// The completed reply's inline actions. The two regenerate tests run on the
// REAL transport over FakeAuthorityGateway's legacy sidecar: since the text
// admission moved to the retained stock WAL owner, a submit travels as a
// wire frame, not a `gateway.call`, so a call-recording fake can no longer
// observe it (it would see the send silently refused, never submitted).
// canonical_rewind_layouts_test pins the same retryLast contract from the
// controller side; these two pin it from the tap: which reply offers the
// retry button, and the truncation keys the accepted frame carries.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/controllers/hands_free_conversation_controller.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/remote_workspace.dart';
import 'package:hermes_android/core/services/ws_client.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:hermes_android/nextgen/data/chat_controller.dart';
import 'package:hermes_android/nextgen/data/nextgen_gateway.dart';
import 'package:hermes_android/nextgen/data/read_aloud.dart';
import 'package:hermes_android/nextgen/nextgen_l10n.dart';
import 'package:hermes_android/nextgen/nextgen_preferences.dart';
import 'package:hermes_android/nextgen/theme/nextgen_theme.dart';
import 'package:hermes_android/nextgen/ui/chat_view.dart';
import 'package:hermes_android/nextgen/ui/nextgen_scope.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_authority_gateway.dart';
import 'support/fake_hands_free_voice.dart';
import 'support/ng_migration_d2_render_chat.dart';
import 'support/pump_chat_updates.dart';

const _history = <Map<String, dynamic>>[
  {'row_id': 41, 'role': 'user', 'content': 'Explain the result'},
  {'row_id': 42, 'role': 'assistant', 'content': 'A finished answer'},
];

const _profile = 'field-work';
const _localId = 'actions-classic';

/// The same transcript as [_history], in the wire gateway's row shape.
const _wireRows = <Map<String, dynamic>>[
  {'row_id': 41, 'role': 'user', 'text': 'Explain the result'},
  {'row_id': 42, 'role': 'assistant', 'text': 'A finished answer'},
];

List<Map<String, dynamic>> _restRows(FakeAuthorityGateway gateway) => [
  for (final row in gateway.rows)
    {
      'id': row['row_id'],
      'role': row['role'],
      'content': row['text'],
      'timestamp': 1000.0 + (row['row_id'] as int),
      if (row['role'] == 'assistant') 'finish_reason': 'stop',
    },
];

MockClient _rest(FakeAuthorityGateway gateway) => MockClient((req) async {
  final path = req.url.path;
  if (path.endsWith('/messages')) {
    return http.Response(
      jsonEncode({'messages': _restRows(gateway)}),
      200,
      headers: {'content-type': 'application/json'},
    );
  }
  if (path.endsWith('/mutation-snapshot')) {
    return http.Response(
      jsonEncode({
        'session_id': gateway.sessionId,
        'exists': true,
        'runtime_revision': gateway.revision,
        'runtime_generation': gateway.generation,
      }),
      200,
    );
  }
  if (path == '/api/sessions/${gateway.sessionId}') {
    return http.Response(
      jsonEncode({
        'id': gateway.sessionId,
        'profile': _profile,
        'cwd': '/srv/authority',
      }),
      200,
    );
  }
  if (path == '/api/sessions') {
    return http.Response(jsonEncode({'sessions': <Object>[]}), 200);
  }
  return http.Response(
    jsonEncode({
      'session': {'id': _localId, 'archived': false},
    }),
    200,
    headers: {'content-type': 'application/json'},
  );
});

DashboardClient _dashboard(FakeAuthorityGateway gateway) => DashboardClient(
  host: 'authority.invalid',
  port: 443,
  useHttps: true,
  proxied: true,
  gatewayProfile: _profile,
  httpClient: _rest(gateway),
);

SavedConnection _connection() => SavedConnection(
  id: 'quick-actions',
  label: 'Authority fixture',
  host: 'authority.invalid',
  port: 443,
  useHttps: true,
  dashboardPortOverride: 443,
  desktopGatewayUrl: 'https://authority.invalid:443',
  gatewayProfile: _profile,
  singleLogin: true,
  signInMethod: 'none',
  apiKey: '',
  dashboardProxied: true,
);

