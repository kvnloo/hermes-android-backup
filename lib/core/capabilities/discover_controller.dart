import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../services/connection_mutation_barrier.dart';
import 'capability_admin.dart';
import 'discover_models.dart';

/// Canonical Desktop public plugin catalogue URL
/// (`apps/desktop/src/app/capabilities/catalog/catalog-data.ts:60`,
/// `website/scripts/extract-plugins.py`).
final Uri desktopPublicPluginsCatalogUri = Uri.parse(
  'https://nousresearch.github.io/hermes-agent/docs/api/plugins.json',
);

/// Default unauthenticated fetcher for Desktop's canonical public plugin feed.
/// Sends NO gateway credentials, cookies, client certificates, or custom
/// headers.
Future<PluginCatalogFeed> defaultDesktopPublicPluginFeedFetcher() async {
  final client = http.Client();
  try {
    final request = http.Request('GET', desktopPublicPluginsCatalogUri);
    final streamed = await client
        .send(request)
        .timeout(const Duration(seconds: 15));
    final response = await http.Response.fromStream(streamed);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw CapabilityException(
        'Public plugin catalog HTTP ${response.statusCode}',
        statusCode: response.statusCode,
      );
    }
    return parseDiscoverPublicPluginsBody(response.body);
  } finally {
    client.close();
  }
}

/// Shared state controller for the reachable Discover Skills & Plugins page.
///
/// Owns category/source/status filtering, fresh server inventory
/// reconciliation, single-flight mutation locking, lost-reply reconciliation,
/// and strict owner/account/profile/barrier epoch fencing.
class DiscoverController extends ChangeNotifier {
  DiscoverController({
    required this._admin,
    required this._owner,
    DiscoverCategory initialCategory = DiscoverCategory.skills,
    DiscoverPublicPluginFeedFetcher? publicPluginFeedFetcher,
    this.onOwnerInvalidated,
  }) : _category = initialCategory,
       _publicPluginFeedFetcher =
           publicPluginFeedFetcher ?? defaultDesktopPublicPluginFeedFetcher {
    ConnectionMutationBarrier.addListener(_onBarrierChanged);
  }

  CapabilityAdmin _admin;
  DiscoverOwnerSnapshot _owner;
  DiscoverPublicPluginFeedFetcher _publicPluginFeedFetcher;

  /// Invoked when the bound gateway/account/profile/barrier epoch changes so
  /// any open detail sheet or confirmation dialog closes immediately.
  VoidCallback? onOwnerInvalidated;

  bool _disposed = false;
  int _epoch = 0;

  DiscoverCategory _category;
  DiscoverFilterMode _filter = DiscoverFilterMode.all;
  String _query = '';
  String _selectedSkillSource = 'all';
  String _selectedPluginTier = 'all';
  String _selectedPluginCategory = 'all';

  // Skills state
  DiscoverLoadStatus _skillsInstalledStatus = DiscoverLoadStatus.loading;
  String? _skillsInstalledError;
  List<SkillRecord> _installedSkills = const [];

  DiscoverLoadStatus _skillsCatalogueStatus = DiscoverLoadStatus.loading;
  String? _skillsCatalogueError;
  List<SkillHubEntry> _officialSkills = const [];
  SkillHubSourcesCatalog? _sourcesCatalog;
  bool _officialSupported = true;
  bool _sourcesSupported = true;
  bool _searchSupported = true;
  bool _previewSupported = true;

  bool _searchingSkills = false;
  bool _hasSearchedSkills = false;
  DiscoverLoadStatus _skillSearchStatus = DiscoverLoadStatus.ready;
  String? _skillSearchError;
  List<SkillHubEntry> _skillSearchResults = const [];
  List<String> _skillSearchTimedOut = const [];

  bool _checkingSkillUpdates = false;
  bool _skillUpdatesChecked = false;
  bool _skillUpdatesSupported = true;
  String? _skillUpdatesError;
  List<SkillHubUpdate> _skillUpdates = const [];

  // Plugins state
  DiscoverLoadStatus _pluginsInstalledStatus = DiscoverLoadStatus.loading;
  String? _pluginsInstalledError;
  List<PluginRecord> _installedPlugins = const [];

  DiscoverLoadStatus _pluginsCatalogueStatus = DiscoverLoadStatus.loading;
  String? _pluginsCatalogueError;
  DiscoverPluginCatalogSource _pluginCatalogSource =
      DiscoverPluginCatalogSource.none;
  List<PluginCatalogEntry> _pluginCatalogEntries = const [];
  List<RemovedPluginEntry> _removedPlugins = const [];
  bool _pluginsLoadedOnce = false;

  bool _checkingPluginUpdates = false;
  bool _pluginUpdatesChecked = false;
  bool _pluginUpdatesSupported = true;
  String? _pluginUpdatesError;
  List<PluginUpdateCheckRow> _pluginCheckRows = const [];

  // Single-flight, lost-reply, restart & post-install tracking (per epoch)
  final Set<String> _inFlightKeys = <String>{};
  final Map<String, String> _uncertainItems = <String, String>{};
  final Map<String, DiscoverPostInstallNote> _postInstallNotes =
      <String, DiscoverPostInstallNote>{};
  final Set<String> _pendingRestartKeys = <String>{};

