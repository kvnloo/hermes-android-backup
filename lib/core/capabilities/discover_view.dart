import 'dart:async';

import 'package:flutter/material.dart';

import '../../nextgen/nextgen_l10n.dart';
import '../../nextgen/theme/nextgen_theme.dart';
import '../../nextgen/ui/nextgen_scope.dart';
import '../../nextgen/ui/widgets.dart';
import '../l10n/l10n.dart';
import 'capability_admin.dart';
import 'discover_controller.dart';
import 'discover_detail_sheet.dart';
import 'discover_models.dart';

/// Shared reachable Discover Skills & Plugins view used by both `NgMorePage`
/// (`NgDiscoverPage`) and `CapabilityAdminScreen` (`Discover` tab).
class DiscoverCatalogueView extends StatefulWidget {
  const DiscoverCatalogueView({
    super.key,
    required this.admin,
    this.owner,
    this.publicPluginFeedFetcher,
    this.initialCategory = DiscoverCategory.skills,
    this.onOpenHost,
    this.controllerForTesting,
  });

  final CapabilityAdmin admin;
  final DiscoverOwnerSnapshot? owner;
  final DiscoverPublicPluginFeedFetcher? publicPluginFeedFetcher;
  final DiscoverCategory initialCategory;
  final VoidCallback? onOpenHost;

  @visibleForTesting
  final DiscoverController? controllerForTesting;

  @override
  State<DiscoverCatalogueView> createState() => _DiscoverCatalogueViewState();
}

class _DiscoverCatalogueViewState extends State<DiscoverCatalogueView> {
  DiscoverController? _ownedController;
  late DiscoverController _controller;
  final _searchController = TextEditingController();
  final List<DiscoverModalCloser> _activeClosers = <DiscoverModalCloser>[];

  String? _actionBanner;
  bool _actionBannerIsError = false;
  bool _ownerChangedNotice = false;

  @override
  void initState() {
    super.initState();
    final initialOwner =
        widget.owner ??
        DiscoverOwnerSnapshot.fallback(
          profile: widget.admin.profile,
          gatewayIdentity: widget.admin,
        );
    final controller =
        widget.controllerForTesting ??
        DiscoverController(
          admin: widget.admin,
          owner: initialOwner,
          initialCategory: widget.initialCategory,
          publicPluginFeedFetcher: widget.publicPluginFeedFetcher,
        );
    if (widget.controllerForTesting == null) {
      _ownedController = controller;
    }
    _controller = controller;
    _controller.onOwnerInvalidated = _handleOwnerInvalidated;
    if (widget.controllerForTesting != null &&
        widget.initialCategory != _controller.category) {
      _controller.setCategory(widget.initialCategory);
    } else {
      unawaited(_controller.loadInitial());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncScopeBinding();
  }

  @override
  void didUpdateWidget(covariant DiscoverCatalogueView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.admin != widget.admin ||
        oldWidget.owner != widget.owner ||
        oldWidget.publicPluginFeedFetcher != widget.publicPluginFeedFetcher) {
      _syncScopeBinding(forceAdmin: true);
    }
  }

  void _syncScopeBinding({bool forceAdmin = false}) {
    final scope = NgScope.maybeOf(context);
    if (widget.owner != null) {
      _controller.updateBinding(
        admin: widget.admin,
        nextOwner: widget.owner!,
        publicPluginFeedFetcher: widget.publicPluginFeedFetcher,
      );
      return;
    }
    if (scope != null) {
      final gw = scope.gateway;
      final nextOwner = DiscoverOwnerSnapshot.fromConnection(
        gw.connection,
        gatewayIdentity: gw,
        profileOverride: gw.profile,
      );
      final nextAdmin = forceAdmin
          ? widget.admin
          : gw.capabilityAdmin();
      _controller.updateBinding(
        admin: nextAdmin,
        nextOwner: nextOwner,
        publicPluginFeedFetcher: widget.publicPluginFeedFetcher,
      );
      return;
    }
    if (forceAdmin) {
      _controller.updateBinding(
        admin: widget.admin,
        nextOwner: DiscoverOwnerSnapshot.fallback(
          profile: widget.admin.profile,
          gatewayIdentity: widget.admin,
        ),
        publicPluginFeedFetcher: widget.publicPluginFeedFetcher,
      );
    }
  }

  void _handleOwnerInvalidated() {
    for (final closer in List<DiscoverModalCloser>.from(_activeClosers)) {
      closer();
    }
    _activeClosers.clear();
    if (!mounted) return;
    _searchController.clear();
    setState(() {
      _ownerChangedNotice = true;
      _actionBanner = null;
      _actionBannerIsError = false;
    });
  }

  void _registerCloser(DiscoverModalCloser closer) {
    _activeClosers.add(closer);
  }

