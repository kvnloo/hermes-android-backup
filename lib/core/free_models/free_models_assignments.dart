import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../nextgen/data/model_catalog.dart' show NgAuxTask;
import '../../nextgen/nextgen_preferences.dart';
import '../services/chat_model_override_store.dart';
import '../services/connection_manager.dart';
import '../services/model_picker_visibility.dart';
import '../services/remote_model_admin.dart';
import '../services/remote_workspace.dart';
import '../services/server_profile_switcher.dart';
import 'free_models_adapters.dart';
import 'free_models_models.dart';

/// Result of enumerating configured providers and authoritative Ares model
/// allocations for one [SavedConnection] and profile.
@immutable
class FreeModelsInventorySnapshot {
  const FreeModelsInventorySnapshot({
    required this.configuredProviders,
    required this.assignments,
    required this.coverage,
  });

  final List<ConfiguredProviderMapping> configuredProviders;
  final List<FreeModelAssignment> assignments;
  final AssignmentCoverage coverage;
}

typedef BotRosterReader = Future<List<BotRosterProfile>> Function();

/// Reads bot profiles once using an ephemeral [WorkspacePane] so callers never
/// leak open workspace bindings.
Future<List<BotRosterProfile>> readBotsFromWorkspace(
  RemoteWorkspaceOwner owner,
) async {
  final pane = owner.pane();
  try {
    final target = await pane.bind(owner.route());
    final roster = await target.botRoster(includeSessions: false);
    return roster.profiles;
  } finally {
    pane.close();
  }
}

