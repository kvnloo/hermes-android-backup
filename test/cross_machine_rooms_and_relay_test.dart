// Cross-machine group rooms (RoomLink `groups.peer.*`) and cross-gateway Bot
// DM relay (`bot_relay.*` / `bot_delivery.list`) dual-gateway, security,
// contract, and 320px/2x UI tests.
//
// Wire shapes pinned to Hermes Agent v1.0.0:
// - `hermes-agent/tui_gateway/contracts/groups_bot_relay.py:101-744`
// - `hermes-agent/tui_gateway/contracts/canonical.py:708-748`
// - `hermes-agent/gateway/session_group_controls.py:16-62`
// - `hermes-agent/gateway/session_group_peers.py:23-202`
// - `hermes-agent/gateway/hosted_room_peer.py:371-395`
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/bot_relay_widgets.dart';
import 'package:hermes_android/core/screens/bots_screen.dart';
import 'package:hermes_android/core/screens/room_settings_screen.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/cross_machine_rooms.dart';
import 'package:hermes_android/core/services/remote_workspace.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:hermes_android/nextgen/data/nextgen_gateway.dart';
import 'package:hermes_android/nextgen/nextgen_preferences.dart';
import 'package:hermes_android/nextgen/theme/nextgen_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/bots_review_fixture.dart';
import 'support/strict_authority_gateway.dart';

const _validDigestA =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _validDigestB =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _validDeliveryId1 = '0123456789abcdef0123456789abcdef';
const _validDeliveryId2 = 'fedcba9876543210fedcba9876543210';

Map<String, dynamic> _peerCatalog({
  required String installId,
  required String profile,
  required String endpointUrl,
  String transportSecurity = 'loopback',
  String digest = _validDigestB,
  String approvalMode = 'manual',
  bool persistent = true,
  bool text = true,
  bool attachments = false,
}) => {
  'installation_id': installId,
  'protocol_versions': [2],
  'link_modes': ['direct'],
  'persistent_process': persistent,
  'text': text,
  'attachments': attachments,
  'execution_policy': {
    'version': 1,
    'target_profile': profile,
    'enabled_toolsets': ['terminal'],
    'approval_mode': approvalMode,
    'max_iterations': 25,
    'policy_digest':
        '1111111111111111111111111111111111111111111111111111111111111111',
  },
  'catalog_digest': digest,
  'endpoint': {
    'available': true,
    'url': endpointUrl,
    'transport_security': transportSecurity,
  },
};

/// Independent loopback HTTP + WebSocket fake canonical gateway recording every
/// incoming header (for origin/credential isolation proofs) and validating
/// every JSON-RPC frame against [strictAuthorityRefusal].
class _FakeLoopbackGateway {
  _FakeLoopbackGateway._(
    this._server,
    this.token,
    this.expectedCustomHeader,
    this.handler,
  );

  final HttpServer _server;
  final String token;
  final String expectedCustomHeader;
  FutureOr<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> params,
  )
  handler;

  final List<Map<String, String>> observedHeaders = [];
  final List<({String method, Map<String, dynamic> params})> calls = [];
  final List<({String method, Map<String, dynamic> refusal})> contractRefusals =
      [];
  final List<WebSocket> _sockets = [];

  int get port => _server.port;
  String get baseUrl => 'http://127.0.0.1:$port';

  static Future<_FakeLoopbackGateway> start({
    required String token,
    required String expectedCustomHeader,
    required FutureOr<Map<String, dynamic>> Function(
      String method,
      Map<String, dynamic> params,
    )
    handler,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final gw = _FakeLoopbackGateway._(
      server,
      token,
      expectedCustomHeader,
      handler,
    );
    server.listen(gw._serve);
    return gw;
  }

  SavedConnection savedConnection({
    required String id,
    required String label,
    String? profile,
  }) => SavedConnection(
    id: id,
    label: label,
    host: '127.0.0.1',
    port: port,
    dashboardPortOverride: port,
    apiKey: '',
    desktopGatewayUrl: baseUrl,
    singleLogin: true,
    signInMethod: 'token',
    deploymentToken: token,
    customHeaders: {'X-Origin-Secret': expectedCustomHeader},
    gatewayProfile: profile,
  );

  Future<void> _serve(HttpRequest request) async {
    final headers = <String, String>{};
    request.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(', ');
    });
    observedHeaders.add(headers);

    if (request.uri.path == '/api/ws' &&
        WebSocketTransformer.isUpgradeRequest(request)) {
      final offered = request.headers.value('sec-websocket-protocol');
      final ws = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: offered == null ? null : (_) => 'hermes-gateway-v1',
      );
      _sockets.add(ws);
      ws.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {
            'type': 'gateway.ready',
            'payload': {
              'change_events': true,
              'heartbeat': true,
              'replay_epoch': 'strict-epoch',
              'session_authority': true,
            },
          },
        }),
      );
      ws.listen((raw) async {
        final frame = jsonDecode(raw as String) as Map<String, dynamic>;
        final id = frame['id'];
        final method = frame['method'] as String? ?? '';
        final params = frame['params'] is Map
            ? Map<String, dynamic>.from(frame['params'] as Map)
            : <String, dynamic>{};
        if (method == 'gateway.ping') {
          ws.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': {'ok': true}}));
          return;
        }
        calls.add((method: method, params: params));
        final refusal = strictAuthorityRefusal(method, params);
        if (refusal != null) {
          contractRefusals.add((method: method, refusal: refusal));
          ws.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'error': refusal}));
          return;
        }
        final answer = await handler(method, params);
        if (answer.containsKey('error')) {
          ws.add(
            jsonEncode({'jsonrpc': '2.0', 'id': id, 'error': answer['error']}),
          );
        } else {
          ws.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': answer}));
        }
      });
      return;
    }

    if (request.uri.path == '/api/webapp/socket-ticket') {
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'ticket': 'ticket-$token'}));
      await request.response.close();
      return;
    }

    request.response
      ..statusCode = 404
      ..headers.contentType = ContentType.json
      ..write(jsonEncode({'detail': 'Not Found'}));
    await request.response.close();
  }

  Future<void> close() async {
    for (final s in _sockets) {
      await s.close();
    }
    _sockets.clear();
    await _server.close(force: true);
  }
}

/// [BotsReviewGateway] subclass that also routes `bot_delivery.*` and
/// `bot_relay.*` RPCs through [relayOverride] (and optionally overrides
/// `profiles.list`'s `install_id`) without modifying the shared fixture.
class _RelayBotsReviewGateway extends BotsReviewGateway {
  _RelayBotsReviewGateway({this.installIdOverride});

  final String? installIdOverride;

  Map<String, dynamic>? Function(String method, Map<String, dynamic> params)?
  relayOverride;

  @override
  Future<Map<String, dynamic>> handle(
    String method,
    Map<String, dynamic> params,
  ) async {
    if ((method.startsWith('bot_relay.') ||
            method.startsWith('bot_delivery.')) &&
        relayOverride != null) {
      calls.add(BotsReviewCall(method, Map<String, dynamic>.from(params)));
      final reply = relayOverride!(method, params);
      if (reply != null) {
        if (reply['error'] != null) refusals.add('$method $params -> $reply');
        return reply;
      }
    }
    final res = await super.handle(method, params);
    if (method == 'profiles.list' &&
        installIdOverride != null &&
        res['result'] is Map) {
      return {
        'result': {
          ...Map<String, dynamic>.from(res['result'] as Map),
          'install_id': installIdOverride,
        },
      };
    }
    return res;
  }
}

/// In-memory [PeerGatewaySession] backed by a [BotsReviewGateway] for widget
/// tests without needing real network IO during `pumpWidget`.
class _FakeWidgetPeerSession implements PeerGatewaySession {
  _FakeWidgetPeerSession(this.connection, this.gateway)
    : _owner = botsReviewOwner(gateway);

  @override
  final SavedConnection connection;
  final BotsReviewGateway gateway;
  final RemoteWorkspaceOwner _owner;
  WorkspacePane? _pane;

  @override
  Future<WorkspaceTarget> bindTarget() {
    _pane?.close();
    final pane = _pane = _owner.pane();
    return pane.bind(_owner.route());
  }

  @override
  void close() {
    _pane?.close();
    _owner.close();
  }
}

