// Cross-machine peer room UI widgets: peer discovery in CreateRoomSheet,
// explicit grant confirmation dialog, and peer route status / Rejoin / Start
// Again Without Peer controls in BotRoomScreen.
import 'dart:async';

import 'package:flutter/material.dart';

import '../../nextgen/theme/nextgen_theme.dart';
import '../l10n/l10n.dart';
import '../services/connection_manager.dart';
import '../services/cross_machine_rooms.dart';
import '../services/remote_workspace.dart';

/// Maps a lender capability refusal reason (`PeerTargetState.reason`) to the
/// actionable localized operator guidance matching Desktop's `PEER_SETUP_TEXT`.
String peerSetupGuidanceText(AppLocalizations l, String reason) =>
    switch (reason) {
      'api_server_required' => l.ng_h1xm_peer_setup_api_server,
      'durable_run_storage_required' => l.ng_h1xm_peer_setup_run_storage,
      'gateway_roomlink_secret_unavailable' => l.ng_h1xm_peer_setup_room_key,
      'execution_policy_unsupported' => l.ng_h1xm_peer_setup_approvals,
      'endpoint_required' => l.ng_h1xm_peer_setup_address,
      'persistent_process_required' => l.ng_h1xm_peer_setup_background,
      'peer_invite_unsupported' ||
      'peer_target_unsupported' ||
      'text_only_required' ||
      'room_link_unavailable' => l.ng_h1xm_peer_setup_update,
      _ => l.ng_h1xm_peer_setup_generic,
    };

/// Localized compact badge label for a peer route status.
String peerStatusBadgeText(AppLocalizations l, String status) =>
    switch (status) {
      'ready' => l.ng_h1xm_peer_badge_ready,
      'needs_reauthorization' => l.ng_h1xm_peer_badge_reauth,
      'unavailable' => l.ng_h1xm_peer_badge_offline,
      _ => l.ng_h1xm_peer_badge_missing,
    };

/// Explicit confirmation dialog required before minting RoomLink peer grants
/// (`groups.peer.invite`) and registering them on the home gateway
/// (`groups.peer.register`).
Future<bool> showPeerGrantConfirmationDialog(
  BuildContext context, {
  required String homeLabel,
  required List<String> targets,
}) async {
  final l = context.sharedL10n;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      key: const Key('room-peer-grant-confirm-dialog'),
      title: Text(l.ng_h1xm_peer_grant_confirm_title),
      content: SingleChildScrollView(
        child: Text(
          l.ng_h1xm_peer_grant_confirm_body(homeLabel, targets.join(', ')),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('room-peer-grant-cancel'),
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(l.cancel),
        ),
        FilledButton(
          key: const Key('room-peer-grant-confirm'),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(l.ng_h1xm_peer_grant_confirm_action),
        ),
      ],
    ),
  );
  return confirmed == true;
}

/// Optional peer-bot discovery and selection section embedded inside
/// [CreateRoomSheet] when the home gateway supports `groups.peer.register` and
/// other saved connections exist. Never dials any peer automatically.
class CreateRoomPeerPickerSection extends StatelessWidget {
  const CreateRoomPeerPickerSection({
    super.key,
    required this.peerConnections,
    required this.selectedPeerConnectionId,
    this.peerPickerEpoch = 0,
    required this.onPeerConnectionChanged,
    required this.onDiscover,
    required this.discovering,
    required this.discoveryError,
    required this.discoveredBots,
    required this.selectedPeerKeys,
    required this.totalSelectedCount,
    required this.enabled,
    required this.onTogglePeerBot,
  });

  final List<SavedConnection> peerConnections;
  final String? selectedPeerConnectionId;
  final int peerPickerEpoch;
  final ValueChanged<String?> onPeerConnectionChanged;
  final VoidCallback onDiscover;
  final bool discovering;
  final String? discoveryError;
  final List<DiscoveredPeerBot> discoveredBots;
  final Set<String> selectedPeerKeys;
  final int totalSelectedCount;
  final bool enabled;
  final void Function(DiscoveredPeerBot bot, bool selected) onTogglePeerBot;