RemoteWorkspaceOwner _owner(
  FakeAuthorityGateway gateway,
  WsClient socket,
  DashboardClient dashboard,
) => RemoteWorkspaceOwner(
  connectionId: 'quick-actions',
  expectedBaseUrl: dashboard.baseUrl,
  profile: _profile,
  dashboard: dashboard,
  connect: () async => socket,
  ownsSocket: (candidate) => identical(candidate, socket),
);

/// NextGen's gateway on the real socket: `call` is the production body.
class _SocketNextGenGateway extends NextGenGateway {
  _SocketNextGenGateway(
    this._owner,
    this._socket,
    SavedConnection connection,
    DashboardClient dashboard,
  ) : super(connection, dashboard: dashboard) {
    _socket.onStreamEvent = debugEmit;
  }

  final RemoteWorkspaceOwner _owner;
  final WsClient _socket;

  @override
  RemoteWorkspaceOwner get workspace => _owner;

  @override
  WsClient? get socket => _socket;

  @override
  bool get sessionAuthority => _socket.sessionAuthority;

  @override
  NgConnectionState get state =>
      const NgConnectionState(NgConnectionPhase.connected);

  @override
  Future<WsClient> connected({
    Duration timeout = const Duration(seconds: 20),
  }) async => _socket;

  @override
  Future<Map<String, dynamic>> call(
    String method,
    Map<String, dynamic> params, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final reply = await _socket.send(method, params, timeout: timeout);
    final error = reply['error'];
    if (error != null) {
      throw JsonRpcError.fromGateway(
        method,
        error is Map ? error : const {},
        fallbackMessage: method,
      );
    }
    final result = reply['result'];
    return result is Map
        ? Map<String, dynamic>.from(result)
        : <String, dynamic>{};
  }
}

Future<void> _settle(WidgetTester tester, [int rounds = 30]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  }
}

typedef _WireChat = ({FakeAuthorityGateway gateway, NgChatController chat});

/// The production chat view on the legacy sidecar's real transport.
Future<_WireChat> _pumpLegacyWireChat(
  WidgetTester tester,
  List<Map<String, dynamic>> rows,
) async {
  await tester.binding.setSurfaceSize(const Size(800, 1400));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  mockChatImageRecovery();
  // The fake truncates and appends to this list in place; never hand it a
  // shared or const list.
  final gateway = FakeAuthorityGateway(authority: false, rows: List.of(rows));
  final socket = await gateway.connect(attach: false);
  final dashboard = _dashboard(gateway);
  final owner = _owner(gateway, socket, dashboard);
  final ng = _SocketNextGenGateway(owner, socket, _connection(), dashboard);
  await ng.call('session.resume', {'session_id': gateway.sessionId});
  final chat = NgChatController(ng, sessionId: gateway.sessionId)
    ..runtimeId = gateway.sessionId;
  final connManager = ConnectionManager(await SharedPreferences.getInstance());
  addTearDown(() {
    chat.dispose();
    ng.dispose();
    owner.close();
  });
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
      home: NgScope(
        connManager: connManager,
        gateway: ng,
        connections: [ng.connection],
        switchTo: (_) async {},
        addGateway: () async {},
        signOut: (_) async {},
        reload: () async {},
        signInAgain: () async {},
        child: NgChatView(chat: chat, onOpenSidebar: () {}, onNewChat: () {}),
      ),
    ),
  );
  await chat.open();
  await _settle(tester);
  return (gateway: gateway, chat: chat);
}

class _PlaybackSpeaker extends FakeVoiceReplySpeaker {
  @override
  Future<HandsFreeSpeechOutcome> speak(
    String text, {
    required bool Function() isCurrent,
  }) {
    held = Completer<HandsFreeSpeechOutcome>();
    return super.speak(text, isCurrent: isCurrent);
  }
}

