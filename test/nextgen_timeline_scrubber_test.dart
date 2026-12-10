// Tests for Item 3: edge timeline scrubber in NextGen chat transcripts.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:hermes_android/nextgen/data/chat_controller.dart';
import 'package:hermes_android/nextgen/data/nextgen_gateway.dart';
import 'package:hermes_android/nextgen/nextgen_preferences.dart';
import 'package:hermes_android/nextgen/theme/nextgen_theme.dart';
import 'package:hermes_android/nextgen/ui/chat_view.dart';
import 'package:hermes_android/nextgen/ui/nextgen_scope.dart';
import 'package:hermes_android/nextgen/ui/sticky_prompt_header.dart';
import 'package:hermes_android/nextgen/ui/timeline_scrubber.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

SavedConnection _conn() => SavedConnection(
  id: 'c1',
  label: 'Home',
  host: '10.0.0.5',
  port: 9119,
  apiKey: '',
  desktopGatewayUrl: 'http://10.0.0.5:9119',
  singleLogin: true,
  signInMethod: 'none',
);

class _FakeDashboard extends DashboardClient {
  _FakeDashboard(this.handler) : super(host: 'fixture.local');

  final Future<http.Response> Function(
    String method,
    String endpoint,
    Map<String, String>? query,
  )
  handler;

  @override
  Future<http.Response> apiRequest(
    String method,
    String endpoint, {
    Object? body,
    Map<String, String>? queryParameters,
    Duration timeout = ApiClient.requestTimeout,
    bool retried = false,
    bool Function()? maySend,
  }) => handler(method, endpoint, queryParameters);
}

List<NgTimelinePrompt> _prompts(int count) => [
  for (var i = 0; i < count; i++)
    NgTimelinePrompt(
      itemKey: 'u$i',
      rowId: (i + 1) * 10,
      preview: 'Prompt number ${i + 1}',
    ),
];

