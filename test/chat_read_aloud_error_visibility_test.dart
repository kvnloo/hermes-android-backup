// Classic Read aloud failure visibility: a provider-direct synthesis
// rejection names its cause in the snackbar, while interrupts, stale
// intents and auto-reads (announce=false) stay silent, and the internal
// StateError('Playback unavailable') keeps mapping to the generic notice.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/controllers/hands_free_conversation_controller.dart'
    show HandsFreeSpeechOutcome;
import 'package:hermes_android/core/screens/chat_screen.dart';
import 'package:hermes_android/core/services/auto_speak_replies.dart';
import 'package:hermes_android/core/services/barge_in_monitor.dart';
import 'package:hermes_android/core/services/barge_in_preference.dart';
import 'package:hermes_android/core/services/client_direct_voice.dart'
    show ClientDirectVoiceException;
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/hands_free_route_observer.dart';
import 'package:hermes_android/core/services/hands_free_speech.dart';
import 'package:hermes_android/core/services/ws_client.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_voice_composer_adapter.dart';

const _directMessage = 'openai TTS error (HTTP 401)';
const _generic = 'Read aloud is unavailable on this device';

/// Speaks on the script: `hang` holds the utterance open until [release],
/// then [toThrow] is thrown (a failed outcome throws StateError upstream).
class _ScriptedSpeaker implements VoiceReplySpeaker {
  bool hang = false;
  Object toThrow = const ClientDirectVoiceException(_directMessage);
  final spoken = <String>[];
  final Completer<void> _release = Completer<void>();

  @override
  Future<bool> prepare() async => true;

  @override
  Future<HandsFreeSpeechOutcome> speak(
    String text, {
    required bool Function() isCurrent,
  }) async {
    spoken.add(text);
    if (hang) await _release.future;
    throw toThrow;
  }

  void release() {
    if (!_release.isCompleted) _release.complete();
  }

  @override
  Future<void> stop() async {}
}

/// Opens the barge-in monitor's microphone by interrupting immediately: the
/// read is told it was cut before its utterance can fail.
class _InterruptingMonitor implements BargeInMonitor {
  @override
  Future<bool> start({
    required void Function() onInterrupt,
    String? echoText,
    bool Function()? isCurrent,
  }) async {
    onInterrupt();
    return true;
  }

