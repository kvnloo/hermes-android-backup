// Cross-machine group rooms (RoomLink `groups.peer.*`) and cross-gateway Bot
// DM relay (`bot_relay.*` / `bot_delivery.list`) built on Ares's existing
// saved-connection and scoped-client abstractions.
//
// Each peer gateway call opens an isolated short-lived `DesktopGatewayClient`
// with ONLY that peer's own credentials and custom headers — never replacing
// or switching the active chat gateway, and never copying tokens across hosts.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'connection_manager.dart';
import 'connection_mutation_barrier.dart';
import 'desktop_gateway_client.dart';
import 'hermes_sign_in.dart';
import 'remote_workspace.dart';
import 'server_profile_switcher.dart';

/// Maximum dispatch lifetime and renewal horizon matching Hermes Desktop
/// (`apps/desktop/src/plugins/hermes-bots/canonical-group-peers.ts:26-27`).
const int roomPeerGrantTtlSeconds = 86400;
const int roomPeerRenewalHorizonSeconds = 30 * 86400;

final _sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');
final _slugNonIdent = RegExp(r'[^a-z0-9_-]+');
final _slugEdgeDash = RegExp(r'^-+|-+$');

/// Thrown when a RoomLink target URL fails strict transport/origin validation.
final class RoomLinkUrlException implements Exception {
  const RoomLinkUrlException(this.reason);
  final String reason;

  @override
  String toString() => 'RoomLinkUrlException($reason)';
}

/// Validates a RoomLink endpoint URL and classifies its transport security
/// (`tls` or `loopback`), matching `gateway/hosted_room_peer.py:371-395`.
///
/// Plaintext HTTP is permitted ONLY toward loopback (`localhost`,
/// `*.localhost`, `127.0.0.0/8`, `::1`). Credentials, queries, and fragments
/// are rejected unconditionally.
({String url, String transportSecurity}) validateRoomLinkUrl(String rawValue) {
  var raw = rawValue.trim();
  while (raw.endsWith('/')) {
    raw = raw.substring(0, raw.length - 1);
  }
  if (raw.isEmpty) {
    throw const RoomLinkUrlException('target_url is invalid');
  }
  final Uri uri;
  try {
    uri = Uri.parse(raw);
  } on FormatException {
    throw const RoomLinkUrlException('target_url is invalid');
  }
  if (!uri.hasScheme || !uri.hasAuthority || uri.host.isEmpty) {
    throw const RoomLinkUrlException('target_url is invalid');
  }
  if (uri.userInfo.isNotEmpty) {
    throw const RoomLinkUrlException('target_url must not contain credentials');
  }
  if (uri.hasQuery || uri.hasFragment) {
    throw const RoomLinkUrlException(
      'target_url must not include query or fragment',
    );
  }
  if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) {
    throw const RoomLinkUrlException('target_url port is invalid');
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'https') {
    return (url: raw, transportSecurity: 'tls');
  }
  if (scheme != 'http') {
    throw const RoomLinkUrlException('target_url must use https');
  }
  var host = uri.host.toLowerCase();
  while (host.endsWith('.')) {
    host = host.substring(0, host.length - 1);
  }
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
  }
  if (host == 'localhost' || host.endsWith('.localhost')) {
    return (url: raw, transportSecurity: 'loopback');
  }
  final parsedIp = InternetAddress.tryParse(host);
  if (parsedIp != null && parsedIp.isLoopback) {
    return (url: raw, transportSecurity: 'loopback');
  }
  throw const RoomLinkUrlException(
    'target_url must use https outside the local machine',
  );
}

/// Evaluation of one peer gateway profile's `groups.capabilities` response
/// (`apps/desktop/src/plugins/hermes-bots/canonical-group-peers.ts:31-73`).
@immutable
final class PeerTargetState {
  const PeerTargetState.ready({
    required this.gateway,
    required this.installationId,
    required this.catalogDigest,
    required this.renewal,
    required this.profile,
    required this.endpointUrl,
    required this.transportSecurity,
  }) : ready = true,
       reason = null;

  const PeerTargetState.unavailable({
    required this.reason,
    this.gateway,
    this.profile = '',
  }) : ready = false,
       installationId = '',
       catalogDigest = '',
       renewal = false,
       endpointUrl = '',
       transportSecurity = '';

  final bool ready;
  final String? gateway;
  final String installationId;
  final String catalogDigest;
  final bool renewal;
  final String profile;
  final String endpointUrl;
  final String transportSecurity;
  final String? reason;
}

/// Evaluates whether a peer gateway's `groups.capabilities` response can lend
/// [targetProfile] to a room hosted on another gateway.
PeerTargetState evaluatePeerTarget(
  RoomCapabilities caps,
  String targetProfile,
) {
  final gateway = caps.authorityGatewayId.trim().isNotEmpty
      ? caps.authorityGatewayId.trim()
      : null;
  PeerTargetState refused(String reason) => PeerTargetState.unavailable(
    reason: reason,
    gateway: gateway,
    profile: targetProfile,
  );

  if (!caps.supports('groups.peer.invite')) {
    return refused('peer_invite_unsupported');
  }
  final link = caps.roomLink;
  if (link['enabled'] != true) {
    final reason = link['reason'];
    return refused(
      reason is String && reason.trim().isNotEmpty
          ? reason.trim()
          : 'room_link_unavailable',
    );
  }
  final rawCatalog = link['catalog'];
  if (rawCatalog is! Map) {
    return refused('room_link_unavailable');
  }
  final catalog = Map<String, dynamic>.from(rawCatalog);

  final versions = catalog['protocol_versions'];
  final linkModes = catalog['link_modes'];
  if (versions is! List ||
      !versions.contains(2) ||
      linkModes is! List ||
      !linkModes.contains('direct')) {
    return refused('peer_target_unsupported');
  }
  if (catalog['persistent_process'] != true) {
    return refused('persistent_process_required');
  }
  if (catalog['text'] != true || catalog['attachments'] != false) {
    return refused('text_only_required');
  }
  final policy = catalog['execution_policy'];
  if (policy is! Map || policy['target_profile'] != targetProfile) {
    return refused('peer_target_unsupported');
  }
  final approvalMode = (policy['approval_mode'] as String? ?? '').trim();
  // Remote turns must never bypass approvals (`hosted_room_peer.py:286`).
  if (approvalMode.isEmpty || approvalMode == 'off') {
    return refused('execution_policy_unsupported');
  }
  final endpoint = catalog['endpoint'];
  if (endpoint is! Map ||
      endpoint['available'] != true ||
      endpoint['url'] is! String ||
      (endpoint['url'] as String).trim().isEmpty) {
    return refused('endpoint_required');
  }
  final ({String url, String transportSecurity}) validated;
  try {
    validated = validateRoomLinkUrl(endpoint['url'] as String);
  } on RoomLinkUrlException {
    return refused('endpoint_required');
  }
  final advertisedSecurity = endpoint['transport_security'] as String? ?? '';
  if (advertisedSecurity.isNotEmpty &&
      advertisedSecurity != validated.transportSecurity) {
    return refused('endpoint_required');
  }

  final catalogInstall = catalog['installation_id'] as String? ?? '';
  final digest = catalog['catalog_digest'] as String? ?? '';
  if (gateway == null ||
      catalogInstall != gateway ||
      !_sha256HexPattern.hasMatch(digest)) {
    return refused('room_link_unavailable');
  }

  return PeerTargetState.ready(
    gateway: gateway,
    installationId: gateway,
    catalogDigest: digest,
    renewal: caps.supportsPeerRenewalHorizon,
    profile: targetProfile,
    endpointUrl: validated.url,
    transportSecurity: validated.transportSecurity,
  );
}

/// Client-side failure reasons during peer seating / rejoin.
final class PeerJoinException implements Exception {
  const PeerJoinException(this.reason, [this.detail]);

  final String reason;
  final String? detail;

  @override
  String toString() =>
      detail == null ? 'PeerJoinException($reason)' : '$reason: $detail';
}

/// One bot discovered on an explicitly selected peer gateway.
@immutable
final class DiscoveredPeerBot {
  const DiscoveredPeerBot({
    required this.connection,
    required this.profile,
    required this.targetState,
    this.installId,
  });

  final SavedConnection connection;
  final BotRosterProfile profile;
  final PeerTargetState targetState;
  final String? installId;

  String get selectionKey => '${connection.id}::${profile.name}';

  bool get installIdConsistent {
    if (installId == null || installId!.isEmpty || !targetState.ready) {
      return true;
    }
    return 'install:$installId' == targetState.installationId ||
        installId == targetState.installationId;
  }

  bool get ready => targetState.ready && installIdConsistent;

  String get unavailableReason {
    if (!targetState.ready) {
      return targetState.reason ?? 'room_link_unavailable';
    }
    if (!installIdConsistent) return 'peer_gateway_changed';
    return '';
  }
}

/// Result of discovering bots on one explicitly selected peer gateway.
@immutable
final class PeerDiscoveryResult {
  const PeerDiscoveryResult({
    required this.connection,
    required this.bots,
    this.installId,
  });

  final SavedConnection connection;
  final List<DiscoveredPeerBot> bots;
  final String? installId;
}

/// Abstract handle for an isolated short-lived peer gateway connection.
///
/// Production uses [DesktopPeerGatewaySession] backed by
/// [DesktopGatewayClient.fromConnection], which dials ONLY that peer's own
/// origin, credentials, deployment token, and custom headers without touching
/// or replacing the active chat gateway.
abstract interface class PeerGatewaySession {
  SavedConnection get connection;
  Future<WorkspaceTarget> bindTarget();
  void close();
}

/// Opens a fresh short-lived [PeerGatewaySession] for [peerConnection].
typedef PeerGatewaySessionOpener =
    PeerGatewaySession Function(SavedConnection peerConnection);

/// Loads candidate saved peer connections (with secrets from secure storage)
/// excluding the active home connection.
typedef PeerConnectionsLoader = Future<List<SavedConnection>> Function();

/// Default production [PeerGatewaySession] backed by an isolated
/// [DesktopGatewayClient] and fenced by the snapshot's load-time
/// [ConnectionMutationBarrier] epoch.
///
/// Rejects stale snapshots in [bindTarget] BEFORE constructing or dialing a
/// [DesktopGatewayClient].
final class DesktopPeerGatewaySession implements PeerGatewaySession {
  DesktopPeerGatewaySession(this.connection)
    : _epoch = connection.snapshotEpoch;

  @override
  final SavedConnection connection;
  final Object? _epoch;
  DesktopGatewayClient? _client;
  WorkspacePane? _pane;
  bool _closed = false;

  @override
  Future<WorkspaceTarget> bindTarget() async {
    if (_closed || !ConnectionMutationBarrier.isCurrent(connection.id, _epoch)) {
      throw const WorkspaceException(WorkspaceFailure.stale);
    }
    _pane?.close();
    final client = _client ??= DesktopGatewayClient.fromConnection(connection);
    final pane = _pane = client.workspace.pane();
    final target = await pane.bind(client.workspace.route());
    if (_closed || !ConnectionMutationBarrier.isCurrent(connection.id, _epoch)) {
      pane.close();
      throw const WorkspaceException(WorkspaceFailure.stale);
    }
    return target;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _pane?.close();
    _pane = null;
    _client?.close();
    _client = null;
  }
}

/// Returns other saved connections eligible as explicit peer gateways (excludes
/// [homeConnectionId], connections lacking dashboard auth, and any connection
/// pointing at the exact same normalized gateway origin as [homeConnection]).
List<SavedConnection> filterEligiblePeerConnections(
  Iterable<SavedConnection> allConnections,
  SavedConnection homeConnection,
) {
  String? homeOrigin;
  try {
    homeOrigin = DesktopGatewayClient.normalizedGatewayBaseUrl(homeConnection);
  } on ArgumentError {
    homeOrigin = null;
  }
  final out = <SavedConnection>[];
  for (final conn in allConnections) {
    if (conn.id == homeConnection.id) continue;
    if (!conn.hasDashboardAuth) continue;
    String? peerOrigin;
    try {
      peerOrigin = DesktopGatewayClient.normalizedGatewayBaseUrl(conn);
    } on ArgumentError {
      continue;
    }
    if (homeOrigin != null && peerOrigin == homeOrigin) continue;
    out.add(conn);
  }
  return List<SavedConnection>.unmodifiable(out);
}

/// Loads eligible saved peer connections with their isolated secure-store
/// credentials via [ConnectionManager.loadConnectionsWithSecrets].
Future<List<SavedConnection>> loadEligiblePeerConnections(
  ConnectionManager manager,
  SavedConnection homeConnection,
) async {
  final all = await manager.loadConnectionsWithSecrets();
  return filterEligiblePeerConnections(all, homeConnection);
}

