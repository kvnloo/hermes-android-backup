import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../services/connection_manager.dart';
import '../services/connection_mutation_barrier.dart';
import 'capability_admin.dart';

/// Top-level catalogue category shown in Discover.
enum DiscoverCategory { skills, plugins }

/// Filter for narrowing Discover entries by server installation state.
enum DiscoverFilterMode { all, available, installed }

/// Distinct load outcomes so UI never conflates empty vs error vs unsupported
/// vs permission denied.
enum DiscoverLoadStatus {
  loading,
  ready,
  empty,
  error,
  unsupported,
  permissionDenied,
}

/// Where the plugin discovery catalogue came from.
enum DiscoverPluginCatalogSource { none, gateway, desktopPublicFeed }

/// Authoritative owner/account/profile/epoch snapshot for Discover requests.
///
/// Any change in gateway instance, connection id, base URL, profile, auth/header
/// fingerprint, or [ConnectionMutationBarrier] epoch invalidates in-flight
/// callbacks and closes pending detail/confirmation UI.
@immutable
class DiscoverOwnerSnapshot {
  const DiscoverOwnerSnapshot({
    required this.connectionId,
    required this.label,
    required this.baseUrl,
    required this.profile,
    required this.authFingerprint,
    required this.gatewayIdentity,
    required this.barrierEpoch,
  });

  factory DiscoverOwnerSnapshot.fromConnection(
    SavedConnection connection, {
    Object? gatewayIdentity,
    String? profileOverride,
  }) {
    final profile = (profileOverride ?? connection.gatewayProfile)?.trim();
    return DiscoverOwnerSnapshot(
      connectionId: connection.id,
      label: connection.label.trim().isEmpty
          ? connection.host
          : connection.label.trim(),
      baseUrl: connection.baseUrl,
      profile: (profile == null || profile.isEmpty) ? null : profile,
      authFingerprint: _authFingerprint(connection),
      gatewayIdentity: gatewayIdentity,
      barrierEpoch: ConnectionMutationBarrier.capture(connection.id),
    );
  }

  factory DiscoverOwnerSnapshot.fallback({
    String? profile,
    Object? gatewayIdentity,
  }) {
    final cleanProfile = profile?.trim();
    return DiscoverOwnerSnapshot(
      connectionId: 'local-admin',
      label: 'Gateway',
      baseUrl: '',
      profile: (cleanProfile == null || cleanProfile.isEmpty)
          ? null
          : cleanProfile,
      authFingerprint: '',
      gatewayIdentity: gatewayIdentity,
      barrierEpoch: null,
    );
  }

  final String connectionId;
  final String label;
  final String baseUrl;
  final String? profile;
  final String authFingerprint;
  final Object? gatewayIdentity;
  final Object? barrierEpoch;

  String get targetLabel {
    final p = profile?.trim();
    return (p != null && p.isNotEmpty) ? '$label · $p' : label;
  }

  bool sameTargetAs(DiscoverOwnerSnapshot other) =>
      connectionId == other.connectionId &&
      baseUrl == other.baseUrl &&
      profile == other.profile &&
      authFingerprint == other.authFingerprint &&
      identical(gatewayIdentity, other.gatewayIdentity);

  bool isBarrierCurrent() {
    if (barrierEpoch == null &&
        !ConnectionMutationBarrier.isPending(connectionId)) {
      return ConnectionMutationBarrier.capture(connectionId) == null;
    }
    return ConnectionMutationBarrier.isCurrent(connectionId, barrierEpoch);
  }

  static String _authFingerprint(SavedConnection c) {
    final headers = c.customHeaders.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final headerDigest = [
      for (final e in headers) '${e.key}=${e.value}',
    ].join('\n');
    return '${Object.hashAll([c.apiKey, c.dashboardUsername, c.dashboardPassword, c.singleLoginUrl, c.clientCertificate?.label, c.clientCertificate?.certificatePemPath, c.clientCertificate?.privateKeyPemPath, c.desktopGatewayUrl, c.dashboardPortOverride, c.dashboardProxied, c.signInMethod, c.deploymentToken, headerDigest])}';
  }
}

/// Post-install/activation summary returned by the gateway so the UI reports
/// installed vs enabled vs setup-needed vs restart-required honestly.
class DiscoverPostInstallNote {
  const DiscoverPostInstallNote({
    required this.itemName,
    required this.enabled,
    this.restartRequired = false,
    this.gatewayReloaded = false,
    this.missingEnv = const [],
    this.knownIssues = const [],
    this.warnings = const [],
    this.missingDependencies = const [],
    this.liveSkills = const [],
    this.liveMcpServers = const [],
    this.deferredKinds = const [],
  });

