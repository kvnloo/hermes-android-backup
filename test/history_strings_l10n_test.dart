// F17 localisation regression test:
// - 'Session history' and 'Import Claude or Codex' come from ARB (never
//   hard-coded in any UI file; the scan covers the whole lib tree so a file
//   move or rename cannot silently drop a surface from the guard).
// - Every new history string (including mandatory ng_ keys) is translated in
//   all 13 non-English ARB catalogues.
// - Shared rewind dialogs render in a non-English locale in both Classic
//   (generated delegate present) and NextGen (ambient locale via sharedL10n).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/widgets/rewind_dialogs.dart';
import 'package:hermes_android/l10n/app_localizations.dart';

const _historyKeys = [
  'session_history',
  'import_claude_or_codex',
  'edit_and_resend',
  'edit_turn_title',
  'edit_turn_body',
  'edit_turn_send',
  'restore_turn_title',
  'restore_turn_body',
  'restore_turn_confirm',
  'edit_turn_later_turns_body',
  'ng_session_history',
  'ng_import_claude_or_codex',
  'ng_edit_and_resend',
  'ng_restore_turn_confirm',
];

void main() {
  test('every history ARB key is translated in all 13 non-English locales', () {
    final dir = Directory('lib/l10n');
    final en =
        jsonDecode(File('${dir.path}/app_en.arb').readAsStringSync())
            as Map<String, dynamic>;
    for (final key in _historyKeys) {
      expect(en[key], isA<String>(), reason: 'app_en.arb $key');
      expect((en[key] as String).trim(), isNotEmpty, reason: 'app_en.arb $key');
    }

    final localeFiles =
        dir
            .listSync()
            .whereType<File>()
            .where(
              (f) => f.path.endsWith('.arb') && !f.path.endsWith('app_en.arb'),
            )
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    expect(localeFiles, hasLength(13));

    for (final file in localeFiles) {
      final map = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      for (final key in _historyKeys) {
        final value = map[key];
        expect(value, isA<String>(), reason: '${file.path} missing $key');
        expect(
          (value as String).trim(),
          isNotEmpty,
          reason: '${file.path} empty $key',
        );
        expect(
          value,
          isNot(en[key]),
          reason: '${file.path} left $key in English',
        );
      }
    }
  });

  test('no UI file hard-codes Session history or Import Claude or Codex',
      () {
    // Scanned instead of listed: the old list named
    // lib/core/screens/chat_screen.dart, which commit 6736b615 deleted when
    // the Classic UI came out of production, and the stale path turned the
    // guard red. A tree scan cannot rot the same way and covers every file
    // added since.
    final sep = Platform.pathSeparator;
    final files = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) {
          if (!f.path.endsWith('.dart')) return false;
          // Only the generated catalogue directory (arb-dir: lib/l10n) is
          // exempt; lib/core/l10n/ is hand-written UI plumbing and stays in
          // scope.
          final segments = f.path.split(sep);
          return !(segments.length > 1 &&
              segments[0] == 'lib' &&
              segments[1] == 'l10n');
        })
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    // Fail loudly if the scan silently covers nothing (restructure, wrong
    // cwd) — the loudness that surfaced the original rot.
    expect(
      files.map((f) => f.path),
      containsAll(<String>[
        'lib${sep}nextgen${sep}ui${sep}chat_view.dart',
        'lib${sep}core${sep}widgets${sep}session_history_page.dart',
      ]),
    );

    final offenders = <String>[];
    for (final file in files) {
      final source = file.readAsStringSync();
      for (final phrase in ['Session history', 'Import Claude or Codex']) {
        for (final literal in ["'$phrase'", '"$phrase"']) {
          if (source.contains(literal)) offenders.add('${file.path} $literal');
        }
      }
    }
    expect(offenders, isEmpty, reason: 'hard-coded history strings in UI');
  });

  for (final classic in [true, false]) {
    final layout = classic ? 'Classic' : 'NextGen';
    testWidgets(
      '$layout renders EditTurnDialog and showRestoreTurnConfirm in German',
      (tester) async {
        final de = lookupAppLocalizations(const Locale('de'));
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('de'),
            localizationsDelegates: classic
                ? AppLocalizations.localizationsDelegates
                : const [
                    GlobalMaterialLocalizations.delegate,
                    GlobalWidgetsLocalizations.delegate,
                    GlobalCupertinoLocalizations.delegate,
                  ],
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) => Column(
                  children: [
                    ElevatedButton(
                      key: const Key('open-edit'),
                      onPressed: () => showDialog<String>(
                        context: context,
                        builder: (_) =>
                            const EditTurnDialog(initialText: 'Hallo'),
                      ),
                      child: const Text('edit'),
                    ),
                    ElevatedButton(
                      key: const Key('open-restore'),
                      onPressed: () => showRestoreTurnConfirm(context),
                      child: const Text('restore'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('open-edit')));
        await tester.pumpAndSettle();
        expect(find.text(de.edit_turn_title), findsOneWidget);
        expect(find.text(de.edit_turn_send), findsOneWidget);
        await tester.tap(find.byKey(const Key('edit-turn-cancel')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('open-restore')));
        await tester.pumpAndSettle();
        expect(find.text(de.restore_turn_title), findsOneWidget);
        expect(find.text(de.restore_turn_confirm), findsOneWidget);
        await tester.tap(find.byKey(const Key('restore-turn-cancel')));
        await tester.pumpAndSettle();
      },
    );
  }
}
