// First-run restore entry point regression.
//
// A fresh install shows the connect screen, where Settings is unreachable —
// so restoring a configuration backup must be possible from this screen.
// The entry point existed (9348a99d) and was lost in the Classic-UI removal
// refactor; this test pins it back in place. The flow mirrors the Settings
// card: pick, passphrase+mode sheet, plan, preview confirmation, apply.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/config_backup.dart';
import 'package:hermes_android/core/services/config_backup_service.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:hermes_android/nextgen/nextgen_home.dart';
import 'package:hermes_android/nextgen/nextgen_l10n.dart';
import 'package:hermes_android/nextgen/nextgen_preferences.dart';
import 'package:hermes_android/nextgen/theme/nextgen_theme.dart';
import 'package:hermes_android/nextgen/ui/config_restore.dart';
import 'package:hermes_android/nextgen/ui/connect_screen.dart';
import 'package:hermes_android/nextgen/ui/first_run.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Credentials implements CredentialStore {
  final values = <String, String>{};

  @override
  String? readCached(String key) => values[key];

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

Future<NgConnectScreen> _mountFirstRun() async {
  SharedPreferences.setMockInitialValues({});
  final manager = ConnectionManager(
    await SharedPreferences.getInstance(),
    credentialStore: _Credentials(),
  );
  return NgConnectScreen(connManager: manager, onConnected: (_) {});
}

ConfigImportPlan _fakePlan(ConfigImportMode mode) => ConfigImportPlan(
  backup: ConfigBackup(
    createdAt: DateTime(2026),
    appVersion: 'test',
    connections: const [],
    preferences: const {},
  ),
  mode: mode,
  preview: ConfigImportPreview(
    createdAt: DateTime(2026),
    appVersion: 'test',
    entries: [],
    removedConnectionLabels: [],
    preferencesCount: 0,
    certificatesCount: 0,
  ),
);

const _okResult = ConfigImportResult(
  connectionsAdded: 1,
  connectionsUpdated: 0,
  connectionsRemoved: 0,
  preferencesApplied: 2,
  preferencesSkipped: 0,
);

const _noopResult = ConfigImportResult(
  connectionsAdded: 0,
  connectionsUpdated: 0,
  connectionsRemoved: 0,
  preferencesApplied: 0,
  preferencesSkipped: 0,
);