  CapabilityAdmin get admin => _admin;
  DiscoverOwnerSnapshot get owner => _owner;
  int get epoch => _epoch;

  DiscoverCategory get category => _category;
  DiscoverFilterMode get filter => _filter;
  String get query => _query;
  String get selectedSkillSource => _selectedSkillSource;
  String get selectedPluginTier => _selectedPluginTier;
  String get selectedPluginCategory => _selectedPluginCategory;

  DiscoverLoadStatus get skillsInstalledStatus => _skillsInstalledStatus;
  String? get skillsInstalledError => _skillsInstalledError;
  List<SkillRecord> get installedSkills => _installedSkills;

  DiscoverLoadStatus get skillsCatalogueStatus => _skillsCatalogueStatus;
  String? get skillsCatalogueError => _skillsCatalogueError;
  SkillHubSourcesCatalog? get sourcesCatalog => _sourcesCatalog;
  bool get officialSupported => _officialSupported;
  bool get sourcesSupported => _sourcesSupported;
  bool get searchSupported => _searchSupported;
  bool get previewSupported => _previewSupported;

  bool get searchingSkills => _searchingSkills;
  bool get hasSearchedSkills => _hasSearchedSkills;
  DiscoverLoadStatus get skillSearchStatus => _skillSearchStatus;
  String? get skillSearchError => _skillSearchError;
  List<String> get skillSearchTimedOut => _skillSearchTimedOut;

  bool get checkingSkillUpdates => _checkingSkillUpdates;
  bool get skillUpdatesChecked => _skillUpdatesChecked;
  bool get skillUpdatesSupported => _skillUpdatesSupported;
  String? get skillUpdatesError => _skillUpdatesError;
  List<SkillHubUpdate> get skillUpdates => _skillUpdates;

  DiscoverLoadStatus get pluginsInstalledStatus => _pluginsInstalledStatus;
  String? get pluginsInstalledError => _pluginsInstalledError;
  List<PluginRecord> get installedPlugins => _installedPlugins;

  DiscoverLoadStatus get pluginsCatalogueStatus => _pluginsCatalogueStatus;
  String? get pluginsCatalogueError => _pluginsCatalogueError;
  DiscoverPluginCatalogSource get pluginCatalogSource => _pluginCatalogSource;
  List<RemovedPluginEntry> get removedPlugins => _removedPlugins;

  bool get checkingPluginUpdates => _checkingPluginUpdates;
  bool get pluginUpdatesChecked => _pluginUpdatesChecked;
  bool get pluginUpdatesSupported => _pluginUpdatesSupported;
  String? get pluginUpdatesError => _pluginUpdatesError;
  List<PluginUpdateCheckRow> get pluginCheckRows => _pluginCheckRows;

  Set<String> get pendingRestartKeys =>
      Set<String>.unmodifiable(_pendingRestartKeys);

  bool isItemBusy(String keyId) => _inFlightKeys.contains(keyId);
  String? uncertainMessageFor(String keyId) => _uncertainItems[keyId];
  DiscoverPostInstallNote? postInstallNoteFor(String keyId) =>
      _postInstallNotes[keyId];

  bool isEpochCurrent(int capturedEpoch, DiscoverOwnerSnapshot capturedOwner) =>
      !_disposed &&
      capturedEpoch == _epoch &&
      _owner.sameTargetAs(capturedOwner) &&
      capturedOwner.isBarrierCurrent();

  void _onBarrierChanged() {
    if (_disposed) return;
    if (!_owner.isBarrierCurrent()) {
      _invalidateOwnerState();
    }
  }

  /// Re-binds controller to a new [admin] and/or [nextOwner]. If the target
  /// gateway, profile, credentials/headers, or barrier epoch changed, all old
  /// state and pending modals are invalidated before reloading.
  void updateBinding({
    required CapabilityAdmin admin,
    required DiscoverOwnerSnapshot nextOwner,
    DiscoverPublicPluginFeedFetcher? publicPluginFeedFetcher,
  }) {
    final fetcherChanged =
        publicPluginFeedFetcher != null &&
        publicPluginFeedFetcher != _publicPluginFeedFetcher;
    if (publicPluginFeedFetcher != null) {
      _publicPluginFeedFetcher = publicPluginFeedFetcher;
    }
    final ownerChanged =
        !_owner.sameTargetAs(nextOwner) || !_owner.isBarrierCurrent();
    _admin = admin;
    if (!ownerChanged && !fetcherChanged) {
      _owner = nextOwner;
      return;
    }
    _owner = nextOwner;
    _invalidateOwnerState();
    unawaited(loadInitial());
  }