  @override
  Widget build(BuildContext context) {
    if (peerConnections.isEmpty) return const SizedBox.shrink();
    final l = context.sharedL10n;
    final c = NgColors.of(context);
    final atMax = totalSelectedCount >= roomMaxMembers;
    final currentId = peerConnections.any((p) => p.id == selectedPeerConnectionId)
        ? selectedPeerConnectionId
        : null;
    final readyBots = [
      for (final b in discoveredBots)
        if (b.ready) b,
    ];
    final blockedBots = [
      for (final b in discoveredBots)
        if (!b.ready) b,
    ];

    return Container(
      key: const Key('room-create-peer-section'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(NgRadii.sm),
        border: Border.all(color: c.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l.ng_h1xm_peer_bots_section,
            style: NgType.label.copyWith(color: c.text),
          ),
          const SizedBox(height: 4),
          Text(
            l.ng_h1xm_peer_bots_hint,
            style: NgType.caption.copyWith(color: c.text2),
          ),
          const SizedBox(height: 10),
          KeyedSubtree(
            key: ValueKey(peerPickerEpoch),
            child: DropdownButtonFormField<String>(
              key: const Key('room-create-peer-gateway-picker'),
              isExpanded: true,
              initialValue: currentId,
              decoration: InputDecoration(
                labelText: l.ng_h1xm_peer_gateway_label,
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              items: [
                for (final conn in peerConnections)
                  DropdownMenuItem<String>(
                    value: conn.id,
                    child: Text(
                      conn.label.isNotEmpty ? conn.label : conn.host,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: enabled && !discovering
                  ? onPeerConnectionChanged
                  : null,
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton.icon(
              key: const Key('room-create-peer-discover'),
              icon: discovering
                  ? const SizedBox.square(
                      dimension: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.travel_explore_outlined, size: 18),
              label: Text(
                discovering
                    ? l.ng_h1xm_peer_discovering
                    : l.ng_h1xm_peer_discover_action,
              ),
              onPressed: enabled && !discovering && currentId != null
                  ? onDiscover
                  : null,
            ),
          ),
          if (discoveryError != null) ...[
            const SizedBox(height: 8),
            Text(
              discoveryError!,
              key: const Key('room-create-peer-error'),
              style: NgType.caption.copyWith(color: c.danger),
            ),
          ],
          if (readyBots.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final bot in readyBots)
                  Builder(
                    builder: (_) {
                      final isSelected = selectedPeerKeys.contains(
                        bot.selectionKey,
                      );
                      final canTap = enabled && (isSelected || !atMax);
                      return FilterChip(
                        key: Key(
                          'room-peer-chip-${bot.connection.id}-${bot.profile.name}',
                        ),
                        label: Text(
                          '${bot.profile.title} · ${bot.connection.label}',
                          overflow: TextOverflow.ellipsis,
                        ),
                        selected: isSelected,
                        onSelected: canTap
                            ? (v) => onTogglePeerBot(bot, v)
                            : null,
                      );
                    },
                  ),
              ],
            ),
          ],
          if (blockedBots.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (final bot in blockedBots)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  l.ng_h1xm_peer_setup_needed(
                    '${bot.profile.title} (${bot.connection.label})',
                    peerSetupGuidanceText(l, bot.unavailableReason),
                  ),
                  key: Key(
                    'room-peer-blocked-${bot.connection.id}-${bot.profile.name}',
                  ),
                  style: NgType.caption.copyWith(color: c.text2),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// Renders peer-member join/recovery rows in [BotRoomScreen] (mirroring
/// Desktop's `CanonicalPeerJoinRows`).
class RoomPeerJoinSection extends StatelessWidget {
  const RoomPeerJoinSection({
    super.key,
    required this.peerViews,
    required this.peerErrors,
    required this.busy,
    required this.canStartWithout,
    required this.onRejoin,
    required this.onStartWithout,
  });

  final List<PeerMemberRouteView> peerViews;
  final Map<String, String> peerErrors;
  final bool busy;
  final bool canStartWithout;
  final void Function(RoomMember member, String status) onRejoin;
  final void Function(RoomMember member) onStartWithout;

  @override
  Widget build(BuildContext context) {
    final away = [
      for (final view in peerViews)
        if (!view.isReady) view,
    ];
    if (away.isEmpty) return const SizedBox.shrink();
    final l = context.sharedL10n;
    final c = NgColors.of(context);

    return Container(
      key: const Key('room-peer-join-section'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: BorderRadius.circular(NgRadii.md),
        border: Border.all(color: c.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l.ng_h1xm_peer_join_section,
            style: NgType.label.copyWith(color: c.text),
          ),
          const SizedBox(height: 8),
          for (final view in away) ...[
            _PeerJoinRow(
              view: view,
              errorText: peerErrors[view.member.memberId],
              busy: busy,
              canStartWithout: canStartWithout,
              onRejoin: () => onRejoin(view.member, view.status),
              onStartWithout: () => onStartWithout(view.member),
            ),
            const SizedBox(height: 8),
          ],
        ],
      ),
    );
  }
}

class _PeerJoinRow extends StatelessWidget {
  const _PeerJoinRow({
    required this.view,
    required this.errorText,
    required this.busy,
    required this.canStartWithout,
    required this.onRejoin,
    required this.onStartWithout,
  });

  final PeerMemberRouteView view;
  final String? errorText;
  final bool busy;
  final bool canStartWithout;
  final VoidCallback onRejoin;
  final VoidCallback onStartWithout;

  @override
  Widget build(BuildContext context) {
    final l = context.sharedL10n;
    final c = NgColors.of(context);
    final name = view.member.title;
    final message = switch (view.status) {
      'needs_reauthorization' => l.ng_h1xm_peer_status_reauth(name),
      'unavailable' => l.ng_h1xm_peer_status_offline(name),
      _ => l.ng_h1xm_peer_status_missing(name),
    };

    return Container(
      key: Key('room-peer-row-${view.member.memberId}'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(NgRadii.sm),
        border: Border.all(color: c.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(message, style: NgType.bodySmall.copyWith(color: c.text)),
          if (errorText != null && errorText!.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              errorText!,
              key: Key('room-peer-error-${view.member.memberId}'),
              style: NgType.caption.copyWith(color: c.danger),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonal(
                key: Key('room-peer-rejoin-${view.member.memberId}'),
                onPressed: busy ? null : onRejoin,
                child: Text(l.ng_h1xm_peer_rejoin_action),
              ),
              if (canStartWithout)
                OutlinedButton(
                  key: Key('room-peer-without-${view.member.memberId}'),
                  onPressed: busy ? null : onStartWithout,
                  child: Text(l.ng_h1xm_peer_start_without_action(name)),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Dialog allowing the user to explicitly select which saved peer gateway hosts
/// [member] before confirming a RoomLink grant mint.
Future<SavedConnection?> showSelectPeerGatewayDialog(
  BuildContext context, {
  required RoomMember member,
  required List<SavedConnection> peerConnections,
}) async {
  final l = context.sharedL10n;
  if (peerConnections.isEmpty) {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('room-peer-no-saved-dialog'),
        title: Text(l.ng_h1xm_peer_rejoin_select_gateway(member.title)),
        content: Text(l.ng_h1xm_peer_rejoin_no_saved),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l.close),
          ),
        ],
      ),
    );
    return null;
  }
  var selectedId = peerConnections.first.id;
  return showDialog<SavedConnection>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setDialogState) => AlertDialog(
        key: const Key('room-peer-select-gateway-dialog'),
        title: Text(l.ng_h1xm_peer_rejoin_select_gateway(member.title)),
        content: DropdownButtonFormField<String>(
          key: const Key('room-peer-select-gateway-dropdown'),
          isExpanded: true,
          initialValue: selectedId,
          decoration: InputDecoration(
            labelText: l.ng_h1xm_peer_gateway_label,
            border: const OutlineInputBorder(),
          ),
          items: [
            for (final conn in peerConnections)
              DropdownMenuItem<String>(
                value: conn.id,
                child: Text(
                  conn.label.isNotEmpty ? conn.label : conn.host,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: (value) {
            if (value != null) setDialogState(() => selectedId = value);
          },
        ),
        actions: [
          TextButton(
            key: const Key('room-peer-select-gateway-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l.cancel),
          ),
          FilledButton(
            key: const Key('room-peer-select-gateway-continue'),
            onPressed: () {
              final chosen = peerConnections
                  .where((c) => c.id == selectedId)
                  .firstOrNull;
              Navigator.of(dialogContext).pop(chosen);
            },
            child: Text(l.ng_h1xm_peer_rejoin_action),
          ),
        ],
      ),
    ),
  );
}