void main() {
  group('Pure timeline scrubber helpers', () {
    test('ngTimelineBarWidth peaks at active and focused markers', () {
      final atActive = ngTimelineBarWidth(3, 3, null);
      final neighbor = ngTimelineBarWidth(4, 3, null);
      final far = ngTimelineBarWidth(10, 3, null);
      expect(atActive, closeTo(18.0, 0.01));
      expect(neighbor, greaterThan(far));
      expect(far, closeTo(8.0, 0.01));
      expect(ngTimelineBarWidth(8, 3, 8.0), closeTo(18.0, 0.01));
    });

    test('ngResolveActiveTimelineIndex matches itemKey then rowId', () {
      final entries = _prompts(4);
      expect(
        ngResolveActiveTimelineIndex(
          entries,
          const NgTranscriptViewportState(activePromptKey: 'u1'),
        ),
        1,
      );
      expect(
        ngResolveActiveTimelineIndex(
          entries,
          const NgTranscriptViewportState(activePromptRowId: 30),
        ),
        2,
      );
      expect(
        ngResolveActiveTimelineIndex(
          entries,
          const NgTranscriptViewportState(),
        ),
        3,
      );
    });
  });

  group('NgTimelineScrubber widget', () {
    testWidgets('is hidden when chat has fewer than three prompts', (t) async {
      final viewport = ValueNotifier(const NgTranscriptViewportState());
      addTearDown(viewport.dispose);

      for (final count in [0, 1, 2]) {
        await t.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
            home: Scaffold(
              body: Stack(
                children: [
                  Positioned.fill(
                    child: NgTimelineScrubber(
                      entries: _prompts(count),
                      viewportState: viewport,
                      onJump: (_) {},
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await t.pump();
        expect(
          find.byKey(const ValueKey('ng-timeline-scrubber')),
          findsNothing,
        );
      }
    });

    testWidgets(
      'supports tap, vertical drag with preview pill, semantics labels and edge clearance on touch and desktop',
      (t) async {
        final viewport = ValueNotifier(
          const NgTranscriptViewportState(activePromptKey: 'u3'),
        );
        addTearDown(viewport.dispose);
        final entries = _prompts(4);
        final jumped = <NgTimelinePrompt>[];

        // Verify touch clearance (Android) first.
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        try {
          await t.binding.setSurfaceSize(const Size(320, 640));
          addTearDown(() => t.binding.setSurfaceSize(null));

          await t.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
              home: MediaQuery(
                data: const MediaQueryData(
                  size: Size(320, 640),
                  textScaler: TextScaler.linear(2.0),
                ),
                child: Scaffold(
                  body: Stack(
                    children: [
                      Positioned.fill(
                        child: NgTimelineScrubber(
                          entries: entries,
                          viewportState: viewport,
                          onJump: jumped.add,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
          await t.pumpAndSettle();

          final rail = find.byKey(const ValueKey('ng-timeline-scrubber'));
          expect(rail, findsOneWidget);
          final railRect = t.getRect(rail);
          // Comfortable touch hit target width and clear of the back-gesture edge.
          expect(
            railRect.width,
            greaterThanOrEqualTo(ngTimelineScrubberHitWidth),
          );
          expect(
            320.0 - railRect.right,
            greaterThanOrEqualTo(ngTimelineScrubberTouchTrailingInset),
          );

          // Semantics labels for rail and individual prompt markers.
          final semHandle = t.ensureSemantics();
          try {
            expect(
              find.bySemanticsLabel(RegExp('Conversation timeline')),
              findsOneWidget,
            );
            expect(
              find.semantics.byLabel('Prompt 1 of 4: Prompt number 1'),
              findsOne,
            );
            expect(
              find.semantics.byLabel('Prompt 4 of 4: Prompt number 4'),
              findsOne,
            );
          } finally {
            semHandle.dispose();
          }

          // Tap near the top of the rail -> jumps to first prompt.
          await t.tapAt(Offset(railRect.center.dx, railRect.top + 12));
          await t.pump();
          expect(jumped.last.itemKey, 'u0');

          // Vertical drag along the rail shows the preview pill and commits on release.
          final gesture = await t.startGesture(
            Offset(railRect.center.dx, railRect.top + 12),
          );
          await gesture.moveTo(
            Offset(railRect.center.dx, railRect.bottom - 12),
          );
          await t.pump();
          expect(
            find.byKey(const ValueKey('ng-timeline-scrubber-preview')),
            findsOneWidget,
          );
          expect(t.takeException(), isNull);
          await gesture.up();
          await t.pump();
          expect(
            find.byKey(const ValueKey('ng-timeline-scrubber-preview')),
            findsNothing,
          );
          expect(jumped.last.itemKey, 'u3');

          // Desktop clearance leaves room for the scrollbar.
          debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
          await t.binding.setSurfaceSize(const Size(1280, 800));
          await t.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              theme: nextGenTheme(Brightness.light, NextGenLook.instance),
              home: Scaffold(
                body: Stack(
                  children: [
                    Positioned.fill(
                      child: NgTimelineScrubber(
                        entries: entries,
                        viewportState: viewport,
                        onJump: jumped.add,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
          await t.pumpAndSettle();
          final desktopRect = t.getRect(rail);
          expect(
            1280.0 - desktopRect.right,
            greaterThanOrEqualTo(ngTimelineScrubberDesktopTrailingInset),
          );
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'mounted NgChatView hides scrubber under 3 prompts and jumps to an unloaded server prompt when >= 3 prompts',
      (t) async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final dash = _FakeDashboard((method, endpoint, query) async {
          if (endpoint == 'sessions/s1/timeline') {
            return http.Response(
              jsonEncode({
                'session_id': 's1',
                'profile': 'default',
                'entries': [
                  {'row_id': 1, 'preview': 'First old prompt', 'timestamp': 1},
                  {'row_id': 2, 'preview': 'Second prompt', 'timestamp': 2},
                  {'row_id': 3, 'preview': 'Third prompt', 'timestamp': 3},
                ],
                'pagination': {
                  'limit': 500,
                  'after_row_id': 0,
                  'returned': 3,
                  'total': 3,
                  'has_more': false,
                  'next_cursor': null,
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (endpoint == 'sessions/s1/messages/around') {
            return http.Response(
              jsonEncode({
                'session_id': 's1',
                'profile': 'default',
                'messages': [
                  {'id': 1, 'role': 'user', 'content': 'First old prompt'},
                  {
                    'id': 2,
                    'role': 'assistant',
                    'content': 'Old reply from around page',
                  },
                ],
                'pagination': {
                  'row_id': 1,
                  'limit': 120,
                  'returned': 2,
                  'order': 'oldest',
                  'offset': 0,
                  'total': 6,
                  'has_older': false,
                  'has_newer': true,
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response(
            jsonEncode({'detail': 'Not Found'}),
            404,
            headers: {'content-type': 'application/json'},
          );
        });

        final gateway = NextGenGateway(_conn(), dashboard: dash);
        final chat = NgChatController(gateway, sessionId: 's1', title: 'Rail');
        addTearDown(gateway.dispose);
        addTearDown(chat.dispose);

        // Start with only 2 loaded prompts -> scrubber hidden.
        chat.debugApplyHistory([
          {'id': 2, 'role': 'user', 'content': 'Second prompt'},
          {'id': 3, 'role': 'user', 'content': 'Third prompt'},
        ]);

        await t.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            theme: nextGenTheme(Brightness.light, NextGenLook.instance),
            home: NgScope(
              connManager: ConnectionManager(prefs),
              gateway: gateway,
              connections: [gateway.connection],
              switchTo: (_) async {},
              addGateway: () async {},
              signOut: (_) async {},
              reload: () async {},
              signInAgain: () async {},
              child: NgChatView(
                chat: chat,
                onOpenSidebar: () {},
                onNewChat: () {},
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('ng-timeline-scrubber')),
          findsNothing,
        );

        // Load server timeline (3 prompts including unloaded row_id 1) -> scrubber appears.
        await chat.loadTimeline();
        await t.pumpAndSettle();

        final rail = find.byKey(const ValueKey('ng-timeline-scrubber'));
        expect(rail, findsOneWidget);
        final rect = t.getRect(rail);

        // Tap top of rail -> loads /messages/around for row_id 1.
        await t.tapAt(Offset(rect.center.dx, rect.top + 10));
        await t.pumpAndSettle();

        expect(chat.viewingHistoryWindow, isTrue);
        expect(find.text('Old reply from around page'), findsOneWidget);
      },
    );
  });
}