/// Reads configured providers and authoritative Ares allocations across:
/// - main / default model route (`getModelInfo`)
/// - fallback chain (`getFallbackConfig`)
/// - auxiliary slots (`getAuxiliaryModels`)
/// - bots / agents profiles ([readBots])
/// - saved current chat & per-session overrides ([ChatModelOverrideStore] + active session)
abstract final class FreeModelsAssignmentInventory {
  static Future<FreeModelsInventorySnapshot> collect({
    required SavedConnection connection,
    required SharedPreferences prefs,
    DashboardClient? dashboardClient,
    ApiClient? apiClient,
    BotRosterReader? readBots,
  }) async {
    final now = DateTime.now().toUtc();
    final assignments = <FreeModelAssignment>[];
    final unavailableReasons = <String>[
      'Other saved gateways and unselected profiles have not been checked',
      'Agent fallback and auxiliary settings outside the selected profile are unknown',
    ];

    final ownsDashboard =
        dashboardClient == null && connection.hasDashboardAuth;
    final ownsApi = apiClient == null && !connection.hasDashboardAuth;
    DashboardClient? dashboard;
    ApiClient? api;
    try {
      dashboard =
          dashboardClient ??
          (connection.hasDashboardAuth
              ? DashboardClient.fromConnection(connection)
              : null);
      api =
          apiClient ??
          (!connection.hasDashboardAuth
              ? ApiClient.forConnection(connection)
              : null);
    } catch (e) {
      unavailableReasons.add('Gateway client unavailable');
      return FreeModelsInventorySnapshot(
        configuredProviders: const [],
        assignments: const [],
        coverage: AssignmentCoverage(
          status: AssignmentCoverageStatus.unavailable,
          mainChecked: false,
          fallbackChecked: false,
          auxiliaryChecked: false,
          botsChecked: false,
          sessionOverridesChecked: false,
          unavailableReasons: List.unmodifiable(unavailableReasons),
          capturedAtUtc: now,
        ),
      );
    }

    try {
      // 1. Configured providers via existing ModelPickerInventory contract.
      final visibility = ModelPickerVisibilityStore.read(
        prefs,
        ModelPickerVisibilityStore.identityOf(connection),
      );
      ModelPickerInventory? pickerInventory;
      Map<String, dynamic>? rawOptions;
      try {
        final source = dashboard != null
            ? ModelPickerSource.dashboard(dashboard)
            : ModelPickerSource.api(api!);
        pickerInventory = await loadModelPickerInventory(
          source,
          visibility: visibility,
        );
        rawOptions = pickerInventory.options;
      } catch (_) {
        unavailableReasons.add('Provider options unavailable');
      }

      // Best-effort named endpoints map for `custom:<name>` endpoint URL lookup.
      final customEndpointUrls = <String, String>{};
      if (dashboard != null) {
        try {
          final endpoints = await RemoteModelAdmin(dashboard).endpoints();
          for (final ep in endpoints) {
            if (ep.id.isNotEmpty && ep.baseUrl.isNotEmpty) {
              customEndpointUrls['custom:${ep.id}'.toLowerCase()] = ep.baseUrl;
              customEndpointUrls[ep.id.toLowerCase()] = ep.baseUrl;
            }
          }
        } catch (_) {
          // Older servers or REST-only setups omit custom-endpoints.
        }
      }

      // Extract any base_url/api_url present in raw options rows.
      final optionEndpoints = <String, String>{};
      if (rawOptions != null && rawOptions['providers'] is List) {
        for (final row in rawOptions['providers'] as List) {
          if (row is! Map) continue;
          final slug = (row['slug'] ?? row['id'])?.toString().trim();
          final url = (row['base_url'] ?? row['api_url'])?.toString().trim();
          if (slug != null &&
              slug.isNotEmpty &&
              url != null &&
              url.isNotEmpty) {
            optionEndpoints[slug.toLowerCase()] = url;
          }
        }
      }

      String? endpointForSlug(String slug) {
        final lower = slug.trim().toLowerCase();
        return customEndpointUrls[lower] ?? optionEndpoints[lower];
      }

      ConfiguredProviderMapping mapProvider(String slug, {String? name}) =>
          resolveConfiguredProviderMapping(
            configuredSlug: slug,
            displayName: name,
            endpointUrl: endpointForSlug(slug),
          );

      // 2. Main / default model route.
      var mainChecked = false;
      String? defaultProvider;
      try {
        final info = dashboard != null
            ? await dashboard.getModelInfo()
            : await api!.getModelInfo();
        mainChecked = true;
        final provider = info['provider']?.toString().trim() ?? '';
        final model = info['model']?.toString().trim() ?? '';
        if (provider.isNotEmpty && model.isNotEmpty) {
          defaultProvider = provider;
          final mapping = mapProvider(provider);
          assignments.add(
            FreeModelAssignment(
              kind: FreeModelAllocationKind.mainDefault,
              configuredProvider: provider,
              canonicalProvider: mapping.canonicalProvider,
              modelId: model,
              targetLabel: 'Default model',
              slotId: 'main',
            ),
          );
        }
      } catch (_) {
        unavailableReasons.add('Default model route unavailable');
      }

      // 3. Fallback chain.
      var fallbackChecked = false;
      if (dashboard != null) {
        try {
          final fb = await dashboard.getFallbackConfig();
          fallbackChecked = true;
          var idx = 1;
          for (final entry in [...fb.entries, ...fb.legacyEntries]) {
            if (!entry.complete) continue;
            final provider = entry.provider.trim();
            final model = entry.model.trim();
            final mapping = mapProvider(provider);
            assignments.add(
              FreeModelAssignment(
                kind: FreeModelAllocationKind.fallback,
                configuredProvider: provider,
                canonicalProvider: mapping.canonicalProvider,
                modelId: model,
                targetLabel: 'Fallback #$idx',
                slotId: 'fallback:$idx',
              ),
            );
            idx++;
          }
        } catch (_) {
          unavailableReasons.add('Fallback chain unavailable');
        }
      } else {
        unavailableReasons.add('Fallback chain requires dashboard access');
      }

      // 4. Auxiliary slots.
      var auxiliaryChecked = false;
      if (dashboard != null) {
        try {
          final auxData = await dashboard.getAuxiliaryModels();
          auxiliaryChecked = true;
          final tasks = NgAuxTask.parseAll(auxData);
          for (final task in tasks) {
            final provider = task.provider.trim();
            final model = task.model.trim();
            if (provider.isEmpty || model.isEmpty) continue;
            final mapping = mapProvider(provider);
            final label = (task.label?.trim().isNotEmpty == true)
                ? task.label!.trim()
                : task.task;
            assignments.add(
              FreeModelAssignment(
                kind: FreeModelAllocationKind.auxiliary,
                configuredProvider: provider,
                canonicalProvider: mapping.canonicalProvider,
                modelId: model,
                targetLabel: 'Auxiliary: $label',
                slotId: 'aux:${task.task}',
              ),
            );
          }
        } catch (_) {
          unavailableReasons.add('Auxiliary model slots unavailable');
        }
      } else {
        unavailableReasons.add('Auxiliary slots require dashboard access');
      }

      // 5. Bots / Agents profiles.
      var botsChecked = false;
      if (readBots != null) {
        try {
          final bots = await readBots();
          botsChecked = true;
          for (final bot in bots) {
            final model = bot.model.trim();
            if (model.isEmpty) continue;
            final resolved = _splitProviderAndModel(
              model,
              explicitProvider: bot.provider.trim(),
              fallbackProvider: defaultProvider ?? '',
            );
            if (resolved.provider.isEmpty || resolved.model.isEmpty) continue;
            final mapping = mapProvider(resolved.provider);
            assignments.add(
              FreeModelAssignment(
                kind: FreeModelAllocationKind.botProfile,
                configuredProvider: resolved.provider,
                canonicalProvider: mapping.canonicalProvider,
                modelId: resolved.model,
                targetLabel: 'Agent: ${bot.title}',
                slotId: 'bot:${bot.name}',
              ),
            );
          }
        } catch (_) {
          unavailableReasons.add('Agent profiles unavailable');
        }
      } else {
        unavailableReasons.add('Agent profiles require live workspace socket');
      }

      // 6. Saved current chat & per-session local overrides.
      var sessionOverridesChecked = false;
      try {
        final store = ChatModelOverrideStore(prefs);
        final scopedId = connectionProfileScopeKey(
          connection.id,
          connection.gatewayProfile,
        );
        final seenSessions = <String>{};
        for (final identity in {scopedId}) {
          final overrides = store.readAllForConnection(identity);
          for (final entry in overrides.entries) {
            if (!seenSessions.add(entry.key)) continue;
            final ov = entry.value;
            final mapping = mapProvider(ov.provider);
            assignments.add(
              FreeModelAssignment(
                kind: FreeModelAllocationKind.sessionOverride,
                configuredProvider: ov.provider,
                canonicalProvider: mapping.canonicalProvider,
                modelId: ov.model,
                targetLabel: 'Chat override (${entry.key})',
                slotId: 'session:${entry.key}',
              ),
            );
          }
        }

        // Current saved active session on this connection/profile.
        final currentSessionId = NextGenPreferences.lastSession(
          prefs,
          connection.id,
          profile: connection.gatewayProfile,
        );
        if (currentSessionId != null &&
            currentSessionId.isNotEmpty &&
            !seenSessions.contains(currentSessionId)) {
          ApiClient? localSessionApi;
          try {
            final sessionClient =
                api ?? (localSessionApi = ApiClient.forConnection(connection));
            final session = await sessionClient.getSession(currentSessionId);
            final rawModel = (session['model'] ?? '').toString().trim();
            final explicitProvider = (session['provider'] ?? '')
                .toString()
                .trim();
            if (rawModel.isNotEmpty) {
              final resolved = _splitProviderAndModel(
                rawModel,
                explicitProvider: explicitProvider,
                fallbackProvider: defaultProvider ?? '',
              );
              if (resolved.provider.isNotEmpty && resolved.model.isNotEmpty) {
                final mapping = mapProvider(resolved.provider);
                final rawTitle = (session['title'] ?? '').toString().trim();
                final title = rawTitle.isNotEmpty ? rawTitle : currentSessionId;
                assignments.add(
                  FreeModelAssignment(
                    kind: FreeModelAllocationKind.sessionOverride,
                    configuredProvider: resolved.provider,
                    canonicalProvider: mapping.canonicalProvider,
                    modelId: resolved.model,
                    targetLabel: 'Current chat ($title)',
                    slotId: 'session:$currentSessionId',
                  ),
                );
              }
            }
          } catch (_) {
            // Current session might not exist yet or might be a draft.
          } finally {
            localSessionApi?.close();
          }
        }
        sessionOverridesChecked = true;
      } catch (_) {
        unavailableReasons.add('Saved chat overrides unavailable');
      }

      // Build configured providers list (only providers configured on this
      // gateway/profile, plus any provider explicitly referenced by an active
      // assignment).
      final configuredBySlug = <String, ConfiguredProviderMapping>{};
      if (pickerInventory != null) {
        final configuredSlugs = {
          ...pickerInventory.automaticallyConfiguredSlugs,
          ...visibility.shownProviders,
        };
        for (final p in pickerInventory.providers) {
          if (!configuredSlugs.contains(p.slug)) continue;
          if (visibility.providerChoice(p.slug) == ProviderVisibility.hide) {
            continue;
          }
          configuredBySlug[p.slug] = mapProvider(p.slug, name: p.name);
        }
      }
      for (final a in assignments) {
        configuredBySlug.putIfAbsent(
          a.configuredProvider,
          () => mapProvider(a.configuredProvider),
        );
      }

      final allChecked =
          mainChecked &&
          fallbackChecked &&
          auxiliaryChecked &&
          botsChecked &&
          sessionOverridesChecked &&
          unavailableReasons.isEmpty;
      final anyChecked =
          mainChecked ||
          fallbackChecked ||
          auxiliaryChecked ||
          botsChecked ||
          sessionOverridesChecked;

      return FreeModelsInventorySnapshot(
        configuredProviders: List.unmodifiable(configuredBySlug.values),
        assignments: List.unmodifiable(assignments),
        coverage: AssignmentCoverage(
          status: allChecked
              ? AssignmentCoverageStatus.complete
              : anyChecked
              ? AssignmentCoverageStatus.partial
              : AssignmentCoverageStatus.unavailable,
          mainChecked: mainChecked,
          fallbackChecked: fallbackChecked,
          auxiliaryChecked: auxiliaryChecked,
          botsChecked: botsChecked,
          sessionOverridesChecked: sessionOverridesChecked,
          unavailableReasons: List.unmodifiable(unavailableReasons),
          capturedAtUtc: now,
        ),
      );
    } finally {
      if (ownsDashboard) dashboard?.close();
      if (ownsApi) api?.close();
    }
  }

  static ({String provider, String model}) _splitProviderAndModel(
    String rawModel, {
    String explicitProvider = '',
    String fallbackProvider = '',
  }) {
    final cleanExplicit = explicitProvider.trim();
    if (cleanExplicit.isNotEmpty) {
      return (provider: cleanExplicit, model: rawModel);
    }
    final colonOrSlash = rawModel.indexOf('/');
    // Models like `openai/gpt-4o` on OpenRouter carry a vendor slash; only treat
    // `provider:model` or explicit `provider` when unambiguous, otherwise use
    // fallbackProvider.
    if (rawModel.contains('::')) {
      final parts = rawModel.split('::');
      if (parts.length == 2 &&
          parts[0].trim().isNotEmpty &&
          parts[1].trim().isNotEmpty) {
        return (provider: parts[0].trim(), model: parts[1].trim());
      }
    }
    if (colonOrSlash > 0 && fallbackProvider.isEmpty) {
      // Wait: without an explicit provider, do not guess `meta/llama` as
      // provider `meta`; fall back to empty provider unless fallbackProvider
      // was confirmed.
      return (provider: '', model: rawModel);
    }
    return (provider: fallbackProvider, model: rawModel);
  }
}