/// Confirms the plan in the preview sheet, the same gate the Settings card
/// requires before anything is written.
Future<void> _confirmPreview(WidgetTester tester) async {
  expect(find.byKey(const Key('import_preview_sheet')), findsOneWidget);
  await tester.tap(find.byKey(const Key('import_apply_button')));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    resetRestoreFlowForTest();
    NextGenLook.instance.themeMode = ThemeMode.system;
    NextGenLook.instance.accent = NgAccent.blue;
    NextGenLook.instance.pureBlack = false;
    NextGenLook.instance.glow = true;
  });

  testWidgets('first-run connect screen offers Restore configuration', (
    tester,
  ) async {
    final screen = await _mountFirstRun();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: screen,
      ),
    );
    await tester.pump();

    expect(
      find.byKey(const Key('connect-restore-config-button')),
      findsOneWidget,
    );
  });

  testWidgets('guided first-run welcome offers Restore configuration', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    var restored = false;
    String? pickedContents;
    String? usedPassphrase;
    ConfigImportMode? usedMode;
    var applied = false;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgFirstRunFlow(
          connManager: manager,
          onConnected: (_) {},
          onRestored: () => restored = true,
          pickBackupFile: () async => 'encrypted-blob',
          planBackup: (contents, passphrase, mode) async {
            pickedContents = contents;
            usedPassphrase = passphrase;
            usedMode = mode;
            return _fakePlan(mode);
          },
          applyBackup: (plan) async {
            applied = true;
            return _okResult;
          },
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byKey(const Key('ng-first-run-restore')));
    await tester.pumpAndSettle();

    // ImportOptionsSheet asks for the passphrase, then the plan is previewed
    // and only applied after the preview is confirmed.
    await tester.enterText(
      find.byKey(const Key('import_passphrase_field')),
      'my-secret-pass',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import_confirm_button')));
    await tester.pumpAndSettle();
    await _confirmPreview(tester);

    expect(pickedContents, 'encrypted-blob');
    expect(usedPassphrase, 'my-secret-pass');
    expect(usedMode, ConfigImportMode.merge);
    expect(applied, isTrue);
    expect(restored, isTrue);
    // The import summary is the flow's only success feedback.
    expect(find.textContaining('settings restored'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('nothing is applied when the preview is dismissed', (
    tester,
  ) async {
    // The preview is the security gate for untrusted files: closing it
    // without confirming must never reach the apply step.
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    var restored = false;
    var applied = false;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgFirstRunFlow(
          connManager: manager,
          onConnected: (_) {},
          onRestored: () => restored = true,
          pickBackupFile: () async => 'blob',
          planBackup: (_, _, mode) async => _fakePlan(mode),
          applyBackup: (_) async {
            applied = true;
            return _noopResult;
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('ng-first-run-restore')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('import_passphrase_field')),
      'passphrase123',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import_confirm_button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('import_preview_sheet')), findsOneWidget);
    await tester.tap(find.byKey(const Key('import_preview_cancel_button')));
    await tester.pumpAndSettle();

    expect(applied, isFalse);
    expect(restored, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('restore aborts when the host dies before the preview', (
    tester,
  ) async {
    // The sheet lives on the root Navigator, so an auto-connect underneath
    // can swap the host screen while the passphrase sheet is still open.
    // Planning writes nothing, but the preview gate needs a live context:
    // without one the flow must bail out without applying anything.
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    var restored = false;
    var applied = false;
    Widget app({required bool host}) => MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: nextGenTheme(Brightness.light, NextGenLook.instance),
      home: host
          ? NgConnectScreen(
              connManager: manager,
              onConnected: (_) {},
              onRestored: () => restored = true,
              pickBackupFile: () async => 'blob',
              planBackup: (_, _, mode) async => _fakePlan(mode),
              applyBackup: (_) async {
                applied = true;
                return _noopResult;
              },
            )
          : const SizedBox(),
    );
    await tester.pumpWidget(app(host: true));
    await tester.pump();
    await tester.tap(find.byKey(const Key('connect-restore-config-button')));
    await tester.pumpAndSettle();

    // Host screen goes away underneath the still-open sheet.
    await tester.pumpWidget(app(host: false));
    await tester.pump();

    await tester.enterText(
      find.byKey(const Key('import_passphrase_field')),
      'passphrase123',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import_confirm_button')));
    await tester.pumpAndSettle();

    expect(applied, isFalse);
    expect(restored, isFalse);
    expect(tester.takeException(), isNull);
  });

  // Review round 1 pins.

  testWidgets('restore reload fires even if the screen unmounts mid-import', (
    tester,
  ) async {
    // The parent reload is a data-layer duty: if the user completes a
    // connection while the (slow) apply is still running and the connect
    // screen unmounts underneath it, onRestored must still fire.
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    var restored = false;
    final applyGate = Completer<ConfigImportResult>();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgConnectScreen(
          connManager: manager,
          onConnected: (_) {},
          onRestored: () => restored = true,
          pickBackupFile: () async => 'blob',
          planBackup: (_, _, mode) async => _fakePlan(mode),
          applyBackup: (_) => applyGate.future,
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('connect-restore-config-button')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('import_passphrase_field')),
      'passphrase123',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import_confirm_button')));
    await tester.pumpAndSettle();
    // Confirm the preview; the apply stays in flight on the gate.
    await tester.tap(find.byKey(const Key('import_apply_button')));
    await tester.pump(); // sheet closes; apply still in flight

    // Host screen goes away while the apply runs.
    await tester.pumpWidget(const SizedBox());
    applyGate.complete(_okResult);
    await tester.pump();

    expect(restored, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('double tap does not start two restore flows', (tester) async {
    // The Settings card hides its buttons behind _busy during an import;
    // the first-run entries must not spawn concurrent imports either.
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    var picks = 0;
    final pickGate = Completer<String?>();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgFirstRunFlow(
          connManager: manager,
          onConnected: (_) {},
          pickBackupFile: () {
            picks++;
            return pickGate.future;
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('ng-first-run-restore')));
    await tester.tap(find.byKey(const Key('ng-first-run-restore')));
    await tester.pump();
    pickGate.complete(null);
    await tester.pumpAndSettle();

    expect(picks, 1);
  });

  testWidgets('restore entry is absent once past first run', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgConnectScreen(
          connManager: manager,
          firstRun: false,
          onConnected: (_) {},
        ),
      ),
    );
    await tester.pump();

    expect(
      find.byKey(const Key('connect-restore-config-button')),
      findsNothing,
    );
  });

  testWidgets('plan failure shows only the sanitized message', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    var restored = false;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgFirstRunFlow(
          connManager: manager,
          onConnected: (_) {},
          onRestored: () => restored = true,
          pickBackupFile: () async => 'blob',
          planBackup: (_, _, _) async {
            throw const ConfigBackupException('sanitized boom');
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('ng-first-run-restore')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('import_passphrase_field')),
      'passphrase123',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import_confirm_button')));
    await tester.pumpAndSettle();

    expect(find.text('sanitized boom'), findsOneWidget);
    expect(restored, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unexpected plan error shows the generic message only', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgFirstRunFlow(
          connManager: manager,
          onConnected: (_) {},
          pickBackupFile: () async => 'blob',
          planBackup: (_, _, _) async {
            throw StateError('raw /home/user/.hermes/secrets leaked');
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('ng-first-run-restore')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('import_passphrase_field')),
      'passphrase123',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import_confirm_button')));
    await tester.pumpAndSettle();

    expect(find.text('The backup could not be restored.'), findsOneWidget);
    expect(find.textContaining('secrets leaked'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('apply failure shows only the sanitized message', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    var restored = false;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgFirstRunFlow(
          connManager: manager,
          onConnected: (_) {},
          onRestored: () => restored = true,
          pickBackupFile: () async => 'blob',
          planBackup: (_, _, mode) async => _fakePlan(mode),
          applyBackup: (_) async {
            throw const ConfigBackupException('apply boom');
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('ng-first-run-restore')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('import_passphrase_field')),
      'passphrase123',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import_confirm_button')));
    await tester.pumpAndSettle();
    await _confirmPreview(tester);

    expect(find.text('apply boom'), findsOneWidget);
    expect(restored, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('dismissing the passphrase sheet cancels without importing', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    var planned = false;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgFirstRunFlow(
          connManager: manager,
          onConnected: (_) {},
          pickBackupFile: () async => 'blob',
          planBackup: (_, _, mode) async {
            planned = true;
            return _fakePlan(mode);
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('ng-first-run-restore')));
    await tester.pumpAndSettle();
    // Tap the modal barrier to dismiss the sheet.
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    // Prove the dismiss actually happened, else this test is vacuous.
    expect(find.byKey(const Key('import_passphrase_field')), findsNothing);
    expect(planned, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('no crash when the host unmounts while the file pick runs', (
    tester,
  ) async {
    // The pick guard exists for a reason: completing the pick after the
    // host screen died must bail out, not open a sheet on a dead context.
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    var planned = false;
    final pickGate = Completer<String?>();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgConnectScreen(
          connManager: manager,
          onConnected: (_) {},
          pickBackupFile: () => pickGate.future,
          planBackup: (_, _, mode) async {
            planned = true;
            return _fakePlan(mode);
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('connect-restore-config-button')));
    await tester.pump();

    await tester.pumpWidget(const SizedBox()); // host dies mid-pick
    pickGate.complete('blob');
    await tester.pumpAndSettle();

    expect(planned, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('file pick failure shows the sanitized message', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgFirstRunFlow(
          connManager: manager,
          onConnected: (_) {},
          pickBackupFile: () async {
            throw const ConfigBackupException('pick boom');
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('ng-first-run-restore')));
    await tester.pumpAndSettle();

    expect(find.text('pick boom'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unexpected pick failure shows the generic message only', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final manager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        home: NgFirstRunFlow(
          connManager: manager,
          onConnected: (_) {},
          pickBackupFile: () async {
            throw StateError('raw /home/user/.hermes/secrets leaked');
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('ng-first-run-restore')));
    await tester.pumpAndSettle();

    expect(find.text('The backup could not be restored.'), findsOneWidget);
    expect(find.textContaining('secrets leaked'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('NextGenHome wires the restore reload on both first-run mounts', (
    tester,
  ) async {
    // Property-level pin for the two onRestored lines in nextgen_home:
    // deleting either leaves the restored state invisible until restart.
    SharedPreferences.setMockInitialValues({});
    final guidedManager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        builder: (context, child) => NgLocalizationScope(child: child!),
        home: NextGenHome(connManager: guidedManager),
      ),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(
      tester.widget<NgFirstRunFlow>(find.byType(NgFirstRunFlow)).onRestored,
      isNotNull,
    );

    // Fallback mount: first run done but no saved connections left.
    SharedPreferences.setMockInitialValues({ngFirstRunDoneKey: true});
    final fallbackManager = ConnectionManager(
      await SharedPreferences.getInstance(),
      credentialStore: _Credentials(),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.light, NextGenLook.instance),
        builder: (context, child) => NgLocalizationScope(child: child!),
        home: NextGenHome(connManager: fallbackManager),
      ),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(
      tester.widget<NgConnectScreen>(find.byType(NgConnectScreen)).onRestored,
      isNotNull,
    );
  });
}