class _UnavailableSpeaker extends FakeVoiceReplySpeaker {
  @override
  Future<bool> prepare() async => false;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('flutter_tts'),
          (_) async => 1,
        );
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('flutter_tts'), null);
  });

  testWidgets('unfinished replies have no completed-reply actions', (
    tester,
  ) async {
    final fixture = RenderChat(history: _history);
    fixture.chat.items.whereType<NgAssistantItem>().single.open = true;
    await fixture.pump(tester);
    expect(find.text('A finished answer'), findsOneWidget);
    expect(find.byTooltip(ngL.ng_copy), findsNothing);
    expect(find.byTooltip(ngL.ng_read_aloud), findsNothing);
    expect(find.byTooltip(ngL.ng_retry), findsNothing);
    expect(
      fixture.gateway.calls.where((c) => c.$1 == 'prompt.submit'),
      isEmpty,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'completed reply offers copy, inline selection, read and regenerate',
    (tester) async {
      final fixture = RenderChat(history: _history);
      await fixture.pump(tester);
      expect(find.byTooltip(ngL.ng_copy), findsOneWidget);
      expect(find.byTooltip(ngL.ng_read_aloud), findsOneWidget);
      expect(find.byTooltip(ngL.ng_retry), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text('A finished answer'),
          matching: find.byType(SelectionArea),
        ),
        findsOneWidget,
      );
      expect(
        fixture.gateway.calls.where((c) => c.$1 == 'prompt.submit'),
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'running chat withholds regenerate while keeping completed reply copy',
    (tester) async {
      final fixture = RenderChat(history: _history);
      fixture.chat.running = true;
      await fixture.pump(tester);
      expect(find.byTooltip(ngL.ng_retry), findsNothing);
      expect(find.byTooltip(ngL.ng_copy), findsOneWidget);
      expect(find.byTooltip(ngL.ng_read_aloud), findsOneWidget);
      expect(
        fixture.gateway.calls.where((c) => c.$1 == 'prompt.submit'),
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('regenerate resolves the durable row and submits exactly once', (
    tester,
  ) async {
    final ng = await _pumpLegacyWireChat(tester, _wireRows);
    await tester.tap(find.byTooltip(ngL.ng_retry));
    await _settle(tester, 80);
    final history = ng.gateway.calls('session.history');
    expect(history, hasLength(1));
    expect(history.single.params['session_id'], ng.gateway.sessionId);
    final sends = ng.gateway.calls('prompt.submit');
    // The WAL owner's first attempt carries an idempotency submission_id,
    // which the legacy sidecar refuses as an unknown key; the compat resend
    // is the only submit the gateway accepts.
    final submitRefusals = ng.gateway.refusals
        .where((r) => r.method == 'prompt.submit')
        .toList();
    expect(submitRefusals, hasLength(1));
    expect(
      submitRefusals.single.error['data'],
      containsPair('reason', contains('submission_id')),
    );
    expect(sends.first.params['submission_id'], isNotEmpty);
    expect(sends.length - submitRefusals.length, 1);
    final submit = sends.last.params;
    expect(submit, containsPair('session_id', ng.gateway.sessionId));
    expect(submit['text'], startsWith('Explain the result'));
    expect(submit, containsPair('confirm_truncate', true));
    expect(submit, containsPair('truncate_before_row_id', 41));
    expect(submit, containsPair('confirm_empty_truncate', true));
    // The legacy sidecar's PromptSubmitParams has no submission_id key: an
    // accepted regenerate never carries one.
    expect(submit.containsKey('submission_id'), isFalse);
    // The accepted frame really executed: the transcript was cut at row 41
    // (both original rows are gone) and the fresh turn is running.
    expect(ng.gateway.rows, hasLength(2));
    expect(ng.gateway.rows.first['text'], startsWith('Explain the result'));
    expect(ng.gateway.rows.last['text'], 'Fresh reply');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('only the latest completed reply can regenerate its own prompt', (
    tester,
  ) async {
    final ng = await _pumpLegacyWireChat(tester, [
      ..._wireRows,
      {'row_id': 43, 'role': 'user', 'text': 'Explain the next result'},
      {'row_id': 44, 'role': 'assistant', 'text': 'The next answer'},
    ]);
    expect(find.byTooltip(ngL.ng_copy), findsNWidgets(2));
    expect(find.byTooltip(ngL.ng_retry), findsOneWidget);
    await tester.tap(find.byTooltip(ngL.ng_retry));
    await _settle(tester, 80);
    final sends = ng.gateway.calls('prompt.submit');
    final submitRefusals = ng.gateway.refusals
        .where((r) => r.method == 'prompt.submit')
        .toList();
    expect(submitRefusals, hasLength(1));
    expect(
      submitRefusals.single.error['data'],
      containsPair('reason', contains('submission_id')),
    );
    expect(sends.first.params['submission_id'], isNotEmpty);
    expect(sends.length - submitRefusals.length, 1);
    expect(sends.last.params['text'], startsWith('Explain the next result'));
    expect(sends.last.params, containsPair('truncate_before_row_id', 43));
    expect(sends.last.params, containsPair('session_id', ng.gateway.sessionId));
    // The cut landed at row 43: the first turn's reply survives, the later
    // turn is gone, and the fresh turn answers the regenerated prompt.
    final texts = ng.gateway.rows.map((row) => row['text']);
    expect(texts, contains('A finished answer'));
    expect(texts, isNot(contains('The next answer')));
    expect(ng.gateway.rows, hasLength(4));
    expect(ng.gateway.rows.last['text'], 'Fresh reply');
    expect(find.text('A finished answer'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('reply text is selectable directly and actions remain usable', (
    tester,
  ) async {
    final selected = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          selected.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final fixture = RenderChat(history: _history);
    await fixture.pump(tester);
    // NextGen replaces the Classic full-action sheet/Select text dialog with
    // direct SelectionArea selection and the completed reply's inline actions.
    await tester.longPress(find.text('A finished answer'));
    await tester.pumpAndSettle();
    final selection = tester.state<SelectionAreaState>(
      find.ancestor(
        of: find.text('A finished answer'),
        matching: find.byType(SelectionArea),
      ),
    );
    final copy = selection.selectableRegion.contextMenuButtonItems.singleWhere(
      (item) => item.type == ContextMenuButtonType.copy,
    );
    expect(copy.onPressed, isNotNull);
    copy.onPressed!();
    await tester.pump();
    expect(selected, hasLength(1));
    expect(selected.single, isNotEmpty);
    expect('A finished answer', contains(selected.single));
    expect(find.byTooltip(ngL.ng_copy), findsOneWidget);
    expect(find.byTooltip(ngL.ng_read_aloud), findsOneWidget);
    expect(find.byTooltip(ngL.ng_retry), findsOneWidget);
    expect(
      fixture.gateway.calls.where((c) => c.$1 == 'prompt.submit'),
      isEmpty,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('copy writes the exact reply and confirms it to the user', (
    tester,
  ) async {
    final clips = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clips.add((call.arguments as Map)['text']);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final fixture = RenderChat(history: _history);
    await fixture.pump(tester);
    await tester.tap(find.byTooltip(ngL.ng_copy));
    await tester.pump();
    expect(clips, ['A finished answer']);
    expect(find.text(ngL.ng_copied), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('read aloud dispatches this reply and Stop cancels playback', (
    tester,
  ) async {
    final fixture = RenderChat(history: _history);
    final speaker = _PlaybackSpeaker();
    final read = NgReadAloud(speaker: speaker);
    addTearDown(() async => tester.pumpWidget(const SizedBox()));
    await tester.pumpWidget(
      await fixture.app(child: fixture.view(readAloudFactory: () => read)),
    );
    await tester.pump();
    await tester.tap(find.byTooltip(ngL.ng_read_aloud));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(speaker.texts, ['A finished answer']);
    expect(
      read.readingKey,
      fixture.chat.items.whereType<NgAssistantItem>().single.key,
    );
    await tester.tap(find.byTooltip(ngL.ng_stop).first);
    await tester.pump();
    expect(speaker.playing, isFalse);
    expect(read.readingKey, isNull);
    expect(speaker.stops, greaterThan(0));
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
    'unavailable playback reports failure without speaking or submitting',
    (tester) async {
      final fixture = RenderChat(history: _history);
      final speaker = _UnavailableSpeaker();
      final read = NgReadAloud(speaker: speaker);
      addTearDown(() async => tester.pumpWidget(const SizedBox()));
      await tester.pumpWidget(
        await fixture.app(child: fixture.view(readAloudFactory: () => read)),
      );
      await tester.pump();
      await tester.tap(find.byTooltip(ngL.ng_read_aloud));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(speaker.texts, isEmpty);
      expect(read.readingKey, isNull);
      expect(
        find.text(ngL.read_aloud_is_unavailable_on_this_device),
        findsOneWidget,
      );
      expect(
        fixture.gateway.calls.where((c) => c.$1 == 'prompt.submit'),
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );
}
