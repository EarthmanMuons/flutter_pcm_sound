import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum LogLevel { none, error, standard, verbose }

// Apple Documentation: https://developer.apple.com/documentation/avfaudio/avaudiosessioncategory
enum IosAudioCategory {
  soloAmbient, // same as ambient, but other apps will be muted. Other apps will be muted.
  ambient, // same as soloAmbient, but other apps are not muted.
  playback, // audio will play when phone is locked, like the music app
  playAndRecord, //
}

// Android Documentation: https://developer.android.com/reference/android/media/AudioAttributes
enum AndroidAudioUsage {
  unknown, // USAGE_UNKNOWN
  media, // USAGE_MEDIA (default)
  voiceCommunication, // USAGE_VOICE_COMMUNICATION
  voiceCommunicationSignalling, // USAGE_VOICE_COMMUNICATION_SIGNALLING
  alarm, // USAGE_ALARM
  notification, // USAGE_NOTIFICATION
  notificationRingtone, // USAGE_NOTIFICATION_RINGTONE
  notificationEvent, // USAGE_NOTIFICATION_EVENT
  assistanceAccessibility, // USAGE_ASSISTANCE_ACCESSIBILITY
  assistanceNavigationGuidance, // USAGE_ASSISTANCE_NAVIGATION_GUIDANCE
  assistanceSonification, // USAGE_ASSISTANCE_SONIFICATION
  game, // USAGE_GAME
  assistant, // USAGE_ASSISTANT
}

// Android Documentation: https://developer.android.com/reference/android/media/AudioAttributes
enum AndroidAudioContentType {
  unknown, // CONTENT_TYPE_UNKNOWN
  speech, // CONTENT_TYPE_SPEECH
  music, // CONTENT_TYPE_MUSIC (default)
  movie, // CONTENT_TYPE_MOVIE
  sonification, // CONTENT_TYPE_SONIFICATION
}

/// A change in whether iOS allows playback.
enum PcmInterruption {
  /// Playback stopped and the queue was discarded. Feeding throws a
  /// [PlatformException] with the code `Suspended`.
  began,

  /// Feeding works again, but playback should wait for the user to ask for it.
  ended,

  /// Feeding works again, and playback should continue without being asked.
  endedShouldResume,
}

class FlutterPcmSound {
  static const MethodChannel _channel = MethodChannel(
    'flutter_pcm_sound/methods',
  );

  static Function(int)? onFeedSamplesCallback;

  static void Function(PcmInterruption)? _onInterruption;

  static LogLevel _logLevel = LogLevel.standard;

  static bool _needsStart = true;

  static int _feedCount = 0;

  static int _channelCount = 1;

  /// set log level
  static Future<void> setLogLevel(LogLevel level) async {
    _logLevel = level;
    return await _invokeMethod('setLogLevel', {'log_level': level.index});
  }

  /// setup audio
  /// [sampleRate] is from 4000 to 192000 Hz, and [channelCount] is 1 or 2.
  /// [iosAudioCategory] is iOS only.
  /// [iosAllowBackgroundAudio] is iOS only. When false, entering the background
  /// interrupts playback. See [setInterruptionCallback].
  /// [androidAudioUsage] is Android only. See [AndroidAudioUsage].
  /// [androidAudioContentType] is Android only. See [AndroidAudioContentType].
  static Future<void> setup({
    required int sampleRate,
    required int channelCount,
    IosAudioCategory iosAudioCategory = IosAudioCategory.playback,
    bool iosAllowBackgroundAudio = false,
    AndroidAudioUsage androidAudioUsage = AndroidAudioUsage.media,
    AndroidAudioContentType androidAudioContentType =
        AndroidAudioContentType.music,
  }) async {
    RangeError.checkValueInInterval(sampleRate, 4000, 192000, 'sampleRate');
    RangeError.checkValueInInterval(channelCount, 1, 2, 'channelCount');
    _channelCount = channelCount;
    _needsStart = true; // setup discards anything still queued
    return await _invokeMethod('setup', {
      'sample_rate': sampleRate,
      'num_channels': channelCount,
      'ios_audio_category': iosAudioCategory.name,
      'ios_allow_background_audio': iosAllowBackgroundAudio,
      'android_audio_usage': androidAudioUsage.name,
      'android_audio_content_type': androidAudioContentType.name,
    });
  }

  /// queue 16-bit samples (little endian)
  ///
  /// Throws while playback is suspended. See [setInterruptionCallback].
  ///
  /// Samples from a failed feed are never played. Unless playback was only
  /// suspended, it may need another [setup] before feeds work again.
  ///
  /// [buffer] must hold whole frames, with one sample for each channel.
  static Future<void> feed(PcmArrayInt16 buffer) async {
    if (buffer.bytes.lengthInBytes % (2 * _channelCount) != 0) {
      throw ArgumentError.value(
        buffer.bytes.lengthInBytes,
        'buffer',
        'must hold whole frames of $_channelCount 16-bit samples',
      );
    }
    if (buffer.count == 0) return;
    _needsStart = false;
    final feed = ++_feedCount;
    try {
      await _invokeMethod('feed', {
        // The bytes may be a view into a larger buffer, so send only that part.
        'buffer': Uint8List.sublistView(buffer.bytes),
      });
    } on PlatformException {
      // A newer feed may have been accepted since.
      if (feed == _feedCount) _needsStart = true;
      rethrow;
    }
  }

