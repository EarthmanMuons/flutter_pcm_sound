#import "FlutterPcmSoundPlugin.h"
#import "PcmQueue.h"
#import <AudioToolbox/AudioToolbox.h>

#if TARGET_OS_IOS
#import <AVFoundation/AVFoundation.h>
#endif

#define kOutputBus 0
#define NAMESPACE @"flutter_pcm_sound"

typedef NS_ENUM(NSUInteger, LogLevel) {
    none = 0,
    error = 1,
    standard = 2,
    verbose = 3,
};

// How long the audio unit plays silence before stopping, so that brief gaps
// between feeds don't restart it.
static const int64_t kIdleStopDelay = 500 * NSEC_PER_MSEC;

// Everything the render callback uses. It runs on a real-time thread, so it
// must not lock, allocate, or send Objective-C messages.
typedef struct {
    PcmQueue queue;
    size_t bytesPerFrame;
    _Atomic(uint64_t) feedThreshold;
    // The value of PcmQueueWritten when each event was last sent.
    _Atomic(uint64_t) lastLowBufferFeed;
    _Atomic(uint64_t) lastZeroFeed;
    __unsafe_unretained dispatch_source_t eventSource;
} PcmPlayback;

typedef struct {
    uint64_t feed;
    uint64_t remainingFrames;
    bool isLowBuffer;
    bool isZero;
} PcmEvents;

static PcmEvents PendingEvents(PcmPlayback *playback)
{
    PcmEvents events;
    events.feed = PcmQueueWritten(&playback->queue);
    events.remainingFrames = PcmQueueLength(&playback->queue) / playback->bytesPerFrame;
    events.isLowBuffer = events.remainingFrames <= atomic_load(&playback->feedThreshold)
        && atomic_load(&playback->lastLowBufferFeed) != events.feed;
    events.isZero = events.remainingFrames == 0
        && atomic_load(&playback->lastZeroFeed) != events.feed;
    return events;
}

@interface FlutterPcmSoundPlugin ()
@property(nonatomic) NSObject<FlutterPluginRegistrar> *registrar;
@property(nonatomic) FlutterMethodChannel *mMethodChannel;
@property(nonatomic) LogLevel mLogLevel;
// Serializes all audio session and audio unit work, which can block.
@property(nonatomic) dispatch_queue_t mAudioQueue;
@property(nonatomic) AudioComponentInstance mAudioUnit;
@property(nonatomic) PcmPlayback *mPlayback;
@property(nonatomic) dispatch_source_t mEventSource;
@property(nonatomic) int mNumChannels;
@property(nonatomic) int mFeedThreshold;
@property(nonatomic) bool mDidSetup;
// From entering the background until the app is active again. Starting any
// earlier, such as just after an unlock, can fail with code 561015905.
@property(nonatomic) BOOL mIsInBackground;
@property(nonatomic) BOOL mIsInterrupted;
// Whether feeds may check if the interruption is over, since iOS refused to
// activate the session in the foreground and may never report the end.
@property(nonatomic) BOOL mMayRetryActivation;
// Whether feeds are rejected, because of either condition above.
@property(nonatomic) BOOL mIsSuspended;
@property(nonatomic) BOOL mShouldResume;
@property(nonatomic) BOOL mNeedsActivation;
@property(nonatomic) BOOL mAllowBackgroundAudio;
@end