  void _invalidateOwnerState() {
    _epoch++;
    _inFlightKeys.clear();
    _uncertainItems.clear();
    _postInstallNotes.clear();
    _pendingRestartKeys.clear();

    _skillsInstalledStatus = DiscoverLoadStatus.loading;
    _skillsInstalledError = null;
    _installedSkills = const [];
    _skillsCatalogueStatus = DiscoverLoadStatus.loading;
    _skillsCatalogueError = null;
    _officialSkills = const [];
    _sourcesCatalog = null;
    _officialSupported = true;
    _sourcesSupported = true;
    _searchSupported = true;
    _previewSupported = true;
    _searchingSkills = false;
    _hasSearchedSkills = false;
    _skillSearchStatus = DiscoverLoadStatus.ready;
    _skillSearchError = null;
    _skillSearchResults = const [];
    _skillSearchTimedOut = const [];
    _checkingSkillUpdates = false;
    _skillUpdatesChecked = false;
    _skillUpdatesSupported = true;
    _skillUpdatesError = null;
    _skillUpdates = const [];

    _pluginsInstalledStatus = DiscoverLoadStatus.loading;
    _pluginsInstalledError = null;
    _installedPlugins = const [];
    _pluginsCatalogueStatus = DiscoverLoadStatus.loading;
    _pluginsCatalogueError = null;
    _pluginCatalogSource = DiscoverPluginCatalogSource.none;
    _pluginCatalogEntries = const [];
    _removedPlugins = const [];
    _pluginsLoadedOnce = false;
    _checkingPluginUpdates = false;
    _pluginUpdatesChecked = false;
    _pluginUpdatesSupported = true;
    _pluginUpdatesError = null;
    _pluginCheckRows = const [];

    onOwnerInvalidated?.call();
    _safeNotify();
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _epoch++;
    ConnectionMutationBarrier.removeListener(_onBarrierChanged);
    super.dispose();
  }

  void setCategory(DiscoverCategory next) {
    if (_category == next) return;
    _category = next;
    _safeNotify();
    if (next == DiscoverCategory.plugins && !_pluginsLoadedOnce) {
      unawaited(loadPlugins());
    }
  }

  void setFilter(DiscoverFilterMode next) {
    if (_filter == next) return;
    _filter = next;
    _safeNotify();
  }

  void setQuery(String value) {
    if (_query == value) return;
    _query = value;
    if (value.trim().isEmpty && _hasSearchedSkills) {
      _hasSearchedSkills = false;
      _skillSearchResults = const [];
      _skillSearchTimedOut = const [];
      _skillSearchError = null;
      _skillSearchStatus = DiscoverLoadStatus.ready;
    }
    _safeNotify();
  }

  void setSelectedSkillSource(String sourceId) {
    if (_selectedSkillSource == sourceId) return;
    _selectedSkillSource = sourceId;
    _safeNotify();
  }

  void setSelectedPluginTier(String tier) {
    if (_selectedPluginTier == tier) return;
    _selectedPluginTier = tier;
    _safeNotify();
  }

  void setSelectedPluginCategory(String category) {
    if (_selectedPluginCategory == category) return;
    _selectedPluginCategory = category;
    _safeNotify();
  }

  void clearFilters() {
    _query = '';
    _filter = DiscoverFilterMode.all;
    _selectedSkillSource = 'all';
    _selectedPluginTier = 'all';
    _selectedPluginCategory = 'all';
    _hasSearchedSkills = false;
    _skillSearchResults = const [];
    _skillSearchTimedOut = const [];
    _skillSearchError = null;
    _skillSearchStatus = DiscoverLoadStatus.ready;
    _safeNotify();
  }

  Future<void> loadInitial() async {
    if (_category == DiscoverCategory.skills) {
      await loadSkills();
    } else {
      await loadPlugins();
    }
  }

  Future<void> loadSkills() async {
    await Future.wait([loadSkillsInventory(), loadSkillsCatalogue()]);
  }