  /// set the threshold at which we call the
  /// feed callback. i.e. if we have X or fewer
  /// queued frames, the feed callback will be invoked
  static Future<void> setFeedThreshold(int threshold) async {
    return await _invokeMethod('setFeedThreshold', {
      'feed_threshold': threshold,
    });
  }

  /// Your feed callback is invoked _once_ for each of these events:
  /// - Low-buffer event: when the number of queued frames reaches the threshold set with `setFeedThreshold`
  /// - Zero event: when the queue is empty (`remainingFrames == 0`)
  /// The device keeps a small buffer of its own, so the last frames may not have
  /// been heard yet.
  /// Note: once means once per `feed()`. Every time you feed new data, it allows
  /// the plugin to trigger another low-buffer or zero event.
  static void setFeedCallback(Function(int)? callback) {
    onFeedSamplesCallback = callback;
    _channel.setMethodCallHandler(_methodCallHandler);
  }

  /// Called when iOS interrupts playback, such as for a phone call or on
  /// entering the background, and when it can continue.
  ///
  /// The feed callback is not invoked for either. To continue, feed samples
  /// that suit the current moment, or call [start].
  static void setInterruptionCallback(
    void Function(PcmInterruption)? callback,
  ) {
    _onInterruption = callback;
    _channel.setMethodCallHandler(_methodCallHandler);
  }

  /// convenience function:
  ///   * if needed, invokes your feed callback to start playback
  ///   * returns true if your callback was invoked
  static bool start() {
    if (_needsStart && onFeedSamplesCallback != null) {
      onFeedSamplesCallback!(0);
      return true;
    } else {
      return false;
    }
  }

  /// release all audio resources
  static Future<void> release() async {
    _needsStart = true; // release discards anything still queued
    return await _invokeMethod('release');
  }

  static Future<T?> _invokeMethod<T>(String method, [dynamic arguments]) async {
    if (_logLevel.index >= LogLevel.standard.index) {
      String args = '';
      if (method == 'feed') {
        final Uint8List data = arguments['buffer'];
        if (data.lengthInBytes > 6) {
          args =
              '(${data.lengthInBytes ~/ 2} samples) ${data.sublist(0, 6)} ...';
        } else {
          args = '(${data.lengthInBytes ~/ 2} samples) $data';
        }
      } else if (arguments != null) {
        args = arguments.toString();
      }
      debugPrint("[PCM] invoke: $method $args");
    }
    return await _channel.invokeMethod(method, arguments);
  }

  static Future<dynamic> _methodCallHandler(MethodCall call) async {
    if (_logLevel.index >= LogLevel.standard.index) {
      final String func = '[[ ${call.method} ]]';
      final String args = call.arguments.toString();
      debugPrint("[PCM] $func $args");
    }
    switch (call.method) {
      case 'OnFeedSamples':
        final int remainingFrames = call.arguments["remaining_frames"];
        _needsStart = remainingFrames == 0;
        if (onFeedSamplesCallback != null) {
          onFeedSamplesCallback!(remainingFrames);
        }
        break;
      case 'OnInterruption':
        final interruption = PcmInterruption.values.byName(
          call.arguments['event'],
        );
        if (interruption == PcmInterruption.began) _needsStart = true;
        _onInterruption?.call(interruption);
        break;
      default:
        debugPrint('Method not implemented');
    }
  }
}

class PcmArrayInt16 {
  final ByteData bytes;

  PcmArrayInt16({required this.bytes});

  factory PcmArrayInt16.zeros({required int count}) {
    final Uint8List list = Uint8List(count * 2);
    return PcmArrayInt16(bytes: list.buffer.asByteData());
  }

  factory PcmArrayInt16.empty() {
    return PcmArrayInt16.zeros(count: 0);
  }

  factory PcmArrayInt16.fromList(List<int> list) {
    final byteData = ByteData(list.length * 2);
    for (int i = 0; i < list.length; i++) {
      byteData.setInt16(i * 2, list[i], Endian.host);
    }
    return PcmArrayInt16(bytes: byteData);
  }

  int get count => bytes.lengthInBytes ~/ 2;

  int operator [](int idx) {
    final int vv = bytes.getInt16(idx * 2, Endian.host);
    return vv;
  }

  operator []=(int idx, int value) {
    return bytes.setInt16(idx * 2, value, Endian.host);
  }
}