@implementation FlutterPcmSoundPlugin

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar
{
    FlutterMethodChannel *methodChannel = [FlutterMethodChannel methodChannelWithName:NAMESPACE @"/methods"
                                                                    binaryMessenger:[registrar messenger]];

    FlutterPcmSoundPlugin *instance = [[FlutterPcmSoundPlugin alloc] init];
    instance.mMethodChannel = methodChannel;
    instance.mLogLevel = verbose;
    instance.mAudioQueue = dispatch_queue_create("flutter_pcm_sound.audio",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    instance.mFeedThreshold = 8000;
    instance.mDidSetup = false;
    instance.mAllowBackgroundAudio = false;

#if TARGET_OS_IOS
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:instance selector:@selector(onDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:instance selector:@selector(onDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:instance selector:@selector(onInterruption:) name:AVAudioSessionInterruptionNotification object:[AVAudioSession sharedInstance]];
#endif

    [registrar addMethodCallDelegate:instance channel:methodChannel];

#if TARGET_OS_IOS
    // Required to receive detachFromEngineForRegistrar.
    [registrar publish:instance];
#endif
}

- (void)dealloc
{
    [self cleanup];
}

#if TARGET_OS_IOS
- (void)detachFromEngineForRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    self.mMethodChannel = nil;
    dispatch_async(self.mAudioQueue, ^{
        [self cleanup];
    });
}

- (void)onDidEnterBackground:(NSNotification *)note {
    dispatch_async(self.mAudioQueue, ^{
        self.mIsInBackground = YES;
        [self updateSuspension];
    });
}

- (void)onDidBecomeActive:(NSNotification *)note {
    dispatch_async(self.mAudioQueue, ^{
        self.mIsInBackground = NO;
        if (self.mDidSetup && self.mIsInterrupted) {
            self.mMayRetryActivation = ![self endInterruptionIfPossible];
        }
        [self updateSuspension];
    });
}

// iOS may never report the end of an interruption, but it refuses to activate
// the session during one that is still in progress.
- (BOOL)endInterruptionIfPossible {
    if ([self activateSession] != nil) {return NO;}
    self.mIsInterrupted = NO;
    self.mMayRetryActivation = NO;
    // Only iOS can recommend resuming, and it has not.
    self.mShouldResume = NO;
    return YES;
}

- (void)onInterruption:(NSNotification *)note {
    NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    NSUInteger options = [note.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
    dispatch_async(self.mAudioQueue, ^{
        self.mIsInterrupted = type == AVAudioSessionInterruptionTypeBegan;
        self.mMayRetryActivation = NO;
        if (!self.mIsInterrupted && !(options & AVAudioSessionInterruptionOptionShouldResume)) {
            self.mShouldResume = NO;
        }
        [self updateSuspension];
    });
}

- (void)updateSuspension {
    if (!self.mDidSetup) {return;}
    BOOL isSuspended = self.mIsInterrupted || (self.mIsInBackground && !self.mAllowBackgroundAudio);
    if (isSuspended == self.mIsSuspended) {return;}
    self.mIsSuspended = isSuspended;

    if (isSuspended) {
        self.mShouldResume = YES;
        self.mNeedsActivation = YES;
        // Samples queued for this moment would play late.
        [self stopAndDiscardQueue];
        [self sendInterruption:@"began"];
    } else {
        // If this fails, the next feed tries again.
        BOOL isActive = !self.mNeedsActivation || [self activateSession] == nil;
        [self sendInterruption:isActive && self.mShouldResume ? @"endedShouldResume" : @"ended"];
    }
}

- (NSError *)activateSession {
    NSError *error = nil;
    if ([[AVAudioSession sharedInstance] setActive:YES error:&error]) {
        self.mNeedsActivation = NO;
        return nil;
    }
    NSLog(@"Error activating AVAudioSession: %@", error);
    return error;
}

- (void)sendInterruption:(NSString *)event {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.mMethodChannel invokeMethod:@"OnInterruption" arguments:@{@"event": event}];
    });
}
#endif

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result
{
    FlutterResult mainThreadResult = ^(id value) {
        dispatch_async(dispatch_get_main_queue(), ^{
            result(value);
        });
    };
    dispatch_async(self.mAudioQueue, ^{
        [self performMethodCall:call result:mainThreadResult];
    });
}

