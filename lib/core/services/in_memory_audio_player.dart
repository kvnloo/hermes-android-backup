// In-memory audio playback for streaming PCM WAV segments and server TTS bytes.
//
// Audio bytes are never written to disk or logged on any platform:
// - Android & Windows use `audioplayers`'s in-memory `BytesSource`.
// - iOS, macOS & Linux (where `audioplayers` `BytesSource` would write a temp
//   file under `getTemporaryDirectory()`) play via an ephemeral loopback HTTP
//   server serving strictly from RAM with a random 128-bit token path and
//   full HTTP byte-range (`206 Partial Content`) support for AVPlayer/GStreamer.
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../controllers/hands_free_conversation_controller.dart'
    show HandsFreeSpeechOutcome;
import '../parked_automotive.dart';

/// Builds a finite-length little-endian RIFF/WAVE buffer wrapping signed
/// 16-bit PCM [pcmS16Le] in memory.
Uint8List buildPcmWavBytes(
  Uint8List pcmS16Le, {
  required int sampleRate,
  int channels = 1,
}) {
  final safeRate = sampleRate.clamp(8000, 96000);
  final safeChannels = channels.clamp(1, 2);
  final frameAlign = safeChannels * 2;
  final usableBytes = pcmS16Le.length - (pcmS16Le.length % frameAlign);
  final byteRate = safeRate * frameAlign;
  final totalSize = 44 + usableBytes;

  final out = Uint8List(totalSize);
  final view = ByteData.sublistView(out);

  // "RIFF"
  out[0] = 0x52;
  out[1] = 0x49;
  out[2] = 0x46;
  out[3] = 0x46;
  view.setUint32(4, 36 + usableBytes, Endian.little);
  // "WAVE"
  out[8] = 0x57;
  out[9] = 0x41;
  out[10] = 0x56;
  out[11] = 0x45;
  // "fmt "
  out[12] = 0x66;
  out[13] = 0x6D;
  out[14] = 0x74;
  out[15] = 0x20;
  view.setUint32(16, 16, Endian.little); // PCM fmt chunk size
  view.setUint16(20, 1, Endian.little); // PCM format = 1
  view.setUint16(22, safeChannels, Endian.little);
  view.setUint32(24, safeRate, Endian.little);
  view.setUint32(28, byteRate, Endian.little);
  view.setUint16(32, frameAlign, Endian.little);
  view.setUint16(34, 16, Endian.little); // bits per sample
  // "data"
  out[36] = 0x64;
  out[37] = 0x61;
  out[38] = 0x74;
  out[39] = 0x61;
  view.setUint32(40, usableBytes, Endian.little);
  if (usableBytes > 0) {
    out.setRange(44, 44 + usableBytes, pcmS16Le, 0);
  }
  return out;
}

/// Ephemeral loopback HTTP server that serves a single in-memory audio clip
/// over `http://127.0.0.1:<port>/a/<nonce>.<ext>` so platforms whose audio
/// plugin lacks an in-memory byte source never write audio to disk.
class InMemoryLoopbackAudioServer {
  HttpServer? _server;
  String? _activePath;
  Uint8List? _activeBytes;
  String _activeMimeType = 'audio/wav';
  bool _disposed = false;
  final Random _random = Random.secure();

  @visibleForTesting
  bool get isRunning => _server != null;

  @visibleForTesting
  bool get hasBufferedBytes => _activeBytes != null;

  String _randomNonce() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    final buffer = StringBuffer();
    for (final b in bytes) {
      buffer.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  static String _extensionForMime(String mimeType) {
    final normalized = mimeType.split(';').first.trim().toLowerCase();
    return switch (normalized) {
      'audio/wav' || 'audio/wave' || 'audio/x-wav' => 'wav',
      'audio/mpeg' || 'audio/mp3' => 'mp3',
      'audio/ogg' => 'ogg',
      'audio/flac' => 'flac',
      'audio/mp4' || 'audio/m4a' || 'audio/x-m4a' => 'm4a',
      _ => 'wav',
    };
  }

  /// Stores [bytes] in memory and returns its one-clip loopback URL.
  Future<Uri> stage(Uint8List bytes, {required String mimeType}) async {
    if (_disposed) {
      throw StateError('InMemoryLoopbackAudioServer is disposed');
    }
    var server = _server;
    if (server == null) {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      if (_disposed) {
        await server.close(force: true);
        throw StateError('InMemoryLoopbackAudioServer is disposed');
      }
      _server = server;
      unawaited(_serve(server));
    }
    final ext = _extensionForMime(mimeType);
    final path = '/a/${_randomNonce()}.$ext';
    _activePath = path;
    _activeBytes = bytes;
    _activeMimeType = mimeType;
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: server.port,
      path: path,
    );
  }

