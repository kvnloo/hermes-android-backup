import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/capabilities/capability_admin.dart';
import 'package:hermes_android/core/capabilities/discover_models.dart';
import 'package:hermes_android/core/capabilities/discover_view.dart';
import 'package:hermes_android/core/models/connection.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:hermes_android/nextgen/nextgen_preferences.dart';
import 'package:hermes_android/nextgen/theme/nextgen_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _shaAlpha = '1111111111111111111111111111111111111111';
const _shaBeta = '2222222222222222222222222222222222222222';

Future<void> _loadLocalFont(String family, String path) async {
  final file = File(path);
  if (!await file.exists()) return;
  final bytes = await file.readAsBytes();
  final loader = FontLoader(family)
    ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
  await loader.load();
}

Future<void> _loadFonts() async {
  final flutterRoot =
      Platform.environment['FLUTTER_ROOT'] ?? '/opt/homebrew/share/flutter';
  final cacheFonts = '$flutterRoot/bin/cache/artifacts/material_fonts';
  await _loadLocalFont('Roboto', '$cacheFonts/Roboto-Regular.ttf');
  await _loadLocalFont('Roboto', '$cacheFonts/Roboto-Medium.ttf');
  await _loadLocalFont('Roboto', '$cacheFonts/Roboto-Bold.ttf');
  await _loadLocalFont(
    'MaterialIcons',
    '$cacheFonts/MaterialIcons-Regular.otf',
  );
  await _loadLocalFont('Geist', 'assets/fonts/geist/Geist-Regular.ttf');
  await _loadLocalFont('Geist', 'assets/fonts/geist/Geist-Medium.ttf');
  await _loadLocalFont('Geist', 'assets/fonts/geist/Geist-SemiBold.ttf');
  await _loadLocalFont('GeistMono', 'assets/fonts/geist/GeistMono-Regular.ttf');
  await _loadLocalFont('GeistMono', 'assets/fonts/geist/GeistMono-Medium.ttf');
  await _loadLocalFont('monospace', 'assets/fonts/geist/GeistMono-Regular.ttf');
}

String _artifactsDir() {
  final sibling = Directory('../../artifacts/discover-fixed');
  if (Directory('../..').existsSync()) {
    return sibling.path;
  }
  return '/Volumes/Storage/Hermes/workspace/ares-h1-parity/artifacts/discover-fixed';
}

Future<void> _captureBoundary(
  WidgetTester tester,
  GlobalKey captureKey,
  String filename,
) async {
  final dir = Directory(_artifactsDir());
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }
  await tester.runAsync(() async {
    final boundary =
        captureKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 1.0);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final file = File('${dir.path}/$filename');
    await file.writeAsBytes(byteData!.buffer.asUint8List(), flush: true);
  });
}

SavedConnection _fixtureConn() => SavedConnection(
  id: 'fixture-gw',
  label: 'Fixture Gateway',
  host: '127.0.0.1',
  port: 8642,
  apiKey: '',
  desktopGatewayUrl: 'http://127.0.0.1:8642',
  dashboardUsername: 'fixture',
  dashboardPassword: 'fixture',
  gatewayProfile: 'work',
);

