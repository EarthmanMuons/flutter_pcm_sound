import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('flutter_pcm_sound/methods');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;

  setUp(() async {
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await FlutterPcmSound.setLogLevel(LogLevel.none);
    calls.clear();
  });

  Future<void> deviceReports(int remainingFrames) =>
      messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(
          MethodCall('OnFeedSamples', {'remaining_frames': remainingFrames}),
        ),
        (_) {},
      );

  Future<void> deviceInterrupts(String event) =>
      messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(
          MethodCall('OnInterruption', {'event': event}),
        ),
        (_) {},
      );

  test('feed sends samples as 16-bit bytes', () async {
    await FlutterPcmSound.feed(PcmArrayInt16.fromList([1, -2]));

    expect(calls.single.method, 'feed');
    final buffer = (calls.single.arguments as Map)['buffer'] as Uint8List;
    expect(Int16List.sublistView(Uint8List.fromList(buffer)), [1, -2]);
  });

  test('feed sends only the viewed part of a larger buffer', () async {
    final samples = Int16List.fromList([1, 2, 3, 4]);
    await FlutterPcmSound.feed(
      PcmArrayInt16(bytes: ByteData.sublistView(samples, 1, 3)),
    );

    final buffer = (calls.single.arguments as Map)['buffer'] as Uint8List;
    expect(Int16List.sublistView(Uint8List.fromList(buffer)), [2, 3]);
  });

  for (final (name, discard) in [
    ('release', FlutterPcmSound.release),
    ('setup', () => FlutterPcmSound.setup(sampleRate: 44100, channelCount: 1)),
  ]) {
    test('start asks for samples after $name discards the queue', () async {
      final requests = <int>[];
      FlutterPcmSound.setFeedCallback(requests.add);
      addTearDown(() => FlutterPcmSound.setFeedCallback(null));

      await FlutterPcmSound.feed(PcmArrayInt16.zeros(count: 8));
      await discard();

      expect(FlutterPcmSound.start(), isTrue);
      expect(requests, [0]);
    });
  }

  test('start asks for samples only when nothing is playing', () async {
    final requests = <int>[];
    FlutterPcmSound.setFeedCallback(requests.add);
    addTearDown(() => FlutterPcmSound.setFeedCallback(null));

    await deviceReports(0);
    expect(FlutterPcmSound.start(), isTrue);
    expect(requests, [0, 0]);

    await FlutterPcmSound.feed(PcmArrayInt16.zeros(count: 8));
    expect(FlutterPcmSound.start(), isFalse);

    await deviceReports(4);
    expect(requests, [0, 0, 4]);
  });

  test('interruptions are reported apart from requests for samples', () async {
    final requests = <int>[];
    final interruptions = <PcmInterruption>[];
    FlutterPcmSound.setFeedCallback(requests.add);
    FlutterPcmSound.setInterruptionCallback(interruptions.add);
    addTearDown(() {
      FlutterPcmSound.setFeedCallback(null);
      FlutterPcmSound.setInterruptionCallback(null);
    });

    for (final event in ['began', 'ended', 'endedShouldResume']) {
      await deviceInterrupts(event);
    }

    expect(interruptions, PcmInterruption.values);
    expect(requests, isEmpty);
  });

  test('start asks for samples after an interruption', () async {
    final requests = <int>[];
    FlutterPcmSound.setFeedCallback(requests.add);
    addTearDown(() => FlutterPcmSound.setFeedCallback(null));

    await FlutterPcmSound.feed(PcmArrayInt16.zeros(count: 8));
    await deviceInterrupts('began');
    await deviceInterrupts('ended');

    expect(FlutterPcmSound.start(), isTrue);
    expect(requests, [0]);
  });

  test('start does nothing if a feed resumed playback already', () async {
    final requests = <int>[];
    FlutterPcmSound.setFeedCallback(requests.add);
    addTearDown(() => FlutterPcmSound.setFeedCallback(null));

    await deviceInterrupts('began');
    await FlutterPcmSound.feed(PcmArrayInt16.zeros(count: 8));
    await deviceInterrupts('ended');

    expect(FlutterPcmSound.start(), isFalse);
    expect(requests, isEmpty);
  });

  test('setup rejects unsupported formats', () async {
    for (final (sampleRate, channelCount) in [(44100, 0), (44100, 3), (0, 1)]) {
      await expectLater(
        FlutterPcmSound.setup(
          sampleRate: sampleRate,
          channelCount: channelCount,
        ),
        throwsRangeError,
      );
    }
    expect(calls, isEmpty);
  });

  test('feed rejects incomplete frames', () async {
    await FlutterPcmSound.setup(sampleRate: 44100, channelCount: 2);
    addTearDown(
      () => FlutterPcmSound.setup(sampleRate: 44100, channelCount: 1),
    );
    calls.clear();

    await expectLater(
      FlutterPcmSound.feed(PcmArrayInt16.zeros(count: 3)),
      throwsArgumentError,
    );
    await FlutterPcmSound.feed(PcmArrayInt16.zeros(count: 4));
    expect(calls, hasLength(1));
  });

  test('feed ignores an empty buffer', () async {
    await FlutterPcmSound.feed(PcmArrayInt16.empty());
    expect(calls, isEmpty);
  });

  group('after a failed feed', () {
    late List<Completer<bool>> replies;
    late List<int> requests;

    setUp(() {
      replies = [];
      messenger.setMockMethodCallHandler(channel, (call) {
        replies.add(Completer<bool>());
        return replies.last.future;
      });
      requests = [];
      FlutterPcmSound.setFeedCallback(requests.add);
      addTearDown(() => FlutterPcmSound.setFeedCallback(null));
    });

    Future<void> feed() => FlutterPcmSound.feed(PcmArrayInt16.zeros(count: 8));
    final suspended = PlatformException(code: 'Suspended');

    test('start asks for samples', () async {
      final failing = expectLater(feed(), throwsA(isA<PlatformException>()));
      await pumpEventQueue();
      replies.single.completeError(suspended);
      await failing;

      expect(FlutterPcmSound.start(), isTrue);
      expect(requests, [0]);
    });

    test('start asks for samples despite a newer empty feed', () async {
      final failing = expectLater(feed(), throwsA(isA<PlatformException>()));
      await FlutterPcmSound.feed(PcmArrayInt16.empty());
      await pumpEventQueue();
      replies.single.completeError(suspended);
      await failing;

      expect(FlutterPcmSound.start(), isTrue);
      expect(requests, [0]);
    });

    test('start does nothing if a newer feed is playing', () async {
      final failing = expectLater(feed(), throwsA(isA<PlatformException>()));
      final playing = feed();
      await pumpEventQueue();
      replies.first.completeError(suspended);
      replies.last.complete(true);
      await Future.wait([failing, playing]);

      expect(FlutterPcmSound.start(), isFalse);
      expect(requests, isEmpty);
    });
  });
}