  @override
  Future<void> stop() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({'verbose_mode': false});
    bargeInEnabled.value = false;
    autoSpeakRepliesEnabled.value = false;
  });

  tearDown(() {
    bargeInEnabled.value = false;
    autoSpeakRepliesEnabled.value = false;
  });

  // Pumps a chat, sends 'hello' and completes the turn with [reply]. The
  // speaker is injected as the reply speaker, so Read aloud drives it.
  Future<_ScriptedSpeaker> pumpExchange(
    WidgetTester tester, {
    GlobalKey<NavigatorState>? navigator,
    _ScriptedSpeaker? speaker,
    BargeInMonitor Function()? bargeInMonitor,
    bool expectAutoRead = false,
  }) async {
    final scripted = speaker ?? _ScriptedSpeaker();
    StreamCallback? emit;
    final done = Completer<void>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        navigatorObservers: [handsFreeRouteObserver],
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ChatScreen(
          connection: SavedConnection(
            id: 'read-error-fixture',
            label: 'ReadError',
            host: 'voice.fixture',
            port: 8642,
            apiKey: 'synthetic-key',
          ),
          session: const Session(
            id: 'read-error-chat',
            title: 'ReadError',
            model: 'm',
            source: 'test',
            messageCount: 0,
            isActive: true,
            preview: '',
            startedAt: 1,
          ),
          testApiClient: ApiClient(
            baseUrl: 'http://voice.fixture',
            apiKey: 'synthetic-key',
            httpClient: MockClient(
              (_) async => http.Response(jsonEncode({'data': []}), 200),
            ),
          ),
          testVoiceComposerAdapter: FakeVoiceComposerAdapter(),
          testVoiceReplySpeaker: scripted,
          testBargeInMonitor: bargeInMonitor,
          testRemotePromptSubmit:
              ({
                required sessionId,
                required text,
                required onEvent,
                required onSent,
              }) async {
                emit = onEvent;
                onSent();
                onEvent(
                  StreamEvent(
                    type: 'message.start',
                    data: const {},
                    turnId: 'wire-owned',
                  ),
                );
                await done.future;
              },
          testNormalResume:
              ({required localSessionId, required storedSessionId}) async =>
                  const ResumedGatewaySession(
                    runtimeSessionId: 'wire-runtime',
                    running: false,
                  ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('chat-message-composer')),
      'hello',
    );
    await tester.tap(find.byKey(const Key('chat-send-message')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    const reply = 'The one and only reply.';
    for (final event in [
      StreamEvent(
        type: 'message.delta',
        data: const {'text': reply},
        turnId: 'wire-owned',
      ),
      StreamEvent(
        type: 'message.complete',
        data: const {'text': reply, 'status': 'completed'},
        turnId: 'wire-owned',
      ),
      StreamEvent(
        type: 'turn.end',
        data: const {'status': 'completed'},
        turnId: 'wire-owned',
      ),
    ]) {
      emit!(event);
    }
    done.complete();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(
      scripted.spoken,
      expectAutoRead ? isNotEmpty : isEmpty,
      reason: expectAutoRead
          ? 'auto-read must have spoken the reply'
          : 'no auto-read in these tests',
    );
    return scripted;
  }

  testWidgets(
    'a client-direct rejection shows its message in the snackbar',
    (tester) async {
      final speaker = await pumpExchange(tester);
      await tester.tap(find.byKey(const Key('message-action-read')));
      await tester.pump();
      await tester.pump();
      expect(speaker.spoken, ['The one and only reply.']);
      expect(find.text(_directMessage), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'an empty direct message falls back to the generic notice',
    (tester) async {
      final speaker = await pumpExchange(tester);
      speaker.toThrow = const ClientDirectVoiceException('   ');
      await tester.tap(find.byKey(const Key('message-action-read')));
      await tester.pump();
      await tester.pump();
      expect(speaker.spoken, ['The one and only reply.']);
      expect(find.text(_generic), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'the internal StateError keeps mapping to the generic notice',
    (tester) async {
      final speaker = await pumpExchange(tester);
      // A non-completed outcome throws StateError('Playback unavailable')
      // inside the read: the user must never see that diagnostic.
      speaker.toThrow = StateError('Playback unavailable');
      await tester.tap(find.byKey(const Key('message-action-read')));
      await tester.pump();
      await tester.pump();
      expect(find.text(_generic), findsOneWidget);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.textContaining('Playback unavailable'), findsNothing);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('a barge-in interrupt suppresses the failure notice', (
    tester,
  ) async {
    bargeInEnabled.value = true;
    await pumpExchange(
      tester,
      speaker: _ScriptedSpeaker(),
      bargeInMonitor: _InterruptingMonitor.new,
    );
    await tester.tap(find.byKey(const Key('message-action-read')));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    // Neither the direct-voice text nor the generic failure appears; the
    // reading announcement's exit animation is not a failure.
    expect(find.text(_directMessage), findsNothing);
    expect(find.text(_generic), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('a stale intent suppresses the failure notice', (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    final speaker = await pumpExchange(tester, navigator: navigator)
      ..hang = true;
    await tester.tap(find.byKey(const Key('message-action-read')));
    await tester.pump();
    await tester.pump();
    expect(speaker.spoken, ['The one and only reply.']);
    // Leaving the chat's route makes the read's intent stale.
    unawaited(
      navigator.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => const Scaffold()),
      ),
    );
    await tester.pumpAndSettle();
    speaker.release();
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    expect(find.text(_directMessage), findsNothing);
    expect(find.text(_generic), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('an auto-read (announce=false) suppresses the notice', (
    tester,
  ) async {
    autoSpeakRepliesEnabled.value = true;
    final speaker = _ScriptedSpeaker();
    await pumpExchange(tester, speaker: speaker, expectAutoRead: true);
    expect(speaker.spoken, ['The one and only reply.']);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text(_directMessage), findsNothing);
    expect(find.text(_generic), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