/// One peer member's live status in a hosted room (`groups.state`
/// `driver_status.peer_routes`).
@immutable
final class PeerMemberRouteView {
  const PeerMemberRouteView({required this.member, required this.status});

  final RoomMember member;

  /// `ready`, `missing`, `needs_reauthorization`, or `unavailable`.
  final String status;

  bool get isReady => status == 'ready';
}

/// Matches peer members in [members] against [routes] from
/// `RoomDriverStatus.peerRoutes` (mirroring Desktop's `peerMemberStates`).
List<PeerMemberRouteView> peerMemberStates(
  List<RoomMember> members,
  List<PeerRouteStatus> routes,
) {
  final byId = <String, String>{
    for (final r in routes)
      if (r.memberId.isNotEmpty && r.status.isNotEmpty) r.memberId: r.status,
  };
  return List<PeerMemberRouteView>.unmodifiable([
    for (final m in members)
      if (m.isPeer)
        PeerMemberRouteView(member: m, status: byId[m.memberId] ?? 'missing'),
  ]);
}

/// Roster construction problem matching Desktop's `CanonicalRosterProblem`.
enum CrossMachineRosterProblem {
  groupSize,
  peerNotReady,
  duplicateMember,
}

/// Result of building a mixed local + pinned-peer roster for `groups.create`.
@immutable
final class CrossMachineRosterBuild {
  const CrossMachineRosterBuild.ok({
    required this.members,
    required this.peerSeats,
  }) : problem = null;

  const CrossMachineRosterBuild.problem(this.problem)
    : members = const [],
      peerSeats = const [];

  final List<RoomMember> members;
  final List<({RoomMember member, DiscoveredPeerBot peer})> peerSeats;
  final CrossMachineRosterProblem? problem;

  bool get isOk => problem == null;
}

String _slug(String value) => value
    .toLowerCase()
    .replaceAll(_slugNonIdent, '-')
    .replaceAll(_slugEdgeDash, '');

String _fnv1aSuffix(String value) {
  var hash = 0x811c9dc5;
  for (final code in value.codeUnits) {
    hash ^= code;
    hash = (hash * 0x01000193) & 0xFFFFFFFF;
  }
  return 'c${hash.toRadixString(36)}';
}

String _peerConnectionSuffix(
  DiscoveredPeerBot peer,
  List<DiscoveredPeerBot> rivals,
) {
  List<String> ladder(DiscoveredPeerBot b) => [
    _slug(b.connection.label),
    _slug(b.connection.id),
    _fnv1aSuffix(b.connection.id),
  ];

  final mine = ladder(peer);
  for (var i = 0; i < mine.length; i++) {
    if (mine[i].isEmpty) continue;
    final collides = rivals.any((r) => ladder(r)[i] == mine[i]);
    if (!collides) return mine[i];
  }
  return mine[2];
}

/// Builds exact local + pinned-peer `RoomMember` descriptors for
/// `groups.create` (matching Desktop's `canonicalGroupRoster` in
/// `canonical-groups.ts:220-279`).
CrossMachineRosterBuild buildCrossMachineRoster({
  required List<RoomMember> localMembers,
  required List<DiscoveredPeerBot> peerBots,
}) {
  final total = localMembers.length + peerBots.length;
  if (total < roomMinMembers || total > roomMaxMembers) {
    return const CrossMachineRosterBuild.problem(
      CrossMachineRosterProblem.groupSize,
    );
  }
  final seen = <String>{'handle:all', 'handle:everyone'};
  final out = <RoomMember>[];
  final seats = <({RoomMember member, DiscoveredPeerBot peer})>[];

  final allBaseHandles = <String>[
    for (final m in localMembers)
      (m.handle.isNotEmpty ? m.handle : m.profile).toLowerCase(),
    for (final p in peerBots) p.profile.handle.toLowerCase(),
  ];

  for (final local in localMembers) {
    final handle = local.handle.isNotEmpty ? local.handle : local.profile;
    final member = RoomMember(
      memberId: local.memberId.isNotEmpty ? local.memberId : local.profile,
      profile: local.profile,
      handle: handle,
      displayName: local.displayName,
      target: local.target ?? {'kind': 'local', 'profile': local.profile},
    );
    final keys = [
      'handle:${member.handle.toLowerCase()}',
      'id:${member.memberId.toLowerCase()}',
      'profile:${member.profile.toLowerCase()}',
    ];
    if (member.profile.trim().isEmpty ||
        member.handle.trim().isEmpty ||
        keys.any(seen.contains)) {
      return const CrossMachineRosterBuild.problem(
        CrossMachineRosterProblem.duplicateMember,
      );
    }
    seen.addAll(keys);
    out.add(member);
  }

  for (final peer in peerBots) {
    if (!peer.ready) {
      return const CrossMachineRosterBuild.problem(
        CrossMachineRosterProblem.peerNotReady,
      );
    }
    final base = peer.profile.handle;
    final baseLower = base.toLowerCase();
    final handleCount = allBaseHandles.where((h) => h == baseLower).length;
    final peerRivals = [
      for (final other in peerBots)
        if (!identical(other, peer) &&
            other.profile.handle.toLowerCase() == baseLower)
          other,
    ];
    final handle = handleCount > 1
        ? '$base-${_peerConnectionSuffix(peer, peerRivals)}'
        : base;
    final label = peer.connection.label.trim().isNotEmpty
        ? '${peer.profile.title} · ${peer.connection.label.trim()}'
        : peer.profile.title;
    final member = RoomMember(
      memberId: handle,
      profile: peer.targetState.profile,
      handle: handle,
      displayName: label,
      target: {
        'kind': 'peer',
        'peer_id': peer.targetState.installationId,
        'installation_id': peer.targetState.installationId,
        'profile': peer.targetState.profile,
        'capability_digest': peer.targetState.catalogDigest,
      },
    );
    final keys = [
      'handle:${member.handle.toLowerCase()}',
      'id:${member.memberId.toLowerCase()}',
    ];
    if (member.profile.trim().isEmpty ||
        member.handle.trim().isEmpty ||
        keys.any(seen.contains)) {
      return const CrossMachineRosterBuild.problem(
        CrossMachineRosterProblem.duplicateMember,
      );
    }
    seen.addAll(keys);
    out.add(member);
    seats.add((member: member, peer: peer));
  }

  return CrossMachineRosterBuild.ok(
    members: List<RoomMember>.unmodifiable(out),
    peerSeats: List.unmodifiable(seats),
  );
}

/// Frozen room-creation payload retained across uncertain retries.
@immutable
final class CrossMachineRoomCreationPayload {
  const CrossMachineRoomCreationPayload({
    required this.roomId,
    required this.name,
    required this.members,
  });

  final String roomId;
  final String name;
  final List<RoomMember> members;
}

/// Preserves one room creation attempt's `room_id` and exact payload across
/// uncertain retries (`canonical-groups.ts:282-347`), so a dropped response
/// never creates a duplicate room.
final class CrossMachineRoomCreationIntent {
  String? _key;
  CrossMachineRoomCreationPayload? _payload;
  bool uncertain = false;

  CrossMachineRoomCreationPayload payloadFor(
    String key,
    CrossMachineRoomCreationPayload Function() makePayload,
  ) {
    if (_key != key || _payload == null) {
      _key = key;
      _payload = makePayload();
      uncertain = false;
    }
    return _payload!;
  }

  String roomIdFor(String key, String Function() generateRoomId) => payloadFor(
    key,
    () => CrossMachineRoomCreationPayload(
      roomId: generateRoomId(),
      name: '',
      members: const [],
    ),
  ).roomId;

  void markUncertain() => uncertain = true;

  void clear() {
    _key = null;
    _payload = null;
    uncertain = false;
  }
}

/// One peer member that failed to join during room creation or replacement.
@immutable
final class UnjoinedPeerFailure {
  const UnjoinedPeerFailure({required this.member, required this.error});

  final RoomMember member;
  final Object error;
}

/// Result of creating a cross-machine room on the home gateway and seating its
/// peer members.
@immutable
final class CrossMachineRoomCreateResult {
  const CrossMachineRoomCreateResult({
    required this.room,
    this.unjoined = const [],
  });

  final RoomSummary room;
  final List<UnjoinedPeerFailure> unjoined;
}

/// Persisted lifecycle state for a multi-peer "Start again without peer"
/// room migration.
enum RoomMigrationStatus {
  /// Replacement room created while original room remains alive pending
  /// explicit peer rejoins and user-confirmed completion.
  active,

  /// `groups.disband` was dispatched (or attempted) with an uncertain or
  /// retryable outcome; keep provenance until confirmed disbanded via
  /// `groups.state(include_disbanded: true)` or explicitly abandoned.
  disbandUncertain,
}

/// Non-secret identity of one retained pinned-peer member required in the
/// replacement room before migration may finish.
///
/// Never carries RoomLink grant tokens or gateway secrets.
@immutable
final class MigrationPeerIdentity {
  const MigrationPeerIdentity({
    required this.memberId,
    required this.profile,
    required this.handle,
    required this.displayName,
    required this.installationId,
    required this.capabilityDigest,
  });

  final String memberId;
  final String profile;
  final String handle;
  final String displayName;
  final String installationId;
  final String capabilityDigest;

  String get displayLabel => handle.isNotEmpty
      ? '@$handle'
      : (displayName.isNotEmpty ? displayName : memberId);

  factory MigrationPeerIdentity.fromRoomMember(RoomMember member) =>
      MigrationPeerIdentity(
        memberId: member.memberId,
        profile: member.peerProfile ?? member.profile,
        handle: member.handle,
        displayName: member.displayName,
        installationId: member.peerInstallationId ?? '',
        capabilityDigest: member.peerCapabilityDigest ?? '',
      );

  bool matchesMember(RoomMember member) =>
      member.isPeer &&
      member.memberId == memberId &&
      (member.peerInstallationId ?? '') == installationId &&
      (member.peerProfile ?? member.profile) == profile &&
      (member.peerCapabilityDigest ?? '') == capabilityDigest;

  Map<String, Object?> toJson() => {
    'member_id': memberId,
    'profile': profile,
    'handle': handle,
    'display_name': displayName,
    'installation_id': installationId,
    'capability_digest': capabilityDigest,
  };

  static MigrationPeerIdentity? parse(Object? raw) {
    if (raw is! Map) return null;
    final memberId = raw['member_id'];
    final profile = raw['profile'];
    final installationId = raw['installation_id'];
    final capabilityDigest = raw['capability_digest'];
    if (memberId is! String ||
        memberId.trim().isEmpty ||
        profile is! String ||
        profile.trim().isEmpty ||
        installationId is! String ||
        installationId.trim().isEmpty ||
        capabilityDigest is! String ||
        capabilityDigest.trim().isEmpty) {
      return null;
    }
    return MigrationPeerIdentity(
      memberId: memberId.trim(),
      profile: profile.trim(),
      handle: (raw['handle'] as String? ?? '').trim(),
      displayName: (raw['display_name'] as String? ?? '').trim(),
      installationId: installationId.trim(),
      capabilityDigest: capabilityDigest.trim(),
    );
  }
}

/// Durable, account-namespaced provenance for an in-progress multi-peer
/// "Start again without peer" room migration.
///
/// Stores ONLY non-secret identifiers and authority metadata (never peer grants,
/// bearer tokens, passwords, or custom headers).
@immutable
final class RoomMigrationRecord {
  const RoomMigrationRecord({
    required this.ownerKey,
    required this.connectionId,
    required this.profile,
    required this.homeOrigin,
    required this.originalRoomId,
    required this.originalRoomName,
    required this.originalAuthorityGatewayId,
    required this.originalAuthorityEpoch,
    required this.originalRevision,
    required this.originalMemberSignatures,
    required this.replacementRoomId,
    required this.replacementRoomName,
    required this.removedMemberId,
    required this.removedMemberLabel,
    required this.requiredPeers,
    required this.cancelId,
    required this.status,
    required this.createdAtMs,
    required this.updatedAtMs,
  });

  final String ownerKey;
  final String connectionId;
  final String profile;
  final String homeOrigin;
  final String originalRoomId;
  final String originalRoomName;
  final String originalAuthorityGatewayId;
  final int originalAuthorityEpoch;
  final int originalRevision;
  final List<String> originalMemberSignatures;
  final String replacementRoomId;
  final String replacementRoomName;
  final String removedMemberId;
  final String removedMemberLabel;
  final List<MigrationPeerIdentity> requiredPeers;
  final String cancelId;
  final RoomMigrationStatus status;
  final int createdAtMs;
  final int updatedAtMs;

