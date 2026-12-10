import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/capabilities/capability_admin.dart';
import '../../core/capabilities/discover_models.dart';
import '../../core/capabilities/discover_view.dart';
import '../../core/screens/host_operations_screen.dart';
import 'nextgen_scope.dart';

/// Reachable Discover Skills & Plugins page for NextGen (both compact/More
/// and desktop/command-palette navigation), backed by the shared
/// [DiscoverCatalogueScreen] and [CapabilityAdmin].
class NgDiscoverPage extends StatelessWidget {
  const NgDiscoverPage({
    super.key,
    this.initialCategory = DiscoverCategory.skills,
    this.publicPluginFeedFetcher,
  });

  final DiscoverCategory initialCategory;

  @visibleForTesting
  final DiscoverPublicPluginFeedFetcher? publicPluginFeedFetcher;

  @override
  Widget build(BuildContext context) {
    final gateway = NgScope.of(context).gateway;
    final admin = CapabilityAdmin.fromDashboard(
      gateway.dashboard,
      profile: gateway.profile,
      rpc: (method, params) async {
        await gateway.connected();
        return gateway.call(
          method,
          params,
          timeout: method == 'plugins.manage'
              ? const Duration(seconds: 120)
              : const Duration(seconds: 45),
        );
      },
    );
    final owner = DiscoverOwnerSnapshot.fromConnection(
      gateway.connection,
      gatewayIdentity: gateway,
      profileOverride: gateway.profile,
    );
    return DiscoverCatalogueScreen(
      admin: admin,
      owner: owner,
      initialCategory: initialCategory,
      publicPluginFeedFetcher: publicPluginFeedFetcher,
      onOpenHost: () {
        final scope = NgScope.maybeOf(context);
        if (scope == null) return;
        unawaited(
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => HostOperationsScreen(
                owner: scope.gateway.workspace,
                route: scope.gateway.workspace.route(),
                connection: scope.gateway.connection,
              ),
            ),
          ),
        );
      },
    );
  }
}