- (void)performMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result
{
    @try
    {
        if ([@"setLogLevel" isEqualToString:call.method])
        {
            NSDictionary *args = (NSDictionary*)call.arguments;
            NSNumber *logLevelNumber  = args[@"log_level"];

            self.mLogLevel = (LogLevel)[logLevelNumber integerValue];

            result(@YES);
        }
        else if ([@"setup" isEqualToString:call.method])
        {
            NSDictionary *args = (NSDictionary*)call.arguments;
            NSNumber *sampleRate       = args[@"sample_rate"];
            NSNumber *numChannels      = args[@"num_channels"];
#if TARGET_OS_IOS
            NSString *iosAudioCategory = args[@"ios_audio_category"];
            self.mAllowBackgroundAudio = [args[@"ios_allow_background_audio"] boolValue];
#endif

            // First, so that a failed setup leaves nothing in the old format.
            [self cleanup];

            self.mNumChannels = [numChannels intValue];

#if TARGET_OS_IOS
            // iOS audio category
            AVAudioSessionCategory category = AVAudioSessionCategorySoloAmbient;
            if ([iosAudioCategory isEqualToString:@"ambient"]) {
                category = AVAudioSessionCategoryAmbient;
            } else if ([iosAudioCategory isEqualToString:@"soloAmbient"]) {
                category = AVAudioSessionCategorySoloAmbient;
            } else if ([iosAudioCategory isEqualToString:@"playback"]) {
                category = AVAudioSessionCategoryPlayback;
            }
            else if ([iosAudioCategory isEqualToString:@"playAndRecord"]) {
                category = AVAudioSessionCategoryPlayAndRecord;
            }
            
            // Set the AVAudioSession category based on the string value
            NSError *error = nil;
            [[AVAudioSession sharedInstance] setCategory:category error:&error];
            if (error) {
                NSLog(@"Error setting AVAudioSession category: %@", error);
                result([FlutterError errorWithCode:@"AVAudioSessionError" 
                                        message:@"Error setting AVAudioSession category" 
                                        details:[error localizedDescription]]);
                return;
            }
            
            // Activate the audio session
            [[AVAudioSession sharedInstance] setActive:YES error:&error];
            if (error) {
                NSLog(@"Error activating AVAudioSession: %@", error);
                result([FlutterError errorWithCode:@"AVAudioSessionError" 
                                        message:@"Error activating AVAudioSession" 
                                        details:[error localizedDescription]]);
                return;
            }
#endif

            if (![self createPlayback]) {
                result([FlutterError errorWithCode:@"OutOfMemory" message:@"could not create the sample queue" details:nil]);
                return;
            }

            // create
            AudioComponentDescription desc;
            desc.componentType = kAudioUnitType_Output;
#if TARGET_OS_IOS
            desc.componentSubType = kAudioUnitSubType_RemoteIO;
#else // MacOS
            desc.componentSubType = kAudioUnitSubType_DefaultOutput;
#endif
            desc.componentFlags = 0;
            desc.componentFlagsMask = 0;
            desc.componentManufacturer = kAudioUnitManufacturer_Apple;

            AudioComponent inputComponent = AudioComponentFindNext(NULL, &desc);
            OSStatus status = AudioComponentInstanceNew(inputComponent, &_mAudioUnit);
            if (status != noErr) {
                NSString* message = [NSString stringWithFormat:@"AudioComponentInstanceNew failed. OSStatus: %@", @(status)];
                result([FlutterError errorWithCode:@"AudioUnitError" message:message details:nil]);
                return;
            }

            // set stream format
            AudioStreamBasicDescription audioFormat = {0};
            audioFormat.mSampleRate = [sampleRate intValue];
            audioFormat.mFormatID = kAudioFormatLinearPCM;
            audioFormat.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
            audioFormat.mFramesPerPacket = 1;
            audioFormat.mChannelsPerFrame = self.mNumChannels;
            audioFormat.mBitsPerChannel = 16;
            audioFormat.mBytesPerFrame = self.mNumChannels * (audioFormat.mBitsPerChannel / 8);
            audioFormat.mBytesPerPacket = audioFormat.mBytesPerFrame * audioFormat.mFramesPerPacket;

            status = AudioUnitSetProperty(_mAudioUnit,
                                    kAudioUnitProperty_StreamFormat,
                                    kAudioUnitScope_Input,
                                    kOutputBus,
                                    &audioFormat,
                                    sizeof(audioFormat));
            if (status != noErr) {
                NSString* message = [NSString stringWithFormat:@"AudioUnitSetProperty StreamFormat failed. OSStatus: %@", @(status)];
                result([FlutterError errorWithCode:@"AudioUnitError" message:message details:nil]);
                return;
            }

            // set callback
            AURenderCallbackStruct callback;
            callback.inputProc = RenderCallback;
            callback.inputProcRefCon = _mPlayback;

            status = AudioUnitSetProperty(_mAudioUnit,
                                kAudioUnitProperty_SetRenderCallback,
                                kAudioUnitScope_Global,
                                kOutputBus,
                                &callback,
                                sizeof(callback));
            if (status != noErr) {
                NSString* message = [NSString stringWithFormat:@"AudioUnitSetProperty SetRenderCallback failed. OSStatus: %@", @(status)];
                result([FlutterError errorWithCode:@"AudioUnitError" message:message details:nil]);
                return;
            }

            // initialize
            status = AudioUnitInitialize(_mAudioUnit);
            if (status != noErr) {
                NSString* message = [NSString stringWithFormat:@"AudioUnitInitialize failed. OSStatus: %@", @(status)];
                result([FlutterError errorWithCode:@"AudioUnitError" message:message details:nil]);
                return;
            }

            self.mDidSetup = true;
            self.mIsInterrupted = NO;
            self.mMayRetryActivation = NO;
            self.mIsSuspended = self.mIsInBackground && !self.mAllowBackgroundAudio;
            self.mShouldResume = YES;
            self.mNeedsActivation = NO;
            
            result(@YES);
        }
        else if ([@"feed" isEqualToString:call.method])
        {
            // setup check
            if (self.mDidSetup == false) {
                result([FlutterError errorWithCode:@"Setup" message:@"must call setup first" details:nil]);
                return;
            }

#if TARGET_OS_IOS
            if (self.mMayRetryActivation && !self.mIsInBackground && [self endInterruptionIfPossible]) {
                [self updateSuspension];
            }
#endif

            if (self.mIsSuspended) {
                result([FlutterError errorWithCode:@"Suspended" message:@"playback is interrupted or in the background" details:nil]);
                return;
            }

#if TARGET_OS_IOS
            if (self.mNeedsActivation) {
                NSError *error = [self activateSession];
                if (error != nil) {
                    result([FlutterError errorWithCode:@"AVAudioSessionError"
                                            message:@"Error activating AVAudioSession"
                                            details:[error localizedDescription]]);
                    return;
                }
            }
#endif

            NSDictionary *args = (NSDictionary*)call.arguments;
            FlutterStandardTypedData *buffer = args[@"buffer"];

            if (buffer.data.length == 0) {
                result(@YES);
                return;
            }

            if (!PcmQueueWrite(&_mPlayback->queue, buffer.data.bytes, buffer.data.length)) {
                result([FlutterError errorWithCode:@"OutOfMemory" message:@"could not queue samples" details:nil]);
                return;
            }

            // start
            OSStatus status = AudioOutputUnitStart(_mAudioUnit);
            if (status != noErr) {
                [self stopAndDiscardQueue];
                NSString* message = [NSString stringWithFormat:@"AudioOutputUnitStart failed. OSStatus: %@", @(status)];
                result([FlutterError errorWithCode:@"AudioUnitError" message:message details:nil]);
                return;
            }

            result(@YES);
        }
        else if ([@"setFeedThreshold" isEqualToString:call.method])
        {
            NSDictionary *args = (NSDictionary*)call.arguments;
            NSNumber *feedThreshold = args[@"feed_threshold"];

            self.mFeedThreshold = MAX(0, [feedThreshold intValue]);
            if (_mPlayback != NULL) {
                atomic_store(&_mPlayback->feedThreshold, (uint64_t)self.mFeedThreshold);
            }

            result(@YES);
        }
        else if([@"release" isEqualToString:call.method])
        {
            [self cleanup];
            result(@YES);
        }
        else
        {
            result([FlutterError errorWithCode:@"functionNotImplemented" message:call.method details:nil]);
        }
    }
    @catch (NSException *e)
    {
        NSString *stackTrace = [[e callStackSymbols] componentsJoinedByString:@"\n"];
        NSDictionary *details = @{@"stackTrace": stackTrace};
        result([FlutterError errorWithCode:@"iosException" message:[e reason] details:details]);
    }
}