  RoomMigrationRecord copyWith({
    RoomMigrationStatus? status,
    int? updatedAtMs,
  }) => RoomMigrationRecord(
    ownerKey: ownerKey,
    connectionId: connectionId,
    profile: profile,
    homeOrigin: homeOrigin,
    originalRoomId: originalRoomId,
    originalRoomName: originalRoomName,
    originalAuthorityGatewayId: originalAuthorityGatewayId,
    originalAuthorityEpoch: originalAuthorityEpoch,
    originalRevision: originalRevision,
    originalMemberSignatures: originalMemberSignatures,
    replacementRoomId: replacementRoomId,
    replacementRoomName: replacementRoomName,
    removedMemberId: removedMemberId,
    removedMemberLabel: removedMemberLabel,
    requiredPeers: requiredPeers,
    cancelId: cancelId,
    status: status ?? this.status,
    createdAtMs: createdAtMs,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  Map<String, Object?> toJson() => {
    'owner_key': ownerKey,
    'connection_id': connectionId,
    'profile': profile,
    'home_origin': homeOrigin,
    'original_room_id': originalRoomId,
    'original_room_name': originalRoomName,
    'original_authority_gateway_id': originalAuthorityGatewayId,
    'original_authority_epoch': originalAuthorityEpoch,
    'original_revision': originalRevision,
    'original_member_signatures': originalMemberSignatures,
    'replacement_room_id': replacementRoomId,
    'replacement_room_name': replacementRoomName,
    'removed_member_id': removedMemberId,
    'removed_member_label': removedMemberLabel,
    'required_peers': [for (final p in requiredPeers) p.toJson()],
    'cancel_id': cancelId,
    'status': status.name,
    'created_at_ms': createdAtMs,
    'updated_at_ms': updatedAtMs,
  };

  static RoomMigrationRecord? parse(Object? raw) {
    if (raw is! Map) return null;
    // Defense-in-depth: refuse any record polluted with secret fields.
    if (raw.containsKey('grant') ||
        raw.containsKey('deployment_token') ||
        raw.containsKey('dashboard_password') ||
        raw.containsKey('api_key')) {
      return null;
    }
    String? nonEmptyStr(String key) {
      final v = raw[key];
      return v is String && v.trim().isNotEmpty ? v.trim() : null;
    }

    final ownerKey = nonEmptyStr('owner_key');
    final connectionId = nonEmptyStr('connection_id');
    final profile = raw['profile'] is String ? (raw['profile'] as String).trim() : null;
    final homeOrigin = raw['home_origin'] is String
        ? (raw['home_origin'] as String).trim()
        : null;
    final originalRoomId = nonEmptyStr('original_room_id');
    final originalRoomName = raw['original_room_name'] is String
        ? (raw['original_room_name'] as String).trim()
        : originalRoomId;
    final originalAuthorityGatewayId =
        raw['original_authority_gateway_id'] is String
        ? (raw['original_authority_gateway_id'] as String).trim()
        : '';
    final originalAuthorityEpoch = raw['original_authority_epoch'];
    final originalRevision = raw['original_revision'];
    final rawSigs = raw['original_member_signatures'];
    final replacementRoomId = nonEmptyStr('replacement_room_id');
    final replacementRoomName = raw['replacement_room_name'] is String
        ? (raw['replacement_room_name'] as String).trim()
        : replacementRoomId;
    final removedMemberId = nonEmptyStr('removed_member_id');
    final removedMemberLabel = raw['removed_member_label'] is String
        ? (raw['removed_member_label'] as String).trim()
        : removedMemberId;
    final rawPeers = raw['required_peers'];
    final cancelId = nonEmptyStr('cancel_id');
    final status = RoomMigrationStatus.values
        .where((s) => s.name == raw['status'])
        .firstOrNull;
    final createdAtMs = raw['created_at_ms'];
    final updatedAtMs = raw['updated_at_ms'];

    if (ownerKey == null ||
        connectionId == null ||
        profile == null ||
        homeOrigin == null ||
        originalRoomId == null ||
        originalRoomName == null ||
        originalAuthorityEpoch is! int ||
        originalAuthorityEpoch < 1 ||
        originalRevision is! int ||
        originalRevision < 0 ||
        rawSigs is! List ||
        replacementRoomId == null ||
        replacementRoomName == null ||
        removedMemberId == null ||
        removedMemberLabel == null ||
        rawPeers is! List ||
        cancelId == null ||
        status == null ||
        createdAtMs is! int ||
        updatedAtMs is! int) {
      return null;
    }

    final sigs = <String>[];
    for (final item in rawSigs) {
      if (item is! String || item.isEmpty) return null;
      sigs.add(item);
    }
    final peers = <MigrationPeerIdentity>[];
    for (final item in rawPeers) {
      final parsed = MigrationPeerIdentity.parse(item);
      if (parsed == null) return null;
      peers.add(parsed);
    }

    return RoomMigrationRecord(
      ownerKey: ownerKey,
      connectionId: connectionId,
      profile: profile,
      homeOrigin: homeOrigin,
      originalRoomId: originalRoomId,
      originalRoomName: originalRoomName,
      originalAuthorityGatewayId: originalAuthorityGatewayId,
      originalAuthorityEpoch: originalAuthorityEpoch,
      originalRevision: originalRevision,
      originalMemberSignatures: List<String>.unmodifiable(sigs),
      replacementRoomId: replacementRoomId,
      replacementRoomName: replacementRoomName,
      removedMemberId: removedMemberId,
      removedMemberLabel: removedMemberLabel,
      requiredPeers: List<MigrationPeerIdentity>.unmodifiable(peers),
      cancelId: cancelId,
      status: status,
      createdAtMs: createdAtMs,
      updatedAtMs: updatedAtMs,
    );
  }
}

/// Canonical member identity signature for drift comparison (secret-free).
List<String> canonicalRoomMemberSignatures(List<RoomMember> members) {
  final sigs = <String>[
    for (final m in members)
      if (m.isPeer)
        jsonEncode([
          'peer',
          m.memberId,
          m.profile,
          m.handle,
          m.peerInstallationId ?? '',
          m.peerProfile ?? m.profile,
          m.peerCapabilityDigest ?? '',
        ])
      else
        jsonEncode(['local', m.memberId, m.profile, m.handle]),
  ]..sort();
  return List<String>.unmodifiable(sigs);
}

/// Account- and connection-namespaced local persistence for room migration
/// provenance and uncertain creation intents (`SharedPreferences`).
///
/// Every read/write serializes on a single queue, namespaces by a one-way
/// SHA-256 digest of `(connectionId, profile, origin, account principal,
/// credential digest)`, and never stores raw secrets or peer grants.
abstract final class RoomMigrationStore {
  static const _recordsPrefix = 'ares.room_migration.v1.';
  static const _intentsPrefix = 'ares.room_migration_intent.v1.';
  static const int maxRecordsPerOwner = 64;
  static const int maxIntentsPerOwner = 32;
  static Future<void>? _tail;

  static String normalizedProfile(
    SavedConnection connection, {
    String? profile,
  }) =>
      normalizeServerProfile(profile ?? connection.gatewayProfile) ?? '';

  static String normalizedHomeOrigin(SavedConnection connection) {
    try {
      return DesktopGatewayClient.normalizedGatewayBaseUrl(connection);
    } on ArgumentError {
      return connection.baseUrl;
    }
  }

  /// Derives a collision-free, secret-free 64-char hex ownership key binding
  /// saved connection ID, normalized profile, gateway origin, account/sign-in
  /// identity, and credential fingerprint.
  static String ownerKeyFor(
    SavedConnection connection, {
    String? profile,
  }) {
    final effProfile = normalizedProfile(connection, profile: profile);
    final origin = normalizedHomeOrigin(connection);
    final singleUrl = connection.singleLoginUrl;
    final session = singleUrl == null
        ? null
        : HermesSignInVault.instance.sessionFor(singleUrl);
    final principal = session == null
        ? null
        : [
            session.provider,
            session.userId,
            if (session.userId?.isNotEmpty != true) session.accessToken,
          ];
    final credDigest = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              connection.apiKey,
              connection.dashboardPassword ?? '',
              connection.deploymentToken ?? '',
              connection.clientCertificate?.privateKeyPassword ?? '',
            ]),
          ),
        )
        .toString();
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              connection.id,
              effProfile,
              origin,
              connection.signInMethod ?? '',
              connection.dashboardUsername ?? '',
              principal,
              credDigest,
            ]),
          ),
        )
        .toString();
  }

  static Future<T> _serialized<T>(
    Future<T> Function(SharedPreferences prefs) action, {
    Future<SharedPreferences?> Function()? preferences,
  }) {
    Future<T> perform() async {
      final prefs = preferences != null
          ? await preferences()
          : await SharedPreferences.getInstance();
      if (prefs == null) {
        throw StateError('SharedPreferences unavailable');
      }
      return action(prefs);
    }

    final previous = _tail;
    final flight = previous == null
        ? perform()
        : previous.then((_) => perform());
    final tail = flight.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _tail = tail;
    tail.whenComplete(() {
      if (identical(_tail, tail)) _tail = null;
    }).ignore();
    return flight;
  }

  static Map<String, RoomMigrationRecord> _readOwnerMap(
    SharedPreferences prefs,
    String ownerKey,
  ) {
    final raw = prefs.getString('$_recordsPrefix$ownerKey');
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final out = <String, RoomMigrationRecord>{};
      for (final entry in decoded.entries) {
        final parsed = RoomMigrationRecord.parse(entry.value);
        if (parsed != null && parsed.ownerKey == ownerKey) {
          out[parsed.replacementRoomId] = parsed;
        }
      }
      return out;
    } on FormatException {
      return {};
    }
  }

  static Future<void> _writeOwnerMap(
    SharedPreferences prefs,
    String ownerKey,
    Map<String, RoomMigrationRecord> records,
  ) async {
    final key = '$_recordsPrefix$ownerKey';
    if (records.isEmpty) {
      await prefs.remove(key);
      return;
    }
    final ordered = records.values.toList()
      ..sort((a, b) => a.updatedAtMs.compareTo(b.updatedAtMs));
    final trimmed = ordered.length > maxRecordsPerOwner
        ? ordered.sublist(ordered.length - maxRecordsPerOwner)
        : ordered;
    await prefs.setString(
      key,
      jsonEncode({
        for (final r in trimmed) r.replacementRoomId: r.toJson(),
      }),
    );
  }

  static Future<void> save(
    RoomMigrationRecord record, {
    Future<SharedPreferences?> Function()? preferences,
  }) => _serialized((prefs) async {
    final map = _readOwnerMap(prefs, record.ownerKey);
    map[record.replacementRoomId] = record;
    await _writeOwnerMap(prefs, record.ownerKey, map);
  }, preferences: preferences);

  static Future<RoomMigrationRecord?> readForReplacementRoom({
    required SavedConnection homeConnection,
    required String? profile,
    required String replacementRoomId,
    Future<SharedPreferences?> Function()? preferences,
  }) {
    final ownerKey = ownerKeyFor(homeConnection, profile: profile);
    final normProfile = normalizedProfile(homeConnection, profile: profile);
    return _serialized((prefs) async {
      final map = _readOwnerMap(prefs, ownerKey);
      final record = map[replacementRoomId];
      if (record == null) return null;
      if (record.ownerKey != ownerKey ||
          record.connectionId != homeConnection.id ||
          record.profile != normProfile ||
          record.replacementRoomId != replacementRoomId) {
        return null;
      }
      return record;
    }, preferences: preferences);
  }

  static Future<RoomMigrationRecord?> readForOriginalRoom({
    required SavedConnection homeConnection,
    required String? profile,
    required String originalRoomId,
    Future<SharedPreferences?> Function()? preferences,
  }) {
    final ownerKey = ownerKeyFor(homeConnection, profile: profile);
    final normProfile = normalizedProfile(homeConnection, profile: profile);
    return _serialized((prefs) async {
      final map = _readOwnerMap(prefs, ownerKey);
      RoomMigrationRecord? best;
      for (final record in map.values) {
        if (record.ownerKey != ownerKey ||
            record.connectionId != homeConnection.id ||
            record.profile != normProfile ||
            record.originalRoomId != originalRoomId) {
          continue;
        }
        if (best == null || record.updatedAtMs > best.updatedAtMs) {
          best = record;
        }
      }
      return best;
    }, preferences: preferences);
  }

  static Future<void> remove({
    required SavedConnection homeConnection,
    required String? profile,
    required String replacementRoomId,
    Future<SharedPreferences?> Function()? preferences,
  }) {
    final ownerKey = ownerKeyFor(homeConnection, profile: profile);
    return _serialized((prefs) async {
      final map = _readOwnerMap(prefs, ownerKey);
      if (map.remove(replacementRoomId) == null) return;
      await _writeOwnerMap(prefs, ownerKey, map);
    }, preferences: preferences);
  }

  static Map<String, CrossMachineRoomCreationPayload> _readIntentMap(
    SharedPreferences prefs,
    String ownerKey,
  ) {
    final raw = prefs.getString('$_intentsPrefix$ownerKey');
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final out = <String, CrossMachineRoomCreationPayload>{};
      for (final entry in decoded.entries) {
        final k = entry.key;
        final v = entry.value;
        if (k is! String || v is! Map) continue;
        final roomId = v['room_id'];
        final name = v['name'];
        final membersRaw = v['members'];
        if (roomId is! String ||
            roomId.isEmpty ||
            name is! String ||
            membersRaw is! List) {
          continue;
        }
        final members = <RoomMember>[
          for (final item in membersRaw)
            if (item is Map) RoomMember.fromJson(item),
        ];
        if (members.length < roomMinMembers) continue;
        out[k] = CrossMachineRoomCreationPayload(
          roomId: roomId,
          name: name,
          members: List<RoomMember>.unmodifiable(members),
        );
      }
      return out;
    } on FormatException {
      return {};
    }
  }

  static Future<void> _writeIntentMap(
    SharedPreferences prefs,
    String ownerKey,
    Map<String, CrossMachineRoomCreationPayload> intents,
  ) async {
    final key = '$_intentsPrefix$ownerKey';
    if (intents.isEmpty) {
      await prefs.remove(key);
      return;
    }
    final keys = intents.keys.toList();
    final trimmedKeys = keys.length > maxIntentsPerOwner
        ? keys.sublist(keys.length - maxIntentsPerOwner)
        : keys;
    await prefs.setString(
      key,
      jsonEncode({
        for (final k in trimmedKeys)
          k: {
            'room_id': intents[k]!.roomId,
            'name': intents[k]!.name,
            'members': [
              for (final m in intents[k]!.members)
                {
                  'member_id': m.memberId,
                  'profile': m.profile,
                  if (m.handle.isNotEmpty) 'handle': m.handle,
                  if (m.displayName.isNotEmpty) 'display_name': m.displayName,
                  'target': ?m.target,
                },
            ],
          },
      }),
    );
  }

  static Future<CrossMachineRoomCreationPayload?> readCreationIntent({
    required String ownerKey,
    required String attemptKey,
    Future<SharedPreferences?> Function()? preferences,
  }) => _serialized((prefs) async {
    final map = _readIntentMap(prefs, ownerKey);
    return map[attemptKey];
  }, preferences: preferences);

  static Future<void> saveCreationIntent({
    required String ownerKey,
    required String attemptKey,
    required CrossMachineRoomCreationPayload payload,
    Future<SharedPreferences?> Function()? preferences,
  }) => _serialized((prefs) async {
    final map = _readIntentMap(prefs, ownerKey);
    map[attemptKey] = payload;
    await _writeIntentMap(prefs, ownerKey, map);
  }, preferences: preferences);

  static Future<void> removeCreationIntent({
    required String ownerKey,
    required String attemptKey,
    Future<SharedPreferences?> Function()? preferences,
  }) => _serialized((prefs) async {
    final map = _readIntentMap(prefs, ownerKey);
    if (map.remove(attemptKey) == null) return;
    await _writeIntentMap(prefs, ownerKey, map);
  }, preferences: preferences);
}