  final String itemName;
  final bool enabled;
  final bool restartRequired;
  final bool gatewayReloaded;
  final List<String> missingEnv;
  final List<String> knownIssues;
  final List<String> warnings;
  final List<String> missingDependencies;
  final List<String> liveSkills;
  final List<String> liveMcpServers;
  final List<String> deferredKinds;

  bool get needsSetup => missingEnv.isNotEmpty || knownIssues.isNotEmpty;
}

/// Unified view item for a Discover skill row (hub entry and/or installed skill).
class DiscoverSkillItem {
  const DiscoverSkillItem({
    required this.name,
    required this.description,
    required this.source,
    required this.identifier,
    required this.trustLevel,
    this.category,
    this.repo,
    this.tags = const [],
    this.installedRecord,
    this.installedByHubId = false,
    this.updateAvailable = false,
    this.isFeatured = false,
  });

  final String name;
  final String description;
  final String source;
  final String identifier;
  final String trustLevel;
  final String? category;
  final String? repo;
  final List<String> tags;
  final SkillRecord? installedRecord;
  final bool installedByHubId;
  final bool updateAvailable;
  final bool isFeatured;

  bool get installed => installedRecord != null || installedByHubId;
  bool get enabled => installedRecord?.enabled ?? false;
  bool get locked => installedRecord?.locked ?? false;
  bool get editable => installedRecord?.editable ?? false;
  bool get hubUninstallable => installedRecord?.provenance == 'hub';
  String get keyId =>
      identifier.isNotEmpty ? 'skill:$identifier' : 'skill:$name';
}

/// Unified view item for a Discover plugin row (catalogue entry and/or
/// installed plugin).
class DiscoverPluginItem {
  const DiscoverPluginItem({
    required this.name,
    required this.title,
    required this.description,
    required this.tier,
    required this.category,
    this.repo = '',
    this.sha = '',
    this.subdir = '',
    this.maintainer = '',
    this.version = '',
    this.requiresHermes = '',
    this.docsUrl = '',
    this.platforms = const [],
    this.providesTools = const [],
    this.providesHooks = const [],
    this.providesMiddleware = const [],
    this.requiresEnv = const [],
    this.knownIssues = const [],
    this.installedRecord,
    this.catalogReportedInstalled = false,
    this.installedSha,
    this.catalogUpdateAvailable = false,
    this.restartRequired = false,
    this.postInstallNote,
  });

  final String name;
  final String title;
  final String description;
  final String tier;
  final String category;
  final String repo;
  final String sha;
  final String subdir;
  final String maintainer;
  final String version;
  final String requiresHermes;
  final String docsUrl;
  final List<String> platforms;
  final List<String> providesTools;
  final List<String> providesHooks;
  final List<String> providesMiddleware;
  final List<String> requiresEnv;
  final List<String> knownIssues;
  final PluginRecord? installedRecord;
  final bool catalogReportedInstalled;
  final String? installedSha;
  final bool catalogUpdateAvailable;
  final bool restartRequired;
  final DiscoverPostInstallNote? postInstallNote;

  String get displayName => title.trim().isNotEmpty ? title.trim() : name;
  bool get installed => installedRecord != null || catalogReportedInstalled;
  bool get enabled => installedRecord?.enabled ?? false;
  bool get updateAvailable =>
      (installedRecord?.updateAvailable ?? false) || catalogUpdateAvailable;
  bool get removable => installedRecord?.removable ?? false;
  bool get needsSetup =>
      (installedRecord?.missingRequiredSettings.isNotEmpty ?? false) ||
      (installedRecord?.servers.any((s) => s.state != 'connected') ?? false) ||
      (postInstallNote?.missingEnv.isNotEmpty ?? false);
  String get installIdentifier => subdir.isNotEmpty ? '$repo#$subdir' : repo;
  String get keyId => 'plugin:$name';
}

/// Result of fetching Desktop's canonical static plugin feed.
typedef DiscoverPublicPluginFeedFetcher = Future<PluginCatalogFeed> Function();

/// Validates a catalog JSON body without gateway auth.
PluginCatalogFeed parseDiscoverPublicPluginsBody(String rawBody) {
  final decoded = jsonDecode(rawBody);
  return CapabilityAdmin.parsePublicPluginsJson(decoded);
}
