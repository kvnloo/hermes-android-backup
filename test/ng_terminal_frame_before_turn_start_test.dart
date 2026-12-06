// Audit #449 H1: a terminal frame (turn.end / turn.error / error) that arrives
// before the first message.start was dropped by the _awaitingTurnStart gate,
// so a turn that fails before streaming could leave `running` true forever
// and wedge the composer on Stop.
//
// Mutation-disproof of the audit's full claim: the bare-error case (no turnId
// — the host-supervisor shape) is the one that actually wedged: red before the
// fix, green after. turn.error and turn.end carrying a turnId were already
// settled before the fix — the stock owner treats a turnId-bearing terminal
// frame as ownership authority when it has adopted no wire turn yet, and
// settles the controller through the owner path. Those two cases stay here as
// controller-level contract pins (the settle must not depend on which path
// delivers it), and the straggler case pins the guard the fix must not break.
//
// Accepted protocol ambiguity (review round 1): a terminal frame with no
// turnId cannot be attributed to a turn, so it always settles the awaiting
// submission — a turnId-less previous-turn straggler would settle it too. The
// pre-fix owner recovery path had the same race (history read releases the
// fresh turn as unknown), so the fix adds no new exposure; the bare-error test
// pins this pass-through deliberately. A straggler carrying the previous
// turn's id stays dropped; _eventTurnId survives a settle, so _preSendTurnId
// is null only on a first send or when the previous turn never streamed a
// tagged frame — in both cases no straggler id exists to collide with.
//
// The fresh-turn cases first emit a status.update carrying the turn id so the
// owner adopts it and the terminal frame can settle the owner too; a bare
// error is never ownership authority (production settles it from the history
// read, which this fixture does not serve), so that case closes the lifecycle
// with a trailing turn.end after asserting, and pins that the double settle
// keeps the failure and leaves no phantom empty reply.
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/ws_client.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/ng_migration_d5_chat.dart';
import 'support/ng_migration_d5_pump.dart';
import 'support/pump_chat_updates.dart' show mockChatImageRecovery;

Future<void> _send(WidgetTester t, String text) async {
  await t.enterText(find.byKey(ngD5Composer), text);
  await t.pump();
  await t.tap(find.byTooltip('Send'));
  await pumpNgD5(t);
}

void _event(
  NgD5ChatFixture f,
  String type,
  Map<String, dynamic> data, {
  String? turnId,
}) => f.gateway.debugEmit(
  StreamEvent(
    type: type,
    data: data,
    sessionId: 'runtime',
    turnId: turnId,
  ),
);

/// A settle that races a held recovery read can leave backoff timers armed;
/// drain them so teardown sees no pending timers (same pattern as
/// chat_remote_submit_failure_test).
Future<void> _drainRecovery(WidgetTester t) =>
    t.pump(const Duration(seconds: 31));

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({'verbose_mode': true});
    mockChatImageRecovery();
  });

  testWidgets(
    'turn.error before any message.start settles the turn',
    (tester) async {
      final f = await NgD5ChatFixture.mount(tester, id: 'wedge-error');
      await _send(tester, 'Fail before streaming');
      expect(f.chat.running, isTrue);
      _event(f, 'status.update', {'status': 'thinking'}, turnId: 'fresh-turn');
      _event(f, 'turn.error', {
        'status': 'error',
        'message': 'Provider unavailable',
      }, turnId: 'fresh-turn');
      await pumpNgD5(tester);
      expect(
        f.chat.running,
        isFalse,
        reason:
            'a terminal frame before the first message.start must settle '
            'the turn instead of wedging the composer on running',
      );
      expect(f.chat.error, contains('Provider unavailable'));
      await _drainRecovery(tester);
    },
  );

  testWidgets(
    'a bare error event before any message.start settles the turn',
    (tester) async {
      final f = await NgD5ChatFixture.mount(tester, id: 'wedge-bare');
      await _send(tester, 'Crash before streaming');
      expect(f.chat.running, isTrue);
      _event(f, 'status.update', {'status': 'thinking'}, turnId: 'fresh-turn');
      // Host supervisors push a bare error with no turnId; it cannot be
      // attributed to a turn, so it settles the awaiting submission.
      _event(f, 'error', {'message': 'Host crashed'});
      await pumpNgD5(tester);
      expect(
        f.chat.running,
        isFalse,
        reason: 'host supervisors push error events; the controller must '
            'settle instead of wedging on running',
      );
      expect(f.chat.error, contains('Host crashed'));
      final itemsAfterSettle = f.chat.items.length;
      // The stock owner never treats a bare error as ownership authority;
      // production settles it from history. Close the lifecycle so the
      // fixture (which cannot serve that read) leaves no recovery timers,
      // and pin that the second settle keeps the failure and adds no
      // phantom empty assistant item.
      _event(f, 'turn.end', {'status': 'completed'}, turnId: 'fresh-turn');
      await pumpNgD5(tester);
      expect(f.chat.error, contains('Host crashed'));
      expect(f.chat.items.length, itemsAfterSettle);
      await _drainRecovery(tester);
    },
  );

  testWidgets(
    'turn.end before any message.start settles the turn',
    (tester) async {
      final f = await NgD5ChatFixture.mount(tester, id: 'wedge-stop');
      await _send(tester, 'Stop before first token');
      expect(f.chat.running, isTrue);
      _event(f, 'status.update', {'status': 'thinking'}, turnId: 'fresh-turn');
      _event(f, 'turn.end', {'status': 'interrupted'}, turnId: 'fresh-turn');
      await pumpNgD5(tester);
      expect(
        f.chat.running,
        isFalse,
        reason: 'Stop pressed before the first token ends the turn with '
            'turn.end only; the composer must return to idle',
      );
      await _drainRecovery(tester);
    },
  );

  testWidgets(
    "the previous turn's straggler terminal frame still stays dropped",
    (tester) async {
      final f = await NgD5ChatFixture.mount(tester, id: 'straggler');
      await _send(tester, 'Turn A');
      _event(f, 'message.start', {}, turnId: 'turn-A');
      await pumpNgD5(tester);
      _event(f, 'turn.end', {'status': 'completed'}, turnId: 'turn-A');
      await pumpNgD5(tester);
      expect(f.chat.running, isFalse);
      await _send(tester, 'Turn B');
      // B is submitted but has not streamed yet. A late duplicate terminal
      // frame for A must not settle (and taint) B.
      _event(f, 'turn.error', {
        'status': 'error',
        'message': 'Stale A failure',
      }, turnId: 'turn-A');
      await pumpNgD5(tester);
      expect(
        f.chat.running,
        isTrue,
        reason: "the previous turn's late terminal frame must not settle "
            'the new submission that has not started yet',
      );
      expect(f.chat.error, isNull);
      _event(f, 'message.start', {}, turnId: 'turn-B');
      await pumpNgD5(tester);
      _event(f, 'turn.end', {'status': 'completed'}, turnId: 'turn-B');
      await pumpNgD5(tester);
      expect(f.chat.running, isFalse);
      await _drainRecovery(tester);
    },
  );
}