/// Authoritative readiness evaluation for a replacement room before allowing
/// or executing "Finish migration".
@immutable
final class MigrationReplacementReadiness {
  const MigrationReplacementReadiness({
    required this.ready,
    this.replacementDisbanded = false,
    this.driverStatusMissing = false,
    this.missingMembers = const [],
    this.unreadyPeers = const [],
  });

  final bool ready;
  final bool replacementDisbanded;
  final bool driverStatusMissing;
  final List<MigrationPeerIdentity> missingMembers;
  final List<({MigrationPeerIdentity peer, String status})> unreadyPeers;
}

/// Evaluates fresh canonical `groups.state` of the replacement room against
/// [record.requiredPeers]. Never uses stale local flags.
MigrationReplacementReadiness evaluateReplacementReadiness(
  RoomMigrationRecord record,
  RoomReadResult replacementState,
) {
  final room = replacementState.room;
  if (room.roomId != record.replacementRoomId) {
    return MigrationReplacementReadiness(
      ready: false,
      missingMembers: record.requiredPeers,
    );
  }
  if (room.disbanded) {
    return const MigrationReplacementReadiness(
      ready: false,
      replacementDisbanded: true,
    );
  }
  final missing = <MigrationPeerIdentity>[];
  for (final req in record.requiredPeers) {
    final found = room.members.any(req.matchesMember);
    if (!found) {
      missing.add(req);
    }
  }
  final driver = replacementState.driverStatus;
  final hasPeers =
      record.requiredPeers.isNotEmpty || room.members.any((m) => m.isPeer);
  if (hasPeers && driver == null) {
    return MigrationReplacementReadiness(
      ready: false,
      driverStatusMissing: true,
      missingMembers: List<MigrationPeerIdentity>.unmodifiable(missing),
    );
  }
  final peerViews = peerMemberStates(
    room.members,
    driver?.peerRoutes ?? const [],
  );
  final statusByMemberId = <String, String>{
    for (final v in peerViews) v.member.memberId: v.status,
  };
  final unready = <({MigrationPeerIdentity peer, String status})>[];
  final seenIds = <String>{};
  for (final req in record.requiredPeers) {
    if (missing.contains(req)) continue;
    final st = statusByMemberId[req.memberId] ?? 'missing';
    seenIds.add(req.memberId);
    if (st != 'ready') {
      unready.add((peer: req, status: st));
    }
  }
  for (final v in peerViews) {
    if (seenIds.contains(v.member.memberId)) continue;
    if (!v.isReady) {
      unready.add((
        peer: MigrationPeerIdentity.fromRoomMember(v.member),
        status: v.status,
      ));
    }
  }
  final ready = missing.isEmpty && unready.isEmpty;
  return MigrationReplacementReadiness(
    ready: ready,
    missingMembers: List<MigrationPeerIdentity>.unmodifiable(missing),
    unreadyPeers: List.unmodifiable(unready),
  );
}

enum MigrationDriftReason {
  authorityChanged,
  epochChanged,
  revisionChanged,
  membershipChanged,
}

enum MigrationOriginalStatus {
  intact,
  alreadyDisbanded,
  drifted,
}

/// Authoritative check of the original room against stored migration
/// provenance.
@immutable
final class MigrationOriginalCheck {
  const MigrationOriginalCheck({
    required this.status,
    required this.room,
    this.driftReasons = const {},
  });

  final MigrationOriginalStatus status;
  final RoomSummary room;
  final Set<MigrationDriftReason> driftReasons;

  bool get isIntact => status == MigrationOriginalStatus.intact;
  bool get isAlreadyDisbanded =>
      status == MigrationOriginalStatus.alreadyDisbanded;
  bool get hasDrift => status == MigrationOriginalStatus.drifted;
}

MigrationOriginalCheck evaluateOriginalRoomState(
  RoomMigrationRecord record,
  RoomReadResult originalState,
) {
  final room = originalState.room;
  if (room.disbanded) {
    return MigrationOriginalCheck(
      status: MigrationOriginalStatus.alreadyDisbanded,
      room: room,
    );
  }
  final reasons = <MigrationDriftReason>{};
  if (room.authorityGatewayId != record.originalAuthorityGatewayId) {
    reasons.add(MigrationDriftReason.authorityChanged);
  }
  if (room.authorityEpoch != record.originalAuthorityEpoch) {
    reasons.add(MigrationDriftReason.epochChanged);
  }
  if (room.revision != record.originalRevision) {
    reasons.add(MigrationDriftReason.revisionChanged);
  }
  final currentSigs = canonicalRoomMemberSignatures(room.members);
  if (!listEquals(currentSigs, record.originalMemberSignatures)) {
    reasons.add(MigrationDriftReason.membershipChanged);
  }
  if (reasons.isNotEmpty) {
    return MigrationOriginalCheck(
      status: MigrationOriginalStatus.drifted,
      room: room,
      driftReasons: Set<MigrationDriftReason>.unmodifiable(reasons),
    );
  }
  return MigrationOriginalCheck(
    status: MigrationOriginalStatus.intact,
    room: room,
  );
}

@immutable
final class MigrationOnLoadResult {
  const MigrationOnLoadResult({
    required this.reconciledCompleted,
    required this.readiness,
    this.originalCheck,
  });

  final bool reconciledCompleted;
  final MigrationReplacementReadiness readiness;
  final MigrationOriginalCheck? originalCheck;
}

enum MigrationCompletionStatus {
  completed,
  completedIdempotently,
  abortedReplacementDisbanded,
  abortedReplacementNotReady,
  abortedOriginalAlreadyDisbanded,
  abortedOriginalDrifted,
  abortedOwnerChanged,
  refused,
  uncertain,
}

@immutable
final class MigrationCompletionResult {
  const MigrationCompletionResult({
    required this.status,
    this.readiness,
    this.originalCheck,
    this.tombstone,
    this.error,
    this.reasonCode,
  });

  final MigrationCompletionStatus status;
  final MigrationReplacementReadiness? readiness;
  final MigrationOriginalCheck? originalCheck;
  final RoomTombstone? tombstone;
  final Object? error;
  final String? reasonCode;

  bool get isCompleted =>
      status == MigrationCompletionStatus.completed ||
      status == MigrationCompletionStatus.completedIdempotently;
}

/// Result of replacing a room without one unreachable/removed peer member.
@immutable
final class StartRoomWithoutPeerResult {
  const StartRoomWithoutPeerResult({
    required this.replacementRoom,
    this.unjoined = const [],
    required this.originalDisbanded,
    this.disbandError,
    this.migrationRecord,
  });

  final RoomSummary replacementRoom;
  final List<UnjoinedPeerFailure> unjoined;
  final bool originalDisbanded;
  final Object? disbandError;
  final RoomMigrationRecord? migrationRecord;
}

/// Coordinator for cross-machine peer rooms (`groups.peer.*`) using isolated
/// short-lived peer gateway clients.
final class CrossMachineRoomCoordinator {
  CrossMachineRoomCoordinator({
    required this.homeConnection,
    PeerGatewaySessionOpener? openPeerSession,
    Future<SharedPreferences?> Function()? preferences,
  }) : _openPeerSession = openPeerSession ?? DesktopPeerGatewaySession.new,
       _preferences = preferences ?? _defaultSharedPreferences;

  final SavedConnection homeConnection;
  final PeerGatewaySessionOpener _openPeerSession;
  final Future<SharedPreferences?> Function() _preferences;

  static Future<SharedPreferences?> _defaultSharedPreferences() async {
    try {
      return await SharedPreferences.getInstance();
    } catch (_) {
      return null;
    }
  }

  void _checkNotSameGateway(SavedConnection peerConnection) {
    if (peerConnection.id == homeConnection.id) {
      throw const PeerJoinException('peer_same_as_home');
    }
    try {
      if (DesktopGatewayClient.normalizedGatewayBaseUrl(peerConnection) ==
          DesktopGatewayClient.normalizedGatewayBaseUrl(homeConnection)) {
        throw const PeerJoinException('peer_same_as_home');
      }
    } on ArgumentError {
      throw const PeerJoinException('peer_connection_invalid');
    }
  }

  static final _startWithoutPeerIntents =
      <String, CrossMachineRoomCreationIntent>{};

  @visibleForTesting
  static void clearStartWithoutPeerIntents() => _startWithoutPeerIntents.clear();

  /// Explicitly discovers profiles and RoomLink peer capability on ONE
  /// user-selected [peerConnection]. Never dials unselected connections and
  /// always closes its short-lived client in `finally`.
  Future<PeerDiscoveryResult> discoverPeerConnection(
    SavedConnection peerConnection, {
    required bool Function() homeStillCurrent,
  }) async {
    _checkNotSameGateway(peerConnection);
    if (!homeStillCurrent() || !peerConnection.isSnapshotCurrent) {
      throw const WorkspaceException(WorkspaceFailure.stale);
    }
    final peerEpoch = peerConnection.snapshotEpoch;
    final session = _openPeerSession(peerConnection);
    try {
      final peerTarget = await session.bindTarget();
      if (!homeStillCurrent() ||
          !ConnectionMutationBarrier.isCurrent(peerConnection.id, peerEpoch)) {
        throw const WorkspaceException(WorkspaceFailure.stale);
      }
      final roster = await peerTarget.botRoster(includeSessions: false);
      if (!homeStillCurrent() ||
          !ConnectionMutationBarrier.isCurrent(peerConnection.id, peerEpoch)) {
        throw const WorkspaceException(WorkspaceFailure.stale);
      }
      final discovered = <DiscoveredPeerBot>[];
      for (final bot in roster.profiles) {
        if (!homeStillCurrent() ||
            !ConnectionMutationBarrier.isCurrent(
              peerConnection.id,
              peerEpoch,
            )) {
          throw const WorkspaceException(WorkspaceFailure.stale);
        }
        PeerTargetState state;
        try {
          final caps = await peerTarget.roomCapabilities(profile: bot.name);
          state = evaluatePeerTarget(caps, bot.name);
        } on WorkspaceException catch (e) {
          state = PeerTargetState.unavailable(
            reason: e.reason == WorkspaceFailure.unsupported
                ? 'peer_invite_unsupported'
                : 'unreachable',
            profile: bot.name,
          );
        } catch (_) {
          state = PeerTargetState.unavailable(
            reason: 'unreachable',
            profile: bot.name,
          );
        }
        discovered.add(
          DiscoveredPeerBot(
            connection: peerConnection,
            profile: bot,
            targetState: state,
            installId: roster.installId,
          ),
        );
      }
      return PeerDiscoveryResult(
        connection: peerConnection,
        bots: List<DiscoveredPeerBot>.unmodifiable(discovered),
        installId: roster.installId,
      );
    } finally {
      session.close();
    }
  }