  /// Drops any staged audio bytes from memory immediately.
  void clear() {
    _activePath = null;
    _activeBytes = null;
  }

  Future<void> _serve(HttpServer server) async {
    await for (final request in server) {
      try {
        final path = request.uri.path;
        final bytes = _activeBytes;
        if (bytes == null ||
            path != _activePath ||
            (request.method != 'GET' && request.method != 'HEAD')) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          continue;
        }
        final total = bytes.length;
        final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
        request.response.headers
          ..set(HttpHeaders.contentTypeHeader, _activeMimeType)
          ..set(HttpHeaders.acceptRangesHeader, 'bytes')
          ..set(HttpHeaders.cacheControlHeader, 'no-store');

        if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
          final parsed = _parseByteRange(rangeHeader.substring(6), total);
          if (parsed == null) {
            request.response
              ..statusCode = HttpStatus.requestedRangeNotSatisfiable
              ..headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
            await request.response.close();
            continue;
          }
          final (start, end) = parsed;
          final sliceLength = end - start + 1;
          request.response
            ..statusCode = HttpStatus.partialContent
            ..headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$total',
            )
            ..headers.contentLength = sliceLength;
          if (request.method == 'GET') {
            request.response.add(Uint8List.sublistView(bytes, start, end + 1));
          }
          await request.response.close();
          continue;
        }

        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentLength = total;
        if (request.method == 'GET') {
          request.response.add(bytes);
        }
        await request.response.close();
      } catch (_) {
        try {
          await request.response.close();
        } catch (_) {}
      }
    }
  }

  static (int, int)? _parseByteRange(String spec, int total) {
    if (total <= 0) return null;
    final first = spec.split(',').first.trim();
    final dash = first.indexOf('-');
    if (dash < 0) return null;
    final left = first.substring(0, dash).trim();
    final right = first.substring(dash + 1).trim();
    int start;
    int end;
    if (left.isEmpty) {
      final suffix = int.tryParse(right);
      if (suffix == null || suffix <= 0) return null;
      start = (total - suffix).clamp(0, total - 1);
      end = total - 1;
    } else {
      final parsedStart = int.tryParse(left);
      if (parsedStart == null || parsedStart < 0 || parsedStart >= total) {
        return null;
      }
      start = parsedStart;
      if (right.isEmpty) {
        end = total - 1;
      } else {
        final parsedEnd = int.tryParse(right);
        if (parsedEnd == null || parsedEnd < start) return null;
        end = parsedEnd.clamp(start, total - 1);
      }
    }
    return (start, end);
  }

  /// Clears staged bytes and closes the loopback server.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    clear();
    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.close(force: true);
      } catch (_) {}
    }
  }
}

/// Injectable playback seam for in-memory encoded audio clips (WAV, MP3, OGG,
/// FLAC). Tests replace this to verify chunk ordering and instant barge-in
/// without touching a native audio device.
abstract interface class InMemoryAudioSegmentSink {
  /// Plays one encoded audio clip and resolves when it completes, is cancelled
  /// by [stop], or fails.
  Future<HandsFreeSpeechOutcome> playSegment(
    Uint8List bytes, {
    required String mimeType,
  });

  /// Stops active playback immediately and clears any staged bytes.
  Future<void> stop();

  /// Releases the player and any loopback resources.
  Future<void> dispose();
}