  @override
  void dispose() {
    _controller.onOwnerInvalidated = null;
    _ownedController?.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _setBanner(String? message, {bool isError = false}) {
    if (!mounted) return;
    setState(() {
      _actionBanner = message;
      _actionBannerIsError = isError;
      if (message != null) _ownerChangedNotice = false;
    });
  }

  Future<void> _submitSearch() async {
    _setBanner(null);
    final q = _searchController.text;
    _controller.setQuery(q);
    if (_controller.category == DiscoverCategory.skills) {
      await _controller.searchSkillsHub(q);
    }
  }

  Future<void> _installSkillFlow(DiscoverSkillItem item) async {
    final l10n = context.sharedL10n;
    final capturedEpoch = _controller.epoch;
    final capturedOwner = _controller.owner;
    if (_controller.isInstallBlocked(item.keyId)) return;

    final sourceLabel = item.identifier.isNotEmpty
        ? item.identifier
        : item.name;
    final confirmed = await showDiscoverInstallConfirmDialog(
      context,
      owner: capturedOwner,
      itemName: item.name,
      source: sourceLabel,
      isPlugin: false,
      registerCloser: _registerCloser,
    );
    if (!confirmed ||
        !mounted ||
        !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
      return;
    }

    try {
      final result = await _controller.installSkill(item);
      if (!mounted ||
          result == null ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      if (result.installed) {
        _setBanner(
          l10n.ng_discover_install_success(
            item.name,
            capturedOwner.targetLabel,
          ),
        );
        return;
      }
      if (result.scan.blocked) {
        _setBanner(
          l10n.rel_ops_cap_install_blocked(
            result.scan.verdict,
            result.scan.findings.join('; '),
          ),
          isError: true,
        );
        return;
      }
      if (result.scan.caution) {
        await _showSkillCautionUnavailableDialog(
          item.name,
          sourceLabel,
          capturedOwner,
          result.scan.findings,
        );
        return;
      }
      final state = _controller.installRecordFor(item.keyId);
      if (state?.status == DiscoverInstallStatus.failed) {
        _setBanner(
          l10n.ng_discover_install_failed(state!.errorMessage ?? ''),
          isError: true,
        );
      } else if (state?.status == DiscoverInstallStatus.outcomeUnknown) {
        _setBanner(l10n.ng_discover_install_outcome_unknown, isError: true);
      } else {
        _setBanner(
          l10n.ng_discover_install_spawned_pending(capturedOwner.targetLabel),
        );
      }
    } catch (error) {
      if (!mounted ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      final uncertain = _controller.uncertainMessageFor(item.keyId);
      _setBanner(
        uncertain != null ? l10n.ng_discover_install_outcome_unknown : '$error',
        isError: true,
      );
    }
  }

  Future<void> _showSkillCautionUnavailableDialog(
    String name,
    String identifier,
    DiscoverOwnerSnapshot owner,
    List<String> findings,
  ) async {
    final nav = Navigator.of(context);
    var closed = false;
    _registerCloser(() {
      if (!closed && nav.canPop()) {
        closed = true;
        nav.pop();
      }
    });
    final l10n = context.sharedL10n;
    final c = NgColors.of(context);
    final command = 'hermes skills install $identifier --force';
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('discover-skill-caution-unavailable'),
        backgroundColor: c.surface,
        title: Text(l10n.ng_discover_skill_scan_caution_title(name)),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l10n.ng_discover_skill_caution_unavailable(command),
                style: NgType.bodySmall.copyWith(color: c.text2),
              ),
              if (findings.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  findings.join('; '),
                  style: NgType.caption.copyWith(color: c.warning),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const Key('discover-skill-caution-close'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l10n.close),
          ),
        ],
      ),
    );
    closed = true;
  }

  Future<void> _toggleSkillFlow(DiscoverSkillItem item, bool enabled) async {
    final capturedEpoch = _controller.epoch;
    final capturedOwner = _controller.owner;
    try {
      await _controller.setSkillEnabled(item, enabled);
    } catch (error) {
      if (!mounted ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      _setBanner('$error', isError: true);
    }
  }

  Future<void> _removeSkillFlow(DiscoverSkillItem item) async {
    final capturedEpoch = _controller.epoch;
    final capturedOwner = _controller.owner;
    final confirmed = await showDiscoverRemoveConfirmDialog(
      context,
      owner: capturedOwner,
      itemName: item.name,
      registerCloser: _registerCloser,
    );
    if (!confirmed ||
        !mounted ||
        !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
      return;
    }
    try {
      await _controller.uninstallSkill(item);
    } catch (error) {
      if (!mounted ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      _setBanner('$error', isError: true);
    }
  }

  Future<void> _installPluginFlow(DiscoverPluginItem item) async {
    final l10n = context.sharedL10n;
    final capturedEpoch = _controller.epoch;
    final capturedOwner = _controller.owner;
    if (_controller.isInstallBlocked(item.keyId)) return;

    final confirmedIdentifier = item.installIdentifier.trim();
    if (confirmedIdentifier.isEmpty) {
      _setBanner(l10n.ng_discover_error_title, isError: true);
      return;
    }

    final removed =
        _controller.findRemovedMatch(item.name) ??
        _controller.findRemovedMatch(item.repo) ??
        _controller.findRemovedMatch(confirmedIdentifier);
    if (removed != null) {
      _setBanner(
        l10n.ng_discover_removed_blocked(
          removed.reason.isEmpty ? removed.name : removed.reason,
        ),
        isError: true,
      );
      return;
    }

    var commitSha = item.sha.trim().toLowerCase();
    final components = <String>[];
    final warnings = <String>[
      if (isInsecurePluginSource(confirmedIdentifier))
        l10n.ng_discover_insecure_scheme_warning,
      ...item.knownIssues,
    ];

    if (commitSha.isEmpty || !isFullCommitSha(commitSha)) {
      try {
        final inspected = await _controller.inspectPluginSource(
          confirmedIdentifier,
        );
        if (!mounted ||
            !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
          return;
        }
        if (!inspected.ok ||
            inspected.sha == null ||
            !isFullCommitSha(inspected.sha!)) {
          _setBanner(
            inspected.error ?? l10n.ng_discover_git_ref_invalid,
            isError: true,
          );
          return;
        }
        commitSha = inspected.sha!.toLowerCase();
        if (inspected.agent) {
          components.add(l10n.ng_discover_detail_component_agent);
        }
        if (inspected.desktop) {
          components.add(l10n.ng_discover_detail_component_desktop);
        }
        warnings.addAll(inspected.warnings);
      } catch (error) {
        if (!mounted ||
            !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
          return;
        }
        _setBanner('$error', isError: true);
        return;
      }
    }

    final confirmedSource = DiscoverConfirmedPluginSource(
      catalogName: item.name,
      repo: item.repo,
      subdir: item.subdir,
      identifier: confirmedIdentifier,
      sha: commitSha,
    );

    final confirmed = await showDiscoverInstallConfirmDialog(
      context,
      owner: capturedOwner,
      itemName: item.displayName,
      source: confirmedSource.identifier,
      isPlugin: true,
      commitSha: confirmedSource.sha,
      components: components,
      warnings: warnings,
      setupEnv: item.requiresEnv,
      registerCloser: _registerCloser,
    );
    if (!confirmed ||
        !mounted ||
        !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
      return;
    }

    // Re-verify immediately before dispatch so inspect/confirm -> dispatch
    // catalogue drift or kill-list additions refuse before any install RPC.
    try {
      await _controller.verifyCatalogSourceBeforeDispatch(
        confirmedSource,
        capturedEpoch: capturedEpoch,
        capturedOwner: capturedOwner,
      );
    } catch (error) {
      if (!mounted ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      _setBanner('$error', isError: true);
      return;
    }

    await _executePluginInstall(
      capturedEpoch: capturedEpoch,
      capturedOwner: capturedOwner,
      itemName: item.displayName,
      catalogName: item.name,
      identifier: confirmedSource.identifier,
      ref: confirmedSource.sha,
    );
  }

  Future<void> _executePluginInstall({
    required int capturedEpoch,
    required DiscoverOwnerSnapshot capturedOwner,
    required String itemName,
    String identifier = '',
    String? catalogName,
    required String ref,
  }) async {
    final l10n = context.sharedL10n;
    try {
      final outcome = await _controller.installPlugin(
        identifier: identifier,
        catalogName: catalogName,
        ref: ref,
      );
      if (!mounted ||
          outcome == null ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      if (!outcome.ok) {
        final msg = outcome.scanBlocked
            ? l10n.rel_ops_cap_the_scan_blocked_this_plugin
            : outcome.consentRequired
            ? l10n.rel_ops_cap_this_update_adds_capabilities_nothing_changed_yet
            : (outcome.message ?? l10n.rel_ops_cap_the_plugin_was_not_changed);
        _setBanner(
          outcome.lines.isEmpty ? msg : '$msg (${outcome.lines.join('; ')})',
          isError: true,
        );
        return;
      }
      final name = outcome.pluginName ?? itemName;
      if (outcome.missingEnv.isNotEmpty) {
        _setBanner(
          l10n.ng_discover_setup_banner(name, outcome.missingEnv.join(', ')),
        );
      } else {
        _setBanner(
          l10n.ng_discover_install_success(name, capturedOwner.targetLabel),
        );
      }
    } catch (error) {
      if (!mounted ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      final keyId = 'plugin:${catalogName ?? identifier}';
      final uncertain = _controller.uncertainMessageFor(keyId);
      _setBanner(
        uncertain != null ? l10n.ng_discover_install_outcome_unknown : '$error',
        isError: true,
      );
    }
  }

  Future<void> _openGitPluginInstallSheet() async {
    final capturedEpoch = _controller.epoch;
    final capturedOwner = _controller.owner;
    await showDiscoverGitPluginInstallSheet(
      context,
      controller: _controller,
      registerCloser: _registerCloser,
      onConfirmedGitInstall:
          ({
            required String identifier,
            required String commitSha,
            List<String> components = const [],
            List<String> warnings = const [],
          }) async {
            if (!mounted ||
                !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
              return;
            }
            final confirmed = await showDiscoverInstallConfirmDialog(
              context,
              owner: capturedOwner,
              itemName: identifier,
              source: identifier,
              isPlugin: true,
              commitSha: commitSha,
              components: components,
              warnings: warnings,
              registerCloser: _registerCloser,
            );
            if (!confirmed ||
                !mounted ||
                !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
              return;
            }
            await _executePluginInstall(
              capturedEpoch: capturedEpoch,
              capturedOwner: capturedOwner,
              itemName: identifier,
              identifier: identifier,
              ref: commitSha,
            );
          },
    );
  }

  Future<void> _togglePluginFlow(DiscoverPluginItem item, bool enabled) async {
    final l10n = context.sharedL10n;
    final capturedEpoch = _controller.epoch;
    final capturedOwner = _controller.owner;
    try {
      final outcome = await _controller.togglePlugin(item, enabled);
      if (!mounted ||
          outcome == null ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      if (!enabled && outcome.restartRequired) {
        _setBanner(l10n.ng_discover_disable_still_running(item.displayName));
      } else if (outcome.missingDependencies.isNotEmpty) {
        _setBanner(
          l10n.ng_discover_missing_deps_banner(
            item.displayName,
            outcome.missingDependencies.join(', '),
          ),
        );
      }
    } catch (error) {
      if (!mounted ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      _setBanner('$error', isError: true);
    }
  }

  Future<void> _updatePluginFlow(DiscoverPluginItem item) async {
    final l10n = context.sharedL10n;
    final capturedEpoch = _controller.epoch;
    final capturedOwner = _controller.owner;
    try {
      final result = await _controller.updatePlugin(item);
      if (!mounted ||
          result == null ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      if (!result.ok) {
        if (result.consentRequired) {
          final accept = await _confirmPluginUpdateConsent(
            item.displayName,
            result.lines,
          );
          if (accept &&
              mounted &&
              _controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
            final accepted = await _controller.updatePlugin(
              item,
              acceptCapabilities: true,
            );
            if (accepted != null &&
                accepted.ok &&
                mounted &&
                _controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
              _announcePluginUpdateResult(l10n, item.displayName, accepted);
            }
          }
          return;
        }
        if (result.scanBlocked) {
          final force = await _confirmPluginScanBypass(
            item.displayName,
            result.lines,
          );
          if (force &&
              mounted &&
              _controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
            final forced = await _controller.updatePlugin(item, force: true);
            if (forced != null &&
                forced.ok &&
                mounted &&
                _controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
              _announcePluginUpdateResult(l10n, item.displayName, forced);
            }
          }
          return;
        }
        _setBanner(
          result.message ?? l10n.rel_ops_cap_the_plugin_was_not_changed,
          isError: true,
        );
        return;
      }
      _announcePluginUpdateResult(l10n, item.displayName, result);
    } catch (error) {
      if (!mounted ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      _setBanner('$error', isError: true);
    }
  }

  void _announcePluginUpdateResult(
    AppLocalizations l10n,
    String displayName,
    PluginMutation result,
  ) {
    if (result.loadError?.trim().isNotEmpty ?? false) {
      _setBanner(result.loadError!, isError: true);
      return;
    }
    if (result.missingDependencies.isNotEmpty) {
      _setBanner(
        l10n.ng_discover_missing_deps_banner(
          displayName,
          result.missingDependencies.join(', '),
        ),
      );
      return;
    }
    if (result.restartRequired || (!result.unchanged && !result.gatewayReloaded)) {
      _setBanner(l10n.ng_discover_update_restart_banner(displayName));
    }
  }

  Future<bool> _confirmPluginUpdateConsent(
    String name,
    List<String> lines,
  ) async {
    final nav = Navigator.of(context);
    var closed = false;
    _registerCloser(() {
      if (!closed && nav.canPop()) {
        closed = true;
        nav.pop(false);
      }
    });
    final l10n = context.sharedL10n;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(name),
        content: SingleChildScrollView(
          child: Text(
            [
              l10n.rel_ops_cap_this_update_adds_capabilities_nothing_changed_yet,
              ...lines,
            ].join('\n'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.rel_ops_cap_accept_capabilities),
          ),
        ],
      ),
    );
    closed = true;
    return confirmed == true;
  }

  Future<bool> _confirmPluginScanBypass(String name, List<String> lines) async {
    final nav = Navigator.of(context);
    var closed = false;
    _registerCloser(() {
      if (!closed && nav.canPop()) {
        closed = true;
        nav.pop(false);
      }
    });
    final l10n = context.sharedL10n;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.rel_ops_cap_install_despite_scan(name)),
        content: SingleChildScrollView(
          child: Text(
            [l10n.rel_ops_cap_scan_warning(name), ...lines].join('\n'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.rel_ops_cap_install_anyway(name)),
          ),
        ],
      ),
    );
    closed = true;
    return confirmed == true;
  }

  Future<void> _removePluginFlow(DiscoverPluginItem item) async {
    final capturedEpoch = _controller.epoch;
    final capturedOwner = _controller.owner;
    final confirmed = await showDiscoverRemoveConfirmDialog(
      context,
      owner: capturedOwner,
      itemName: item.displayName,
      registerCloser: _registerCloser,
    );
    if (!confirmed ||
        !mounted ||
        !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
      return;
    }
    try {
      await _controller.removePlugin(item);
    } catch (error) {
      if (!mounted ||
          !_controller.isEpochCurrent(capturedEpoch, capturedOwner)) {
        return;
      }
      _setBanner('$error', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = NgColors.of(context);
    final l10n = context.sharedL10n;
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final isSkills = _controller.category == DiscoverCategory.skills;
        final skillItems = isSkills
            ? _controller.buildSkillItems()
            : const <DiscoverSkillItem>[];
        final pluginItems = isSkills
            ? const <DiscoverPluginItem>[]
            : _controller.buildPluginItems();

        return Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 960),
            child: ListView(
              key: const Key('discover-list'),
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              children: [
                _buildHeaderRow(c, l10n),
                const SizedBox(height: 12),
                _buildCategoryControls(c, l10n),
                const SizedBox(height: 12),
                _buildSearchAndActions(c, l10n, isSkills),
                const SizedBox(height: 10),
                _buildFilterControls(c, l10n, isSkills),
                if (_ownerChangedNotice) ...[
                  const SizedBox(height: 10),
                  _BannerCard(
                    key: const Key('discover-owner-changed-banner'),
                    text: l10n.ng_discover_owner_changed,
                    color: c.warning,
                    background: c.warningSoft,
                  ),
                ],
                if (_actionBanner != null) ...[
                  const SizedBox(height: 10),
                  _BannerCard(
                    key: const Key('discover-action-banner'),
                    text: _actionBanner!,
                    color: _actionBannerIsError ? c.danger : c.accentText,
                    background: _actionBannerIsError
                        ? c.dangerSoft
                        : c.accentSoft,
                  ),
                ],
                if (_controller.pendingRestartKeys.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  _BannerCard(
                    key: const Key('discover-restart-banner'),
                    text: l10n.ng_discover_restart_banner,
                    color: c.warning,
                    background: c.warningSoft,
                    actionLabel: widget.onOpenHost != null
                        ? l10n.ng_host_browser_open_host
                        : null,
                    onAction: widget.onOpenHost,
                  ),
                ],
                ..._buildUpdateBanner(c, l10n, isSkills),
                const SizedBox(height: 12),
                if (isSkills)
                  ..._buildSkillsBody(c, l10n, skillItems)
                else
                  ..._buildPluginsBody(c, l10n, pluginItems),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeaderRow(NgColors c, AppLocalizations l10n) {
    final sourceLabel = _controller.category == DiscoverCategory.plugins
        ? switch (_controller.pluginCatalogSource) {
            DiscoverPluginCatalogSource.gateway =>
              l10n.ng_discover_source_gateway,
            DiscoverPluginCatalogSource.desktopPublicFeed =>
              l10n.ng_discover_source_public_feed,
            DiscoverPluginCatalogSource.none => null,
          }
        : null;
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        NgPill(
          _controller.owner.targetLabel,
          key: const Key('discover-target-pill'),
          icon: Icons.dns_outlined,
          tone: NgTone.neutral,
        ),
        if (sourceLabel != null)
          NgPill(
            sourceLabel,
            key: const Key('discover-source-origin-pill'),
            icon: Icons.verified_outlined,
            tone: NgTone.accent,
          ),
      ],
    );
  }

  Widget _buildCategoryControls(NgColors c, AppLocalizations l10n) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        ChoiceChip(
          key: const Key('discover-category-skills'),
          label: Text(l10n.ng_discover_skills_tab),
          selected: _controller.category == DiscoverCategory.skills,
          onSelected: (_) => _controller.setCategory(DiscoverCategory.skills),
        ),
        ChoiceChip(
          key: const Key('discover-category-plugins'),
          label: Text(l10n.ng_discover_plugins_tab),
          selected: _controller.category == DiscoverCategory.plugins,
          onSelected: (_) => _controller.setCategory(DiscoverCategory.plugins),
        ),
      ],
    );
  }

  Widget _buildSearchAndActions(
    NgColors c,
    AppLocalizations l10n,
    bool isSkills,
  ) {
    final checking = isSkills
        ? _controller.checkingSkillUpdates
        : _controller.checkingPluginUpdates;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const Key('discover-search-input'),
          controller: _searchController,
          textInputAction: TextInputAction.search,
          onChanged: (value) {
            _controller.setQuery(value);
          },
          onSubmitted: (_) => _submitSearch(),
          decoration: InputDecoration(
            hintText: isSkills
                ? l10n.ng_discover_search_skills_hint
                : l10n.ng_discover_search_plugins_hint,
            prefixIcon: const Icon(Icons.search),
            suffixIcon: _searchController.text.isNotEmpty
                ? IconButton(
                    key: const Key('discover-search-clear'),
                    onPressed: () {
                      _searchController.clear();
                      _controller.setQuery('');
                    },
                    icon: const Icon(Icons.close),
                  )
                : IconButton(
                    key: const Key('discover-search-submit'),
                    onPressed: _submitSearch,
                    icon: const Icon(Icons.arrow_forward),
                  ),
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              key: const Key('discover-refresh-button'),
              onPressed: () => isSkills
                  ? _controller.loadSkills()
                  : _controller.loadPlugins(),
              icon: const Icon(Icons.refresh, size: 16),
              label: Text(l10n.ng_discover_refresh),
            ),
            if ((isSkills && _controller.skillUpdatesSupported) ||
                (!isSkills && _controller.pluginUpdatesSupported))
              OutlinedButton.icon(
                key: const Key('discover-check-updates'),
                onPressed: checking
                    ? null
                    : () => isSkills
                          ? _controller.checkSkillUpdates()
                          : _controller.checkPluginUpdates(),
                icon: const Icon(Icons.system_update_alt, size: 16),
                label: Text(
                  checking
                      ? l10n.ng_discover_checking_updates
                      : l10n.ng_discover_check_updates,
                ),
              ),
            if (!isSkills)
              FilledButton.tonalIcon(
                key: const Key('discover-git-install-button'),
                onPressed: _openGitPluginInstallSheet,
                icon: const Icon(Icons.add_link, size: 16),
                label: Text(l10n.ng_discover_install_from_git),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildFilterControls(
    NgColors c,
    AppLocalizations l10n,
    bool isSkills,
  ) {
    final sources =
        _controller.sourcesCatalog?.sources ?? const <SkillHubSource>[];
    final pluginCategories = _controller.availablePluginCategories;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            ChoiceChip(
              key: const Key('discover-filter-all'),
              label: Text(l10n.ng_discover_filter_all),
              selected: _controller.filter == DiscoverFilterMode.all,
              onSelected: (_) => _controller.setFilter(DiscoverFilterMode.all),
            ),
            ChoiceChip(
              key: const Key('discover-filter-available'),
              label: Text(l10n.ng_discover_filter_available),
              selected: _controller.filter == DiscoverFilterMode.available,
              onSelected: (_) =>
                  _controller.setFilter(DiscoverFilterMode.available),
            ),
            ChoiceChip(
              key: const Key('discover-filter-installed'),
              label: Text(l10n.ng_discover_filter_installed),
              selected: _controller.filter == DiscoverFilterMode.installed,
              onSelected: (_) =>
                  _controller.setFilter(DiscoverFilterMode.installed),
            ),
          ],
        ),
        if (isSkills && sources.isNotEmpty) ...[
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            key: ValueKey(
              'discover-skill-source-${_controller.selectedSkillSource}',
            ),
            initialValue: _controller.selectedSkillSource,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: l10n.ng_discover_source_filter_label,
            ),
            items: [
              DropdownMenuItem(
                value: 'all',
                child: Text(l10n.ng_discover_source_all),
              ),
              for (final src in sources)
                DropdownMenuItem(
                  value: src.id,
                  child: Text(
                    src.rateLimited
                        ? l10n.ng_h1ad_hub_source_rate_limited(src.label)
                        : src.label,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (value) {
              if (value != null) _controller.setSelectedSkillSource(value);
            },
          ),
        ] else if (!isSkills) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              SizedBox(
                width: 170,
                child: DropdownButtonFormField<String>(
                  key: ValueKey(
                    'discover-plugin-tier-${_controller.selectedPluginTier}',
                  ),
                  initialValue: _controller.selectedPluginTier,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: l10n.ng_discover_tier_filter_label,
                  ),
                  items: [
                    DropdownMenuItem(
                      value: 'all',
                      child: Text(l10n.ng_discover_tier_all),
                    ),
                    const DropdownMenuItem(
                      value: 'official',
                      child: Text('official'),
                    ),
                    const DropdownMenuItem(
                      value: 'verified',
                      child: Text('verified'),
                    ),
                    const DropdownMenuItem(
                      value: 'community',
                      child: Text('community'),
                    ),
                  ],
                  onChanged: (value) {
                    if (value != null) _controller.setSelectedPluginTier(value);
                  },
                ),
              ),
              if (pluginCategories.isNotEmpty)
                SizedBox(
                  width: 170,
                  child: DropdownButtonFormField<String>(
                    key: ValueKey(
                      'discover-plugin-cat-${_controller.selectedPluginCategory}',
                    ),
                    initialValue: _controller.selectedPluginCategory,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: l10n.ng_discover_category_filter_label,
                    ),
                    items: [
                      DropdownMenuItem(
                        value: 'all',
                        child: Text(l10n.ng_discover_category_all),
                      ),
                      for (final cat in pluginCategories)
                        DropdownMenuItem(
                          value: cat,
                          child: Text(cat, overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: (value) {
                      if (value != null) {
                        _controller.setSelectedPluginCategory(value);
                      }
                    },
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }

  List<Widget> _buildUpdateBanner(
    NgColors c,
    AppLocalizations l10n,
    bool isSkills,
  ) {
    if (isSkills) {
      if (_controller.checkingSkillUpdates) {
        return const [
          SizedBox(height: 8),
          LinearProgressIndicator(key: Key('discover-updates-loading')),
        ];
      }
      if (_controller.skillUpdatesError != null) {
        return [
          const SizedBox(height: 10),
          _BannerCard(
            key: const Key('discover-updates-error'),
            text: l10n.ng_discover_update_check_failed(
              _controller.skillUpdatesError!,
            ),
            color: c.danger,
            background: c.dangerSoft,
          ),
        ];
      }
      if (_controller.skillUpdatesChecked) {
        final count = _controller.skillUpdates.length;
        if (count == 0) {
          return [
            const SizedBox(height: 10),
            _BannerCard(
              key: const Key('discover-updates-empty'),
              text: l10n.ng_discover_no_updates,
              color: c.text2,
              background: c.surface2,
            ),
          ];
        }
        return [
          const SizedBox(height: 10),
          _BannerCard(
            key: const Key('discover-updates-available'),
            text: l10n.ng_discover_updates_found(count),
            color: c.warning,
            background: c.warningSoft,
            actionLabel: l10n.rel_ops_cap_update_all,
            onAction: () => _controller.updateAllHubSkills(),
          ),
        ];
      }
      return const [];
    }

    if (_controller.checkingPluginUpdates) {
      return const [
        SizedBox(height: 8),
        LinearProgressIndicator(key: Key('discover-updates-loading')),
      ];
    }
    if (_controller.pluginUpdatesError != null) {
      return [
        const SizedBox(height: 10),
        _BannerCard(
          key: const Key('discover-updates-error'),
          text: l10n.ng_discover_update_check_failed(
            _controller.pluginUpdatesError!,
          ),
          color: c.danger,
          background: c.dangerSoft,
        ),
      ];
    }
    if (_controller.pluginUpdatesChecked) {
      final count = _controller.pluginCheckRows
          .where((r) => r.updateAvailable == true)
          .length;
      return [
        const SizedBox(height: 10),
        _BannerCard(
          key: Key(
            count == 0
                ? 'discover-updates-empty'
                : 'discover-updates-available',
          ),
          text: count == 0
              ? l10n.ng_discover_no_updates
              : l10n.ng_discover_updates_found(count),
          color: count == 0 ? c.text2 : c.warning,
          background: count == 0 ? c.surface2 : c.warningSoft,
        ),
      ];
    }
    return const [];
  }

  List<Widget> _buildSkillsBody(
    NgColors c,
    AppLocalizations l10n,
    List<DiscoverSkillItem> items,
  ) {
    final loading =
        _controller.skillsInstalledStatus == DiscoverLoadStatus.loading ||
        _controller.skillsCatalogueStatus == DiscoverLoadStatus.loading ||
        _controller.searchingSkills;
    final widgets = <Widget>[];

    if (loading) {
      widgets.add(
        const Padding(
          padding: EdgeInsets.only(bottom: 10),
          child: LinearProgressIndicator(key: Key('discover-loading')),
        ),
      );
    }

    if (_controller.skillSearchTimedOut.isNotEmpty) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _BannerCard(
            key: const Key('discover-search-timeout'),
            text: l10n.ng_h1ad_hub_timed_out(
              _controller.skillSearchTimedOut.join(', '),
            ),
            color: c.warning,
            background: c.warningSoft,
          ),
        ),
      );
    }

    final catStatus = _controller.hasSearchedSkills
        ? _controller.skillSearchStatus
        : _controller.skillsCatalogueStatus;
    final catError = _controller.hasSearchedSkills
        ? _controller.skillSearchError
        : _controller.skillsCatalogueError;

    // Show discovery-level status banner whenever discovery failed/denied/
    // unsupported, while still rendering any installed skills below!
    if (catStatus == DiscoverLoadStatus.permissionDenied) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _StateBanner(
            key: const Key('discover-permission-denied'),
            icon: Icons.lock_outline,
            title: l10n.ng_discover_permission_denied_title,
            body: catError ?? l10n.ng_discover_permission_denied_body,
            actionLabel: l10n.ng_discover_retry,
            onAction: _controller.loadSkills,
            toneColor: c.danger,
          ),
        ),
      );
    } else if (catStatus == DiscoverLoadStatus.unsupported) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _StateBanner(
            key: const Key('discover-unsupported'),
            icon: Icons.cloud_off_outlined,
            title: l10n.ng_discover_title,
            body: l10n.ng_discover_unsupported_skills,
            toneColor: c.text2,
          ),
        ),
      );
    } else if (catStatus == DiscoverLoadStatus.error && catError != null) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _StateBanner(
            key: const Key('discover-error'),
            icon: Icons.error_outline,
            title: l10n.ng_discover_error_title,
            body: catError,
            actionLabel: l10n.ng_discover_retry,
            onAction: _controller.loadSkills,
            toneColor: c.danger,
          ),
        ),
      );
    }

    if (_controller.skillsInstalledStatus == DiscoverLoadStatus.error &&
        _controller.skillsInstalledError != null) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _StateBanner(
            key: const Key('discover-installed-error'),
            icon: Icons.error_outline,
            title: l10n.failed_to_load_skills,
            body: _controller.skillsInstalledError!,
            actionLabel: l10n.ng_discover_retry,
            onAction: _controller.loadSkillsInventory,
            toneColor: c.danger,
          ),
        ),
      );
    }

    if (items.isEmpty && !loading) {
      final hasFilter =
          _controller.query.trim().isNotEmpty ||
          _controller.filter != DiscoverFilterMode.all ||
          _controller.selectedSkillSource != 'all';
      if (catStatus != DiscoverLoadStatus.permissionDenied &&
          catStatus != DiscoverLoadStatus.unsupported &&
          catStatus != DiscoverLoadStatus.error) {
        widgets.add(
          NgEmpty(
            key: const Key('discover-empty'),
            icon: Icons.explore_off_outlined,
            title: l10n.ng_discover_empty_title,
            body: hasFilter
                ? l10n.ng_discover_empty_filtered
                : l10n.ng_h1ad_hub_empty_official,
            action: hasFilter
                ? FilledButton.tonal(
                    key: const Key('discover-clear-filters'),
                    onPressed: () {
                      _searchController.clear();
                      _controller.clearFilters();
                    },
                    child: Text(l10n.ng_discover_clear_filters),
                  )
                : null,
          ),
        );
      }
      return widgets;
    }

    for (final item in items) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _buildSkillCard(c, l10n, item),
        ),
      );
    }
    return widgets;
  }

  Widget _buildSkillCard(
    NgColors c,
    AppLocalizations l10n,
    DiscoverSkillItem item,
  ) {
    final busy = _controller.isItemBusy(item.keyId);
    final installState =
        item.installState ?? _controller.installRecordFor(item.keyId);
    final blocked =
        _controller.isInstallBlocked(item.keyId) ||
        (installState?.blocksNewInstall ?? false);
    final uncertain =
        _controller.uncertainMessageFor(item.keyId) ??
        (installState?.status == DiscoverInstallStatus.outcomeUnknown
            ? (installState?.errorMessage ?? 'Outcome unknown')
            : null);
    final isSpawned = installState?.status == DiscoverInstallStatus.spawned;
    final isFailed = installState?.status == DiscoverInstallStatus.failed;
    final cardKey = Key(
      'discover-skill-card-${item.identifier.isNotEmpty ? item.identifier : item.name}',
    );
    return NgCard(
      key: cardKey,
      onTap: () => showDiscoverSkillDetailSheet(
        context,
        controller: _controller,
        item: item,
        registerCloser: _registerCloser,
        onInstall: _installSkillFlow,
        onToggle: _toggleSkillFlow,
        onRemove: _removeSkillFlow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  item.name,
                  style: NgType.label.copyWith(color: c.text),
                ),
              ),
              if (item.installed)
                NgPill(
                  item.installedRecord != null
                      ? (item.enabled
                            ? l10n.ng_discover_status_enabled
                            : l10n.ng_discover_status_disabled)
                      : l10n.ng_discover_status_installed,
                  tone: item.installedRecord == null || item.enabled
                      ? NgTone.success
                      : NgTone.warning,
                ),
            ],
          ),
          if (item.description.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              item.description,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: NgType.bodySmall.copyWith(color: c.text2),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              if (item.source.isNotEmpty) NgPill(item.source),
              if (item.trustLevel.isNotEmpty) NgPill(item.trustLevel),
              if (item.category != null && item.category!.isNotEmpty)
                NgPill(item.category!),
              if (item.isFeatured)
                NgPill(l10n.ng_discover_badge_featured, tone: NgTone.accent),
              if (item.updateAvailable)
                NgPill(
                  l10n.ng_discover_status_update_available,
                  tone: NgTone.warning,
                ),
            ],
          ),
          if (isSpawned) ...[
            const SizedBox(height: 8),
            Text(
              l10n.ng_discover_install_spawned_pending(
                _controller.owner.targetLabel,
              ),
              key: Key('discover-pending-${item.name}'),
              style: NgType.caption.copyWith(color: c.accentText),
            ),
          ] else if (uncertain != null) ...[
            const SizedBox(height: 8),
            Text(
              l10n.ng_discover_install_outcome_unknown,
              key: Key('discover-uncertain-${item.name}'),
              style: NgType.caption.copyWith(color: c.warning),
            ),
          ] else if (isFailed &&
              (installState?.errorMessage?.isNotEmpty ?? false)) ...[
            const SizedBox(height: 8),
            Text(
              l10n.ng_discover_install_failed(installState!.errorMessage!),
              key: Key('discover-failed-${item.name}'),
              style: NgType.caption.copyWith(color: c.danger),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              OutlinedButton(
                key: Key('discover-skill-details-${item.name}'),
                onPressed: () => showDiscoverSkillDetailSheet(
                  context,
                  controller: _controller,
                  item: item,
                  registerCloser: _registerCloser,
                  onInstall: _installSkillFlow,
                  onToggle: _toggleSkillFlow,
                  onRemove: _removeSkillFlow,
                ),
                child: Text(l10n.ng_discover_details),
              ),
              if (!item.installed)
                FilledButton(
                  key: Key('discover-skill-install-${item.name}'),
                  onPressed: blocked ? null : () => _installSkillFlow(item),
                  child: Text(
                    uncertain != null
                        ? l10n.ng_discover_outcome_unknown_button
                        : (busy || isSpawned)
                        ? l10n.ng_discover_pending_install
                        : l10n.ng_discover_install,
                  ),
                )
              else if (item.installedRecord != null) ...[
                FilledButton.tonal(
                  key: Key('discover-skill-toggle-${item.name}'),
                  onPressed: busy
                      ? null
                      : () => _toggleSkillFlow(item, !item.enabled),
                  child: Text(
                    item.enabled
                        ? l10n.ng_discover_disable
                        : l10n.ng_discover_enable,
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  List<Widget> _buildPluginsBody(
    NgColors c,
    AppLocalizations l10n,
    List<DiscoverPluginItem> items,
  ) {
    final loading =
        _controller.pluginsInstalledStatus == DiscoverLoadStatus.loading ||
        _controller.pluginsCatalogueStatus == DiscoverLoadStatus.loading;
    final widgets = <Widget>[];

    if (loading) {
      widgets.add(
        const Padding(
          padding: EdgeInsets.only(bottom: 10),
          child: LinearProgressIndicator(key: Key('discover-loading')),
        ),
      );
    }

    final catStatus = _controller.pluginsCatalogueStatus;
    final catError = _controller.pluginsCatalogueError;

    if (catStatus == DiscoverLoadStatus.permissionDenied) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _StateBanner(
            key: const Key('discover-permission-denied'),
            icon: Icons.lock_outline,
            title: l10n.ng_discover_permission_denied_title,
            body: catError ?? l10n.ng_discover_permission_denied_body,
            actionLabel: l10n.ng_discover_retry,
            onAction: _controller.loadPlugins,
            toneColor: c.danger,
          ),
        ),
      );
    } else if (catStatus == DiscoverLoadStatus.unsupported) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _StateBanner(
            key: const Key('discover-unsupported'),
            icon: Icons.cloud_off_outlined,
            title: l10n.ng_discover_title,
            body: l10n.ng_discover_unsupported_plugins(
              catError ?? 'HTTP/RPC unsupported',
            ),
            actionLabel: l10n.ng_discover_retry,
            onAction: _controller.loadPluginsCatalogue,
            toneColor: c.text2,
          ),
        ),
      );
    } else if (catStatus == DiscoverLoadStatus.error && catError != null) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _StateBanner(
            key: const Key('discover-error'),
            icon: Icons.error_outline,
            title: l10n.ng_discover_error_title,
            body: catError,
            actionLabel: l10n.ng_discover_retry,
            onAction: _controller.loadPluginsCatalogue,
            toneColor: c.danger,
          ),
        ),
      );
    }

    if (_controller.pluginsInstalledStatus == DiscoverLoadStatus.error &&
        _controller.pluginsInstalledError != null) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _StateBanner(
            key: const Key('discover-installed-error'),
            icon: Icons.error_outline,
            title: l10n.ng_discover_error_title,
            body: _controller.pluginsInstalledError!,
            actionLabel: l10n.ng_discover_retry,
            onAction: _controller.loadPluginsInventory,
            toneColor: c.danger,
          ),
        ),
      );
    }

    if (items.isEmpty && !loading) {
      final hasFilter =
          _controller.query.trim().isNotEmpty ||
          _controller.filter != DiscoverFilterMode.all ||
          _controller.selectedPluginTier != 'all' ||
          _controller.selectedPluginCategory != 'all';
      if (catStatus != DiscoverLoadStatus.permissionDenied &&
          catStatus != DiscoverLoadStatus.unsupported &&
          catStatus != DiscoverLoadStatus.error) {
        widgets.add(
          NgEmpty(
            key: const Key('discover-empty'),
            icon: Icons.extension_off_outlined,
            title: l10n.ng_discover_empty_title,
            body: hasFilter
                ? l10n.ng_discover_empty_filtered
                : l10n.ng_discover_empty_title,
            action: hasFilter
                ? FilledButton.tonal(
                    key: const Key('discover-clear-filters'),
                    onPressed: () {
                      _searchController.clear();
                      _controller.clearFilters();
                    },
                    child: Text(l10n.ng_discover_clear_filters),
                  )
                : null,
          ),
        );
      }
      return widgets;
    }

    for (final item in items) {
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _buildPluginCard(c, l10n, item),
        ),
      );
    }
    return widgets;
  }

  Widget _buildPluginCard(
    NgColors c,
    AppLocalizations l10n,
    DiscoverPluginItem item,
  ) {
    final busy = _controller.isItemBusy(item.keyId);
    final installState =
        item.installState ?? _controller.installRecordFor(item.keyId);
    final blocked =
        _controller.isInstallBlocked(item.keyId) ||
        (installState?.blocksNewInstall ?? false);
    final uncertain =
        _controller.uncertainMessageFor(item.keyId) ??
        (installState?.status == DiscoverInstallStatus.outcomeUnknown
            ? (installState?.errorMessage ?? 'Outcome unknown')
            : null);
    final note = item.postInstallNote;
    final missingEnv = <String>{
      ...?note?.missingEnv,
      ...?item.installedRecord?.missingRequiredSettings,
    }.toList();
    final missingDeps = note?.missingDependencies ?? const <String>[];

    return NgCard(
      key: Key('discover-plugin-card-${item.name}'),
      onTap: () => showDiscoverPluginDetailSheet(
        context,
        controller: _controller,
        item: item,
        registerCloser: _registerCloser,
        onInstall: _installPluginFlow,
        onToggle: _togglePluginFlow,
        onUpdate: _updatePluginFlow,
        onRemove: _removePluginFlow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  item.displayName,
                  style: NgType.label.copyWith(color: c.text),
                ),
              ),
              if (item.installed)
                NgPill(
                  item.installedRecord != null
                      ? (item.enabled
                            ? l10n.ng_discover_status_enabled
                            : l10n.ng_discover_status_disabled)
                      : l10n.ng_discover_status_installed,
                  tone: item.installedRecord == null || item.enabled
                      ? NgTone.success
                      : NgTone.warning,
                ),
            ],
          ),
          if (item.description.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              item.description,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: NgType.bodySmall.copyWith(color: c.text2),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              if (item.tier.isNotEmpty) NgPill(item.tier),
              if (item.category.isNotEmpty) NgPill(item.category),
              if (item.version.isNotEmpty) NgPill('v${item.version}'),
              if (item.sha.length >= 8) NgPill(item.sha.substring(0, 8)),
              if (item.needsSetup)
                NgPill(
                  l10n.ng_discover_status_needs_setup,
                  tone: NgTone.warning,
                ),
              if (item.restartRequired)
                NgPill(
                  l10n.ng_discover_status_restart_required,
                  tone: NgTone.warning,
                ),
              if (item.updateAvailable)
                NgPill(
                  l10n.ng_discover_status_update_available,
                  tone: NgTone.warning,
                ),
            ],
          ),
          if (item.disabledStillRunning) ...[
            const SizedBox(height: 6),
            Text(
              l10n.ng_discover_disabled_still_running_note,
              key: Key('discover-disabled-still-running-${item.name}'),
              style: NgType.caption.copyWith(color: c.warning),
            ),
          ],
          if (missingDeps.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              l10n.ng_discover_missing_deps_banner(
                item.displayName,
                missingDeps.join(', '),
              ),
              key: Key('discover-missing-deps-${item.name}'),
              style: NgType.caption.copyWith(color: c.warning),
            ),
          ],
          if (note?.loadError?.isNotEmpty ?? false) ...[
            const SizedBox(height: 6),
            Text(
              note!.loadError!,
              key: Key('discover-load-error-${item.name}'),
              style: NgType.caption.copyWith(color: c.danger),
            ),
          ],
          if (missingEnv.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              l10n.ng_discover_setup_banner(
                item.displayName,
                missingEnv.join(', '),
              ),
              style: NgType.caption.copyWith(color: c.warning),
            ),
          ],
          if (uncertain != null) ...[
            const SizedBox(height: 8),
            Text(
              l10n.ng_discover_install_outcome_unknown,
              key: Key('discover-uncertain-${item.name}'),
              style: NgType.caption.copyWith(color: c.warning),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              OutlinedButton(
                key: Key('discover-plugin-details-${item.name}'),
                onPressed: () => showDiscoverPluginDetailSheet(
                  context,
                  controller: _controller,
                  item: item,
                  registerCloser: _registerCloser,
                  onInstall: _installPluginFlow,
                  onToggle: _togglePluginFlow,
                  onUpdate: _updatePluginFlow,
                  onRemove: _removePluginFlow,
                ),
                child: Text(l10n.ng_discover_details),
              ),
              if (!item.installed)
                FilledButton(
                  key: Key('discover-plugin-install-${item.name}'),
                  onPressed: blocked ? null : () => _installPluginFlow(item),
                  child: Text(
                    uncertain != null
                        ? l10n.ng_discover_outcome_unknown_button
                        : busy
                        ? l10n.ng_discover_pending_install
                        : l10n.ng_discover_install,
                  ),
                )
              else ...[
                if ((item.installedRecord?.key ?? '').isNotEmpty)
                  FilledButton.tonal(
                    key: Key('discover-plugin-toggle-${item.name}'),
                    onPressed: busy
                        ? null
                        : () => _togglePluginFlow(item, !item.enabled),
                    child: Text(
                      item.enabled
                          ? l10n.ng_discover_disable
                          : l10n.ng_discover_enable,
                    ),
                  ),
                if (item.updateAvailable)
                  FilledButton.tonal(
                    key: Key('discover-plugin-update-${item.name}'),
                    onPressed: busy ? null : () => _updatePluginFlow(item),
                    child: Text(l10n.ng_discover_update),
                  ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// Standalone screen wrapping [DiscoverCatalogueView] with [NgPage] chrome.
class DiscoverCatalogueScreen extends StatelessWidget {
  const DiscoverCatalogueScreen({
    super.key,
    required this.admin,
    this.owner,
    this.publicPluginFeedFetcher,
    this.initialCategory = DiscoverCategory.skills,
    this.onOpenHost,
  });

  final CapabilityAdmin admin;
  final DiscoverOwnerSnapshot? owner;
  final DiscoverPublicPluginFeedFetcher? publicPluginFeedFetcher;
  final DiscoverCategory initialCategory;
  final VoidCallback? onOpenHost;

  @override
  Widget build(BuildContext context) {
    final title =
        AppLocalizations.of(context)?.ng_discover_title ??
        ngL.ng_discover_title;
    return NgPage(
      title: title,
      body: SafeArea(
        top: false,
        child: DiscoverCatalogueView(
          admin: admin,
          owner: owner,
          publicPluginFeedFetcher: publicPluginFeedFetcher,
          initialCategory: initialCategory,
          onOpenHost: onOpenHost,
        ),
      ),
    );
  }
}

class _BannerCard extends StatelessWidget {
  const _BannerCard({
    super.key,
    required this.text,
    required this.color,
    required this.background,
    this.actionLabel,
    this.onAction,
  });

  final String text;
  final Color color;
  final Color background;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(NgRadii.md),
        border: Border.all(color: color),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, style: NgType.bodySmall.copyWith(color: color)),
          if (actionLabel != null && onAction != null) ...[
            const SizedBox(height: 8),
            TextButton(onPressed: onAction, child: Text(actionLabel!)),
          ],
        ],
      ),
    );
  }
}

class _StateBanner extends StatelessWidget {
  const _StateBanner({
    super.key,
    required this.icon,
    required this.title,
    required this.body,
    required this.toneColor,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String body;
  final Color toneColor;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final c = NgColors.of(context);
    return NgCard(
      borderColor: toneColor,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: toneColor, size: 20),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: NgType.label.copyWith(color: c.text)),
                const SizedBox(height: 4),
                Text(body, style: NgType.bodySmall.copyWith(color: c.text2)),
                if (actionLabel != null && onAction != null) ...[
                  const SizedBox(height: 8),
                  FilledButton.tonal(
                    onPressed: onAction,
                    child: Text(actionLabel!),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