  /// Mints a room-scoped grant on [peerConnection] (`groups.peer.invite`) and
  /// binds it on [homeTarget] (`groups.peer.register`).
  ///
  /// Callers MUST obtain explicit user confirmation before invoking this
  /// method. Enforces exact `(authority_gateway_id, authority_epoch)`, catalog
  /// digest, endpoint URL validation, and revokes the grant if the room
  /// disbanded during registration.
  Future<RoomPeerRegistration> seatPeerMember({
    required WorkspaceTarget homeTarget,
    required RoomSummary room,
    required RoomMember member,
    required SavedConnection peerConnection,
    bool alreadyJoined = false,
  }) async {
    _checkNotSameGateway(peerConnection);
    homeTarget.checkCurrent();
    if (!peerConnection.isSnapshotCurrent) {
      throw const WorkspaceException(WorkspaceFailure.stale);
    }
    final pinInstall = member.peerInstallationId;
    final pinDigest = member.peerCapabilityDigest;
    final pinProfile = member.peerProfile;
    if (!member.isPeer ||
        pinInstall == null ||
        pinDigest == null ||
        pinProfile == null ||
        room.authorityGatewayId.isEmpty ||
        room.authorityEpoch < 1) {
      throw const PeerJoinException('peer_gateway_changed');
    }

    // Re-read home room state before minting any grant on the peer gateway
    // (stale authority/disband fence, `canonical-group-peers.ts:371-380`).
    final preState = await homeTarget.roomState(
      room.roomId,
      includeDisbanded: true,
    );
    homeTarget.checkCurrent();
    if (!peerConnection.isSnapshotCurrent) {
      throw const WorkspaceException(WorkspaceFailure.stale);
    }
    if (preState.room.disbanded ||
        preState.room.authorityGatewayId != room.authorityGatewayId ||
        preState.room.authorityEpoch != room.authorityEpoch) {
      throw const PeerJoinException('room_ended');
    }

    final peerEpoch = peerConnection.snapshotEpoch;
    final session = _openPeerSession(peerConnection);
    try {
      final peerTarget = await session.bindTarget();
      homeTarget.checkCurrent();
      if (!ConnectionMutationBarrier.isCurrent(peerConnection.id, peerEpoch)) {
        throw const WorkspaceException(WorkspaceFailure.stale);
      }

      // Live capability check on the selected peer connection.
      final peerCaps = await peerTarget.roomCapabilities(profile: pinProfile);
      homeTarget.checkCurrent();
      final evaluated = evaluatePeerTarget(peerCaps, pinProfile);
      if (evaluated.gateway != pinInstall) {
        throw const PeerJoinException('peer_connection_missing');
      }
      if (!evaluated.ready) {
        throw PeerJoinException(evaluated.reason ?? 'room_link_unavailable');
      }
      if (evaluated.catalogDigest != pinDigest) {
        throw const PeerJoinException('peer_gateway_changed');
      }

      // Mint grant on PEER gateway ONLY.
      final invitation = await peerTarget.roomPeerInvite(
        roomId: room.roomId,
        homeInstallId: room.authorityGatewayId,
        authorityGatewayId: room.authorityGatewayId,
        authorityEpoch: room.authorityEpoch,
        memberId: member.memberId,
        targetProfile: pinProfile,
        ttlSeconds: roomPeerGrantTtlSeconds,
        statusTtlSeconds: evaluated.renewal
            ? roomPeerRenewalHorizonSeconds
            : null,
      );
      homeTarget.checkCurrent();

      // Strict identity & endpoint validation before passing grant to home
      // (`canonical-group-peers.ts:194-199`).
      final catalogEndpoint = invitation.catalog['endpoint'];
      final catalogUrl = catalogEndpoint is Map
          ? (catalogEndpoint['url'] as String? ?? '').trim()
          : '';
      if (invitation.grant.isEmpty ||
          invitation.targetProfile != pinProfile ||
          invitation.catalog['installation_id'] != pinInstall ||
          invitation.catalog['catalog_digest'] != pinDigest ||
          catalogUrl.isEmpty ||
          invitation.endpointUrl != catalogUrl) {
        throw const PeerJoinException('peer_gateway_changed');
      }
      final validatedEndpoint = validateRoomLinkUrl(invitation.endpointUrl);

      try {
        final receipt = await homeTarget.roomPeerRegister(
          roomId: room.roomId,
          memberId: member.memberId,
          targetUrl: validatedEndpoint.url,
          targetProfile: invitation.targetProfile,
          grant: invitation.grant,
          catalog: invitation.catalog,
        );
        if (!receipt.registered || receipt.targetInstallId != pinInstall) {
          throw const PeerJoinException('registration_unconfirmed');
        }
        return receipt;
      } catch (error) {
        // Check if room ended while registration was in flight -> revoke grant
        // at peer so no authority outlives a disbanded room.
        RoomReadResult? postState;
        try {
          postState = await homeTarget.roomState(
            room.roomId,
            includeDisbanded: true,
          );
        } catch (_) {
          postState = null;
        }
        final sameRoom =
            postState != null &&
            postState.room.roomId == room.roomId &&
            postState.room.authorityGatewayId == room.authorityGatewayId &&
            postState.room.authorityEpoch == room.authorityEpoch;
        if (sameRoom && postState.room.disbanded) {
          try {
            await peerTarget.roomPeerRevoke(
              grant: invitation.grant,
              targetProfile: pinProfile,
            );
          } catch (_) {
            // Best-effort revoke; surface the register failure.
          }
          rethrow;
        }
        // Transport failure (not a typed RPC refusal): for a first join, a live
        // `ready` peer_route proves the grant landed.
        if (error is! RoomRefusal && error is! PeerJoinException) {
          if (!alreadyJoined && sameRoom) {
            final routes = postState.driverStatus?.peerRoutes ?? const [];
            final liveStatus = peerMemberStates([
              member,
            ], routes).firstOrNull?.status;
            if (liveStatus == 'ready') {
              return RoomPeerRegistration(
                registered: true,
                mode: 'direct',
                transportSecurity: validatedEndpoint.transportSecurity,
                targetInstallId: pinInstall,
                targetProfile: pinProfile,
              );
            }
          }
          throw const PeerJoinException('registration_unconfirmed');
        }
        rethrow;
      }
    } finally {
      session.close();
    }
  }

  /// Creates a cross-machine room on [homeTarget] with pinned peer members and
  /// seats each peer member through its own isolated peer client.
  ///
  /// Uses [intent] so a retry after an uncertain network drop reuses the exact
  /// same `room_id`. Returns any peer members that failed to seat in
  /// `unjoined` so the user can retry them individually in the room.
  Future<CrossMachineRoomCreateResult> createRoomWithPeers({
    required WorkspaceTarget homeTarget,
    required String name,
    required List<RoomMember> localMembers,
    required List<DiscoveredPeerBot> peerBots,
    required CrossMachineRoomCreationIntent intent,
    String Function()? generateRoomId,
  }) async {
    homeTarget.checkCurrent();
    for (final p in peerBots) {
      if (!p.connection.isSnapshotCurrent) {
        throw const WorkspaceException(WorkspaceFailure.stale);
      }
    }
    final built = buildCrossMachineRoster(
      localMembers: localMembers,
      peerBots: peerBots,
    );
    if (!built.isOk) {
      throw PeerJoinException('roster_${built.problem!.name}');
    }
    final intentKey = jsonEncode([
      homeConnection.id,
      name.trim(),
      [
        for (final m in localMembers) m.profile,
        for (final p in peerBots) p.selectionKey,
      ],
    ]);
    final roomId = intent.roomIdFor(
      intentKey,
      generateRoomId ??
          () {
            final slug = _slug(name.trim());
            final suffix = const Uuid().v4().substring(0, 8);
            return slug.isNotEmpty ? 'room-$slug-$suffix' : 'room-$suffix';
          },
    );

    final RoomSummary created;
    try {
      created = await homeTarget.roomCreate(
        roomId: roomId,
        name: name.trim(),
        members: built.members,
      );
      intent.clear();
    } on RoomRefusal {
      intent.clear();
      rethrow;
    } catch (_) {
      intent.markUncertain();
      rethrow;
    }
    homeTarget.checkCurrent();

    // Seat each pinned peer member concurrently across its own peer gateway;
    // partial failures never abort the others and are surfaced in `unjoined`.
    final unjoined = <UnjoinedPeerFailure>[];
    final peerMembers = created.members.where((m) => m.isPeer).toList();
    await Future.wait(
      peerMembers.map((member) async {
        final match = built.peerSeats.where(
          (s) =>
              s.peer.targetState.installationId == member.peerInstallationId &&
              s.peer.targetState.profile == member.peerProfile,
        );
        final seat = match.isNotEmpty ? match.first : null;
        if (seat == null) {
          unjoined.add(
            UnjoinedPeerFailure(
              member: member,
              error: const PeerJoinException('peer_connection_missing'),
            ),
          );
          return;
        }
        try {
          await seatPeerMember(
            homeTarget: homeTarget,
            room: created,
            member: member,
            peerConnection: seat.peer.connection,
          );
        } catch (error) {
          unjoined.add(UnjoinedPeerFailure(member: member, error: error));
        }
      }),
    );

    return CrossMachineRoomCreateResult(
      room: created,
      unjoined: List<UnjoinedPeerFailure>.unmodifiable(unjoined),
    );
  }