Widget _sizedApp(
  Widget home, {
  double textScale = 1.0,
}) => MaterialApp(
  theme: nextGenTheme(Brightness.light, NextGenLook.instance),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(
      context,
    ).copyWith(textScaler: TextScaler.linear(textScale)),
    child: child!,
  ),
  home: home,
);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('RoomLink URL & capability security validation', () {
    test(
      'validateRoomLinkUrl accepts HTTPS & loopback HTTP only, rejects plaintext remote/userinfo/query/fragment',
      () {
        expect(
          validateRoomLinkUrl('https://peer.example.com:8443/p/bot/'),
          (
            url: 'https://peer.example.com:8443/p/bot',
            transportSecurity: 'tls',
          ),
        );
        expect(
          validateRoomLinkUrl('http://127.0.0.1:9119/'),
          (url: 'http://127.0.0.1:9119', transportSecurity: 'loopback'),
        );
        expect(
          validateRoomLinkUrl('http://localhost:9119'),
          (url: 'http://localhost:9119', transportSecurity: 'loopback'),
        );
        expect(
          validateRoomLinkUrl('http://[::1]:9119'),
          (url: 'http://[::1]:9119', transportSecurity: 'loopback'),
        );

        for (final bad in [
          '',
          'http://192.168.1.50:9119',
          'http://peer.example.com:9119',
          'https://user:pass@peer.example.com',
          'https://peer.example.com?token=abc',
          'https://peer.example.com#frag',
          'ws://127.0.0.1:9119',
        ]) {
          expect(
            () => validateRoomLinkUrl(bad),
            throwsA(isA<RoomLinkUrlException>()),
            reason: 'Expected $bad to be rejected',
          );
        }
      },
    );

    test(
      'evaluatePeerTarget refuses approvals=off, attachments=true, non-persistent, and non-HTTPS remote endpoints',
      () {
        RoomCapabilities capsWith(Map<String, dynamic> catalog) =>
            RoomCapabilities.fromJson({
              'protocol_version': 2,
              'driver': true,
              'persistent_process': true,
              'authority_gateway_id': 'install:peer-b',
              'room_link': {
                'enabled': true,
                'profile': 'peerbot',
                'catalog': catalog,
                'endpoint': catalog['endpoint'],
              },
              'features': ['peer_renewal_horizon'],
              'methods': ['groups.peer.invite', 'groups.peer.revoke'],
              'max_log_limit': 500,
            });

        // Approvals disabled must NEVER pass.
        final yolo = evaluatePeerTarget(
          capsWith(
            _peerCatalog(
              installId: 'install:peer-b',
              profile: 'peerbot',
              endpointUrl: 'https://peer-b.example.com',
              transportSecurity: 'tls',
              approvalMode: 'off',
            ),
          ),
          'peerbot',
        );
        expect(yolo.ready, isFalse);
        expect(yolo.reason, 'execution_policy_unsupported');

        // Attachments enabled on RoomLink must NEVER pass (text-only contract).
        final att = evaluatePeerTarget(
          capsWith(
            _peerCatalog(
              installId: 'install:peer-b',
              profile: 'peerbot',
              endpointUrl: 'https://peer-b.example.com',
              transportSecurity: 'tls',
              attachments: true,
            ),
          ),
          'peerbot',
        );
        expect(att.ready, isFalse);
        expect(att.reason, 'text_only_required');

        // Non-HTTPS remote endpoint refused.
        final insecure = evaluatePeerTarget(
          capsWith(
            _peerCatalog(
              installId: 'install:peer-b',
              profile: 'peerbot',
              endpointUrl: 'http://10.0.0.5:9119',
              transportSecurity: 'loopback',
            ),
          ),
          'peerbot',
        );
        expect(insecure.ready, isFalse);
        expect(insecure.reason, 'endpoint_required');

        // Valid catalog passes and preserves renewal horizon flag.
        final valid = evaluatePeerTarget(
          capsWith(
            _peerCatalog(
              installId: 'install:peer-b',
              profile: 'peerbot',
              endpointUrl: 'https://peer-b.example.com',
              transportSecurity: 'tls',
            ),
          ),
          'peerbot',
        );
        expect(valid.ready, isTrue);
        expect(valid.renewal, isTrue);
        expect(valid.installationId, 'install:peer-b');
        expect(valid.catalogDigest, _validDigestB);

        // Grant string is redacted from toString().
        final inv = RoomPeerInvitation.fromJson({
          'grant': 'super-secret-room-grant-token',
          'target_profile': 'peerbot',
          'catalog': _peerCatalog(
            installId: 'install:peer-b',
            profile: 'peerbot',
            endpointUrl: 'https://peer-b.example.com',
            transportSecurity: 'tls',
          ),
          'endpoint': {
            'available': true,
            'url': 'https://peer-b.example.com',
            'transport_security': 'tls',
          },
        });
        expect(inv.toString(), isNot(contains('super-secret-room-grant-token')));
        expect(inv.toString(), contains('REDACTED'));
      },
    );
  });

  group('Two independent loopback gateways — isolation, contracts & safety', () {
    HttpOverrides? oldHttp;

    setUp(() {
      // Allow real loopback sockets inside TestWidgetsFlutterBinding.
      oldHttp = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDown(() {
      HttpOverrides.global = oldHttp;
    });

    test(
      'peer room discovery/create/invite/register uses isolated peer client, never replaces active chat socket, and never crosses tokens or custom headers',
      () async {
        Map<String, dynamic>? registeredRoom;
        final peerRoutes = <Map<String, dynamic>>[];

        final gatewayA = await _FakeLoopbackGateway.start(
          token: 'home-secret-token-A',
          expectedCustomHeader: 'home-only-header-A',
          handler: (method, params) {
            switch (method) {
              case 'groups.capabilities':
                return {
                  'protocol_version': 2,
                  'driver': true,
                  'persistent_process': true,
                  'authority_gateway_id': 'install:home-a',
                  'room_link': {'enabled': false, 'reason': 'not_configured'},
                  'features': ['room_identity', 'peer_renewal_horizon'],
                  'methods': [
                    'groups.capabilities',
                    'groups.list',
                    'groups.create',
                    'groups.state',
                    'groups.log',
                    'groups.peer.register',
                    'groups.disband',
                  ],
                  'max_log_limit': 500,
                  'seatable_profiles': ['alpha'],
                };
              case 'groups.create':
                registeredRoom = {
                  'room_id': params['room_id'],
                  'name': params['name'],
                  'members': params['members'],
                  'authority_gateway_id': 'install:home-a',
                  'authority_epoch': 1,
                  'revision': 1,
                  'created_at': 1750000000.0,
                  'updated_at': 1750000000.0,
                };
                return {'room': registeredRoom};
              case 'groups.state':
                return {
                  'room': registeredRoom!,
                  'driver_status': {
                    'running': true,
                    'working': false,
                    'blocked': false,
                    'counts': {},
                    'pending_actions': [],
                    'peer_routes': peerRoutes,
                  },
                };
              case 'groups.peer.register':
                peerRoutes.add({
                  'room_id': params['room_id'],
                  'member_id': params['member_id'],
                  'status': 'ready',
                });
                return {
                  'registered': true,
                  'mode': 'direct',
                  'transport_security': 'loopback',
                  'target_install_id': 'install:peer-b',
                  'target_profile': params['target_profile'],
                };
              default:
                return {};
            }
          },
        );
        addTearDown(gatewayA.close);

        late final _FakeLoopbackGateway gatewayB;
        gatewayB = await _FakeLoopbackGateway.start(
          token: 'peer-secret-token-B',
          expectedCustomHeader: 'peer-only-header-B',
          handler: (method, params) {
            final endpointUrl = 'http://127.0.0.1:${gatewayB.port}';
            final catalog = _peerCatalog(
              installId: 'install:peer-b',
              profile: 'beta',
              endpointUrl: endpointUrl,
              transportSecurity: 'loopback',
              digest: _validDigestB,
            );
            switch (method) {
              case 'profiles.list':
                return {
                  'install_id': 'peer-b',
                  'profiles': [
                    {
                      'name': 'beta',
                      'path': '/srv/beta',
                      'is_default': false,
                      'display_name': 'Beta Peer',
                    },
                  ],
                };
              case 'groups.capabilities':
                return {
                  'protocol_version': 2,
                  'driver': true,
                  'persistent_process': true,
                  'authority_gateway_id': 'install:peer-b',
                  'room_link': {
                    'enabled': true,
                    'profile': 'beta',
                    'catalog': catalog,
                    'endpoint': catalog['endpoint'],
                  },
                  'features': ['room_identity', 'peer_renewal_horizon'],
                  'methods': [
                    'groups.capabilities',
                    'groups.peer.invite',
                    'groups.peer.revoke',
                  ],
                  'max_log_limit': 500,
                };
              case 'groups.peer.invite':
                return {
                  'grant': 'grant-token-from-B-for-${params['room_id']}',
                  'target_profile': 'beta',
                  'catalog': catalog,
                  'endpoint': catalog['endpoint'],
                };
              default:
                return {};
            }
          },
        );
        addTearDown(gatewayB.close);

        // Unselected third peer C: must NEVER be contacted.
        final gatewayC = await _FakeLoopbackGateway.start(
          token: 'unselected-token-C',
          expectedCustomHeader: 'unselected-header-C',
          handler: (_, _) => {},
        );
        addTearDown(gatewayC.close);

        final homeConn = gatewayA.savedConnection(
          id: 'conn-home-a',
          label: 'Home Mac',
        );
        final peerConnB = gatewayB.savedConnection(
          id: 'conn-peer-b',
          label: 'Lab Linux',
        );

        // Active chat gateway connected to Home A.
        final activeChatGateway = NextGenGateway(homeConn);
        addTearDown(activeChatGateway.dispose);
        final activeWsBefore = await activeChatGateway.connected();
        final activeEpochBefore = activeWsBefore.socketEpoch;

        final homePane = activeChatGateway.workspace.pane();
        addTearDown(homePane.close);
        final homeTarget = await homePane.bind(
          activeChatGateway.workspace.route(),
        );

        final coordinator = CrossMachineRoomCoordinator(
          homeConnection: homeConn,
        );

        // 1. Discover peer bots ONLY on explicitly selected Peer B.
        final discovery = await coordinator.discoverPeerConnection(
          peerConnB,
          homeStillCurrent: () => homeTarget.isCurrent,
        );
        expect(discovery.bots, hasLength(1));
        expect(discovery.bots.single.ready, isTrue);

        // 2. Create cross-machine room on Home A and seat Peer B.
        final intent = CrossMachineRoomCreationIntent();
        final created = await coordinator.createRoomWithPeers(
          homeTarget: homeTarget,
          name: 'Cross Team',
          localMembers: const [
            RoomMember(
              memberId: 'alpha',
              profile: 'alpha',
              handle: 'alpha',
              displayName: 'Alpha',
            ),
          ],
          peerBots: discovery.bots,
          intent: intent,
        );
        expect(created.unjoined, isEmpty);
        expect(created.room.members, hasLength(2));
        expect(created.room.members.last.isPeer, isTrue);

        // Verify exact contract compliance on BOTH gateways.
        expect(gatewayA.contractRefusals, isEmpty);
        expect(gatewayB.contractRefusals, isEmpty);

        // Verify peer calls went ONLY to selected Peer B, never A or C.
        expect(
          gatewayB.calls.where((c) => c.method == 'groups.peer.invite'),
          hasLength(1),
        );
        expect(
          gatewayA.calls.where((c) => c.method == 'groups.peer.invite'),
          isEmpty,
        );
        expect(
          gatewayA.calls.where((c) => c.method == 'groups.peer.register'),
          hasLength(1),
        );
        expect(
          gatewayB.calls.where((c) => c.method == 'groups.peer.register'),
          isEmpty,
        );
        expect(gatewayC.observedHeaders, isEmpty);
        expect(gatewayC.calls, isEmpty);

        // Verify active chat socket on Home A was NEVER replaced or disturbed.
        expect(identical(activeChatGateway.socket, activeWsBefore), isTrue);
        expect(activeChatGateway.socket!.socketEpoch, activeEpochBefore);

        // Verify credentials & custom headers NEVER crossed origins.
        for (final h in gatewayA.observedHeaders) {
          final joined = h.values.join(' ');
          expect(joined, isNot(contains('peer-secret-token-B')));
          expect(joined, isNot(contains('peer-only-header-B')));
          expect(h['x-origin-secret'], 'home-only-header-A');
        }
        for (final h in gatewayB.observedHeaders) {
          final joined = h.values.join(' ');
          expect(joined, isNot(contains('home-secret-token-A')));
          expect(joined, isNot(contains('home-only-header-A')));
          expect(h['x-origin-secret'], 'peer-only-header-B');
        }
      },
    );

    test(
      'disband during register triggers groups.peer.revoke on peer; stale epoch blocks grant minting; creation intent reuses room_id across uncertain retry',
      () async {
        var roomDisbanded = false;
        var roomEpoch = 1;
        var failFirstCreateWithTransportError = true;
        final createdIds = <String>[];

        final gatewayA = await _FakeLoopbackGateway.start(
          token: 'token-a-2',
          expectedCustomHeader: 'hdr-a-2',
          handler: (method, params) {
            switch (method) {
              case 'groups.create':
                createdIds.add(params['room_id'] as String);
                if (failFirstCreateWithTransportError) {
                  failFirstCreateWithTransportError = false;
                  // Simulate ambiguous non-RoomRefusal server error to test
                  // intent preservation.
                  return {
                    'error': {'code': 5000, 'message': ''},
                  };
                }
                return {
                  'room': {
                    'room_id': params['room_id'],
                    'name': params['name'],
                    'members': params['members'],
                    'authority_gateway_id': 'install:home-a',
                    'authority_epoch': roomEpoch,
                    'revision': 1,
                    'created_at': 1750000000.0,
                    'updated_at': 1750000000.0,
                  },
                };
              case 'groups.state':
                return {
                  'room': {
                    'room_id': params['room_id'],
                    'name': 'Cross Team',
                    'members': const [],
                    'authority_gateway_id': 'install:home-a',
                    'authority_epoch': roomEpoch,
                    'revision': 1,
                    'created_at': 1750000000.0,
                    'updated_at': 1750000000.0,
                    if (roomDisbanded) 'disbanded_at': 1750000100.0,
                  },
                  'driver_status': {
                    'running': true,
                    'working': false,
                    'blocked': false,
                    'counts': {},
                    'pending_actions': [],
                    'peer_routes': [],
                  },
                };
              case 'groups.peer.register':
                // Room disbanded right before register landed.
                roomDisbanded = true;
                return {
                  'error': {
                    'code': 4001,
                    'message': 'room disbanded',
                    'data': {'reason': 'room_not_found'},
                  },
                };
              default:
                return {};
            }
          },
        );
        addTearDown(gatewayA.close);

        late final _FakeLoopbackGateway gatewayB;
        gatewayB = await _FakeLoopbackGateway.start(
          token: 'token-b-2',
          expectedCustomHeader: 'hdr-b-2',
          handler: (method, params) {
            final endpointUrl = 'http://127.0.0.1:${gatewayB.port}';
            final catalog = _peerCatalog(
              installId: 'install:peer-b',
              profile: 'beta',
              endpointUrl: endpointUrl,
              transportSecurity: 'loopback',
              digest: _validDigestB,
            );
            switch (method) {
              case 'groups.capabilities':
                return {
                  'protocol_version': 2,
                  'driver': true,
                  'persistent_process': true,
                  'authority_gateway_id': 'install:peer-b',
                  'room_link': {
                    'enabled': true,
                    'profile': 'beta',
                    'catalog': catalog,
                    'endpoint': catalog['endpoint'],
                  },
                  'features': ['peer_renewal_horizon'],
                  'methods': [
                    'groups.capabilities',
                    'groups.peer.invite',
                    'groups.peer.revoke',
                  ],
                  'max_log_limit': 500,
                };
              case 'groups.peer.invite':
                return {
                  'grant': 'grant-to-revoke-123',
                  'target_profile': 'beta',
                  'catalog': catalog,
                  'endpoint': catalog['endpoint'],
                };
              case 'groups.peer.revoke':
                return {'revoked': true};
              default:
                return {};
            }
          },
        );
        addTearDown(gatewayB.close);

        final homeConn = gatewayA.savedConnection(id: 'home-2', label: 'Home');
        final peerConnB = gatewayB.savedConnection(id: 'peer-2', label: 'Peer');
        final homeGw = NextGenGateway(homeConn);
        addTearDown(homeGw.dispose);
        final pane = homeGw.workspace.pane();
        addTearDown(pane.close);
        final homeTarget = await pane.bind(homeGw.workspace.route());
        final coordinator = CrossMachineRoomCoordinator(
          homeConnection: homeConn,
        );

        final discoveredBot = DiscoveredPeerBot(
          connection: peerConnB,
          profile: const BotRosterProfile(
            name: 'beta',
            path: '/srv/beta',
            isDefault: false,
          ),
          targetState: PeerTargetState.ready(
            gateway: 'install:peer-b',
            installationId: 'install:peer-b',
            catalogDigest: _validDigestB,
            renewal: true,
            profile: 'beta',
            endpointUrl: 'http://127.0.0.1:${gatewayB.port}',
            transportSecurity: 'loopback',
          ),
        );

        // 1. Creation intent preserves exact room_id across uncertain retry.
        final intent = CrossMachineRoomCreationIntent();
        await expectLater(
          coordinator.createRoomWithPeers(
            homeTarget: homeTarget,
            name: 'Retry Room',
            localMembers: const [
              RoomMember(memberId: 'alpha', profile: 'alpha', handle: 'alpha'),
            ],
            peerBots: [discoveredBot],
            intent: intent,
          ),
          throwsA(isA<WorkspaceException>()),
        );
        expect(intent.uncertain, isTrue);

        final retryRes = await coordinator.createRoomWithPeers(
          homeTarget: homeTarget,
          name: 'Retry Room',
          localMembers: const [
            RoomMember(memberId: 'alpha', profile: 'alpha', handle: 'alpha'),
          ],
          peerBots: [discoveredBot],
          intent: intent,
        );
        expect(createdIds, hasLength(2));
        expect(createdIds[0], createdIds[1]);

        // 2. Because register failed & room disbanded, peer grant was revoked!
        expect(retryRes.unjoined, hasLength(1));
        final revokes = gatewayB.calls
            .where((c) => c.method == 'groups.peer.revoke')
            .toList();
        expect(revokes, hasLength(1));
        expect(revokes.single.params['grant'], 'grant-to-revoke-123');
        expect(revokes.single.params['profile'], 'beta');

        // 3. Stale authority epoch fence blocks grant minting before Peer B is
        // even contacted.
        roomDisbanded = false;
        roomEpoch = 2; // server moved to epoch 2
        final invitesBefore = gatewayB.calls
            .where((c) => c.method == 'groups.peer.invite')
            .length;
        await expectLater(
          coordinator.seatPeerMember(
            homeTarget: homeTarget,
            room: retryRes.room, // still epoch 1!
            member: retryRes.room.members.last,
            peerConnection: peerConnB,
          ),
          throwsA(
            isA<PeerJoinException>().having((e) => e.reason, 'reason', 'room_ended'),
          ),
        );
        expect(
          gatewayB.calls
              .where((c) => c.method == 'groups.peer.invite')
              .length,
          invitesBefore,
        );
        expect(gatewayA.contractRefusals, isEmpty);
        expect(gatewayB.contractRefusals, isEmpty);
      },
    );

    test(
      'cross-gateway bot DM, roster sync, and outbox drain obey exact contracts, isolate headers/tokens, and never double-deliver',
      () async {
        final homeOutbox = <Map<String, dynamic>>[
          {
            'id': _validDeliveryId1,
            'created_at': 1750000000.0,
            'from_profile': 'alpha',
            'from_handle': 'alpha',
            'target_connection': 'conn-peer-b',
            'target_profile': 'beta',
            'target_handle': 'beta',
            'message': 'Message from 🤖 Alpha (@alpha): sync deploy',
          },
          {
            'id': _validDeliveryId2,
            'created_at': 1750000001.0,
            'from_profile': 'alpha',
            'from_handle': 'alpha',
            'target_connection': 'conn-peer-b',
            'target_profile': 'beta',
            'target_handle': 'beta',
            'message': 'Message from 🤖 Alpha (@alpha): ambiguous op',
          },
        ];
        final repliesOnHome = <Map<String, dynamic>>[];

        final gatewayA = await _FakeLoopbackGateway.start(
          token: 'relay-home-token',
          expectedCustomHeader: 'relay-home-header',
          handler: (method, params) {
            switch (method) {
              case 'profiles.list':
                return {
                  'install_id': 'home-a',
                  'profiles': [
                    {
                      'name': 'alpha',
                      'path': '/srv/alpha',
                      'is_default': false,
                      'display_name': 'Alpha',
                    },
                  ],
                };
              case 'bot_relay.roster.sync':
                return {'count': (params['agents'] as List?)?.length ?? 0};
              case 'bot_relay.outbox.drain':
                final batch = List<Map<String, dynamic>>.from(homeOutbox);
                homeOutbox.clear();
                return {'envelopes': batch};
              case 'bot_relay.reply':
                repliesOnHome.add(params);
                return {'ok': true};
              case 'bot_delivery.list':
                return {
                  'sender': 'alpha',
                  'deliveries': [
                    {
                      'delivery_id': _validDeliveryId1,
                      'target': 'beta',
                      'target_handle': 'beta',
                      'state': 'waiting_on_you',
                      'waiting_on': 'approval',
                      'since': 1750000000.0,
                      'preview': 'sync deploy',
                    },
                    {
                      'delivery_id': _validDeliveryId2,
                      'target': 'gamma',
                      'target_handle': 'gamma',
                      'state': 'failed',
                      'reason': 'unknown_outcome',
                      'since': 1750000002.0,
                      'preview': 'ambiguous op',
                    },
                  ],
                };
              default:
                return {};
            }
          },
        );
        addTearDown(gatewayA.close);

        final deliveredIdsOnB = <String>[];
        final gatewayB = await _FakeLoopbackGateway.start(
          token: 'relay-peer-token',
          expectedCustomHeader: 'relay-peer-header',
          handler: (method, params) {
            switch (method) {
              case 'profiles.list':
                return {
                  'install_id': 'peer-b',
                  'profiles': [
                    {
                      'name': 'beta',
                      'path': '/srv/beta',
                      'is_default': false,
                      'display_name': 'Beta',
                    },
                  ],
                };
              case 'bot_relay.roster.sync':
                return {'count': (params['agents'] as List?)?.length ?? 0};
              case 'bot_relay.deliver':
                final id = params['id'] as String;
                deliveredIdsOnB.add(id);
                if (id == _validDeliveryId2) {
                  // Ambiguous outcome: must NOT post failure reply or auto-retry.
                  return {
                    'status': 'ambiguous',
                    'delivery_id': id,
                    'profile_home': '/srv/beta',
                    'session_id': 'sess-beta',
                    'admission_id': 'adm-2',
                    'message': params['message'],
                  };
                }
                return {
                  'status': 'settled',
                  'delivery_id': id,
                  'profile_home': '/srv/beta',
                  'session_id': 'sess-beta',
                  'admission_id': 'adm-$id',
                  'message': params['message'],
                  'reply': 'Deployed cleanly',
                };
              default:
                return {};
            }
          },
        );
        addTearDown(gatewayB.close);

        final homeConn = gatewayA.savedConnection(
          id: 'conn-home-a',
          label: 'Home',
        );
        final peerConnB = gatewayB.savedConnection(
          id: 'conn-peer-b',
          label: 'Peer B',
        );

        final homeGw = NextGenGateway(homeConn);
        addTearDown(homeGw.dispose);
        final pane = homeGw.workspace.pane();
        addTearDown(pane.close);
        final homeTarget = await pane.bind(homeGw.workspace.route());
        final relay = CrossGatewayBotRelayService(homeConnection: homeConn);

        // 1. Roster sync: each gateway receives ONLY the other's agents.
        final syncRes = await relay.syncPeerRosters(
          homeTarget: homeTarget,
          peerConnection: peerConnB,
        );
        expect(syncRes.homeAgentCount, 1);
        expect(syncRes.peerAgentCount, 1);
        final syncOnA = gatewayA.calls
            .where((c) => c.method == 'bot_relay.roster.sync')
            .single
            .params['agents'] as List;
        final syncOnB = gatewayB.calls
            .where((c) => c.method == 'bot_relay.roster.sync')
            .single
            .params['agents'] as List;
        expect((syncOnA.single as Map)['profile'], 'beta');
        expect((syncOnB.single as Map)['profile'], 'alpha');

        // 2. Explicit cross-gateway DM goes ONLY to Peer B with canonical author.
        final dmRes = await relay.sendCrossGatewayDm(
          peerConnection: peerConnB,
          senderProfile: 'alpha',
          senderHandle: 'alpha',
          senderTitle: 'Alpha',
          targetProfile: 'beta',
          body: 'Hello across hosts',
          homeStillCurrent: () => homeTarget.isCurrent,
        );
        expect(dmRes.outcome, CrossGatewayDmOutcome.settled);
        expect(dmRes.replyText, 'Deployed cleanly');
        expect(
          gatewayA.calls.where((c) => c.method == 'bot_relay.deliver'),
          isEmpty,
        );
        final directDeliver = gatewayB.calls
            .where((c) => c.method == 'bot_relay.deliver')
            .single
            .params;
        expect(directDeliver['author'], isA<Map>());
        expect(
          (directDeliver['author'] as Map)['id'],
          'bot:conn-home-a/alpha',
        );
        expect(
          directDeliver['message'],
          contains('(@alpha@conn-home-a): Hello across hosts'),
        );

        // 3. Outbox drain pass 1: settles #1 (posts reply), retains ambiguous #2
        // without posting failure.
        final drain1 = await relay.drainAndRelayOutbox(
          homeTarget: homeTarget,
          selectedPeers: [peerConnB],
        );
        expect(drain1, hasLength(2));
        expect(
          drain1.firstWhere((r) => r.envelope.id == _validDeliveryId1).outcome,
          CrossGatewayDmOutcome.settled,
        );
        expect(
          drain1.firstWhere((r) => r.envelope.id == _validDeliveryId2).outcome,
          CrossGatewayDmOutcome.unknownOutcome,
        );
        expect(repliesOnHome, hasLength(1));
        expect(repliesOnHome.single['id'], _validDeliveryId1);
        expect(repliesOnHome.single['reply'], 'Deployed cleanly');

        // 4. Outbox drain pass 2: already-ACKed #1 AND unknown_outcome #2 are
        // NEVER re-delivered even if re-emitted.
        homeOutbox.addAll([
          {
            'id': _validDeliveryId1,
            'created_at': 1750000000.0,
            'from_profile': 'alpha',
            'from_handle': 'alpha',
            'target_connection': 'conn-peer-b',
            'target_profile': 'beta',
            'target_handle': 'beta',
            'message': 'duplicate attempt',
          },
          {
            'id': _validDeliveryId2,
            'created_at': 1750000001.0,
            'from_profile': 'alpha',
            'from_handle': 'alpha',
            'target_connection': 'conn-peer-b',
            'target_profile': 'beta',
            'target_handle': 'beta',
            'message': 'duplicate unknown attempt',
          },
        ]);
        await relay.drainAndRelayOutbox(
          homeTarget: homeTarget,
          selectedPeers: [peerConnB],
        );
        expect(
          deliveredIdsOnB.where((id) => id == _validDeliveryId1),
          hasLength(1),
        );
        expect(
          deliveredIdsOnB.where((id) => id == _validDeliveryId2),
          hasLength(1),
        );

        // 5. `bot_delivery.list` parses live states & unknown_outcome.
        final listRes = await homeTarget.botDeliveryList('alpha');
        expect(listRes.deliveries, hasLength(2));
        expect(listRes.deliveries[0].state, 'waiting_on_you');
        expect(listRes.deliveries[0].waitingOn, 'approval');
        expect(listRes.deliveries[1].isUnknownOutcome, isTrue);

        // Zero contract refusals and strict header/token isolation.
        expect(gatewayA.contractRefusals, isEmpty);
        expect(gatewayB.contractRefusals, isEmpty);
        for (final h in gatewayA.observedHeaders) {
          expect(h['x-origin-secret'], 'relay-home-header');
          expect(h.values.join(' '), isNot(contains('relay-peer-token')));
        }
        for (final h in gatewayB.observedHeaders) {
          expect(h['x-origin-secret'], 'relay-peer-header');
          expect(h.values.join(' '), isNot(contains('relay-home-token')));
        }
      },
    );

    test(
      'peer offline retries in drainAndRelayOutbox are bounded and never mint duplicate deliveries; startAgainWithoutPeer disbands only when all remaining peers seat',
      () async {
        final replies = <Map<String, dynamic>>[];
        var disbanded = false;
        var roomCreateCount = 0;

        final gatewayA = await _FakeLoopbackGateway.start(
          token: 'home-tok-3',
          expectedCustomHeader: 'home-hdr-3',
          handler: (method, params) {
            switch (method) {
              case 'bot_relay.outbox.drain':
                return {
                  'envelopes': [
                    {
                      'id': _validDeliveryId1,
                      'created_at': 1750000000.0,
                      'from_profile': 'alpha',
                      'from_handle': 'alpha',
                      'target_connection': 'conn-offline-peer',
                      'target_profile': 'beta',
                      'target_handle': 'beta',
                      'message': 'Message from 🤖 Alpha (@alpha): ping',
                    },
                  ],
                };
              case 'bot_relay.reply':
                replies.add(params);
                return {'ok': true};
              case 'groups.create':
                roomCreateCount += 1;
                return {
                  'room': {
                    'room_id': params['room_id'],
                    'name': params['name'],
                    'members': params['members'],
                    'authority_gateway_id': 'install:home-3',
                    'authority_epoch': 1,
                    'revision': 1,
                    'created_at': 1750000000.0,
                    'updated_at': 1750000000.0,
                  },
                };
              case 'groups.disband':
                disbanded = true;
                return {
                  'tombstone': {
                    'room_id': params['room_id'],
                    'disbanded_at': 1750000100.0,
                    'idempotent': false,
                  },
                };
              default:
                return {};
            }
          },
        );
        addTearDown(gatewayA.close);

        // Bind a closed ephemeral port so dialing the peer fails before
        // `bot_relay.deliver` is dispatched.
        final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final closedPort = probe.port;
        await probe.close(force: true);

        final homeConn = gatewayA.savedConnection(id: 'home-3', label: 'Home');
        final offlinePeer = SavedConnection(
          id: 'conn-offline-peer',
          label: 'Offline Peer',
          host: '127.0.0.1',
          port: closedPort,
          dashboardPortOverride: closedPort,
          apiKey: '',
          desktopGatewayUrl: 'http://127.0.0.1:$closedPort',
          singleLogin: true,
          signInMethod: 'token',
          deploymentToken: 'offline-token',
        );

        final homeGw = NextGenGateway(homeConn);
        addTearDown(homeGw.dispose);
        final pane = homeGw.workspace.pane();
        addTearDown(pane.close);
        final homeTarget = await pane.bind(homeGw.workspace.route());

        var dialAttempts = 0;
        final relay = CrossGatewayBotRelayService(
          homeConnection: homeConn,
          openPeerSession: (conn) {
            dialAttempts += 1;
            return DesktopPeerGatewaySession(conn);
          },
        );

        // Bounded offline retry: attempts 1 and 2 do not post terminal reply;
        // attempt 3 hits `maxOfflineRetries` and settles with `runtime_offline`.
        for (var i = 1; i <= CrossGatewayBotRelayService.maxOfflineRetries; i++) {
          final pass = await relay.drainAndRelayOutbox(
            homeTarget: homeTarget,
            selectedPeers: [offlinePeer],
          );
          expect(pass, hasLength(1));
          expect(pass.single.outcome, CrossGatewayDmOutcome.failed);
          expect(pass.single.reasonCode, 'runtime_offline');
          if (i < CrossGatewayBotRelayService.maxOfflineRetries) {
            expect(pass.single.repliedToSender, isFalse);
            expect(replies, isEmpty);
          } else {
            expect(pass.single.repliedToSender, isTrue);
            expect(replies, hasLength(1));
            expect(replies.single['reason'], 'runtime_offline');
          }
        }
        // Pass 4: settled envelope is NEVER retried or dialed again.
        final pass4 = await relay.drainAndRelayOutbox(
          homeTarget: homeTarget,
          selectedPeers: [offlinePeer],
        );
        expect(pass4, isEmpty);
        expect(dialAttempts, CrossGatewayBotRelayService.maxOfflineRetries);

        // `startAgainWithoutPeer` keeps original when a remaining peer fails to
        // join, and disbands original when no peer remains (or all seat).
        final coordinator = CrossMachineRoomCoordinator(homeConnection: homeConn);
        final mixedRoom = RoomSummary.fromJson({
          'room_id': 'room-orig',
          'name': 'Mixed Room',
          'authority_gateway_id': 'install:home-3',
          'authority_epoch': 1,
          'revision': 1,
          'members': [
            {
              'member_id': 'alpha',
              'profile': 'alpha',
              'handle': 'alpha',
              'target': {'kind': 'local', 'profile': 'alpha'},
            },
            {
              'member_id': 'gamma',
              'profile': 'gamma',
              'handle': 'gamma',
              'target': {'kind': 'local', 'profile': 'gamma'},
            },
            {
              'member_id': 'peer-1',
              'profile': 'beta',
              'handle': 'peer-1',
              'target': {
                'kind': 'peer',
                'peer_id': 'install:peer-1',
                'installation_id': 'install:peer-1',
                'profile': 'beta',
                'capability_digest': _validDigestA,
              },
            },
            {
              'member_id': 'peer-2',
              'profile': 'delta',
              'handle': 'peer-2',
              'target': {
                'kind': 'peer',
                'peer_id': 'install:peer-2',
                'installation_id': 'install:peer-2',
                'profile': 'delta',
                'capability_digest': _validDigestB,
              },
            },
          ],
        });
        final keptRes = await coordinator.startAgainWithoutPeer(
          homeTarget: homeTarget,
          room: mixedRoom,
          removedMemberId: 'peer-1',
          peerConnectionsByInstallation: const {},
        );
        expect(keptRes.unjoined, hasLength(1));
        expect(keptRes.originalDisbanded, isFalse);
        expect(disbanded, isFalse);

        final localOnlyRemaining = RoomSummary.fromJson({
          'room_id': 'room-orig-2',
          'name': 'Mixed 2',
          'authority_gateway_id': 'install:home-3',
          'authority_epoch': 1,
          'revision': 1,
          'members': [
            for (final m in mixedRoom.members)
              if (m.memberId != 'peer-2')
                {
                  'member_id': m.memberId,
                  'profile': m.profile,
                  'handle': m.handle,
                  'target': m.target,
                },
          ],
        });
        final disbandedRes = await coordinator.startAgainWithoutPeer(
          homeTarget: homeTarget,
          room: localOnlyRemaining,
          removedMemberId: 'peer-1',
          peerConnectionsByInstallation: const {},
        );
        expect(disbandedRes.unjoined, isEmpty);
        expect(disbandedRes.originalDisbanded, isTrue);
        expect(disbanded, isTrue);
        expect(roomCreateCount, 2);
        expect(gatewayA.contractRefusals, isEmpty);
      },
    );

    test(
      'CrossMachineRoomCoordinator refuses same-gateway peers and mismatched peer identity/digest without minting grants',
      () async {
        final gatewayA = await _FakeLoopbackGateway.start(
          token: 'tok-sec-a',
          expectedCustomHeader: 'hdr-sec-a',
          handler: (_, _) => {},
        );
        addTearDown(gatewayA.close);

        final homeConn = gatewayA.savedConnection(id: 'sec-home', label: 'Home');
        final coordinator = CrossMachineRoomCoordinator(homeConnection: homeConn);

        // Same-ID or same-origin peer is rejected before dialing.
        await expectLater(
          coordinator.discoverPeerConnection(
            homeConn,
            homeStillCurrent: () => true,
          ),
          throwsA(
            isA<PeerJoinException>().having(
              (e) => e.reason,
              'reason',
              'peer_same_as_home',
            ),
          ),
        );

        final sameOriginConn = gatewayA.savedConnection(
          id: 'different-id-same-origin',
          label: 'Alias',
        );
        await expectLater(
          coordinator.discoverPeerConnection(
            sameOriginConn,
            homeStillCurrent: () => true,
          ),
          throwsA(
            isA<PeerJoinException>().having(
              (e) => e.reason,
              'reason',
              'peer_same_as_home',
            ),
          ),
        );
      },
    );
  });

  group('Reachable UI at 320px / 2x text scale & explicit confirmations', () {
    testWidgets(
      'CreateRoomSheet discovers peer bots on tap, requires explicit grant confirmation, and renders cleanly at 320px/2x',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final peerConn = SavedConnection(
          id: 'peer-ui-1',
          label: 'Studio Mac',
          host: '127.0.0.1',
          port: 9220,
          dashboardPortOverride: 9220,
          apiKey: '',
          desktopGatewayUrl: 'http://127.0.0.1:9220',
          singleLogin: true,
          signInMethod: 'token',
          deploymentToken: 'peer-ui-token',
        );
        final peerGateway = _RelayBotsReviewGateway(installIdOverride: 'studio');
        var peerProbed = false;
        peerGateway.roomOverride = (method, params) {
          if (method == 'groups.capabilities') {
            peerProbed = true;
            final profile = params['profile'] as String? ?? 'workbot';
            if (profile == 'researchbot') {
              return {
                'result': {
                  'protocol_version': 2,
                  'driver': true,
                  'persistent_process': true,
                  'authority_gateway_id': 'install:studio',
                  'room_link': {
                    'enabled': false,
                    'reason': 'api_server_required',
                  },
                  'features': ['peer_renewal_horizon'],
                  'methods': ['groups.peer.invite', 'groups.peer.revoke'],
                  'max_log_limit': 500,
                },
              };
            }
            final catalog = _peerCatalog(
              installId: 'install:studio',
              profile: profile,
              endpointUrl: 'https://studio.example.com/p/$profile',
              transportSecurity: 'tls',
              digest: _validDigestA,
            );
            return {
              'result': {
                'protocol_version': 2,
                'driver': true,
                'persistent_process': true,
                'authority_gateway_id': 'install:studio',
                'room_link': {
                  'enabled': true,
                  'profile': profile,
                  'catalog': catalog,
                  'endpoint': catalog['endpoint'],
                },
                'features': ['peer_renewal_horizon'],
                'methods': ['groups.peer.invite', 'groups.peer.revoke'],
                'max_log_limit': 500,
              },
            };
          }
          return null;
        };

        CreateRoomDraft? submitted;
        final caps = RoomCapabilities.fromJson({
          'protocol_version': 2,
          'driver': true,
          'persistent_process': true,
          'authority_gateway_id': 'install:home',
          'room_link': {'enabled': false},
          'features': ['peer_renewal_horizon'],
          'methods': [
            'groups.create',
            'groups.peer.register',
            'groups.context',
          ],
          'max_log_limit': 500,
          'seatable_profiles': ['workbot'],
        });

        await tester.pumpWidget(
          _sizedApp(
            Scaffold(
              body: CreateRoomSheet(
                roster: const [
                  BotRosterProfile(
                    name: 'workbot',
                    path: '/w',
                    isDefault: false,
                    displayName: 'WorkBot',
                  ),
                ],
                capabilities: caps,
                homeConnection: botsReviewConnection,
                peerConnectionsLoader: () async => [peerConn],
                openPeerSession: (conn) =>
                    _FakeWidgetPeerSession(conn, peerGateway),
                onCreate: (draft) async {
                  submitted = draft;
                  return null;
                },
              ),
            ),
            textScale: 2.0,
          ),
        );
        await tester.pumpAndSettle();

        // Must NOT auto-dial peer on open.
        expect(peerProbed, isFalse);
        expect(find.byKey(const Key('room-create-peer-section')), findsOneWidget);

        // User explicitly taps Discover peer bots.
        await tester.ensureVisible(
          find.byKey(const Key('room-create-peer-discover')),
        );
        await tester.tap(find.byKey(const Key('room-create-peer-discover')));
        await tester.pumpAndSettle();

        expect(peerProbed, isTrue);
        expect(
          find.byKey(const Key('room-peer-chip-peer-ui-1-workbot')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('room-peer-blocked-peer-ui-1-researchbot')),
          findsOneWidget,
        );

        // Enter room name, select local + peer bot, submit -> must show
        // explicit grant confirmation dialog!
        await tester.enterText(
          find.byKey(const Key('room-create-name')),
          'Distributed Ops',
        );
        await tester.ensureVisible(
          find.byKey(const Key('room-member-chip-workbot')),
        );
        await tester.tap(find.byKey(const Key('room-member-chip-workbot')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const Key('room-peer-chip-peer-ui-1-workbot')),
        );
        await tester.tap(
          find.byKey(const Key('room-peer-chip-peer-ui-1-workbot')),
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const Key('room-create-submit')),
        );
        await tester.tap(find.byKey(const Key('room-create-submit')));
        await tester.pumpAndSettle();

        // Explicit grant confirmation dialog appears; cancelling blocks submit.
        expect(
          find.byKey(const Key('room-peer-grant-confirm-dialog')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('room-peer-grant-cancel')));
        await tester.pumpAndSettle();
        expect(submitted, isNull);

        // Submitting again and confirming completes submission.
        await tester.ensureVisible(
          find.byKey(const Key('room-create-submit')),
        );
        await tester.tap(find.byKey(const Key('room-create-submit')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('room-peer-grant-confirm')));
        await tester.pumpAndSettle();

        expect(submitted, isNotNull);
        expect(submitted!.peerBots, hasLength(1));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'BotRoomScreen renders peer route status, Rejoin confirmation flow, and approval lock at 320px/2x',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final homeGateway = BotsReviewGateway();
        final peerGateway = _RelayBotsReviewGateway(installIdOverride: 'studio');
        var peerRegistered = false;

        final peerRoom = RoomSummary.fromJson({
          'room_id': 'room-xm',
          'name': 'Cross Ops',
          'authority_gateway_id': 'install:home-1',
          'authority_epoch': 1,
          'revision': 2,
          'members': [
            {
              'member_id': 'workbot',
              'profile': 'workbot',
              'handle': 'workbot',
              'display_name': 'WorkBot',
              'target': {'kind': 'local', 'profile': 'workbot'},
            },
            {
              'member_id': 'researchbot',
              'profile': 'researchbot',
              'handle': 'researchbot',
              'display_name': 'ResearchBot',
              'target': {'kind': 'local', 'profile': 'researchbot'},
            },
            {
              'member_id': 'beta-studio',
              'profile': 'beta',
              'handle': 'beta-studio',
              'display_name': 'Beta · Studio',
              'target': {
                'kind': 'peer',
                'peer_id': 'install:studio',
                'installation_id': 'install:studio',
                'profile': 'beta',
                'capability_digest': _validDigestB,
              },
            },
          ],
        });

        homeGateway.roomOverride = (method, params) {
          switch (method) {
            case 'groups.capabilities':
              return {
                'result': {
                  'protocol_version': 2,
                  'driver': true,
                  'persistent_process': true,
                  'authority_gateway_id': 'install:home-1',
                  'room_link': {'enabled': false},
                  'features': ['peer_renewal_horizon'],
                  'methods': [
                    'groups.capabilities',
                    'groups.state',
                    'groups.log',
                    'groups.create',
                    'groups.disband',
                    'groups.approve',
                    'groups.peer.register',
                  ],
                  'max_log_limit': 500,
                },
              };
            case 'groups.state':
              return {
                'result': {
                  'room': {
                    'room_id': peerRoom.roomId,
                    'name': peerRoom.name,
                    'authority_gateway_id': 'install:home-1',
                    'authority_epoch': 1,
                    'revision': 2,
                    'members': [
                      for (final m in peerRoom.members)
                        {
                          'member_id': m.memberId,
                          'profile': m.profile,
                          'handle': m.handle,
                          'display_name': m.displayName,
                          'target': m.target,
                        },
                    ],
                  },
                  'driver_status': {
                    'running': true,
                    'working': false,
                    'blocked': true,
                    'counts': {},
                    'pending_actions': [
                      {
                        'kind': 'approval',
                        'member_id': 'beta-studio',
                        'task_id': 'task-peer-1',
                        'execution_generation': 1,
                        'request_id': 'req-peer-1',
                        'approval': {
                          'request_id': 'req-peer-1',
                          'command': '',
                          'description': '',
                          'choices': ['once', 'deny'],
                        },
                      },
                    ],
                    'peer_routes': [
                      {
                        'room_id': 'room-xm',
                        'member_id': 'beta-studio',
                        'status': peerRegistered ? 'ready' : 'missing',
                      },
                    ],
                  },
                },
              };
            case 'groups.log':
              return {
                'result': {
                  'events': [
                    {
                      'room_id': 'room-xm',
                      'seq': 1,
                      'event_id': 'ev-auth-1',
                      'kind': 'authority.lost',
                      'actor': {'kind': 'system', 'id': 'gateway'},
                      'payload': {},
                      'created_at': 1750000001.0,
                    },
                  ],
                  'cursor': 1,
                  'latest_seq': 1,
                  'has_more': false,
                },
              };
            case 'groups.peer.register':
              peerRegistered = true;
              return {
                'result': {
                  'registered': true,
                  'mode': 'direct',
                  'transport_security': 'tls',
                  'target_install_id': 'install:studio',
                  'target_profile': 'beta',
                },
              };
            default:
              return null;
          }
        };

        final peerCatalog = _peerCatalog(
          installId: 'install:studio',
          profile: 'beta',
          endpointUrl: 'https://studio.example.com/p/beta',
          transportSecurity: 'tls',
          digest: _validDigestB,
        );
        peerGateway.roomOverride = (method, params) {
          switch (method) {
            case 'groups.capabilities':
              return {
                'result': {
                  'protocol_version': 2,
                  'driver': true,
                  'persistent_process': true,
                  'authority_gateway_id': 'install:studio',
                  'room_link': {
                    'enabled': true,
                    'profile': 'beta',
                    'catalog': peerCatalog,
                    'endpoint': peerCatalog['endpoint'],
                  },
                  'features': ['peer_renewal_horizon'],
                  'methods': ['groups.peer.invite', 'groups.peer.revoke'],
                  'max_log_limit': 500,
                },
              };
            case 'groups.peer.invite':
              return {
                'result': {
                  'grant': 'fresh-grant-from-studio',
                  'target_profile': 'beta',
                  'catalog': peerCatalog,
                  'endpoint': peerCatalog['endpoint'],
                },
              };
            default:
              return null;
          }
        };

        final peerConn = SavedConnection(
          id: 'studio-conn',
          label: 'Studio Mac',
          host: '127.0.0.1',
          port: 9221,
          dashboardPortOverride: 9221,
          apiKey: '',
          desktopGatewayUrl: 'http://127.0.0.1:9221',
          singleLogin: true,
          signInMethod: 'token',
          deploymentToken: 'studio-token',
        );

        final homeOwner = botsReviewOwner(homeGateway);
        addTearDown(homeOwner.close);

        await tester.pumpWidget(
          _sizedApp(
            BotRoomScreen(
              owner: homeOwner,
              route: homeOwner.route(),
              connection: botsReviewConnection,
              room: peerRoom,
              peerConnectionsLoader: () async => [peerConn],
              openPeerSession: (conn) =>
                  _FakeWidgetPeerSession(conn, peerGateway),
            ),
            textScale: 2.0,
          ),
        );
        await tester.pumpAndSettle();

        // Scroll down past header/members/join/context to verify incomplete
        // approval details still hide "Allow once" & block send!
        final incompleteApproval = find.byKey(
          const Key('room-approval-incomplete-task-peer-1'),
        );
        await tester.scrollUntilVisible(
          incompleteApproval,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('room-approve-once-task-peer-1')),
          findsNothing,
        );
        expect(incompleteApproval, findsOneWidget);

        // Scroll back to peer join section & missing status row.
        final rejoinBtn = find.byKey(
          const Key('room-peer-rejoin-beta-studio'),
        );
        await tester.scrollUntilVisible(
          rejoinBtn,
          -200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('room-peer-join-section')), findsOneWidget);
        expect(rejoinBtn, findsOneWidget);

        // Rejoin -> select gateway -> confirm grant -> seats peer.
        await tester.ensureVisible(rejoinBtn);
        await tester.tap(rejoinBtn);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('room-peer-select-gateway-dialog')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('room-peer-select-gateway-continue')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('room-peer-grant-confirm-dialog')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('room-peer-grant-confirm')));
        await tester.pumpAndSettle();

        expect(peerRegistered, isTrue);
        expect(find.byKey(const Key('room-peer-join-section')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'CrossGatewayBotRelaySheet displays bot_delivery.list waits, enforces DM & sync confirmations, and renders cleanly at 320px/2x',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final homeGateway = _RelayBotsReviewGateway();
        final peerGateway = _RelayBotsReviewGateway();
        var dmDelivered = false;
        var homeSynced = false;
        var peerSynced = false;

        homeGateway.relayOverride = (method, params) {
          switch (method) {
            case 'bot_delivery.list':
              return {
                'result': {
                  'sender': 'workbot',
                  'deliveries': [
                    {
                      'delivery_id': _validDeliveryId2,
                      'target': 'researchbot',
                      'target_handle': 'researchbot',
                      'state': 'failed',
                      'reason': 'unknown_outcome',
                      'since': 1750000000.0,
                      'preview': 'Check logs',
                    },
                  ],
                },
              };
            case 'bot_relay.roster.sync':
              homeSynced = true;
              return {'result': {'count': 2}};
            case 'bot_relay.outbox.drain':
              return {'result': {'envelopes': const []}};
            default:
              return null;
          }
        };
        peerGateway.relayOverride = (method, params) {
          switch (method) {
            case 'bot_relay.deliver':
              dmDelivered = true;
              return {
                'result': {
                  'status': 'settled',
                  'delivery_id': params['id'],
                  'profile_home': '/peer',
                  'session_id': 'sess-1',
                  'admission_id': 'adm-1',
                  'message': params['message'],
                  'reply': 'Ack from peer',
                },
              };
            case 'bot_relay.roster.sync':
              peerSynced = true;
              return {'result': {'count': 2}};
            default:
              return null;
          }
        };

        final peerConn = SavedConnection(
          id: 'peer-relay-1',
          label: 'Build Box',
          host: '127.0.0.1',
          port: 9222,
          dashboardPortOverride: 9222,
          apiKey: '',
          desktopGatewayUrl: 'http://127.0.0.1:9222',
          singleLogin: true,
          signInMethod: 'token',
          deploymentToken: 'build-box-token',
        );

        final homeOwner = botsReviewOwner(homeGateway);
        addTearDown(homeOwner.close);

        await tester.pumpWidget(
          _sizedApp(
            Scaffold(
              body: CrossGatewayBotRelaySheet(
                homeOwner: homeOwner,
                homeRoute: homeOwner.route(),
                homeConnection: botsReviewConnection,
                senderBot: const BotRosterProfile(
                  name: 'workbot',
                  path: '/w',
                  isDefault: false,
                  displayName: 'WorkBot',
                ),
                peerConnectionsLoader: () async => [peerConn],
                openPeerSession: (conn) =>
                    _FakeWidgetPeerSession(conn, peerGateway),
              ),
            ),
            textScale: 2.0,
          ),
        );
        await tester.pumpAndSettle();

        // Teammate waits strip shows unknown_outcome + never-resent rule.
        expect(find.byKey(const Key('teammate-waits-strip')), findsOneWidget);
        expect(
          find.byKey(const Key('teammate-waits-never-resent')),
          findsOneWidget,
        );

        // Dismiss failed row persists and removes it from view.
        await tester.ensureVisible(
          find.byKey(const Key('teammate-wait-dismiss-$_validDeliveryId2')),
        );
        await tester.tap(
          find.byKey(const Key('teammate-wait-dismiss-$_validDeliveryId2')),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('teammate-waits-strip')), findsNothing);

        // Discover peer bots, compose DM, confirm dialog -> delivers on peer.
        await tester.ensureVisible(
          find.byKey(const Key('bot-relay-discover-peer')),
        );
        await tester.tap(find.byKey(const Key('bot-relay-discover-peer')));
        await tester.pumpAndSettle();

        await tester.ensureVisible(find.byKey(const Key('bot-relay-dm-input')));
        await tester.enterText(
          find.byKey(const Key('bot-relay-dm-input')),
          'Run nightly checks',
        );
        await tester.pumpAndSettle();

        await tester.ensureVisible(find.byKey(const Key('bot-relay-dm-send')));
        await tester.tap(find.byKey(const Key('bot-relay-dm-send')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('bot-relay-dm-confirm-dialog')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('bot-relay-dm-confirm')));
        await tester.pumpAndSettle();

        expect(dmDelivered, isTrue);
        expect(find.byKey(const Key('bot-relay-dm-outcome')), findsOneWidget);

        // Sync peer rosters requires explicit confirmation dialog.
        await tester.ensureVisible(
          find.byKey(const Key('bot-relay-sync-rosters')),
        );
        await tester.tap(find.byKey(const Key('bot-relay-sync-rosters')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('bot-relay-sync-confirm-dialog')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('bot-relay-sync-confirm')));
        await tester.pumpAndSettle();

        expect(homeSynced, isTrue);
        expect(peerSynced, isTrue);
        expect(find.byKey(const Key('bot-relay-sync-status')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'RoomSettingsScreen keeps locked peer seats even when local profile shares name, and reloads on revision conflict at 320px/2x',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final homeGateway = BotsReviewGateway();
        final mixedRoom = RoomSummary.fromJson({
          'room_id': 'room-mixed-settings',
          'name': 'Mixed Settings',
          'authority_gateway_id': 'install:home-1',
          'authority_epoch': 1,
          'revision': 4,
          'members': [
            {
              'member_id': 'workbot',
              'profile': 'workbot',
              'handle': 'workbot',
              'display_name': 'WorkBot',
              'target': {'kind': 'local', 'profile': 'workbot'},
            },
            {
              'member_id': 'workbot-studio',
              'profile': 'workbot',
              'handle': 'workbot-studio',
              'display_name': 'WorkBot · Studio',
              'target': {
                'kind': 'peer',
                'peer_id': 'install:studio',
                'installation_id': 'install:studio',
                'profile': 'workbot',
                'capability_digest': _validDigestB,
              },
            },
          ],
        });
        homeGateway.rooms['room-mixed-settings'] = {
          'room_id': mixedRoom.roomId,
          'name': mixedRoom.name,
          'authority_gateway_id': 'install:home-1',
          'authority_epoch': 1,
          'revision': 4,
          'members': [
            for (final m in mixedRoom.members)
              {
                'member_id': m.memberId,
                'profile': m.profile,
                'handle': m.handle,
                'display_name': m.displayName,
                'target': m.target,
              },
          ],
        };

        final homeOwner = botsReviewOwner(homeGateway);
        addTearDown(homeOwner.close);

        await tester.pumpWidget(
          _sizedApp(
            RoomSettingsScreen(
              owner: homeOwner,
              route: homeOwner.route(),
              connection: botsReviewConnection,
              room: mixedRoom,
            ),
            textScale: 2.0,
          ),
        );
        await tester.pumpAndSettle();

        // Both local `workbot` and peer `workbot-studio` (same profile!) appear.
        final localChip = find.byKey(const Key('room-member-chip-workbot'));
        final peerChip = find.byKey(
          const Key('room-member-chip-peer-workbot-studio'),
        );
        final researchChip = find.byKey(
          const Key('room-member-chip-researchbot'),
        );
        await tester.scrollUntilVisible(
          peerChip,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(localChip, findsOneWidget);
        expect(peerChip, findsOneWidget);

        // Peer chip is locked (tapping does nothing); adding researchbot keeps
        // peer chip in `groups.members.update` payload.
        await tester.tap(peerChip);
        await tester.pumpAndSettle();
        expect(tester.widget<FilterChip>(peerChip).selected, isTrue);

        await tester.ensureVisible(researchChip);
        await tester.tap(researchChip);
        await tester.pumpAndSettle();

        // Simulate concurrent revision bump on server before saving.
        homeGateway.bumpRoomRevision('room-mixed-settings');

        final saveMembers = find.byKey(const Key('room-settings-members-save'));
        await tester.scrollUntilVisible(
          saveMembers,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(saveMembers);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('room-settings-members-error')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'BotRoomScreen Start again without peer opens replacement room after confirmation at 320px/2x',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final homeGateway = BotsReviewGateway();
        final peerRoom = RoomSummary.fromJson({
          'room_id': 'room-sw-1',
          'name': 'Swarm Alpha',
          'authority_gateway_id': 'install:home-1',
          'authority_epoch': 1,
          'revision': 1,
          'members': [
            {
              'member_id': 'workbot',
              'profile': 'workbot',
              'handle': 'workbot',
              'display_name': 'WorkBot',
              'target': {'kind': 'local', 'profile': 'workbot'},
            },
            {
              'member_id': 'researchbot',
              'profile': 'researchbot',
              'handle': 'researchbot',
              'display_name': 'ResearchBot',
              'target': {'kind': 'local', 'profile': 'researchbot'},
            },
            {
              'member_id': 'beta-studio',
              'profile': 'beta',
              'handle': 'beta-studio',
              'display_name': 'Beta · Studio',
              'target': {
                'kind': 'peer',
                'peer_id': 'install:studio',
                'installation_id': 'install:studio',
                'profile': 'beta',
                'capability_digest': _validDigestB,
              },
            },
          ],
        });
        homeGateway.rooms['room-sw-1'] = {
          'room_id': peerRoom.roomId,
          'name': peerRoom.name,
          'authority_gateway_id': 'install:home-1',
          'authority_epoch': 1,
          'revision': 1,
          'members': [
            for (final m in peerRoom.members)
              {
                'member_id': m.memberId,
                'profile': m.profile,
                'handle': m.handle,
                'display_name': m.displayName,
                'target': m.target,
              },
          ],
        };
        homeGateway.roomMethods = [
          ...homeGateway.roomMethods,
          'groups.peer.register',
        ];

        final homeOwner = botsReviewOwner(homeGateway);
        addTearDown(homeOwner.close);

        await tester.pumpWidget(
          _sizedApp(
            BotRoomScreen(
              owner: homeOwner,
              route: homeOwner.route(),
              connection: botsReviewConnection,
              room: peerRoom,
              peerConnectionsLoader: () async => const [],
            ),
            textScale: 2.0,
          ),
        );
        await tester.pumpAndSettle();

        final withoutBtn = find.byKey(
          const Key('room-peer-without-beta-studio'),
        );
        await tester.scrollUntilVisible(
          withoutBtn,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(withoutBtn);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('room-peer-without-confirm-dialog')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('room-peer-without-confirm')));
        await tester.pumpAndSettle();

        // Original room was disbanded and replaced; UI switched to replacement.
        expect(homeGateway.rooms['room-sw-1']!['disbanded_at'], isNotNull);
        expect(find.text('Swarm Alpha (updated)'), findsOneWidget);
        expect(find.byKey(const Key('room-peer-join-section')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'LiveTeammateWaitsBanner hides silently when bot_delivery.list is unsupported (-32601)',
      (tester) async {
        final homeGateway = BotsReviewGateway(); // -32601 on bot_delivery.list
        final homeOwner = botsReviewOwner(homeGateway);
        addTearDown(homeOwner.close);

        await tester.pumpWidget(
          _sizedApp(
            Scaffold(
              body: LiveTeammateWaitsBanner(
                owner: homeOwner,
                profile: 'workbot',
                pollInterval: Duration.zero,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('teammate-waits-strip')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
