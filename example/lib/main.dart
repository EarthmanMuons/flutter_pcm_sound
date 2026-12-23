import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';

import 'major_scale.dart';

void main() {
  runApp(MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return PcmSoundApp();
  }
}

class PcmSoundApp extends StatefulWidget {
  @override
  State<PcmSoundApp> createState() => _PcmSoundAppState();
}

class _PcmSoundAppState extends State<PcmSoundApp> {
  static const int sampleRate = 48000;
  bool _isPlaying = false;
  int _remainingFrames = 0;
  MajorScale scale = MajorScale(sampleRate: sampleRate, noteDuration: 0.20);

  final GlobalKey<ScaffoldMessengerState> _scaffoldMessengerKey =
      GlobalKey<ScaffoldMessengerState>();

  @override
  void initState() {
    super.initState();
    unawaited(
      FlutterPcmSound.setLogLevel(LogLevel.verbose).onError(_showError),
    );
    unawaited(
      FlutterPcmSound.setup(
        sampleRate: sampleRate,
        channelCount: 1,
      ).onError(_showError),
    );
    unawaited(
      FlutterPcmSound.setFeedThreshold(sampleRate ~/ 10).onError(_showError),
    );
    FlutterPcmSound.setFeedCallback(_onFeed);
    FlutterPcmSound.setInterruptionCallback(_onInterruption);
  }

  @override
  void dispose() {
    unawaited(FlutterPcmSound.release().onError(_showError));
    super.dispose();
  }

  bool _showError(Object? err, StackTrace st) {
    _scaffoldMessengerKey.currentState?.showSnackBar(
      SnackBar(content: Text("feed failed: $err")),
    );
    return true;
  }

  void _onFeed(int remainingFrames) async {
    setState(() {
      _remainingFrames = remainingFrames;
    });

    if (_isPlaying) {
      final List<int> frames = scale.generate(periods: 20);
      await FlutterPcmSound.feed(
        PcmArrayInt16.fromList(frames),
      ).onError(_showError);
    }
  }

  void _onInterruption(PcmInterruption interruption) {
    switch (interruption) {
      case PcmInterruption.began:
        break;
      case PcmInterruption.ended:
        _isPlaying = false;
      case PcmInterruption.endedShouldResume:
        if (_isPlaying) FlutterPcmSound.start();
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      scaffoldMessengerKey: _scaffoldMessengerKey,
      theme: ThemeData(primarySwatch: Colors.blue),
      home: Scaffold(
        appBar: AppBar(centerTitle: true, title: Text('Flutter PCM Sound')),
        body: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              ElevatedButton(
                onPressed: () {
                  _isPlaying = true;
                  FlutterPcmSound.start();
                },
                child: Text('Play'),
              ),
              ElevatedButton(
                onPressed: () {
                  _isPlaying = false;
                },
                child: Text('Stop'),
              ),
              Text('$_remainingFrames Remaining Frames'),
            ],
          ),
        ),
      ),
    );
  }
}
