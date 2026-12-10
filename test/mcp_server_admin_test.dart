import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/capabilities/capability_admin.dart';
import 'package:hermes_android/core/capabilities/capability_pages.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:hermes_android/nextgen/nextgen_preferences.dart';
import 'package:hermes_android/nextgen/theme/nextgen_theme.dart';

// Wire fixtures copied from Hermes Agent v1.0.0:
// - GET /api/mcp/servers: hermes_cli/web_routers/mcp.py:76,
//   hermes_cli/web_server_mcp.py:84-109 (_mcp_server_summary)
// - DELETE /api/mcp/servers/{name}: hermes_cli/web_routers/mcp.py:166-184
// - POST /api/mcp/servers/{name}/auth: hermes_cli/web_routers/mcp.py:221-281
// - GET/DELETE /api/mcp/oauth/flows/{flow_id}: hermes_cli/web_routers/mcp.py:297-320
// - DashboardOAuthFlow.snapshot(): tools/mcp/auth/flows.py:175-186
// - PUT /api/mcp/servers/{name}/tools: hermes_cli/web_routers/mcp.py:376-393,
//   MCPServerToolsUpdate in hermes_cli/web_models.py:419-422

const _serversFixture = {
  'servers': [
    {
      'name': 'linear',
      'transport': 'http',
      'url': 'https://mcp.linear.app/mcp',
      'command': null,
      'args': <String>[],
      'env': <String, String>{},
      'auth': 'oauth',
      'enabled': true,
      'tools': {
        'include': ['list_issues', 'create_issue'],
      },
      'source': 'config',
      'plugin': null,
    },
    {
      'name': 'local-fs',
      'transport': 'stdio',
      'url': null,
      'command': 'npx',
      'args': ['-y', '@modelcontextprotocol/server-filesystem'],
      'env': <String, String>{},
      'auth': null,
      'enabled': true,
      'tools': {
        'exclude': ['delete_file'],
      },
      'source': 'config',
      'plugin': null,
    },
    {
      'name': 'plugin-srv',
      'transport': 'http',
      'url': 'https://plugin.example/mcp',
      'command': null,
      'args': <String>[],
      'env': <String, String>{},
      'auth': 'header',
      'enabled': true,
      'tools': null,
      'source': 'plugin',
      'plugin': 'example-plugin',
    },
  ],
};