  /// Creates a replacement room without [removedMemberId], re-seats any
  /// remaining peer members using [peerConnectionsByInstallation], and disbands
  /// the original room ONLY if every remaining peer joined successfully
  /// (exact Desktop parity: `canonical-group-peers.ts:397-419`).
  ///
  /// Retains the exact replacement `room_id`, `name`, and `members` payload
  /// keyed by `(homeConnection.id, homeProfile, room.roomId, removedMemberId)`
  /// across uncertain create failures (including screen/sheet reopen) until
  /// confirmed success or definitive [RoomRefusal].
  Future<StartRoomWithoutPeerResult> startAgainWithoutPeer({
    required WorkspaceTarget homeTarget,
    required RoomSummary room,
    required String removedMemberId,
    required Map<String, SavedConnection> peerConnectionsByInstallation,
    String? replacementName,
    CrossMachineRoomCreationIntent? intent,
  }) async {
    homeTarget.checkCurrent();
    final remaining = [
      for (final m in room.members)
        if (m.memberId != removedMemberId) m,
    ];
    if (remaining.length < roomMinMembers) {
      throw const PeerJoinException('roster_groupSize');
    }
    for (final member in remaining) {
      if (!member.isPeer) continue;
      final installId = member.peerInstallationId;
      final peerConn = installId != null
          ? peerConnectionsByInstallation[installId]
          : null;
      if (peerConn != null && !peerConn.isSnapshotCurrent) {
        throw const WorkspaceException(WorkspaceFailure.stale);
      }
    }

    final homeProfile = RoomMigrationStore.normalizedProfile(
      homeConnection,
      profile: homeTarget.effectiveProfile,
    );
    final ownerKey = RoomMigrationStore.ownerKeyFor(
      homeConnection,
      profile: homeProfile,
    );
    final attemptKey = jsonEncode([
      ownerKey,
      homeConnection.id,
      homeProfile,
      room.roomId,
      removedMemberId,
    ]);
    final resolvedIntent =
        intent ??
        _startWithoutPeerIntents.putIfAbsent(
          attemptKey,
          CrossMachineRoomCreationIntent.new,
        );
    final nextName = (replacementName ?? '${room.name} (updated)').trim();

    // Restore persisted creation intent across screen/app restarts so an
    // uncertain `groups.create` retry sends the exact same `room_id` & payload.
    CrossMachineRoomCreationPayload? persistedPayload;
    if (intent == null) {
      try {
        persistedPayload = await RoomMigrationStore.readCreationIntent(
          ownerKey: ownerKey,
          attemptKey: attemptKey,
          preferences: _preferences,
        );
      } catch (_) {
        persistedPayload = null;
      }
    }
    homeTarget.checkCurrent();

    final payload = resolvedIntent.payloadFor(
      attemptKey,
      () =>
          persistedPayload ??
          CrossMachineRoomCreationPayload(
            roomId: 'room-${const Uuid().v4().substring(0, 12)}',
            name: nextName,
            members: List<RoomMember>.unmodifiable(remaining),
          ),
    );
    if (intent == null) {
      try {
        await RoomMigrationStore.saveCreationIntent(
          ownerKey: ownerKey,
          attemptKey: attemptKey,
          payload: payload,
          preferences: _preferences,
        );
      } catch (_) {
        // Best-effort local persistence when SharedPreferences is unavailable.
      }
    }
    homeTarget.checkCurrent();

    final RoomSummary replacement;
    try {
      replacement = await homeTarget.roomCreate(
        roomId: payload.roomId,
        name: payload.name,
        members: payload.members,
      );
      resolvedIntent.clear();
      if (intent == null) {
        _startWithoutPeerIntents.remove(attemptKey);
        try {
          await RoomMigrationStore.removeCreationIntent(
            ownerKey: ownerKey,
            attemptKey: attemptKey,
            preferences: _preferences,
          );
        } catch (_) {}
      }
    } on RoomRefusal {
      resolvedIntent.clear();
      if (intent == null) {
        _startWithoutPeerIntents.remove(attemptKey);
        try {
          await RoomMigrationStore.removeCreationIntent(
            ownerKey: ownerKey,
            attemptKey: attemptKey,
            preferences: _preferences,
          );
        } catch (_) {}
      }
      rethrow;
    } catch (_) {
      resolvedIntent.markUncertain();
      rethrow;
    }
    homeTarget.checkCurrent();

    final unjoined = <UnjoinedPeerFailure>[];
    for (final member in replacement.members.where((m) => m.isPeer)) {
      final installId = member.peerInstallationId;
      final peerConn = installId != null
          ? peerConnectionsByInstallation[installId]
          : null;
      if (peerConn == null) {
        unjoined.add(
          UnjoinedPeerFailure(
            member: member,
            error: const PeerJoinException('peer_connection_missing'),
          ),
        );
        continue;
      }
      try {
        await seatPeerMember(
          homeTarget: homeTarget,
          room: replacement,
          member: member,
          peerConnection: peerConn,
        );
      } catch (error) {
        unjoined.add(UnjoinedPeerFailure(member: member, error: error));
      }
    }

    final removedMember = room.members
        .where((m) => m.memberId == removedMemberId)
        .firstOrNull;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final baseRecord = RoomMigrationRecord(
      ownerKey: ownerKey,
      connectionId: homeConnection.id,
      profile: homeProfile,
      homeOrigin: RoomMigrationStore.normalizedHomeOrigin(homeConnection),
      originalRoomId: room.roomId,
      originalRoomName: room.name.isNotEmpty ? room.name : room.roomId,
      originalAuthorityGatewayId: room.authorityGatewayId,
      originalAuthorityEpoch: room.authorityEpoch,
      originalRevision: room.revision,
      originalMemberSignatures: canonicalRoomMemberSignatures(room.members),
      replacementRoomId: replacement.roomId,
      replacementRoomName: replacement.name.isNotEmpty
          ? replacement.name
          : replacement.roomId,
      removedMemberId: removedMemberId,
      removedMemberLabel: removedMember?.title ?? removedMemberId,
      requiredPeers: List<MigrationPeerIdentity>.unmodifiable([
        for (final m in remaining)
          if (m.isPeer) MigrationPeerIdentity.fromRoomMember(m),
      ]),
      cancelId: const Uuid().v4(),
      status: RoomMigrationStatus.active,
      createdAtMs: nowMs,
      updatedAtMs: nowMs,
    );

    var originalDisbanded = false;
    Object? disbandError;
    RoomMigrationRecord? persistedRecord;
    if (unjoined.isEmpty) {
      // Contract note: `groups.disband` (`gateway/session_group_controls.py:47`,
      // `tui_gateway/contracts/groups_bot_relay.py:374-391`) only accepts
      // `room_id`, `cancel_id`, and `profile` (no `expected_revision` or
      // cross-gateway atomicity). If disband fails/drops, preserve provenance
      // in `disbandUncertain` for safe user-confirmed reconciliation.
      try {
        final tombstone = await homeTarget.roomDisband(
          room.roomId,
          cancelId: baseRecord.cancelId,
        );
        originalDisbanded = tombstone.roomId == room.roomId;
      } catch (error) {
        disbandError = error;
      }
      if (!originalDisbanded) {
        persistedRecord = baseRecord.copyWith(
          status: RoomMigrationStatus.disbandUncertain,
          updatedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
        try {
          await RoomMigrationStore.save(
            persistedRecord,
            preferences: _preferences,
          );
        } catch (_) {}
      } else {
        try {
          await RoomMigrationStore.remove(
            homeConnection: homeConnection,
            profile: homeProfile,
            replacementRoomId: replacement.roomId,
            preferences: _preferences,
          );
        } catch (_) {}
      }
    } else {
      persistedRecord = baseRecord;
      try {
        await RoomMigrationStore.save(
          persistedRecord,
          preferences: _preferences,
        );
      } catch (_) {}
    }

    return StartRoomWithoutPeerResult(
      replacementRoom: replacement,
      unjoined: List<UnjoinedPeerFailure>.unmodifiable(unjoined),
      originalDisbanded: originalDisbanded,
      disbandError: disbandError,
      migrationRecord: persistedRecord,
    );
  }

  /// Loads any persisted migration record owned by [homeConnection] and
  /// [homeTarget]'s profile for [replacementRoomId].
  Future<RoomMigrationRecord?> loadMigrationForReplacementRoom({
    required WorkspaceTarget homeTarget,
    required String replacementRoomId,
  }) async {
    homeTarget.checkCurrent();
    final homeProfile = RoomMigrationStore.normalizedProfile(
      homeConnection,
      profile: homeTarget.effectiveProfile,
    );
    try {
      return await RoomMigrationStore.readForReplacementRoom(
        homeConnection: homeConnection,
        profile: homeProfile,
        replacementRoomId: replacementRoomId,
        preferences: _preferences,
      );
    } catch (_) {
      return null;
    }
  }

  /// Loads any persisted migration record owned by [homeConnection] and
  /// [homeTarget]'s profile whose original room is [originalRoomId].
  Future<RoomMigrationRecord?> loadMigrationForOriginalRoom({
    required WorkspaceTarget homeTarget,
    required String originalRoomId,
  }) async {
    homeTarget.checkCurrent();
    final homeProfile = RoomMigrationStore.normalizedProfile(
      homeConnection,
      profile: homeTarget.effectiveProfile,
    );
    try {
      return await RoomMigrationStore.readForOriginalRoom(
        homeConnection: homeConnection,
        profile: homeProfile,
        originalRoomId: originalRoomId,
        preferences: _preferences,
      );
    } catch (_) {
      return null;
    }
  }

  /// Fresh-reads the original room (`include_disbanded: true`) when loading a
  /// replacement room. If a previous user-confirmed disband had an uncertain
  /// outcome (`RoomMigrationStatus.disbandUncertain`) and the server now shows
  /// `disbanded_at != null`, reconciles completion idempotently and clears the
  /// persisted record.
  Future<MigrationOnLoadResult> reconcileMigrationOnLoad({
    required WorkspaceTarget homeTarget,
    required RoomReadResult replacementState,
    required RoomMigrationRecord record,
  }) async {
    homeTarget.checkCurrent();
    final homeProfile = RoomMigrationStore.normalizedProfile(
      homeConnection,
      profile: homeTarget.effectiveProfile,
    );
    final expectedOwnerKey = RoomMigrationStore.ownerKeyFor(
      homeConnection,
      profile: homeProfile,
    );
    if (record.ownerKey != expectedOwnerKey ||
        record.connectionId != homeConnection.id ||
        record.profile != homeProfile) {
      throw const WorkspaceException(WorkspaceFailure.mismatch);
    }
    final readiness = evaluateReplacementReadiness(record, replacementState);
    final originalState = await homeTarget.roomState(
      record.originalRoomId,
      includeDisbanded: true,
    );
    homeTarget.checkCurrent();
    final originalCheck = evaluateOriginalRoomState(record, originalState);
    if (record.status == RoomMigrationStatus.disbandUncertain &&
        originalCheck.isAlreadyDisbanded) {
      await RoomMigrationStore.remove(
        homeConnection: homeConnection,
        profile: homeProfile,
        replacementRoomId: record.replacementRoomId,
        preferences: _preferences,
      );
      return MigrationOnLoadResult(
        reconciledCompleted: true,
        readiness: readiness,
        originalCheck: originalCheck,
      );
    }
    return MigrationOnLoadResult(
      reconciledCompleted: false,
      readiness: readiness,
      originalCheck: originalCheck,
    );
  }

  /// Completes a multi-peer room migration after explicit user confirmation.
  ///
  /// Performs fresh authoritative reads of BOTH the replacement room (proving
  /// all retained peers are in current membership and their server `peer_routes`
  /// are `ready`) AND the original room (`include_disbanded: true`, proving
  /// authority gateway, authority epoch, revision, membership, and non-disbanded
  /// state still match provenance) immediately before calling `groups.disband`.
  ///
  /// **Contract race notice**: Hermes Agent `groups.disband`
  /// (`gateway/session_group_controls.py:47`,
  /// `tui_gateway/contracts/groups_bot_relay.py:374-391`) accepts ONLY
  /// `room_id`, `cancel_id`, and `profile` — it does not support a client
  /// `expected_revision` or `expected_epoch` parameter, and there is no
  /// cross-gateway atomicity. A concurrent change on the home gateway between
  /// the fresh `groups.state` check and `groups.disband` cannot be wire-fenced.
  Future<MigrationCompletionResult> completeRoomMigration({
    required WorkspaceTarget homeTarget,
    required RoomMigrationRecord record,
  }) async {
    try {
      homeTarget.checkCurrent();
    } on WorkspaceException catch (e) {
      return MigrationCompletionResult(
        status: MigrationCompletionStatus.abortedOwnerChanged,
        error: e,
      );
    }
    final homeProfile = RoomMigrationStore.normalizedProfile(
      homeConnection,
      profile: homeTarget.effectiveProfile,
    );
    final expectedOwnerKey = RoomMigrationStore.ownerKeyFor(
      homeConnection,
      profile: homeProfile,
    );
    if (record.ownerKey != expectedOwnerKey ||
        record.connectionId != homeConnection.id ||
        record.profile != homeProfile) {
      return const MigrationCompletionResult(
        status: MigrationCompletionStatus.abortedOwnerChanged,
      );
    }

    final RoomReadResult replacementState;
    try {
      replacementState = await homeTarget.roomState(
        record.replacementRoomId,
        includeDisbanded: true,
      );
      homeTarget.checkCurrent();
    } on WorkspaceException catch (e) {
      return MigrationCompletionResult(
        status: !homeTarget.isCurrent
            ? MigrationCompletionStatus.abortedOwnerChanged
            : MigrationCompletionStatus.uncertain,
        error: e,
      );
    } catch (e) {
      return MigrationCompletionResult(
        status: !homeTarget.isCurrent
            ? MigrationCompletionStatus.abortedOwnerChanged
            : MigrationCompletionStatus.uncertain,
        error: e,
      );
    }

    final readiness = evaluateReplacementReadiness(record, replacementState);
    if (readiness.replacementDisbanded) {
      return MigrationCompletionResult(
        status: MigrationCompletionStatus.abortedReplacementDisbanded,
        readiness: readiness,
      );
    }
    if (!readiness.ready) {
      return MigrationCompletionResult(
        status: MigrationCompletionStatus.abortedReplacementNotReady,
        readiness: readiness,
      );
    }

    final RoomReadResult originalState;
    try {
      originalState = await homeTarget.roomState(
        record.originalRoomId,
        includeDisbanded: true,
      );
      homeTarget.checkCurrent();
    } on WorkspaceException catch (e) {
      return MigrationCompletionResult(
        status: !homeTarget.isCurrent
            ? MigrationCompletionStatus.abortedOwnerChanged
            : MigrationCompletionStatus.uncertain,
        readiness: readiness,
        error: e,
      );
    } catch (e) {
      return MigrationCompletionResult(
        status: !homeTarget.isCurrent
            ? MigrationCompletionStatus.abortedOwnerChanged
            : MigrationCompletionStatus.uncertain,
        readiness: readiness,
        error: e,
      );
    }

    final originalCheck = evaluateOriginalRoomState(record, originalState);
    if (originalCheck.isAlreadyDisbanded) {
      if (record.status == RoomMigrationStatus.disbandUncertain) {
        await RoomMigrationStore.remove(
          homeConnection: homeConnection,
          profile: homeProfile,
          replacementRoomId: record.replacementRoomId,
          preferences: _preferences,
        );
        return MigrationCompletionResult(
          status: MigrationCompletionStatus.completedIdempotently,
          readiness: readiness,
          originalCheck: originalCheck,
        );
      }
      return MigrationCompletionResult(
        status: MigrationCompletionStatus.abortedOriginalAlreadyDisbanded,
        readiness: readiness,
        originalCheck: originalCheck,
      );
    }
    if (originalCheck.hasDrift) {
      return MigrationCompletionResult(
        status: MigrationCompletionStatus.abortedOriginalDrifted,
        readiness: readiness,
        originalCheck: originalCheck,
      );
    }

    // Persist `disbandUncertain` BEFORE sending `groups.disband` so a lost
    // reply, crash, or close/reopen reconciles idempotently with `cancelId`.
    final pendingRecord = record.copyWith(
      status: RoomMigrationStatus.disbandUncertain,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    try {
      await RoomMigrationStore.save(pendingRecord, preferences: _preferences);
    } catch (_) {}

    try {
      homeTarget.checkCurrent();
    } on WorkspaceException catch (e) {
      return MigrationCompletionResult(
        status: MigrationCompletionStatus.abortedOwnerChanged,
        readiness: readiness,
        originalCheck: originalCheck,
        error: e,
      );
    }

    try {
      final tombstone = await homeTarget.roomDisband(
        record.originalRoomId,
        cancelId: record.cancelId,
      );
      if (tombstone.roomId == record.originalRoomId) {
        await RoomMigrationStore.remove(
          homeConnection: homeConnection,
          profile: homeProfile,
          replacementRoomId: record.replacementRoomId,
          preferences: _preferences,
        );
        return MigrationCompletionResult(
          status: tombstone.idempotent
              ? MigrationCompletionStatus.completedIdempotently
              : MigrationCompletionStatus.completed,
          readiness: readiness,
          originalCheck: originalCheck,
          tombstone: tombstone,
        );
      }
      return MigrationCompletionResult(
        status: MigrationCompletionStatus.uncertain,
        readiness: readiness,
        originalCheck: originalCheck,
      );
    } on RoomRefusal catch (e) {
      return MigrationCompletionResult(
        status: MigrationCompletionStatus.refused,
        readiness: readiness,
        originalCheck: originalCheck,
        error: e,
        reasonCode: e.reasonCode,
      );
    } catch (e) {
      if (!homeConnection.isSnapshotCurrent) {
        return MigrationCompletionResult(
          status: MigrationCompletionStatus.abortedOwnerChanged,
          readiness: readiness,
          originalCheck: originalCheck,
          error: e,
        );
      }
      // Handle lost disband reply idempotently via fresh source read when
      // current target remains usable; otherwise preserve `disbandUncertain`
      // so reconnect / reopen reconciles via `reconcileMigrationOnLoad`.
      if (homeTarget.isCurrent) {
        try {
          final postState = await homeTarget.roomState(
            record.originalRoomId,
            includeDisbanded: true,
          );
          homeTarget.checkCurrent();
          if (postState.room.disbanded &&
              postState.room.roomId == record.originalRoomId) {
            await RoomMigrationStore.remove(
              homeConnection: homeConnection,
              profile: homeProfile,
              replacementRoomId: record.replacementRoomId,
              preferences: _preferences,
            );
            return MigrationCompletionResult(
              status: MigrationCompletionStatus.completedIdempotently,
              readiness: readiness,
              originalCheck: evaluateOriginalRoomState(record, postState),
              error: e,
            );
          }
        } catch (_) {
          // Still unreachable or socket replaced: keep `disbandUncertain`.
        }
      }
      return MigrationCompletionResult(
        status: MigrationCompletionStatus.uncertain,
        readiness: readiness,
        originalCheck: originalCheck,
        error: e,
      );
    }
  }

  /// Explicitly abandons local migration tracking without ending the original
  /// room.
  Future<void> abandonRoomMigration({
    required WorkspaceTarget homeTarget,
    required RoomMigrationRecord record,
  }) async {
    homeTarget.checkCurrent();
    final homeProfile = RoomMigrationStore.normalizedProfile(
      homeConnection,
      profile: homeTarget.effectiveProfile,
    );
    final expectedOwnerKey = RoomMigrationStore.ownerKeyFor(
      homeConnection,
      profile: homeProfile,
    );
    if (record.ownerKey != expectedOwnerKey ||
        record.connectionId != homeConnection.id ||
        record.profile != homeProfile) {
      throw const WorkspaceException(WorkspaceFailure.mismatch);
    }
    await RoomMigrationStore.remove(
      homeConnection: homeConnection,
      profile: homeProfile,
      replacementRoomId: record.replacementRoomId,
      preferences: _preferences,
    );
  }
}

// ── Cross-gateway Bot DM relay ───────────────────────────────────────────────

/// Generates a 32-char lowercase hex delivery id matching
/// `bots/live_delivery.py::_delivery_id` (`^[0-9a-f]{32,64}$`).
String generateRelayDeliveryId() => const Uuid().v4().replaceAll('-', '');

/// Outcome of one cross-gateway bot DM delivery or outbox relay attempt.
enum CrossGatewayDmOutcome {
  settled,
  inProgress,
  failed,
  unknownOutcome,
}

/// Result of one `bot_relay.deliver` call with exact receipt metadata.
@immutable
final class CrossGatewayDmResult {
  const CrossGatewayDmResult({
    required this.deliveryId,
    required this.outcome,
    required this.targetConnectionLabel,
    required this.targetProfile,
    this.receipt,
    this.replyText,
    this.errorText,
    this.reasonCode,
  });

  final String deliveryId;
  final CrossGatewayDmOutcome outcome;
  final String targetConnectionLabel;
  final String targetProfile;
  final BotRelayDeliverReceipt? receipt;
  final String? replyText;
  final String? errorText;
  final String? reasonCode;
}

/// Summary of one `bot_relay.roster.sync` exchange between home and peer.
@immutable
final class PeerRosterSyncResult {
  const PeerRosterSyncResult({
    required this.homeAcceptedCount,
    required this.peerAcceptedCount,
    required this.homeAgentCount,
    required this.peerAgentCount,
  });

  final int homeAcceptedCount;
  final int peerAcceptedCount;
  final int homeAgentCount;
  final int peerAgentCount;
}

/// Outcome of one outbox envelope processed during a bounded relay pass.
@immutable
final class OutboxRelayItemResult {
  const OutboxRelayItemResult({
    required this.envelope,
    required this.outcome,
    required this.repliedToSender,
    this.detail,
    this.reasonCode,
  });

  final BotRelayEnvelope envelope;
  final CrossGatewayDmOutcome outcome;
  final bool repliedToSender;
  final String? detail;
  final String? reasonCode;
}

/// Coordinator for explicit cross-gateway Bot DM sending, peer roster sync,
/// and bounded outbox draining (`bot_relay.*`).
///
/// Tracks claimed-but-unACKed envelopes per sender connection and serializes
/// deliveries per `(target_connection, target_profile)` lane so concurrent
/// drains never double-deliver or race the target's turn lock.
final class CrossGatewayBotRelayService {
  CrossGatewayBotRelayService({
    required this.homeConnection,
    PeerGatewaySessionOpener? openPeerSession,
  }) : _openPeerSession = openPeerSession ?? DesktopPeerGatewaySession.new;

  final SavedConnection homeConnection;
  final PeerGatewaySessionOpener _openPeerSession;

  /// Maximum retries when a selected peer gateway is unreachable before
  /// `bot_relay.deliver` is dispatched.
  static const int maxOfflineRetries = 3;

  /// Claimed envelopes retained until terminal `bot_relay.reply` ACK.
  final _pendingBySender = <String, Map<String, BotRelayEnvelope>>{};

  /// Envelope IDs already terminally ACKed to prevent duplicate delivery.
  final _ackedEnvelopeIds = <String>{};

  /// Envelope IDs whose `bot_relay.deliver` outcome was unknown (`ambiguous`
  /// or post-send transport failure): never auto-resent.
  final _unknownOutcomeIds = <String>{};

  /// Bounded attempt count for envelopes whose target peer was offline at dial.
  final _offlineAttempts = <String, int>{};

  /// Per-target delivery lane tails (`targetConnection::targetProfile`).
  final _targetLanes = <String, Future<void>>{};

  void _checkNotSameGateway(SavedConnection peerConnection) {
    if (peerConnection.id == homeConnection.id) {
      throw const PeerJoinException('peer_same_as_home');
    }
    try {
      if (DesktopGatewayClient.normalizedGatewayBaseUrl(peerConnection) ==
          DesktopGatewayClient.normalizedGatewayBaseUrl(homeConnection)) {
        throw const PeerJoinException('peer_same_as_home');
      }
    } on ArgumentError {
      throw const PeerJoinException('peer_connection_invalid');
    }
  }

  /// Sends one identified DM (`bot_relay.deliver`) from [senderProfile] on
  /// [homeConnection] to [targetProfile] on the explicitly selected
  /// [peerConnection] ONLY.
  ///
  /// Never resends on ambiguous/unknown receipt or transport failure.
  Future<CrossGatewayDmResult> sendCrossGatewayDm({
    required SavedConnection peerConnection,
    required String senderProfile,
    required String senderHandle,
    required String senderTitle,
    required String targetProfile,
    required String body,
    required bool Function() homeStillCurrent,
    String? deliveryId,
  }) async {
    _checkNotSameGateway(peerConnection);
    final trimmedBody = body.trim();
    if (trimmedBody.isEmpty || targetProfile.trim().isEmpty) {
      throw const WorkspaceException(WorkspaceFailure.invalid);
    }
    if (!homeStillCurrent() || !peerConnection.isSnapshotCurrent) {
      throw const WorkspaceException(WorkspaceFailure.stale);
    }
    final id = deliveryId ?? generateRelayDeliveryId();
    final peerLabel = peerConnection.label.trim().isNotEmpty
        ? peerConnection.label.trim()
        : peerConnection.id;
    final cleanHandle = senderHandle.trim().replaceFirst(RegExp('^@'), '');
    final displaySender = senderTitle.trim().isNotEmpty
        ? senderTitle.trim()
        : senderProfile;
    final stampedMessage =
        'Message from 🤖 $displaySender (@${cleanHandle.isEmpty ? senderProfile : cleanHandle}): $trimmedBody';

    final peerEpoch = peerConnection.snapshotEpoch;
    final session = _openPeerSession(peerConnection);
    try {
      final peerTarget = await session.bindTarget();
      if (!homeStillCurrent() ||
          !ConnectionMutationBarrier.isCurrent(peerConnection.id, peerEpoch)) {
        throw const WorkspaceException(WorkspaceFailure.stale);
      }
      final receipt = await peerTarget.botRelayDeliver(
        deliveryId: id,
        targetProfile: targetProfile.trim(),
        message: stampedMessage,
        fromProfile: senderProfile.trim(),
        fromHandle: cleanHandle.isEmpty ? senderProfile.trim() : cleanHandle,
        fromConnection: homeConnection.id,
      );
      return _classifyReceipt(
        deliveryId: id,
        receipt: receipt,
        targetConnectionLabel: peerLabel,
        targetProfile: targetProfile.trim(),
      );
    } on BotRelayRefusal catch (e) {
      final reason = e.reasonCode?.trim() ?? '';
      // A transport-boundary `runtime_unavailable` or untyped failure cannot
      // prove nothing was admitted -> unknown outcome, never auto-resend.
      if (reason.isEmpty || reason == 'runtime_unavailable') {
        return CrossGatewayDmResult(
          deliveryId: id,
          outcome: CrossGatewayDmOutcome.unknownOutcome,
          targetConnectionLabel: peerLabel,
          targetProfile: targetProfile.trim(),
          errorText: e.message,
          reasonCode: reason.isEmpty ? 'unknown_outcome' : reason,
        );
      }
      return CrossGatewayDmResult(
        deliveryId: id,
        outcome: CrossGatewayDmOutcome.failed,
        targetConnectionLabel: peerLabel,
        targetProfile: targetProfile.trim(),
        errorText: e.message,
        reasonCode: reason,
      );
    } on WorkspaceException {
      rethrow;
    } catch (e) {
      // Transport drop after dial: outcome is unknown — do not auto-resend.
      return CrossGatewayDmResult(
        deliveryId: id,
        outcome: CrossGatewayDmOutcome.unknownOutcome,
        targetConnectionLabel: peerLabel,
        targetProfile: targetProfile.trim(),
        errorText: '$e',
        reasonCode: 'unknown_outcome',
      );
    } finally {
      session.close();
    }
  }

  /// Fails closed rather than issuing a destructive pairwise
  /// `bot_relay.roster.sync`.
  ///
  /// Pinned Hermes Agent gateways (`tui_gateway/contracts/groups_bot_relay.py`,
  /// `bots/relay.py:137-145`) expose only a gateway-wide replacement RPC
  /// (`bot_relay.roster.sync`) with no remote roster read or merge contract.
  /// Pushing a pairwise roster on mobile would overwrite rows written by other
  /// clients or healthy peers on both recipients.
  Future<PeerRosterSyncResult> syncPeerRosters({
    required WorkspaceTarget homeTarget,
    required SavedConnection peerConnection,
  }) async {
    _checkNotSameGateway(peerConnection);
    homeTarget.checkCurrent();
    if (!peerConnection.isSnapshotCurrent) {
      throw const WorkspaceException(WorkspaceFailure.stale);
    }
    throw const WorkspaceException(WorkspaceFailure.unsupported);
  }

  /// Runs one bounded outbox drain pass on [homeTarget]
  /// (`bot_relay.outbox.drain`), delivering each claimed envelope whose
  /// `target_connection` matches an entry in [selectedPeers] over that peer's
  /// isolated client (`bot_relay.deliver`), and posting terminal replies back
  /// via `bot_relay.reply`.
  ///
  /// Envelopes with the same `(target_connection, target_profile)` execute
  /// serially; ambiguous/transport errors are retained without auto-resending,
  /// and already-ACKed envelopes never ride twice.
  Future<List<OutboxRelayItemResult>> drainAndRelayOutbox({
    required WorkspaceTarget homeTarget,
    required List<SavedConnection> selectedPeers,
  }) async {
    homeTarget.checkCurrent();
    final peersById = <String, SavedConnection>{
      for (final p in selectedPeers)
        if (p.id != homeConnection.id) p.id: p,
    };
    for (final peer in peersById.values) {
      if (!peer.isSnapshotCurrent) {
        throw const WorkspaceException(WorkspaceFailure.stale);
      }
    }

    final drained = await homeTarget.botRelayOutboxDrain();
    homeTarget.checkCurrent();

    final pending = _pendingBySender.putIfAbsent(
      homeConnection.id,
      () => <String, BotRelayEnvelope>{},
    );
    for (final env in drained) {
      if (!_ackedEnvelopeIds.contains(env.id) &&
          !_unknownOutcomeIds.contains(env.id) &&
          !pending.containsKey(env.id)) {
        pending[env.id] = env;
      }
    }

    final batch = pending.values.toList(growable: false);
    if (batch.isEmpty) return const [];

    final results = <OutboxRelayItemResult>[];
    final futures = <Future<void>>[];

    for (final env in batch) {
      // Retain envelopes targeting unselected connections untouched without
      // posting a terminal reply or consuming offline retry budget.
      if (!peersById.containsKey(env.targetConnection)) continue;
      final laneKey = '${env.targetConnection}::${env.targetProfile}';
      final prev = _targetLanes[laneKey] ?? Future<void>.value();
      late Future<void> next;
      next = prev.then((_) async {
        final item = await _deliverClaimedEnvelope(
          homeTarget: homeTarget,
          envelope: env,
          peersById: peersById,
          pending: pending,
        );
        if (item != null) results.add(item);
      });
      _targetLanes[laneKey] = next;
      futures.add(
        next.whenComplete(() {
          if (identical(_targetLanes[laneKey], next)) {
            _targetLanes.remove(laneKey);
          }
        }),
      );
    }

    await Future.wait(futures);
    return List<OutboxRelayItemResult>.unmodifiable(results);
  }

  Future<OutboxRelayItemResult?> _deliverClaimedEnvelope({
    required WorkspaceTarget homeTarget,
    required BotRelayEnvelope envelope,
    required Map<String, SavedConnection> peersById,
    required Map<String, BotRelayEnvelope> pending,
  }) async {
    if (_ackedEnvelopeIds.contains(envelope.id) ||
        _unknownOutcomeIds.contains(envelope.id) ||
        !pending.containsKey(envelope.id)) {
      return null;
    }
    if (!homeTarget.isCurrent) return null;

    Future<bool> postReply({
      String? reply,
      String? error,
      String? reason,
    }) async {
      try {
        final ok = await homeTarget.botRelayReply(
          deliveryId: envelope.id,
          reply: reply,
          error: error,
          reason: reason,
        );
        if (ok) {
          pending.remove(envelope.id);
          _offlineAttempts.remove(envelope.id);
          _ackedEnvelopeIds.add(envelope.id);
        }
        return ok;
      } catch (_) {
        return false;
      }
    }

    final targetPeer = peersById[envelope.targetConnection];
    if (targetPeer == null) {
      return null;
    }
    if (!targetPeer.isSnapshotCurrent) {
      return OutboxRelayItemResult(
        envelope: envelope,
        outcome: CrossGatewayDmOutcome.unknownOutcome,
        repliedToSender: false,
        reasonCode: 'stale',
      );
    }

    final peerEpoch = targetPeer.snapshotEpoch;
    final session = _openPeerSession(targetPeer);
    var deliverDispatched = false;
    try {
      final peerTarget = await session.bindTarget();
      if (!homeTarget.isCurrent ||
          !ConnectionMutationBarrier.isCurrent(targetPeer.id, peerEpoch)) {
        return OutboxRelayItemResult(
          envelope: envelope,
          outcome: CrossGatewayDmOutcome.unknownOutcome,
          repliedToSender: false,
          reasonCode: 'stale',
        );
      }
      deliverDispatched = true;
      final receipt = await peerTarget.botRelayDeliver(
        deliveryId: envelope.id,
        targetProfile: envelope.targetProfile,
        message: envelope.message,
        fromProfile: envelope.fromProfile,
        fromHandle: envelope.fromHandle,
        fromConnection: homeConnection.id,
      );

      // Exact Desktop `settleRelayDelivery` rule (`relay.ts:680-711`):
      // Only a settled/failed receipt with valid identity for THIS envelope
      // posts back; unknown/ambiguous outcomes never auto-resend.
      if (!receipt.matchesEnvelope(envelope.id)) {
        pending.remove(envelope.id);
        _unknownOutcomeIds.add(envelope.id);
        return OutboxRelayItemResult(
          envelope: envelope,
          outcome: CrossGatewayDmOutcome.unknownOutcome,
          repliedToSender: false,
          reasonCode: 'unknown_outcome',
          detail: 'Delivery identity unavailable; retained for recovery',
        );
      }
      if (receipt.status == 'settled') {
        final acked = await postReply(reply: receipt.reply ?? '');
        return OutboxRelayItemResult(
          envelope: envelope,
          outcome: CrossGatewayDmOutcome.settled,
          repliedToSender: acked,
          detail: receipt.reply,
        );
      }
      if (receipt.status == 'failed') {
        final acked = await postReply(
          error: receipt.error ?? receipt.reply ?? 'delivery failed',
          reason: receipt.reason,
        );
        return OutboxRelayItemResult(
          envelope: envelope,
          outcome: CrossGatewayDmOutcome.failed,
          repliedToSender: acked,
          detail: receipt.error ?? receipt.reply,
          reasonCode: receipt.reason,
        );
      }
      if (receipt.status == 'ambiguous') {
        pending.remove(envelope.id);
        _unknownOutcomeIds.add(envelope.id);
        return OutboxRelayItemResult(
          envelope: envelope,
          outcome: CrossGatewayDmOutcome.unknownOutcome,
          repliedToSender: false,
          reasonCode: 'unknown_outcome',
        );
      }
      return OutboxRelayItemResult(
        envelope: envelope,
        outcome: CrossGatewayDmOutcome.inProgress,
        repliedToSender: false,
        reasonCode: receipt.status,
      );
    } on BotRelayRefusal catch (e) {
      final reason = e.reasonCode?.trim() ?? '';
      if (reason.isEmpty || reason == 'runtime_unavailable') {
        // Transport-boundary refusal may follow an admitted turn: never settle
        // as failed and never auto-resend.
        pending.remove(envelope.id);
        _unknownOutcomeIds.add(envelope.id);
        return OutboxRelayItemResult(
          envelope: envelope,
          outcome: CrossGatewayDmOutcome.unknownOutcome,
          repliedToSender: false,
          detail: e.message,
          reasonCode: reason.isEmpty ? 'unknown_outcome' : reason,
        );
      }
      final acked = await postReply(error: e.message, reason: reason);
      return OutboxRelayItemResult(
        envelope: envelope,
        outcome: CrossGatewayDmOutcome.failed,
        repliedToSender: acked,
        detail: e.message,
        reasonCode: reason,
      );
    } catch (e) {
      if (!deliverDispatched) {
        // Peer was offline before `bot_relay.deliver` was ever dispatched:
        // allow bounded retries up to [maxOfflineRetries], then fail cleanly.
        final attempts = (_offlineAttempts[envelope.id] ?? 0) + 1;
        _offlineAttempts[envelope.id] = attempts;
        if (attempts >= maxOfflineRetries) {
          final acked = await postReply(
            error: 'Peer gateway offline after $attempts attempts: $e',
            reason: 'runtime_offline',
          );
          return OutboxRelayItemResult(
            envelope: envelope,
            outcome: CrossGatewayDmOutcome.failed,
            repliedToSender: acked,
            detail: '$e',
            reasonCode: 'runtime_offline',
          );
        }
        return OutboxRelayItemResult(
          envelope: envelope,
          outcome: CrossGatewayDmOutcome.failed,
          repliedToSender: false,
          detail: '$e',
          reasonCode: 'runtime_offline',
        );
      }
      pending.remove(envelope.id);
      _unknownOutcomeIds.add(envelope.id);
      return OutboxRelayItemResult(
        envelope: envelope,
        outcome: CrossGatewayDmOutcome.unknownOutcome,
        repliedToSender: false,
        detail: '$e',
        reasonCode: 'unknown_outcome',
      );
    } finally {
      session.close();
    }
  }

  static CrossGatewayDmResult _classifyReceipt({
    required String deliveryId,
    required BotRelayDeliverReceipt receipt,
    required String targetConnectionLabel,
    required String targetProfile,
  }) {
    if (!receipt.matchesEnvelope(deliveryId)) {
      return CrossGatewayDmResult(
        deliveryId: deliveryId,
        outcome: CrossGatewayDmOutcome.unknownOutcome,
        targetConnectionLabel: targetConnectionLabel,
        targetProfile: targetProfile,
        receipt: receipt,
        reasonCode: 'unknown_outcome',
      );
    }
    if (receipt.status == 'settled') {
      return CrossGatewayDmResult(
        deliveryId: deliveryId,
        outcome: CrossGatewayDmOutcome.settled,
        targetConnectionLabel: targetConnectionLabel,
        targetProfile: targetProfile,
        receipt: receipt,
        replyText: receipt.reply ?? '',
      );
    }
    if (receipt.status == 'failed') {
      return CrossGatewayDmResult(
        deliveryId: deliveryId,
        outcome: CrossGatewayDmOutcome.failed,
        targetConnectionLabel: targetConnectionLabel,
        targetProfile: targetProfile,
        receipt: receipt,
        errorText: receipt.error ?? receipt.reply ?? 'delivery failed',
        reasonCode: receipt.reason ?? 'unknown',
      );
    }
    if (receipt.status == 'ambiguous') {
      return CrossGatewayDmResult(
        deliveryId: deliveryId,
        outcome: CrossGatewayDmOutcome.unknownOutcome,
        targetConnectionLabel: targetConnectionLabel,
        targetProfile: targetProfile,
        receipt: receipt,
        reasonCode: 'unknown_outcome',
      );
    }
    return CrossGatewayDmResult(
      deliveryId: deliveryId,
      outcome: CrossGatewayDmOutcome.inProgress,
      targetConnectionLabel: targetConnectionLabel,
      targetProfile: targetProfile,
      receipt: receipt,
      reasonCode: receipt.status,
    );
  }
}

/// Persisted dismissed failed delivery IDs (matching Desktop's
/// `teammate-waits.tsx:51-69`).
final class BotDeliveryDismissStore {
  static const _prefsKey = 'ares.bot_delivery.dismissed.v1';

  static Set<String> read(SharedPreferences prefs) {
    final list = prefs.getStringList(_prefsKey);
    return list == null ? const <String>{} : Set<String>.unmodifiable(list);
  }

  static Future<Set<String>> dismiss(
    SharedPreferences prefs,
    String deliveryId,
  ) async {
    final next = {...read(prefs), deliveryId};
    // Cap stored IDs so preferences stay bounded across long lifetimes.
    final bounded = next.length > 200
        ? next.skip(next.length - 200).toList()
        : next.toList();
    await prefs.setStringList(_prefsKey, bounded);
    return Set<String>.unmodifiable(bounded);
  }
}
