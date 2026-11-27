import 'dart:collection';

import 'package:flutter_tts/flutter_tts.dart';

class SpeechAlertQueue {
  SpeechAlertQueue(this._tts, this._onError);

  final FlutterTts _tts;
  final void Function(Object error) _onError;
  final Queue<String> _messages = Queue<String>();
  bool _speaking = false;
  bool _ready = false;
  bool _failed = false;
  bool navigationMode = false;

  Future<void> initialize() async {
    await _tts.setAudioAttributesForNavigation();
    await _tts.awaitSpeakCompletion(true);
    _ready = true;
  }

  void enqueue(String message, {required bool highPriority}) {
    if (navigationMode && !highPriority) {
      return;
    }
    if (message.trim().isEmpty) {
      return;
    }
    _messages.add(message);
    _drain();
  }

  Future<void> _drain() async {
    if (_speaking || !_ready || _failed || _messages.isEmpty) {
      return;
    }
    _speaking = true;
    try {
      while (_messages.isNotEmpty) {
        final result = await _tts.speak(_messages.removeFirst(), focus: true);
        if (result != 1) {
          _onError(StateError('Text-to-speech returned status $result'));
        }
      }
    } on Exception catch (error) {
      _failed = true;
      _onError(error);
    } finally {
      _speaking = false;
      if (!_failed && _messages.isNotEmpty) {
        _drain();
      }
    }
  }
}
