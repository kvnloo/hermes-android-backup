import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/composer/context_status.dart';
import '../../core/l10n/l10n.dart';
import '../theme/nextgen_theme.dart';

/// Updates only the label, and only while its route and app are visible.
class VisibleStatusClock extends StatefulWidget {
  const VisibleStatusClock({
    super.key,
    required this.builder,
    this.running = false,
    this.until,
    this.now = DateTime.now,
  });

  final Widget Function(DateTime now) builder;
  final bool running;
  final DateTime? until;
  final DateTime Function() now;

  @override
  State<VisibleStatusClock> createState() => _VisibleStatusClockState();
}

class _VisibleStatusClockState extends State<VisibleStatusClock>
    with WidgetsBindingObserver {
  Timer? _timer;
  bool _visible = false;
  AppLifecycleState? _lifecycle;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lifecycle = WidgetsBinding.instance.lifecycleState;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible =
        TickerMode.valuesOf(context).enabled &&
        ModalRoute.isCurrentOf(context) != false;
    _arm();
  }

  @override
  void didUpdateWidget(VisibleStatusClock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.until != oldWidget.until) {
      _timer?.cancel();
      _timer = null;
    }
    _arm();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setState(() => _lifecycle = state);
    _arm();
  }

  void _arm() {
    final remaining = widget.until?.difference(widget.now());
    if (!_visible ||
        (_lifecycle != null && _lifecycle != AppLifecycleState.resumed) ||
        (!widget.running &&
            (remaining == null || remaining <= Duration.zero))) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    const second = Duration(seconds: 1);
    final delay =
        remaining != null && remaining > Duration.zero && remaining < second
        ? remaining
        : second;
    _timer ??= Timer(delay, () {
      _timer = null;
      setState(() {});
      _arm();
    });
  }

  @override
  Widget build(BuildContext context) => widget.builder(widget.now());

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }
}

class PromptCacheStatus extends StatelessWidget {
  const PromptCacheStatus({
    super.key,
    required this.until,
    this.turnStartedAt,
    this.now = DateTime.now,
  });
  final DateTime? until;
  final DateTime? turnStartedAt;
  final DateTime Function() now;

  @override
  Widget build(BuildContext context) {
    final end = until;
    if (end == null) return const SizedBox.shrink();
    final c = NgColors.of(context);
    final l = context.sharedL10n;
    return VisibleStatusClock(
      running: turnStartedAt != null,
      until: end,
      now: now,
      builder: (time) {
        final left = end.difference(time).inMilliseconds;
        return Padding(
          padding: const EdgeInsetsDirectional.symmetric(horizontal: 16),
          child: Wrap(
            spacing: 12,
            children: [
              Text(
                left > 0
                    ? l.ng_h1pa_cache_warm(formatDuration(left + 999))
                    : l.ng_h1pa_cache_cold,
                style: NgType.caption.copyWith(
                  color: left > 0 ? c.success : c.warning,
                ),
              ),
              if (turnStartedAt case final start?)
                Text(
                  l.ng_h1pa_turn_time(
                    formatDuration(time.difference(start).inMilliseconds),
                  ),
                  style: NgType.caption.copyWith(color: c.text2),
                ),
            ],
          ),
        );
      },
    );
  }
}
