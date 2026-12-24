<p align="center">
    <img alt="Logo" src="site/logo.png" style="height: 300px;" />
</p>

Send real-time PCM audio (16-bit integer) to your device speakers, from your
Flutter app!

This is a maintained fork of
[chipweinberger/flutter_pcm_sound](https://github.com/chipweinberger/flutter_pcm_sound),
which was archived in October 2026.

## Installation

This fork is not published to pub.dev. Depend on a tagged release:

```yaml
dependencies:
  flutter_pcm_sound:
    git:
      url: https://github.com/EarthmanMuons/flutter_pcm_sound.git
      ref: v4.0.0
```

## No Dependencies

FlutterPcmSound has zero dependencies besides Flutter, Android, iOS, and macOS
themselves.

## For Real-Time Audio, _Not_ Audio Files

Unlike other plugins, `flutter_pcm_sound` does _not_ use audio files (For
example: [flutter_soloud](https://pub.dev/packages/flutter_soloud),
[sound_pool](https://pub.dev/packages/soundpool)).

Instead, `flutter_pcm_sound` is for apps that generate audio in realtime a few
milliseconds before you hear it. For example, using
[dart_melty_soundfont](https://pub.dev/packages/dart_melty_soundfont).

## Callback Based

In contrast to [raw_sound](https://pub.dev/packages/raw_sound), FlutterPcmSound
uses a callback `setFeedCallback` to signal when to feed more samples.

You can lower the feed threshold using `setFeedThreshold` to achieve real time
audio, or increase it to have a cushy buffer.

## Event Based Feeding

Unlike traditional audio libraries which use a high-frequency timer-based audio
callback, `flutter_pcm_sound` uses a low-frequency event-based callback. This
integrates more seamlessly in the existing Flutter event loop, without
necessitating an Isolate to ensure precise timing.

Your feed callback is invoked _once_ for each of these events:

- **Low-buffer event**: the number of queued frames reached the threshold set
  with `setFeedThreshold`, i.e. `remainingFrames <= threshold`.
- **Zero event**: the queue is empty, i.e. `remainingFrames == 0`.

`remainingFrames` counts frames still queued in the plugin. The device keeps a
small buffer of its own, so the last of them may not have been heard yet.

Neither event fires when an interruption discards the queue. See
[Interruptions](#interruptions).

**Note:** _once_ means once per `feed()` — every time you feed new data, the
plugin will trigger another low-buffer or zero event when necessary.

> 💡 **Tip:** By altering how many extra samples you `feed` beyond your
> threshold, you can control how often `flutter_pcm_sound` invokes your feed
> callback.

> 💡 **Tip:** You should still consider running your sound code in a Dart
> `Isolate`, so that it is decoupled from UI framedrops.

## Timer Based Feeding

If you prefer, it's easy to wrap `flutter_pcm_sound` to simulate traditional
timer-based feeding, i.e. invoking your feed callback at a specific preferrred
rate, using a Dart timer.

1.  Set a large feed threshold so that `flutter_pcm_sound` regularly tells you
    its `remainingFrames`

2.  Start a Dart-side `Timer.periodic(...)` or `Ticker`

3.  On each timer tick, call your feed callback with the estimated remaining
    frames. i.e.
    `estimatedRemainingFrames = remainingFrames - (elapsedSeconds * sampleRate)`

 <details>
<summary> For an example, click here</summary>

```dart
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';

typedef FeedCallback = List<int> Function(int remainingFrames);

/// wraps FlutterPcmSound w/ timer-based feeding
class FlutterPcmTimer {
  // --- config ---
  static int _sampleRate = 48000;
  static int _channelCount = 1;
  static int _tickHz = 60;

  // --- state ---
  static FeedCallback? _onFeed;
  static bool _isSetup = false;
  static bool _playing = false;
  static Timer? _timer;

  // last native event snapshot
  static int _lastEventFrames = 0;
  static int _lastEventMicros = 0; // timestamp

  // for UI
  static bool get isPlaying => _playing;

  static Future<void> setup({
    int sampleRate = 48000,
    int channelCount = 1,
    int tickHz = 60,
    IosAudioCategory iosAudioCategory = IosAudioCategory.playback,
    bool iosAllowBackgroundAudio = false,
  }) async {
    _sampleRate = sampleRate;
    _channelCount = channelCount;
    _tickHz = tickHz;

    await FlutterPcmSound.setup(
      sampleRate: _sampleRate,
      channelCount: _channelCount,
      iosAudioCategory: iosAudioCategory,
      iosAllowBackgroundAudio: iosAllowBackgroundAudio,
    );

    // Huge threshold → plugin regularly reports `remainingFrames`.
    await FlutterPcmSound.setFeedThreshold(_sampleRate * 60 * 60 * 24 * 365);

    FlutterPcmSound.setFeedCallback((remaining) {
      _lastEventFrames = remaining;
      _lastEventMicros = _nowMicros();
      if (remaining == 0 && _playing) {
        // Refill ASAP, but outside the native callback.
        scheduleMicrotask(_tick);
      }
    });

    FlutterPcmSound.setInterruptionCallback((interruption) {
      _lastEventFrames = 0; // the queue was discarded
      if (interruption == PcmInterruption.ended) stop();
    });

    _isSetup = true;
  }

  static void setFeedCallback(FeedCallback? cb) => _onFeed = cb;

  static void start() {
    if (!_isSetup) throw StateError('Call FlutterPcmTimer.setup(...) first.');
    if (_playing) return;

    _playing = true;
    FlutterPcmSound.start();

    final period = Duration(milliseconds: (1000 / _tickHz).round());
    _timer ??= Timer.periodic(period, (_) => _tick());
  }

  static void stop() {
    if (!_playing && _timer == null) return;
    _playing = false;
    _timer?.cancel();
    _timer = null;
  }

  // --- internals ---

  static void _tick() async {
    if (!_playing) return;

    final estRemaining = _estimatedRemainingFramesNow();
    if (_onFeed == null) return;

    final samples = _onFeed!(estRemaining);
    if (samples.isEmpty) return;

    if (!_playing) return; // guard before async
    try {
      await FlutterPcmSound.feed(PcmArrayInt16.fromList(samples));
    } on PlatformException catch (e) {
      // Later ticks try again until playback can continue.
      if (e.code != 'Suspended') rethrow;
    }
  }

  static int _estimatedRemainingFramesNow() {
    final lastFrames = _lastEventFrames;
    final lastMicros = _lastEventMicros;
    if (lastMicros == 0) return 0;

    final elapsedMicros = _nowMicros() - lastMicros;
    final elapsedFrames = ((elapsedMicros / 1e6) * _sampleRate).round();
    final est = lastFrames - elapsedFrames;
    return est > 0 ? est : 0;
  }

  static int _nowMicros() => DateTime.now().microsecondsSinceEpoch;
}
```

</details>

## Interruptions

On iOS, a phone call or another app can interrupt playback, as does entering the
background unless `iosAllowBackgroundAudio` is set. The queue is discarded, and
`feed` throws a `PlatformException` with the code `Suspended` until playback can
continue.

The feed callback is not invoked when playback is interrupted or when it can
continue, so an app that relies on it alone stays silent afterward. Use
`setInterruptionCallback` to follow both:

- `PcmInterruption.began`: playback stopped, and the queue was discarded.
- `PcmInterruption.endedShouldResume`: iOS recommends resuming. Feed samples
  that suit the current moment, or call `start()`.
- `PcmInterruption.ended`: playback can continue, but iOS does not recommend
  resuming by itself. Wait for the user to start it again.

Playback continues while the app is only inactive, such as under Control Center.

## One-Pedal Driving

To play audio, just keep calling `feed`.

To stop audio, just stop calling `feed`.

> 💡 **Tip:** If you prefer a traditional timer-based API with `start()` and
> `stop()`, I recommend wrapping `flutter_pcm_sound` as described in
> [Timer Based Feeding](#timer-based-feeding).

## Is Playing?

When your feed callback hits `remainingFrames=0`, the queue is empty and
playback is about to finish. The last frames may still be in the device's own
buffer.

## Usage

```dart
// for testing purposes, a C-Major scale (see example/lib/major_scale.dart)
MajorScale scale = MajorScale(sampleRate: 44100, noteDuration: 0.25);

// invoked whenever we need to feed more samples to the platform
void onFeed(int remainingFrames) async {
    // you could use 'remainingFrames' to feed very precisely.
    // But here we just load a few thousand samples everytime we run low.
    List<int> frame = scale.generate(periods: 20);
    await FlutterPcmSound.feed(PcmArrayInt16.fromList(frame));
}

await FlutterPcmSound.setup(sampleRate: 44100, channelCount: 1);
await FlutterPcmSound.setFeedThreshold(8000);
FlutterPcmSound.setFeedCallback(onFeed);
FlutterPcmSound.setInterruptionCallback((interruption) {
    if (interruption == PcmInterruption.endedShouldResume) FlutterPcmSound.start();
});
FlutterPcmSound.start(); // for convenience. Equivalent to calling onFeed(0);
```

## Example App

Enable the platforms you need.

```
cd ./example
flutter config --enable-android
flutter config --enable-ios
flutter config --enable-macos-desktop
flutter create .
flutter run
```

To run the playback tests, which play silence through a real device:

```
flutter test integration_test -d <device>
```