void main() {
  group('MCP server admin wire contracts', () {
    test(
      'GET /api/mcp/servers parses transport, auth, source and tool filters',
      () async {
        // Contract: hermes_cli/web_routers/mcp.py:76, web_server_mcp.py:84-109
        final calls = <List<Object?>>[];
        final admin = CapabilityAdmin(
          profile: 'work',
          rest: (method, path, {query, body, timeout}) async {
            calls.add([method, path, query]);
            return CapabilityResponse(200, jsonEncode(_serversFixture));
          },
        );

        final servers = await admin.mcpServers();

        expect(calls, [
          [
            'GET',
            'mcp/servers',
            {'profile': 'work'},
          ],
        ]);
        expect(servers, hasLength(3));

        final linear = servers[0];
        expect(linear.name, 'linear');
        expect(linear.transport, 'http');
        expect(linear.url, 'https://mcp.linear.app/mcp');
        expect(linear.auth, 'oauth');
        expect(linear.canRemove, isTrue);
        expect(linear.supportsOAuth, isTrue);
        expect(linear.toolsFilter?.include, ['list_issues', 'create_issue']);
        expect(linear.toolsFilter?.exclude, isNull);

        final local = servers[1];
        expect(local.transport, 'stdio');
        expect(local.supportsOAuth, isFalse);
        expect(local.canRemove, isTrue);
        expect(local.toolsFilter?.exclude, ['delete_file']);

        final pluginSrv = servers[2];
        expect(pluginSrv.isPlugin, isTrue);
        expect(pluginSrv.canRemove, isFalse);
        expect(pluginSrv.supportsOAuth, isFalse); // header auth, not OAuth
      },
    );

    test(
      'DELETE /api/mcp/servers/{name} encodes server name and passes profile',
      () async {
        // Contract: hermes_cli/web_routers/mcp.py:166-184
        final calls = <List<Object?>>[];
        final admin = CapabilityAdmin(
          profile: 'work',
          rest: (method, path, {query, body, timeout}) async {
            calls.add([method, path, query]);
            return const CapabilityResponse(200, '{"ok":true}');
          },
        );

        await admin.removeMcpServer('my server');

        expect(calls, [
          [
            'DELETE',
            'mcp/servers/my%20server',
            {'profile': 'work'},
          ],
        ]);
      },
    );

    test('distinguishes missing route 404 from server-not-found 404', () async {
      final oldGateway = CapabilityAdmin(
        rest: (method, path, {query, body, timeout}) async =>
            const CapabilityResponse(404, '{"detail":"Not Found"}'),
      );
      final missingServer = CapabilityAdmin(
        rest: (method, path, {query, body, timeout}) async =>
            const CapabilityResponse(
              404,
              '{"detail":"Server \'ghost\' not found"}',
            ),
      );

      await expectLater(
        oldGateway.removeMcpServer('linear'),
        throwsA(
          isA<CapabilityException>().having(
            (e) => e.notSupported,
            'notSupported',
            isTrue,
          ),
        ),
      );
      await expectLater(
        missingServer.removeMcpServer('ghost'),
        throwsA(
          isA<CapabilityException>().having(
            (e) => e.notSupported,
            'notSupported',
            isFalse,
          ),
        ),
      );
    });

    test(
      'OAuth start, poll and cancel pin exact routes and snapshot shape',
      () async {
        // Contract: hermes_cli/web_routers/mcp.py:221-320,
        // tools/mcp/auth/flows.py:175-186
        final calls = <List<Object?>>[];
        final admin = CapabilityAdmin(
          profile: 'work',
          rest: (method, path, {query, body, timeout}) async {
            calls.add([method, path, query]);
            if (method == 'POST' && path == 'mcp/servers/linear/auth') {
              return CapabilityResponse(
                200,
                jsonEncode({
                  'flow_id': 'flow-123',
                  'server_name': 'linear',
                  'status': 'authorization_required',
                  'authorization_url':
                      'https://auth.linear.app/authorize?state=s1',
                  'error': null,
                }),
              );
            }
            if (method == 'GET' && path == 'mcp/oauth/flows/flow-123') {
              return CapabilityResponse(
                200,
                jsonEncode({
                  'flow_id': 'flow-123',
                  'server_name': 'linear',
                  'status': 'approved',
                  'authorization_url':
                      'https://auth.linear.app/authorize?state=s1',
                  'error': null,
                  'tools': [
                    {'name': 'list_issues', 'description': 'List issues'},
                    {'name': 'create_issue', 'description': 'Create issue'},
                  ],
                }),
              );
            }
            if (method == 'DELETE' && path == 'mcp/oauth/flows/flow-123') {
              return const CapabilityResponse(
                200,
                '{"ok":true,"status":"error"}',
              );
            }
            return const CapabilityResponse(500, '{}');
          },
        );

        final started = await admin.startMcpOAuth('linear');
        expect(started.flowId, 'flow-123');
        expect(started.status, 'authorization_required');
        expect(started.isPending, isTrue);
        expect(
          started.authorizationUrl,
          'https://auth.linear.app/authorize?state=s1',
        );

        final polled = await admin.pollMcpOAuthFlow('flow-123');
        expect(polled.isApproved, isTrue);
        expect(polled.tools, ['list_issues', 'create_issue']);

        final cancelled = await admin.cancelMcpOAuthFlow('flow-123');
        expect(cancelled, 'error');

        expect(calls, [
          [
            'POST',
            'mcp/servers/linear/auth',
            {'profile': 'work'},
          ],
          [
            'GET',
            'mcp/oauth/flows/flow-123',
            {'profile': 'work'},
          ],
          [
            'DELETE',
            'mcp/oauth/flows/flow-123',
            {'profile': 'work'},
          ],
        ]);
      },
    );

    test('OAuth start rejects non-http(s) authorization URL', () async {
      final admin = CapabilityAdmin(
        rest: (method, path, {query, body, timeout}) async =>
            CapabilityResponse(
              200,
              jsonEncode({
                'flow_id': 'flow-bad',
                'server_name': 'linear',
                'status': 'authorization_required',
                'authorization_url': 'javascript:alert(1)',
                'error': null,
              }),
            ),
      );

      await expectLater(
        admin.startMcpOAuth('linear'),
        throwsA(
          isA<CapabilityException>().having(
            (e) => e.reason,
            'reason',
            CapabilityFailure.invalidAuthorizationUrl,
          ),
        ),
      );
    });

    test(
      'PUT /api/mcp/servers/{name}/tools sends include, exclude and clear bodies',
      () async {
        // Contract: hermes_cli/web_routers/mcp.py:376-393,
        // MCPServerToolsUpdate in hermes_cli/web_models.py:419-422
        final calls = <List<Object?>>[];
        final admin = CapabilityAdmin(
          profile: 'work',
          rest: (method, path, {query, body, timeout}) async {
            calls.add([method, path, query, body]);
            final req = body is Map ? body : const {};
            return CapabilityResponse(
              200,
              jsonEncode({
                'ok': true,
                'name': 'linear',
                'tools': req.isEmpty ? null : req,
              }),
            );
          },
        );

        final inc = await admin.setMcpServerTools(
          'linear',
          include: const [' list_issues ', 'list_issues', ''],
        );
        expect(inc?.include, ['list_issues']);

        final exc = await admin.setMcpServerTools(
          'linear',
          exclude: const ['delete_issue'],
        );
        expect(exc?.exclude, ['delete_issue']);

        final cleared = await admin.setMcpServerTools('linear');
        expect(cleared, isNull);

        expect(calls, [
          [
            'PUT',
            'mcp/servers/linear/tools',
            {'profile': 'work'},
            {
              'include': ['list_issues'],
            },
          ],
          [
            'PUT',
            'mcp/servers/linear/tools',
            {'profile': 'work'},
            {
              'exclude': ['delete_issue'],
            },
          ],
          [
            'PUT',
            'mcp/servers/linear/tools',
            {'profile': 'work'},
            <String, Object?>{},
          ],
        ]);
      },
    );
  });

  group('MCP server admin UI', () {
    Widget wrap(
      CapabilityAdmin admin, {
      ExternalUrlLauncher? launcher,
      Duration pollInterval = const Duration(milliseconds: 50),
    }) {
      return MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
        home: CapabilityAdminScreen(
          admin: admin,
          launchExternalUrl: launcher,
          oauthPollInterval: pollInterval,
        ),
      );
    }

    testWidgets(
      'remove MCP server requires confirmation and hides remove on plugin servers',
      (tester) async {
        final servers = List<Map<String, Object?>>.from(
          (_serversFixture['servers']! as List).map(
            (e) => Map<String, Object?>.from(e as Map),
          ),
        );
        final deletes = <String>[];
        final admin = CapabilityAdmin(
          rest: (method, path, {query, body, timeout}) async {
            if (method == 'GET' && path == 'mcp/servers') {
              return CapabilityResponse(200, jsonEncode({'servers': servers}));
            }
            if (method == 'DELETE' && path.startsWith('mcp/servers/')) {
              deletes.add(path);
              final name = Uri.decodeComponent(
                path.substring('mcp/servers/'.length),
              );
              servers.removeWhere((s) => s['name'] == name);
              return const CapabilityResponse(200, '{"ok":true}');
            }
            return const CapabilityResponse(200, '[]');
          },
        );

        await tester.pumpWidget(wrap(admin));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Connectors'));
        await tester.pumpAndSettle();

        // Plugin server cannot be removed; config servers can.
        expect(find.byKey(const Key('mcp-remove-plugin-srv')), findsNothing);
        expect(find.byKey(const Key('mcp-remove-linear')), findsOneWidget);

        // Cancel confirmation does not send DELETE.
        await tester.tap(find.byKey(const Key('mcp-remove-linear')));
        await tester.pumpAndSettle();
        expect(find.text('Remove linear?'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(deletes, isEmpty);

        // Confirm sends DELETE and refreshes list.
        await tester.tap(find.byKey(const Key('mcp-remove-linear')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('confirm-remove-mcp')));
        await tester.pumpAndSettle();

        expect(deletes, ['mcp/servers/linear']);
        expect(find.text('linear'), findsNothing);
      },
    );

    testWidgets(
      'OAuth sign-in opens browser, polls to approval and supports cancel',
      (tester) async {
        final launched = <Uri>[];
        final cancelled = <String>[];
        var pollCount = 0;
        var approveOnSecondPoll = true;

        final admin = CapabilityAdmin(
          rest: (method, path, {query, body, timeout}) async {
            if (method == 'GET' && path == 'mcp/servers') {
              return CapabilityResponse(200, jsonEncode(_serversFixture));
            }
            if (method == 'POST' && path == 'mcp/servers/linear/auth') {
              pollCount = 0;
              return CapabilityResponse(
                200,
                jsonEncode({
                  'flow_id': 'flow-1',
                  'server_name': 'linear',
                  'status': 'authorization_required',
                  'authorization_url':
                      'https://auth.linear.app/authorize?state=ok',
                  'error': null,
                }),
              );
            }
            if (method == 'GET' && path == 'mcp/oauth/flows/flow-1') {
              pollCount += 1;
              if (approveOnSecondPoll && pollCount >= 2) {
                return CapabilityResponse(
                  200,
                  jsonEncode({
                    'flow_id': 'flow-1',
                    'server_name': 'linear',
                    'status': 'approved',
                    'authorization_url':
                        'https://auth.linear.app/authorize?state=ok',
                    'error': null,
                    'tools': [
                      {'name': 'list_issues', 'description': ''},
                      {'name': 'create_issue', 'description': ''},
                    ],
                  }),
                );
              }
              return CapabilityResponse(
                200,
                jsonEncode({
                  'flow_id': 'flow-1',
                  'server_name': 'linear',
                  'status': 'authorization_required',
                  'authorization_url':
                      'https://auth.linear.app/authorize?state=ok',
                  'error': null,
                }),
              );
            }
            if (method == 'DELETE' && path == 'mcp/oauth/flows/flow-1') {
              cancelled.add(path);
              return const CapabilityResponse(
                200,
                '{"ok":true,"status":"error"}',
              );
            }
            return const CapabilityResponse(200, '[]');
          },
        );

        await tester.pumpWidget(
          wrap(
            admin,
            launcher: (uri) async {
              launched.add(uri);
              return true;
            },
            pollInterval: const Duration(milliseconds: 50),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Connectors'));
        await tester.pumpAndSettle();

        // Only HTTP non-header server has OAuth button.
        expect(find.byKey(const Key('mcp-oauth-linear')), findsOneWidget);
        expect(find.byKey(const Key('mcp-oauth-local-fs')), findsNothing);
        expect(find.byKey(const Key('mcp-oauth-plugin-srv')), findsNothing);

        // Start flow -> launches browser -> bounded pumps reach approval.
        await tester.tap(find.byKey(const Key('mcp-oauth-linear')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 10));
        expect(launched, [
          Uri.parse('https://auth.linear.app/authorize?state=ok'),
        ]);
        expect(
          find.byKey(const Key('mcp-oauth-status-waiting')),
          findsOneWidget,
        );

        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump(const Duration(milliseconds: 60));
        expect(
          find.byKey(const Key('mcp-oauth-status-approved')),
          findsOneWidget,
        );
        expect(find.textContaining('2 tools'), findsOneWidget);
        await tester.tap(find.byKey(const Key('mcp-oauth-done')));
        await tester.pumpAndSettle();

        // Now verify cancel while pending sends DELETE /api/mcp/oauth/flows/flow-1.
        approveOnSecondPoll = false;
        await tester.tap(find.byKey(const Key('mcp-oauth-linear')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 10));
        await tester.tap(find.byKey(const Key('mcp-oauth-cancel')));
        await tester.pumpAndSettle();
        expect(cancelled, ['mcp/oauth/flows/flow-1']);
      },
    );

    testWidgets('tool filter editor loads probed tools and persists filter', (
      tester,
    ) async {
      Object? savedBody;
      final admin = CapabilityAdmin(
        rest: (method, path, {query, body, timeout}) async {
          if (method == 'GET' && path == 'mcp/servers') {
            return CapabilityResponse(200, jsonEncode(_serversFixture));
          }
          if (method == 'POST' && path == 'mcp/servers/linear/test') {
            return CapabilityResponse(
              200,
              jsonEncode({
                'ok': true,
                'tools': [
                  {'name': 'list_issues'},
                  {'name': 'create_issue'},
                  {'name': 'archive_issue'},
                ],
              }),
            );
          }
          if (method == 'PUT' && path == 'mcp/servers/linear/tools') {
            savedBody = body;
            return CapabilityResponse(
              200,
              jsonEncode({'ok': true, 'name': 'linear', 'tools': body}),
            );
          }
          return const CapabilityResponse(200, '[]');
        },
      );

      await tester.pumpWidget(wrap(admin));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connectors'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('mcp-tools-linear')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('mcp-filter-load-tools')));
      await tester.pumpAndSettle();

      // Uncheck create_issue and check archive_issue.
      await tester.tap(find.byKey(const Key('mcp-filter-tool-create_issue')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('mcp-filter-tool-archive_issue')));
      await tester.pump();

      await tester.tap(find.byKey(const Key('mcp-filter-save')));
      await tester.pumpAndSettle();

      expect(savedBody, {
        'include': ['list_issues', 'archive_issue'],
      });
    });

    testWidgets(
      'older gateway 404 hides remove, OAuth and tool filter with no error noise',
      (tester) async {
        final admin = CapabilityAdmin(
          rest: (method, path, {query, body, timeout}) async {
            if (method == 'GET' && path == 'mcp/servers') {
              return CapabilityResponse(200, jsonEncode(_serversFixture));
            }
            if (method == 'DELETE' && path == 'mcp/servers/linear') {
              return const CapabilityResponse(404, '{"detail":"Not Found"}');
            }
            if (method == 'POST' && path == 'mcp/servers/linear/auth') {
              return const CapabilityResponse(404, '{"detail":"Not Found"}');
            }
            if (method == 'PUT' && path == 'mcp/servers/linear/tools') {
              return const CapabilityResponse(404, '{"detail":"Not Found"}');
            }
            return const CapabilityResponse(200, '[]');
          },
        );

        await tester.pumpWidget(wrap(admin));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Connectors'));
        await tester.pumpAndSettle();

        // Remove 404 -> hides remove controls silently.
        await tester.tap(find.byKey(const Key('mcp-remove-linear')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('confirm-remove-mcp')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mcp-remove-linear')), findsNothing);
        expect(find.byKey(const Key('connector-error')), findsNothing);

        // OAuth 404 -> hides OAuth controls silently.
        await tester.tap(find.byKey(const Key('mcp-oauth-linear')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mcp-oauth-linear')), findsNothing);
        expect(find.byKey(const Key('connector-error')), findsNothing);

        // Tool filter 404 -> hides tool filter controls silently.
        await tester.tap(find.byKey(const Key('mcp-tools-linear')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('mcp-filter-save')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mcp-tools-linear')), findsNothing);
        expect(find.byKey(const Key('connector-error')), findsNothing);
      },
    );

    testWidgets('fits 320px phone at 2.0x text scale without overflow', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 640);
      addTearDown(tester.view.reset);

      final admin = CapabilityAdmin(
        rest: (method, path, {query, body, timeout}) async {
          if (method == 'GET' && path == 'mcp/servers') {
            return CapabilityResponse(200, jsonEncode(_serversFixture));
          }
          return const CapabilityResponse(200, '[]');
        },
      );

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(2.0),
          ),
          child: wrap(admin),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Connectors'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connectors'));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('linear'),
        120,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('linear'), findsOneWidget);
    });
  });
}