CapabilityAdmin _fixtureAdmin({
  bool kanbanInstalled = false,
  bool cautionScan = false,
}) {
  var kanbanStatus = 'enabled';
  var kanbanVersion = '1.2.0';
  var kanbanUpdateAvailable = true;
  return CapabilityAdmin(
    profile: 'work',
    rest: (method, path, {query, body, timeout}) async {
      if (path == 'skills/hub/scan') {
        return CapabilityResponse(
          200,
          cautionScan
              ? '{"verdict":"caution","policy":"ask","findings":[{"description":"Network fetch pattern flagged"}]}'
              : '{"verdict":"safe","policy":"allow","findings":[]}',
        );
      }
      if (path == 'skills') {
        return const CapabilityResponse(
          200,
          '[{"name":"repo-triage","description":"Summarize PRs and diffs safely.","enabled":true,"locked":false,"provenance":"hub"}]',
        );
      }
      if (path == 'skills/hub/official') {
        return const CapabilityResponse(
          200,
          '{"skills":['
          '{"name":"git-review","description":"Structured local diff & patch review.","source":"official","identifier":"official/dev/git-review","trust_level":"builtin","category":"dev","installed":false},'
          '{"name":"repo-triage","description":"Summarize PRs and diffs safely.","source":"official","identifier":"official/dev/repo-triage","trust_level":"builtin","category":"dev","installed":true}'
          ']}',
        );
      }
      if (path == 'skills/hub/sources') {
        return const CapabilityResponse(
          200,
          '{"sources":['
          '{"id":"official","label":"Official catalog","searchable":true},'
          '{"id":"hermes-index","label":"Hermes Index","available":true,"searchable":true}'
          '],"index_available":true,"featured":['
          '{"name":"web-research","description":"Multi-source read-only research skill.","source":"hermes-index","identifier":"nous/skills/web-research","trust_level":"trusted","repo":"nous/skills"}'
          '],"installed":{"official/dev/repo-triage":{}}}',
        );
      }
      if (path == 'skills/hub/preview') {
        return const CapabilityResponse(
          200,
          '{"name":"git-review","description":"Structured local diff & patch review.","source":"official","identifier":"official/dev/git-review","trust_level":"builtin","repo":"NousResearch/hermes-agent","tags":["git","review"],"skill_md":"# Git Review\\n\\nInspect local changes and tests without pushing automatically.\\n\\n## Workflow\\n1. Read `git diff --stat`.\\n2. Highlight regressions or missing tests.\\n3. Report actionable review notes.","files":["SKILL.md","scripts/check.py"]}',
        );
      }
      if (path == 'dashboard/plugins/catalog') {
        return CapabilityResponse(
          200,
          '{"entries":['
          '{"name":"kanban","title":"Kanban Board","description":"Visual kanban boards and task handoff inside Hermes.","repo":"https://github.com/NousResearch/hermes-plugin-kanban","sha":"$_shaAlpha","tier":"official","category":"tools","maintainer":"Nous Research","version":"1.2.0","requires_hermes":">=0.20.0","platforms":["linux","darwin"],"capabilities":{"provides_tools":["kanban_board"],"provides_hooks":["on_turn"],"provides_middleware":[],"requires_env":["KANBAN_TOKEN"]},"known_issues":["Configure KANBAN_TOKEN before enabling board sync."],"docs_url":"https://hermes-agent.nousresearch.com/docs/plugins/kanban"},'
          '{"name":"memory-palace","title":"Memory Palace","description":"Structured long-horizon recall indexes.","repo":"https://github.com/example/memory-palace","sha":"$_shaBeta","subdir":"plugin","tier":"community","category":"memory","maintainer":"Community Author","version":"0.9.1","platforms":["linux"],"capabilities":{"provides_tools":["palace_recall"],"provides_hooks":[],"provides_middleware":[],"requires_env":[]},"known_issues":[]}'
          '],"removed":[]}',
        );
      }
      return const CapabilityResponse(200, '{"ok":true}');
    },
    rpc: (method, params) async {
      final action = params['action'];
      if (action == 'list') {
        return {
          'plugins': [
            if (kanbanInstalled)
              {
                'name': 'kanban',
                'key': 'kanban',
                'version': kanbanVersion,
                'description':
                    'Visual kanban boards and task handoff inside Hermes.',
                'source': 'user',
                'status': kanbanStatus,
                'has_desktop_half': false,
                'catalog_name': 'kanban',
                'catalog_tier': 'official',
                'installed_sha': _shaAlpha,
                'update_available': kanbanUpdateAvailable,
                'settings_schema': [
                  {
                    'key': 'KANBAN_TOKEN',
                    'label': 'KANBAN_TOKEN',
                    'type': 'secret',
                    'required': true,
                    'has_value': false,
                  },
                ],
                'tools': ['kanban_board'],
              },
            {
              'name': 'paused-helper',
              'key': 'paused-helper',
              'version': '0.4.0',
              'description': 'Local workspace helper plugin.',
              'source': 'user',
              'status': 'disabled',
              'has_desktop_half': false,
              'tools': ['helper_run'],
            },
          ],
        };
      }
      if (action == 'install') {
        return {
          'ok': true,
          'plugin_name': 'kanban',
          'enabled': true,
          'restart_required': true,
          'gateway_reloaded': false,
          'missing_env': ['KANBAN_TOKEN'],
          'warnings': const <String>[],
          'known_issues': const <String>[],
        };
      }
      if (action == 'toggle') {
        if ('${params['key']}' == 'kanban') {
          kanbanStatus = params['enable'] == true ? 'enabled' : 'disabled';
        }
        return {
          'ok': true,
          'name': '${params['key']}',
          'restart_required': true,
          'gateway_reloaded': false,
        };
      }
      if (action == 'update') {
        kanbanVersion = '2.0.0';
        kanbanUpdateAvailable = false;
        return {
          'ok': true,
          'unchanged': false,
          'name': 'kanban',
          'sha': _shaBeta,
          'warnings': const <String>[],
          'gateway_reloaded': false,
          'restart_required': true,
          'activation': {
            'name': 'kanban',
            'key': 'kanban',
            'activated_now': const <String, Object?>{},
            'live_now': null,
            'deferred': {
              'tools': ['kanban_board'],
            },
            'missing_dependencies': ['kanban-sdk'],
            'missing_in': ['gateway'],
            'load_error': null,
          },
        };
      }
      return {'ok': true};
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await _loadFonts();
  });

  testWidgets('Render Discover catalogue PNG screenshots', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final captureKey = GlobalKey();
    final owner = DiscoverOwnerSnapshot.fromConnection(_fixtureConn());

    // 1. Mobile Dark — Skills catalogue browse
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: MaterialApp(
          key: const ValueKey('app-1'),
          debugShowCheckedModeBanner: false,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
          home: DiscoverCatalogueScreen(admin: _fixtureAdmin(), owner: owner),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _captureBoundary(
      tester,
      captureKey,
      '01_mobile_dark_discover_skills.png',
    );

    // 2. Mobile Light — Skill detail / markdown preview sheet
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: MaterialApp(
          key: const ValueKey('app-2'),
          debugShowCheckedModeBanner: false,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: nextGenTheme(Brightness.light, NextGenLook.instance),
          home: DiscoverCatalogueScreen(
            key: const ValueKey('light-skills'),
            admin: _fixtureAdmin(),
            owner: owner,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('discover-skill-details-git-review')),
    );
    await tester.pumpAndSettle();
    await _captureBoundary(
      tester,
      captureKey,
      '02_mobile_light_skill_detail_markdown.png',
    );
    await tester.ensureVisible(find.byKey(const Key('discover-detail-close')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('discover-detail-close')));
    await tester.pumpAndSettle();

    // 3. Mobile Dark — Plugin confirm dialog with 40-char SHA + code-execution warning
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: MaterialApp(
          key: const ValueKey('app-3'),
          debugShowCheckedModeBanner: false,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
          home: DiscoverCatalogueScreen(
            key: const ValueKey('dark-plugin-confirm'),
            admin: _fixtureAdmin(),
            owner: owner,
            initialCategory: DiscoverCategory.plugins,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('discover-plugin-install-kanban')));
    await tester.pumpAndSettle();
    await _captureBoundary(
      tester,
      captureKey,
      '03_mobile_dark_plugin_confirm.png',
    );
    await tester.tap(find.byKey(const Key('discover-confirm-cancel')));
    await tester.pumpAndSettle();

    // 4. Desktop 1280x800 Dark — Installed / setup-needed / restart-required states
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: MaterialApp(
          key: const ValueKey('app-4'),
          debugShowCheckedModeBanner: false,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
          home: DiscoverCatalogueScreen(
            key: const ValueKey('desktop-installed-restart'),
            admin: _fixtureAdmin(kanbanInstalled: true),
            owner: owner,
            initialCategory: DiscoverCategory.plugins,
            onOpenHost: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Toggle paused-helper to trigger Restart required banner honestly
    await tester.ensureVisible(
      find.byKey(const Key('discover-plugin-toggle-paused-helper')),
    );
    await tester.pump();
    await tester.tap(
      find.byKey(const Key('discover-plugin-toggle-paused-helper')),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('discover-target-pill')),
      -200,
      scrollable: find
          .descendant(
            of: find.byKey(const Key('discover-list')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pumpAndSettle();
    await _captureBoundary(
      tester,
      captureKey,
      '04_desktop_dark_plugins_installed_restart.png',
    );

    // 5. Mobile Dark — Caution skill install shows CLI guidance (no unsupported force)
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: MaterialApp(
          key: const ValueKey('app-5'),
          debugShowCheckedModeBanner: false,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
          home: DiscoverCatalogueScreen(
            key: const ValueKey('mobile-caution'),
            admin: _fixtureAdmin(cautionScan: true),
            owner: owner,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('discover-skill-install-git-review')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('discover-confirm-install')));
    await tester.pumpAndSettle();
    await _captureBoundary(
      tester,
      captureKey,
      '05_mobile_dark_caution_unavailable_cli.png',
    );
    await tester.tap(find.byKey(const Key('discover-skill-caution-close')));
    await tester.pumpAndSettle();

    // 6. Desktop 1280x800 Dark — Disabled still-running + update missing_dependencies
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: MaterialApp(
          key: const ValueKey('app-6'),
          debugShowCheckedModeBanner: false,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
          home: DiscoverCatalogueScreen(
            key: const ValueKey('desktop-disable-missing-deps'),
            admin: _fixtureAdmin(kanbanInstalled: true),
            owner: owner,
            initialCategory: DiscoverCategory.plugins,
            onOpenHost: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('discover-plugin-toggle-kanban')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('discover-plugin-update-kanban')));
    await tester.pumpAndSettle();
    await _captureBoundary(
      tester,
      captureKey,
      '06_desktop_dark_disable_still_running_missing_deps.png',
    );
  });
}