- (void)cleanup
{
    if (_mAudioUnit != nil) {
        AudioOutputUnitStop(_mAudioUnit);
        AudioUnitUninitialize(_mAudioUnit);

        // A late render must not reach a deallocated plugin.
        AURenderCallbackStruct noCallback = {0};
        AudioUnitSetProperty(_mAudioUnit,
                             kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Global,
                             kOutputBus,
                             &noCallback,
                             sizeof(noCallback));

        OSStatus status = AudioComponentInstanceDispose(_mAudioUnit);
        if (status != noErr) {
            NSLog(@"AudioComponentInstanceDispose failed. OSStatus: %@", @(status));
            // Leaked along with its event source, since a render may still be
            // using them.
            if (_mEventSource != nil) {(void)CFBridgingRetain(_mEventSource);}
            _mPlayback = NULL;
        }
        _mAudioUnit = nil;
        self.mDidSetup = false;
    }
    if (_mEventSource != nil) {
        dispatch_source_cancel(_mEventSource);
        _mEventSource = nil;
    }
    if (_mPlayback != NULL) {
        PcmQueueDispose(&_mPlayback->queue);
        free(_mPlayback);
        _mPlayback = NULL;
    }
}

- (BOOL)createPlayback
{
    PcmPlayback *playback = calloc(1, sizeof(PcmPlayback));
    if (playback == NULL) {return NO;}
    if (!PcmQueueInit(&playback->queue)) {
        free(playback);
        return NO;
    }
    playback->bytesPerFrame = self.mNumChannels * sizeof(short);
    atomic_init(&playback->feedThreshold, (uint64_t)self.mFeedThreshold);

    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, self.mAudioQueue);
    __weak FlutterPcmSoundPlugin *weakSelf = self;
    dispatch_source_set_event_handler(source, ^{
        [weakSelf sendPendingEvents];
    });
    dispatch_resume(source);

    playback->eventSource = source;
    self.mEventSource = source;
    self.mPlayback = playback;
    return YES;
}

