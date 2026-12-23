package com.lib.flutter_pcm_sound;

import android.media.AudioFormat;
import android.media.AudioTrack;
import android.media.AudioAttributes;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import androidx.annotation.NonNull;

import java.util.Map;
import java.util.HashMap;
import java.util.List;
import java.util.ArrayList;
import java.util.concurrent.LinkedBlockingQueue;
import java.io.StringWriter;
import java.io.PrintWriter;
import java.nio.ByteBuffer;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/**
 * FlutterPcmSoundPlugin implements a "one pedal" PCM sound playback mechanism.
 * Playback starts automatically when samples are fed and stops when no more samples are available.
 */
public class FlutterPcmSoundPlugin implements
    FlutterPlugin,
    MethodChannel.MethodCallHandler
{
    private static final String CHANNEL_NAME = "flutter_pcm_sound/methods";
    private static final String TAG = "FlutterPcmSound";

    // Feed events are only checked between writes, so this also bounds how late they can be.
    private static final int MAX_FRAMES_PER_WRITE = 512;
    private static final long STALLED_WRITE_DELAY_MS = 5;

    private MethodChannel mMethodChannel;
    private Handler mainThreadHandler = new Handler(Looper.getMainLooper());
    private Thread playbackThread;
    private volatile boolean mShouldCleanup = false;

    private AudioTrack mAudioTrack;
    private int mNumChannels;
    private boolean mDidSetup = false;

    private long mFeedThreshold = 8000;
    private long mTotalFeeds = 0;
    private long mLastLowBufferFeed = 0;
    private long mLastZeroFeed = 0;

    // Thread-safe queue for storing audio samples
    private final LinkedBlockingQueue<ByteBuffer> mSamples = new LinkedBlockingQueue<>();

    // Guarded by mSamples
    private long mQueuedBytes = 0;
    private String mPlaybackError = null;

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        BinaryMessenger messenger = binding.getBinaryMessenger();
        mMethodChannel = new MethodChannel(messenger, CHANNEL_NAME);
        mMethodChannel.setMethodCallHandler(this);
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        mMethodChannel.setMethodCallHandler(null);
        cleanup();
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        try {
            switch (call.method) {
                case "setLogLevel": {
                    result.success(true);
                    break;
                }
                case "setup": {
                    int sampleRate = call.argument("sample_rate");
                    mNumChannels = call.argument("num_channels");
                    String androidAudioUsage = call.argument("android_audio_usage");
                    String androidAudioContentType = call.argument("android_audio_content_type");

                    int audioUsage = resolveAudioUsage(androidAudioUsage);
                    int contentType = resolveAudioContentType(androidAudioContentType);

                    // Cleanup existing resources if any
                    cleanup();

                    int channelConfig = (mNumChannels == 2) ?
                        AudioFormat.CHANNEL_OUT_STEREO :
                        AudioFormat.CHANNEL_OUT_MONO;

                    int minBufferSize = AudioTrack.getMinBufferSize(
                        sampleRate, channelConfig, AudioFormat.ENCODING_PCM_16BIT);

                    if (minBufferSize == AudioTrack.ERROR || minBufferSize == AudioTrack.ERROR_BAD_VALUE) {
                        result.error("AudioTrackError", "Invalid buffer size.", null);
                        return;
                    }

                    mAudioTrack = new AudioTrack.Builder()
                        .setAudioAttributes(new AudioAttributes.Builder()
                                .setUsage(audioUsage)
                                .setContentType(contentType)
                                .build())
                        .setAudioFormat(new AudioFormat.Builder()
                                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                .setSampleRate(sampleRate)
                                .setChannelMask(channelConfig)
                                .build())
                        .setBufferSizeInBytes(minBufferSize)
                        .setTransferMode(AudioTrack.MODE_STREAM)
                        .build();

                    if (mAudioTrack.getState() != AudioTrack.STATE_INITIALIZED) {
                        result.error("AudioTrackError", "AudioTrack initialization failed.", null);
                        mAudioTrack.release();
                        mAudioTrack = null;
                        return;
                    }

                    // reset
                    synchronized (mSamples) {
                        mSamples.clear();
                        mQueuedBytes = 0;
                        mPlaybackError = null;
                    }
                    mShouldCleanup = false;

                    // start playback thread
                    playbackThread = new Thread(this::playbackThreadLoop, "PCMPlaybackThread");
                    playbackThread.setPriority(Thread.MAX_PRIORITY);
                    playbackThread.start();

                    mDidSetup = true;

                    result.success(true);
                    break;
                }
                case "feed": {

                    // check setup (to match iOS behavior)
                    if (mDidSetup == false) {
                        result.error("Setup", "must call setup first", null);
                        return;
                    }

                    byte[] buffer = call.argument("buffer");

                    // Split for better performance
                    List<ByteBuffer> chunks = split(buffer, MAX_FRAMES_PER_WRITE * 2 * mNumChannels);

                    // Push samples
                    synchronized (mSamples) {
                        if (mPlaybackError != null) {
                            result.error("AudioTrackError", mPlaybackError, null);
                            return;
                        }
                        for (ByteBuffer chunk : chunks) {
                            mSamples.add(chunk);
                        }
                        mQueuedBytes += buffer.length;
                        mTotalFeeds += 1;
                    }

                    result.success(true);
                    break;
                }
                case "setFeedThreshold": {
                    long feedThreshold = ((Number) call.argument("feed_threshold")).longValue();

                    synchronized (mSamples) {
                        mFeedThreshold = feedThreshold;
                    }

                    result.success(true);
                    break;
                }
                case "release": {
                    cleanup();
                    result.success(true);
                    break;
                }
                default:
                    result.notImplemented();
                    break;
            }


        } catch (Exception e) {
            StringWriter sw = new StringWriter();
            PrintWriter pw = new PrintWriter(sw);
            e.printStackTrace(pw);
            String stackTrace = sw.toString();
            result.error("androidException", e.toString(), stackTrace);
            return;
        }
    }

    /**
     * Cleans up resources by stopping the playback thread and releasing AudioTrack.
     */
    private void cleanup() {
        // stop playback thread
        if (playbackThread != null) {
            mShouldCleanup = true;
            playbackThread.interrupt();
            // Ends a blocking write early, so that the join below is short.
            mAudioTrack.pause();
            mAudioTrack.flush();
            try {
                playbackThread.join();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
            playbackThread = null;
            mAudioTrack.release();
            mAudioTrack = null;
            mDidSetup = false;

            // drop events from the playback that just ended
            mainThreadHandler.removeCallbacksAndMessages(null);
        }
    }

    /**
     * Invokes the 'OnFeedSamples' callback with the number of remaining frames.
     */
    private void invokeFeedCallback(long remainingFrames) {
        Map<String, Object> response = new HashMap<>();
        response.put("remaining_frames", remainingFrames);
        mMethodChannel.invokeMethod("OnFeedSamples", response);
    }

    /**
     * The main loop of the playback thread.
     */
    private void playbackThreadLoop() {
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO);

        PcmWriter writer = new PcmWriter(
            data -> mAudioTrack.write(data, data.remaining(), AudioTrack.WRITE_BLOCKING),
            () -> mShouldCleanup,
            STALLED_WRITE_DELAY_MS);

        mAudioTrack.play();

        while (!mShouldCleanup) {
            int chunkBytes;
            int status;
            try {
                // blocks indefinitely until new data
                ByteBuffer data = mSamples.take();
                chunkBytes = data.remaining();
                status = writer.write(data);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                continue;
            }

            if (status < 0) {
                Log.e(TAG, "AudioTrack write failed: " + status);
                synchronized (mSamples) {
                    mSamples.clear();
                    mQueuedBytes = 0;
                    mPlaybackError = "AudioTrack write failed (" + status + "), call setup again";
                }
                // ask for samples, so that the next feed reports the error
                mainThreadHandler.post(() -> invokeFeedCallback(0));
                break;
            }

            long remainingFrames;
            long totalFeeds;
            long feedThreshold;

            // grab shared data
            synchronized (mSamples) {
                mQueuedBytes -= chunkBytes;
                remainingFrames = mQueuedBytes / (2 * mNumChannels);
                totalFeeds = mTotalFeeds;
                feedThreshold = mFeedThreshold;
            }

            // check for events
            boolean isLowBufferEvent = (remainingFrames <= feedThreshold) && (mLastLowBufferFeed != totalFeeds);
            boolean isZeroCrossingEvent = (remainingFrames == 0) && (mLastZeroFeed != totalFeeds);

            // send events
            if (isLowBufferEvent || isZeroCrossingEvent) {
                if (isLowBufferEvent) {mLastLowBufferFeed = totalFeeds;}
                if (isZeroCrossingEvent) {mLastZeroFeed = totalFeeds;}
                mainThreadHandler.post(() -> invokeFeedCallback(remainingFrames));
            }
        }
    }


    private List<ByteBuffer> split(byte[] buffer, int maxSize) {
        List<ByteBuffer> chunks = new ArrayList<>();
        int offset = 0;
        while (offset < buffer.length) {
            int length = Math.min(buffer.length - offset, maxSize);
            ByteBuffer b = ByteBuffer.wrap(buffer, offset, length);
            chunks.add(b);
            offset += length;
        }
        return chunks;
    }

    private int resolveAudioUsage(String value) {
        if (value == null) return AudioAttributes.USAGE_MEDIA;
        switch (value) {
            case "unknown":                      return AudioAttributes.USAGE_UNKNOWN;
            case "voiceCommunication":           return AudioAttributes.USAGE_VOICE_COMMUNICATION;
            case "voiceCommunicationSignalling": return AudioAttributes.USAGE_VOICE_COMMUNICATION_SIGNALLING;
            case "alarm":                        return AudioAttributes.USAGE_ALARM;
            case "notification":                 return AudioAttributes.USAGE_NOTIFICATION;
            case "notificationRingtone":         return AudioAttributes.USAGE_NOTIFICATION_RINGTONE;
            case "notificationEvent":            return AudioAttributes.USAGE_NOTIFICATION_EVENT;
            case "assistanceAccessibility":      return AudioAttributes.USAGE_ASSISTANCE_ACCESSIBILITY;
            case "assistanceNavigationGuidance": return AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE;
            case "assistanceSonification":       return AudioAttributes.USAGE_ASSISTANCE_SONIFICATION;
            case "game":                         return AudioAttributes.USAGE_GAME;
            case "assistant":                    return AudioAttributes.USAGE_ASSISTANT;
            case "media":
            default:                             return AudioAttributes.USAGE_MEDIA;
        }
    }

    private int resolveAudioContentType(String value) {
        if (value == null) return AudioAttributes.CONTENT_TYPE_MUSIC;
        switch (value) {
            case "unknown":      return AudioAttributes.CONTENT_TYPE_UNKNOWN;
            case "speech":       return AudioAttributes.CONTENT_TYPE_SPEECH;
            case "movie":        return AudioAttributes.CONTENT_TYPE_MOVIE;
            case "sonification": return AudioAttributes.CONTENT_TYPE_SONIFICATION;
            case "music":
            default:             return AudioAttributes.CONTENT_TYPE_MUSIC;
        }
    }
}
