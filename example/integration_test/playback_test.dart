import 'dart:async';
import 'dart:io';

import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

// Plays silence through the real audio output, so this needs a device.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const sampleRate = 44100;
  late List<int> events;

  Future<void> open({required int threshold}) async {
    await FlutterPcmSound.setLogLevel(LogLevel.none);
    FlutterPcmSound.setFeedCallback(events.add);
    await FlutterPcmSound.setup(sampleRate: sampleRate, channelCount: 1);
    await FlutterPcmSound.setFeedThreshold(threshold);
  }

  Future<void> feed(int frames) =>
      FlutterPcmSound.feed(PcmArrayInt16.zeros(count: frames));

  Future<void> wait(int milliseconds) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  setUp(() => events = []);
  tearDown(FlutterPcmSound.release);

  test('each feed reports a low buffer and then an empty one', () async {
    await open(threshold: 1000);
    await feed(8820);
    await wait(900);

    expect(events, hasLength(2));
    expect(events.first, inInclusiveRange(1, 1000));
    expect(events.last, 0);
  });

  test('playback restarts before and after the output goes idle', () async {
    await open(threshold: 0);
    for (final gap in [0, 90, 900]) {
      await wait(gap);
      events.clear();
      await feed(4410);
      await wait(400);
      expect(events, [0], reason: 'after a gap of $gap ms');
    }
  });

  test('feeding on request keeps up with the sample rate', () async {
    await open(threshold: 2048);
    var fed = 0;
    var drained = 0;
    Future<void> feedMore() {
      fed += 1024;
      return feed(1024);
    }

    FlutterPcmSound.setFeedCallback((remainingFrames) {
      if (remainingFrames == 0) drained++;
      unawaited(feedMore());
    });
    final elapsed = Stopwatch()..start();
    for (var i = 0; i < 4; i++) {
      await feedMore();
    }
    await wait(4000);
    final rate = fed / elapsed.elapsedMicroseconds * 1000000;
    FlutterPcmSound.setFeedCallback(null);

    // Android moves samples into its own buffer in bursts, which can empty the
    // queue without a gap in the sound.
    if (!Platform.isAndroid) expect(drained, 0);
    expect(rate, closeTo(sampleRate, sampleRate * 0.1));
  });

  test('no events arrive after a release', () async {
    for (var i = 0; i < 15; i++) {
      await open(threshold: 1000);
      await feed(sampleRate);
      await wait(20);
      await FlutterPcmSound.release();
      events.clear();
      await wait(20);
      expect(events, isEmpty);
    }
  });

  test('a pending idle stop spares playback that follows', () async {
    await open(threshold: 0);
    await feed(441);
    await wait(100);
    expect(events, [0]);

    await open(threshold: 0);
    events.clear();
    await feed(sampleRate);
    await wait(1400);
    expect(events, [0]);
  });

  test('an idle stop spares samples fed just before it', () async {
    await open(threshold: 0);
    await feed(441);
    await wait(350);
    expect(events, [0]);

    events.clear();
    await feed(sampleRate);
    await wait(1400);
    expect(events, [0]);
  });

  test('raising the threshold reports a queue already below it', () async {
    await open(threshold: 0);
    await feed(22050);
    await FlutterPcmSound.setFeedThreshold(30000);
    await wait(200);
    expect(events, hasLength(1));
    expect(events.single, greaterThan(0));
  });
}