/// Default [InMemoryAudioSegmentSink] backed by `package:audioplayers`.
///
/// Uses `BytesSource` on Android and Windows (natively in-memory) and
/// [InMemoryLoopbackAudioServer] + `UrlSource` on iOS, macOS and Linux so no
/// audio bytes ever hit disk.
class AudioplayersInMemorySink implements InMemoryAudioSegmentSink {
  AudioplayersInMemorySink({
    AudioPlayer Function(String playerId)? createPlayer,
    bool? useLoopbackServer,
    this.stallTimeout = const Duration(seconds: 20),
  }) : _createPlayer = createPlayer ?? ((id) => AudioPlayer(playerId: id)),
       _useLoopbackServer =
           useLoopbackServer ??
           (!kIsWeb &&
               (defaultTargetPlatform == TargetPlatform.iOS ||
                   defaultTargetPlatform == TargetPlatform.macOS ||
                   defaultTargetPlatform == TargetPlatform.linux));

  final AudioPlayer Function(String playerId) _createPlayer;
  final bool _useLoopbackServer;
  final Duration stallTimeout;

  AudioPlayer? _player;
  InMemoryLoopbackAudioServer? _loopback;
  Completer<HandsFreeSpeechOutcome>? _active;
  StreamSubscription<void>? _completeSub;
  StreamSubscription<PlayerState>? _stateSub;
  Timer? _stallTimer;
  bool _disposed = false;

  AudioPlayer _ensurePlayer() =>
      _player ??= _createPlayer('ares-stream-tts-${const Uuid().v4()}');

  @override
  Future<HandsFreeSpeechOutcome> playSegment(
    Uint8List bytes, {
    required String mimeType,
  }) async {
    if (isParkedAutomotive || _disposed || bytes.isEmpty) {
      return HandsFreeSpeechOutcome.canceled;
    }
    await stop();
    if (_disposed) return HandsFreeSpeechOutcome.canceled;

    final player = _ensurePlayer();
    final completer = Completer<HandsFreeSpeechOutcome>();
    _active = completer;

    void finish(HandsFreeSpeechOutcome outcome) {
      _stallTimer?.cancel();
      _stallTimer = null;
      if (!completer.isCompleted) {
        completer.complete(outcome);
      }
    }

    _completeSub = player.onPlayerComplete.listen(
      (_) => finish(HandsFreeSpeechOutcome.completed),
      onError: (_) => finish(HandsFreeSpeechOutcome.failed),
    );
    _stateSub = player.onPlayerStateChanged.listen((state) {
      if (state == PlayerState.stopped) {
        finish(HandsFreeSpeechOutcome.canceled);
      }
    });
    _stallTimer = Timer(stallTimeout, () {
      finish(HandsFreeSpeechOutcome.deadline);
    });

    try {
      final Source source;
      if (_useLoopbackServer) {
        final server = _loopback ??= InMemoryLoopbackAudioServer();
        final uri = await server.stage(bytes, mimeType: mimeType);
        if (_disposed || !identical(_active, completer)) {
          server.clear();
          return HandsFreeSpeechOutcome.canceled;
        }
        source = UrlSource(uri.toString(), mimeType: mimeType);
      } else {
        source = BytesSource(bytes, mimeType: mimeType);
      }
      await player.play(source);
      return await completer.future;
    } catch (_) {
      finish(HandsFreeSpeechOutcome.failed);
      return HandsFreeSpeechOutcome.failed;
    } finally {
      _stallTimer?.cancel();
      _stallTimer = null;
      _loopback?.clear();
      if (identical(_active, completer)) {
        _active = null;
      }
      await _completeSub?.cancel();
      _completeSub = null;
      await _stateSub?.cancel();
      _stateSub = null;
    }
  }

  @override
  Future<void> stop() async {
    _stallTimer?.cancel();
    _stallTimer = null;
    _loopback?.clear();
    final active = _active;
    _active = null;
    await _completeSub?.cancel();
    _completeSub = null;
    await _stateSub?.cancel();
    _stateSub = null;
    try {
      await _player?.stop();
    } catch (_) {}
    if (active != null && !active.isCompleted) {
      active.complete(HandsFreeSpeechOutcome.canceled);
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await stop();
    final player = _player;
    _player = null;
    final loopback = _loopback;
    _loopback = null;
    if (player != null) {
      try {
        await player.dispose();
      } catch (_) {}
    }
    if (loopback != null) {
      await loopback.dispose();
    }
  }
}