  Future<void> loadSkillsInventory() async {
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _skillsInstalledStatus = DiscoverLoadStatus.loading;
    _skillsInstalledError = null;
    _safeNotify();
    try {
      final skills = await _admin.skills();
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _installedSkills = skills;
      _skillsInstalledStatus = skills.isEmpty
          ? DiscoverLoadStatus.empty
          : DiscoverLoadStatus.ready;
      _skillsInstalledError = null;
      _reconcileSkillUncertainStates();
    } catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _skillsInstalledStatus = _classifyError(error);
      _skillsInstalledError = _errorText(error);
    }
    _safeNotify();
  }

  Future<void> loadSkillsCatalogue() async {
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _skillsCatalogueStatus = DiscoverLoadStatus.loading;
    _skillsCatalogueError = null;
    _safeNotify();

    List<SkillHubEntry>? official;
    SkillHubSourcesCatalog? sources;
    Object? firstError;

    try {
      official = await _admin.officialHubSkills();
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _officialSupported = true;
    } catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      if (error is CapabilityException && error.notSupported) {
        _officialSupported = false;
      } else {
        firstError ??= error;
      }
    }

    try {
      sources = await _admin.skillHubSources();
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _sourcesSupported = true;
      final validIds = {'all', for (final s in sources.sources) s.id};
      if (!validIds.contains(_selectedSkillSource)) {
        _selectedSkillSource = 'all';
      }
    } catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      if (error is CapabilityException && error.notSupported) {
        _sourcesSupported = false;
      } else {
        firstError ??= error;
      }
    }

    if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
    if (official != null) _officialSkills = official;
    if (sources != null) _sourcesCatalog = sources;

    if (official == null && sources == null) {
      if (!_officialSupported && !_sourcesSupported) {
        _skillsCatalogueStatus = DiscoverLoadStatus.unsupported;
        _skillsCatalogueError = null;
      } else if (firstError != null) {
        _skillsCatalogueStatus = _classifyError(firstError);
        _skillsCatalogueError = _errorText(firstError);
      } else {
        _skillsCatalogueStatus = DiscoverLoadStatus.empty;
      }
    } else {
      final hasRows =
          _officialSkills.isNotEmpty ||
          (_sourcesCatalog?.featured.isNotEmpty ?? false);
      _skillsCatalogueStatus = hasRows
          ? DiscoverLoadStatus.ready
          : DiscoverLoadStatus.empty;
      if (firstError != null) {
        _skillsCatalogueError = _errorText(firstError);
      }
    }
    _reconcileSkillUncertainStates();
    _safeNotify();
  }

  Future<void> searchSkillsHub(String rawQuery) async {
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    final q = rawQuery.trim();
    _query = rawQuery;
    if (q.isEmpty) {
      _hasSearchedSkills = false;
      _skillSearchResults = const [];
      _skillSearchTimedOut = const [];
      _skillSearchError = null;
      _skillSearchStatus = DiscoverLoadStatus.ready;
      _safeNotify();
      return;
    }
    if (!_searchSupported) {
      _hasSearchedSkills = true;
      _skillSearchStatus = DiscoverLoadStatus.unsupported;
      _safeNotify();
      return;
    }
    _searchingSkills = true;
    _skillSearchError = null;
    _safeNotify();
    try {
      final results = await _admin.searchSkillsHub(
        q,
        source: _selectedSkillSource,
      );
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _searchingSkills = false;
      _hasSearchedSkills = true;
      _skillSearchResults = results.results;
      _skillSearchTimedOut = results.timedOut;
      _skillSearchStatus = results.results.isEmpty
          ? DiscoverLoadStatus.empty
          : DiscoverLoadStatus.ready;
    } catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _searchingSkills = false;
      _hasSearchedSkills = true;
      if (error is CapabilityException && error.notSupported) {
        _searchSupported = false;
        _skillSearchStatus = DiscoverLoadStatus.unsupported;
      } else {
        _skillSearchStatus = _classifyError(error);
        _skillSearchError = _errorText(error);
      }
    }
    _safeNotify();
  }

  Future<void> checkSkillUpdates() async {
    if (_checkingSkillUpdates) return;
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _checkingSkillUpdates = true;
    _skillUpdatesError = null;
    _safeNotify();
    try {
      final updates = await _admin.skillHubUpdates();
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _checkingSkillUpdates = false;
      _skillUpdatesChecked = true;
      _skillUpdatesSupported = true;
      _skillUpdates = updates;
      _skillUpdatesError = null;
    } catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _checkingSkillUpdates = false;
      if (error is CapabilityException && error.notSupported) {
        _skillUpdatesSupported = false;
        _skillUpdatesError = error.message;
      } else {
        _skillUpdatesError = _errorText(error);
      }
    }
    _safeNotify();
  }

  Future<SkillHubPreview?> fetchSkillPreview(String identifier) async {
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    try {
      final preview = await _admin.previewHubSkill(identifier);
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return null;
      return preview;
    } on CapabilityException catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return null;
      if (error.notSupported) {
        _previewSupported = false;
        _safeNotify();
      }
      rethrow;
    }
  }

  Future<HubInstallResult?> installSkill(
    DiscoverSkillItem item, {
    bool force = false,
  }) async {
    final keyId = item.keyId;
    if (_inFlightKeys.contains(keyId)) return null;
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    final ident = item.identifier.trim().isNotEmpty
        ? item.identifier.trim()
        : item.name.trim();
    _inFlightKeys.add(keyId);
    _uncertainItems.remove(keyId);
    _safeNotify();
    try {
      final result = await _admin.installHubSkill(ident, force: force);
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return null;
      if (result.installed) {
        _postInstallNotes[keyId] = DiscoverPostInstallNote(
          itemName: item.name,
          enabled: true,
        );
        await loadSkills();
      } else if (!result.scan.blocked && !result.scan.caution) {
        // Spawned background install: reconcile from server inventory without
        // claiming completion prematurely.
        await loadSkillsInventory();
      }
      return result;
    } catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return null;
      if (_isOutcomeUnknown(error)) {
        _uncertainItems[keyId] = _errorText(error);
        // Safe read-only reconciliation (never retries install!).
        unawaited(loadSkillsInventory());
      }
      rethrow;
    } finally {
      if (isEpochCurrent(capturedEpoch, capturedOwner)) {
        _inFlightKeys.remove(keyId);
        _safeNotify();
      }
    }
  }

  Future<void> setSkillEnabled(DiscoverSkillItem item, bool enabled) async {
    final keyId = item.keyId;
    if (_inFlightKeys.contains(keyId)) return;
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _inFlightKeys.add(keyId);
    _safeNotify();
    try {
      await _admin.setSkillEnabled(item.name, enabled);
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      await loadSkillsInventory();
    } finally {
      if (isEpochCurrent(capturedEpoch, capturedOwner)) {
        _inFlightKeys.remove(keyId);
        _safeNotify();
      }
    }
  }

  Future<void> uninstallSkill(DiscoverSkillItem item) async {
    final keyId = item.keyId;
    if (_inFlightKeys.contains(keyId)) return;
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _inFlightKeys.add(keyId);
    _safeNotify();
    try {
      if (item.hubUninstallable) {
        await _admin.uninstallHubSkill(item.name);
      } else {
        await _admin.archiveSkill(item.name);
      }
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _postInstallNotes.remove(keyId);
      await loadSkills();
    } finally {
      if (isEpochCurrent(capturedEpoch, capturedOwner)) {
        _inFlightKeys.remove(keyId);
        _safeNotify();
      }
    }
  }

  Future<void> updateAllHubSkills() async {
    const keyId = 'skill:__update_all__';
    if (_inFlightKeys.contains(keyId)) return;
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _inFlightKeys.add(keyId);
    _safeNotify();
    try {
      await _admin.updateHubSkills();
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      await loadSkillsInventory();
      await checkSkillUpdates();
    } finally {
      if (isEpochCurrent(capturedEpoch, capturedOwner)) {
        _inFlightKeys.remove(keyId);
        _safeNotify();
      }
    }
  }

  // ── Plugins ───────────────────────────────────────────────────────────────

  Future<void> loadPlugins() async {
    _pluginsLoadedOnce = true;
    await Future.wait([loadPluginsInventory(), loadPluginsCatalogue()]);
  }

  Future<void> loadPluginsInventory() async {
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _pluginsInstalledStatus = DiscoverLoadStatus.loading;
    _pluginsInstalledError = null;
    _safeNotify();
    try {
      final list = await _admin.plugins();
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _installedPlugins = list;
      _pluginsInstalledStatus = list.isEmpty
          ? DiscoverLoadStatus.empty
          : DiscoverLoadStatus.ready;
      _pluginsInstalledError = null;
      _reconcilePluginUncertainStates();
    } catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _pluginsInstalledStatus = _classifyError(error);
      _pluginsInstalledError = _errorText(error);
    }
    _safeNotify();
  }

  Future<void> loadPluginsCatalogue() async {
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _pluginsCatalogueStatus = DiscoverLoadStatus.loading;
    _pluginsCatalogueError = null;
    _safeNotify();

    try {
      final feed = await _admin.dashboardPluginCatalog();
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _pluginCatalogEntries = feed.entries;
      _removedPlugins = feed.removed;
      _pluginCatalogSource = DiscoverPluginCatalogSource.gateway;
      _pluginsCatalogueStatus = feed.entries.isEmpty
          ? DiscoverLoadStatus.empty
          : DiscoverLoadStatus.ready;
      _reconcilePluginUncertainStates();
      _safeNotify();
      return;
    } on CapabilityException catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      if (error.permissionDenied) {
        _pluginsCatalogueStatus = DiscoverLoadStatus.permissionDenied;
        _pluginsCatalogueError = error.message;
        _safeNotify();
        return;
      }
      if (!error.notSupported) {
        _pluginsCatalogueStatus = _classifyError(error);
        _pluginsCatalogueError = error.message;
        _safeNotify();
        return;
      }
    } catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _pluginsCatalogueStatus = _classifyError(error);
      _pluginsCatalogueError = _errorText(error);
      _safeNotify();
      return;
    }

    // Gateway route unsupported (404/405/501): follow Desktop client-side
    // canonical feed (`https://nousresearch.github.io/hermes-agent/docs/api/plugins.json`).
    try {
      final publicFeed = await _publicPluginFeedFetcher();
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _pluginCatalogEntries = publicFeed.entries;
      _pluginCatalogSource = DiscoverPluginCatalogSource.desktopPublicFeed;
      _pluginsCatalogueStatus = publicFeed.entries.isEmpty
          ? DiscoverLoadStatus.empty
          : DiscoverLoadStatus.ready;
      _reconcilePluginUncertainStates();
    } catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _pluginCatalogSource = DiscoverPluginCatalogSource.none;
      _pluginsCatalogueStatus = DiscoverLoadStatus.unsupported;
      _pluginsCatalogueError = _errorText(error);
    }
    _safeNotify();
  }

  /// Checks whether [candidate] matches any kill-list entry returned by the
  /// gateway catalogue.
  RemovedPluginEntry? findRemovedMatch(String candidate) {
    final normalized = candidate.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    for (final entry in _removedPlugins) {
      if (entry.name.trim().toLowerCase() == normalized) return entry;
      if (entry.repo.trim().isNotEmpty &&
          normalized.contains(
            entry.repo.trim().toLowerCase().replaceAll(RegExp(r'\.git$'), ''),
          )) {
        return entry;
      }
    }
    return null;
  }

  Future<PluginInspection> inspectPluginSource(
    String identifier, {
    String? catalogName,
  }) async {
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    final result = await _admin.inspectPlugin(
      identifier,
      catalogName: catalogName,
    );
    if (!isEpochCurrent(capturedEpoch, capturedOwner)) {
      throw const CapabilityException('Selected gateway changed.');
    }
    return result;
  }

  Future<PluginInstallOutcome?> installPlugin({
    String identifier = '',
    String? catalogName,
    String? ref,
    String? inspectedSha,
    bool force = false,
    bool enable = true,
  }) async {
    final cleanCatalog = catalogName?.trim();
    final itemName = (cleanCatalog != null && cleanCatalog.isNotEmpty)
        ? cleanCatalog
        : identifier.trim();
    final keyId = 'plugin:$itemName';
    if (_inFlightKeys.contains(keyId)) return null;

    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _inFlightKeys.add(keyId);
    _uncertainItems.remove(keyId);
    _safeNotify();

    try {
      final outcome = await _admin.installPluginDetailed(
        identifier: identifier,
        catalogName: cleanCatalog,
        ref: ref,
        inspectedSha: inspectedSha,
        force: force,
        enable: enable,
      );
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return null;
      if (outcome.ok) {
        final effectiveName = outcome.pluginName ?? itemName;
        final needsRestart =
            outcome.restartRequired || outcome.missingDependencies.isNotEmpty;
        final note = DiscoverPostInstallNote(
          itemName: effectiveName,
          enabled: outcome.enabled ?? enable,
          restartRequired: needsRestart,
          gatewayReloaded: outcome.gatewayReloaded,
          missingEnv: outcome.missingEnv,
          knownIssues: outcome.knownIssues,
          warnings: outcome.warnings,
          missingDependencies: outcome.missingDependencies,
          liveSkills: outcome.liveSkills,
          liveMcpServers: outcome.liveMcpServers,
          deferredKinds: outcome.deferredKinds,
        );
        await loadPluginsInventory();
        if (!isEpochCurrent(capturedEpoch, capturedOwner)) return null;
        if (needsRestart) {
          _pendingRestartKeys.add(effectiveName);
        }
        _postInstallNotes[keyId] = note;
        _postInstallNotes['plugin:$effectiveName'] = note;
      }
      return outcome;
    } catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return null;
      if (_isOutcomeUnknown(error)) {
        _uncertainItems[keyId] = _errorText(error);
        // Reconcile safely from server inventory; never retry install!
        unawaited(loadPluginsInventory());
      }
      rethrow;
    } finally {
      if (isEpochCurrent(capturedEpoch, capturedOwner)) {
        _inFlightKeys.remove(keyId);
        _safeNotify();
      }
    }
  }

  Future<PluginToggleOutcome?> togglePlugin(
    DiscoverPluginItem item,
    bool enable,
  ) async {
    final record = item.installedRecord;
    final key = record?.key.trim() ?? '';
    final keyId = item.keyId;
    if (_inFlightKeys.contains(keyId)) return null;
    if (key.isEmpty) {
      throw const CapabilityException.reason(
        CapabilityFailure.thisGatewayDidNotGiveThePluginAStableKey,
      );
    }
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _inFlightKeys.add(keyId);
    _safeNotify();
    try {
      final outcome = await _admin.togglePluginDetailed(key, enable);
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return null;
      final needsRestart =
          enable &&
          (outcome.restartRequired || outcome.missingDependencies.isNotEmpty);
      if (needsRestart) {
        _pendingRestartKeys.add(key);
        _pendingRestartKeys.add(item.name);
      } else if (!enable || outcome.gatewayReloaded) {
        _pendingRestartKeys.remove(key);
        _pendingRestartKeys.remove(item.name);
      }
      await loadPluginsInventory();
      return outcome;
    } finally {
      if (isEpochCurrent(capturedEpoch, capturedOwner)) {
        _inFlightKeys.remove(keyId);
        _safeNotify();
      }
    }
  }

  Future<void> removePlugin(DiscoverPluginItem item) async {
    if (!item.removable) return;
    final keyId = item.keyId;
    if (_inFlightKeys.contains(keyId)) return;
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _inFlightKeys.add(keyId);
    _safeNotify();
    try {
      final targetName = item.installedRecord?.name ?? item.name;
      await _admin.removePlugin(targetName);
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _pendingRestartKeys.remove(item.installedRecord?.key);
      _pendingRestartKeys.remove(targetName);
      _pendingRestartKeys.remove(item.name);
      _postInstallNotes.remove(keyId);
      _postInstallNotes.remove('plugin:$targetName');
      await loadPluginsInventory();
    } finally {
      if (isEpochCurrent(capturedEpoch, capturedOwner)) {
        _inFlightKeys.remove(keyId);
        _safeNotify();
      }
    }
  }

  Future<void> checkPluginUpdates() async {
    if (_checkingPluginUpdates) return;
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _checkingPluginUpdates = true;
    _pluginUpdatesError = null;
    _safeNotify();
    try {
      final rows = await _admin.checkPluginUpdates();
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _checkingPluginUpdates = false;
      _pluginUpdatesChecked = true;
      _pluginUpdatesSupported = true;
      _pluginCheckRows = rows;
      _pluginUpdatesError = null;
      await loadPluginsInventory();
    } catch (error) {
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return;
      _checkingPluginUpdates = false;
      if (error is CapabilityException && error.pluginActionUnsupported) {
        _pluginUpdatesSupported = false;
        _pluginUpdatesError = error.message;
      } else {
        _pluginUpdatesError = _errorText(error);
      }
    }
    _safeNotify();
  }

  Future<PluginMutation?> updatePlugin(
    DiscoverPluginItem item, {
    bool force = false,
    bool acceptCapabilities = false,
  }) async {
    final keyId = item.keyId;
    if (_inFlightKeys.contains(keyId)) return null;
    final capturedEpoch = _epoch;
    final capturedOwner = _owner;
    _inFlightKeys.add(keyId);
    _safeNotify();
    try {
      final targetName = item.installedRecord?.name ?? item.name;
      final result = await _admin.updatePlugin(
        targetName,
        force: force,
        acceptCapabilities: acceptCapabilities,
      );
      if (!isEpochCurrent(capturedEpoch, capturedOwner)) return null;
      if (result.ok) {
        await loadPluginsInventory();
      }
      return result;
    } finally {
      if (isEpochCurrent(capturedEpoch, capturedOwner)) {
        _inFlightKeys.remove(keyId);
        _safeNotify();
      }
    }
  }

  // ── Merged view lists ─────────────────────────────────────────────────────

  List<String> get availablePluginCategories {
    final set = <String>{
      for (final e in _pluginCatalogEntries)
        if (e.category.trim().isNotEmpty) e.category.trim(),
    };
    final list = set.toList()..sort();
    return list;
  }

  List<DiscoverSkillItem> buildSkillItems() {
    final installedByName = <String, SkillRecord>{
      for (final s in _installedSkills) s.name: s,
    };
    final installedHubIds = <String>{...?_sourcesCatalog?.installedIdentifiers};
    final updatableNames = <String>{for (final u in _skillUpdates) u.name};
    final updatableIds = <String>{
      for (final u in _skillUpdates)
        if (u.identifier.trim().isNotEmpty) u.identifier.trim(),
    };

    final merged = <String, DiscoverSkillItem>{};

    void addHubEntry(SkillHubEntry entry, {bool featured = false}) {
      final rec = installedByName[entry.name];
      final byId =
          entry.installed ||
          (entry.identifier.isNotEmpty &&
              installedHubIds.contains(entry.identifier));
      final item = DiscoverSkillItem(
        name: entry.name,
        description: entry.description,
        source: entry.source,
        identifier: entry.identifier,
        trustLevel: entry.trustLevel,
        category: entry.category,
        repo: entry.repo,
        tags: entry.tags,
        installedRecord: rec,
        installedByHubId: byId,
        updateAvailable:
            updatableNames.contains(entry.name) ||
            (entry.identifier.isNotEmpty &&
                updatableIds.contains(entry.identifier)),
        isFeatured: featured,
      );
      final mapKey = item.identifier.isNotEmpty
          ? 'id:${item.identifier}'
          : 'name:${item.name}';
      merged[mapKey] = item;
    }

    if (_hasSearchedSkills && _searchSupported) {
      for (final entry in _skillSearchResults) {
        addHubEntry(entry);
      }
    } else {
      for (final entry in _officialSkills) {
        addHubEntry(entry);
      }
      for (final entry
          in _sourcesCatalog?.featured ?? const <SkillHubEntry>[]) {
        addHubEntry(entry, featured: true);
      }
    }

    // Append installed skills not already represented in the catalogue slice.
    final representedNames = <String>{
      for (final item in merged.values) item.name,
    };
    for (final rec in _installedSkills) {
      if (representedNames.contains(rec.name)) continue;
      merged['installed:${rec.name}'] = DiscoverSkillItem(
        name: rec.name,
        description: rec.description,
        source: rec.provenance.isEmpty ? 'installed' : rec.provenance,
        identifier: '',
        trustLevel: rec.provenance,
        installedRecord: rec,
        updateAvailable: updatableNames.contains(rec.name),
      );
    }

    final q = _query.trim().toLowerCase();
    return merged.values.where((item) {
      if (_filter == DiscoverFilterMode.available && item.installed) {
        return false;
      }
      if (_filter == DiscoverFilterMode.installed && !item.installed) {
        return false;
      }
      if (_selectedSkillSource != 'all' &&
          !(_hasSearchedSkills && _searchSupported)) {
        if (item.source != _selectedSkillSource) return false;
      }
      if (q.isNotEmpty && !(_hasSearchedSkills && _searchSupported)) {
        final haystack = [
          item.name,
          item.description,
          item.source,
          item.identifier,
          item.category ?? '',
          ...item.tags,
        ].join(' ').toLowerCase();
        if (!haystack.contains(q)) return false;
      }
      return true;
    }).toList();
  }

  List<DiscoverPluginItem> buildPluginItems() {
    final byCatalogName = <String, PluginRecord>{};
    final byName = <String, PluginRecord>{};
    for (final rec in _installedPlugins) {
      if (rec.catalogName != null && rec.catalogName!.isNotEmpty) {
        byCatalogName[rec.catalogName!] = rec;
      }
      byName[rec.name] = rec;
      if (rec.key.isNotEmpty) byName[rec.key] = rec;
    }

    final checkUpdates = <String, bool>{
      for (final row in _pluginCheckRows)
        if (row.updateAvailable == true) row.name: true,
    };

    final merged = <DiscoverPluginItem>[];
    final matchedInstalled = <PluginRecord>{};

    for (final entry in _pluginCatalogEntries) {
      final rec = byCatalogName[entry.name] ?? byName[entry.name];
      if (rec != null) matchedInstalled.add(rec);
      final restartPending =
          (rec != null &&
              (_pendingRestartKeys.contains(rec.key) ||
                  _pendingRestartKeys.contains(rec.name))) ||
          _pendingRestartKeys.contains(entry.name);
      final note =
          _postInstallNotes['plugin:${entry.name}'] ??
          (rec != null ? _postInstallNotes['plugin:${rec.name}'] : null);
      merged.add(
        DiscoverPluginItem(
          name: entry.name,
          title: entry.title,
          description: entry.description,
          tier: entry.tier,
          category: entry.category,
          repo: entry.repo,
          sha: entry.sha,
          subdir: entry.subdir,
          maintainer: entry.maintainer,
          version: rec?.version.isNotEmpty == true
              ? rec!.version
              : entry.version,
          requiresHermes: entry.requiresHermes,
          docsUrl: entry.docsUrl,
          platforms: entry.platforms,
          providesTools: entry.providesTools,
          providesHooks: entry.providesHooks,
          providesMiddleware: entry.providesMiddleware,
          requiresEnv: entry.requiresEnv,
          knownIssues: entry.knownIssues,
          installedRecord: rec,
          // When fresh plugins.manage list succeeded, it is authoritative for
          // the selected profile; fall back to catalog flag only if list has
          // not loaded.
          catalogReportedInstalled:
              _pluginsInstalledStatus == DiscoverLoadStatus.ready ||
                  _pluginsInstalledStatus == DiscoverLoadStatus.empty
              ? false
              : entry.installed,
          installedSha: rec?.installedSha ?? entry.installedSha,
          catalogUpdateAvailable:
              entry.updateAvailable || (checkUpdates[entry.name] ?? false),
          restartRequired: restartPending,
          postInstallNote: note,
        ),
      );
    }

    for (final rec in _installedPlugins) {
      if (matchedInstalled.contains(rec)) continue;
      final restartPending =
          _pendingRestartKeys.contains(rec.key) ||
          _pendingRestartKeys.contains(rec.name);
      merged.add(
        DiscoverPluginItem(
          name: rec.name,
          title: rec.name,
          description: rec.description,
          tier: rec.catalogTier ?? rec.source,
          category: 'general',
          version: rec.version,
          sha: rec.pinnedSha ?? rec.installedSha ?? '',
          providesTools: rec.tools,
          installedRecord: rec,
          installedSha: rec.installedSha ?? rec.pinnedSha,
          catalogUpdateAvailable: checkUpdates[rec.name] ?? false,
          restartRequired: restartPending,
          postInstallNote: _postInstallNotes['plugin:${rec.name}'],
        ),
      );
    }

    final q = _query.trim().toLowerCase();
    return merged.where((item) {
      if (_filter == DiscoverFilterMode.available && item.installed) {
        return false;
      }
      if (_filter == DiscoverFilterMode.installed && !item.installed) {
        return false;
      }
      if (_selectedPluginTier != 'all' && item.tier != _selectedPluginTier) {
        return false;
      }
      if (_selectedPluginCategory != 'all' &&
          item.category != _selectedPluginCategory) {
        return false;
      }
      if (q.isNotEmpty) {
        final haystack = [
          item.name,
          item.title,
          item.description,
          item.tier,
          item.category,
          item.maintainer,
          item.repo,
          ...item.providesTools,
        ].join(' ').toLowerCase();
        if (!haystack.contains(q)) return false;
      }
      return true;
    }).toList();
  }

  void _reconcileSkillUncertainStates() {
    if (_uncertainItems.isEmpty) return;
    final installedNames = {for (final s in _installedSkills) s.name};
    final installedIds = {...?_sourcesCatalog?.installedIdentifiers};
    _uncertainItems.removeWhere((keyId, _) {
      if (!keyId.startsWith('skill:')) return false;
      final token = keyId.substring('skill:'.length);
      return installedNames.contains(token) ||
          installedIds.contains(token) ||
          _officialSkills.any(
            (s) =>
                s.identifier == token &&
                (s.installed || installedNames.contains(s.name)),
          );
    });
  }

  void _reconcilePluginUncertainStates() {
    if (_uncertainItems.isEmpty) return;
    final installedNames = <String>{
      for (final p in _installedPlugins) ...[
        p.name,
        if (p.key.isNotEmpty) p.key,
        if (p.catalogName != null) p.catalogName!,
      ],
    };
    _uncertainItems.removeWhere((keyId, _) {
      if (!keyId.startsWith('plugin:')) return false;
      final token = keyId.substring('plugin:'.length);
      return installedNames.contains(token);
    });
  }

  static DiscoverLoadStatus _classifyError(Object error) {
    if (error is CapabilityException) {
      if (error.permissionDenied) return DiscoverLoadStatus.permissionDenied;
      if (error.notSupported || error.pluginActionUnsupported) {
        return DiscoverLoadStatus.unsupported;
      }
    }
    return DiscoverLoadStatus.error;
  }

  static bool _isOutcomeUnknown(Object error) {
    if (error is CapabilityException && error.outcomeUnknown) return true;
    return error is TimeoutException ||
        error is SocketException ||
        error is HttpException ||
        error is WebSocketException ||
        error is http.ClientException;
  }

  static String _errorText(Object error) {
    if (error is CapabilityException) return error.message;
    return redactLogText('$error');
  }
}