- (void)sendPendingEvents
{
    if (_mPlayback == NULL) {return;}
    PcmEvents events = PendingEvents(_mPlayback);
    if (!events.isLowBuffer && !events.isZero) {return;}

    if (events.isLowBuffer) {atomic_store(&_mPlayback->lastLowBufferFeed, events.feed);}
    if (events.isZero) {
        atomic_store(&_mPlayback->lastZeroFeed, events.feed);
        [self stopIfStillIdleAfterFeed:events.feed];
    }

    NSDictionary *response = @{@"remaining_frames": @(events.remainingFrames)};
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.mMethodChannel invokeMethod:@"OnFeedSamples" arguments:response];
    });
}

- (void)stopIfStillIdleAfterFeed:(uint64_t)feed
{
    // Identifies the playback, which release or setup may replace in the meantime.
    dispatch_source_t source = self.mEventSource;
    __weak FlutterPcmSoundPlugin *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kIdleStopDelay), self.mAudioQueue, ^{
        FlutterPcmSoundPlugin *strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf.mEventSource != source) {return;}
        if (PcmQueueWritten(&strongSelf.mPlayback->queue) != feed) {return;}
        [strongSelf stopAudioUnit];
    });
}

- (void)stopAndDiscardQueue
{
    if (![self stopAudioUnit]) {
        // The queue may still be in use, so only disposing of the audio unit
        // ensures that it is never heard. Playback then needs another setup.
        [self cleanup];
        return;
    }
    PcmQueue *queue = &_mPlayback->queue;
    PcmQueueClear(queue);
    atomic_store(&_mPlayback->lastLowBufferFeed, PcmQueueWritten(queue));
    atomic_store(&_mPlayback->lastZeroFeed, PcmQueueWritten(queue));
}

- (BOOL)stopAudioUnit
{
    if (_mAudioUnit == nil) {return YES;}
    OSStatus status = AudioOutputUnitStop(_mAudioUnit);
    if (status != noErr) {
        NSLog(@"AudioOutputUnitStop failed. OSStatus: %@", @(status));
    }
    return status == noErr;
}


static OSStatus RenderCallback(void *inRefCon,
                               AudioUnitRenderActionFlags *ioActionFlags,
                               const AudioTimeStamp *inTimeStamp,
                               UInt32 inBusNumber,
                               UInt32 inNumberFrames,
                               AudioBufferList *ioData)
{
    PcmPlayback *playback = inRefCon;
    AudioBuffer *buffer = &ioData->mBuffers[0];

    size_t copied = PcmQueueRead(&playback->queue, buffer->mData, buffer->mDataByteSize);
    memset((uint8_t *)buffer->mData + copied, 0, buffer->mDataByteSize - copied);
    if (copied == 0) {
        *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
    }

    PcmEvents events = PendingEvents(playback);
    if (events.isLowBuffer || events.isZero) {
        dispatch_source_merge_data(playback->eventSource, 1);
    }

    return noErr;
}


@end
