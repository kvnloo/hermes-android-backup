import 'agent_browser_annotate_models.dart';
import 'agent_browser_rules.dart';

/// Fixed event union accepted across the untrusted guest-page annotate bridge.
///
/// The page can ONLY propose element picks, area picks, or an Escape-triggered
/// exit. It can never trigger "Add to chat", composer mutation, or message send.
sealed class AnnotateBridgeEvent {
  const AnnotateBridgeEvent();
}

final class AnnotatePickElementEvent extends AnnotateBridgeEvent {
  const AnnotatePickElementEvent({
    required this.rect,
    required this.identity,
    required this.coversSecret,
  });

  final AnnotateRect rect;
  final AnnotateIdentity identity;
  final bool coversSecret;
}

final class AnnotatePickAreaEvent extends AnnotateBridgeEvent {
  const AnnotatePickAreaEvent({required this.rect, required this.coversSecret});

  final AnnotateRect rect;
  final bool coversSecret;
}

final class AnnotateEndEvent extends AnnotateBridgeEvent {
  const AnnotateEndEvent();
}

/// Strict parser and bounds enforcer for payloads drained from the untrusted
/// guest page during Annotate mode.
abstract final class AgentBrowserAnnotateBridge {
  static const double _maxCoord = 100000.0;

  /// Parses raw platform JS result from `drain()` into bounded bridge events.
  ///
  /// - Returns empty immediately when [annotateActive] is false.
  /// - Accepts only `'pick-element'`, `'pick-area'`, and `'end'`.
  /// - Caps accepted pick events so [currentPinCount] never exceeds [maxPins].
  static List<AnnotateBridgeEvent> parseDrainPayload(
    Object? raw, {
    required bool annotateActive,
    required int currentPinCount,
    int maxPins = annotateMaxPins,
  }) {
    if (!annotateActive) return const <AnnotateBridgeEvent>[];
    final decoded = AgentBrowserRules.decodeJsJsonResult(raw);
    if (decoded == null) return const <AnnotateBridgeEvent>[];
    final rawEvents = decoded['events'];
    if (rawEvents is! List) return const <AnnotateBridgeEvent>[];

    final remainingSlots = (maxPins - currentPinCount).clamp(0, maxPins);
    var picksAccepted = 0;
    final out = <AnnotateBridgeEvent>[];

    for (final entry in rawEvents) {
      if (out.length >= maxPins + 1) break;
      if (entry is! Map) continue;
      final type = entry['type'];
      if (type is! String) continue;

      if (type == 'end') {
        out.add(const AnnotateEndEvent());
        continue;
      }

      if (picksAccepted >= remainingSlots) continue;

      final rect = _parseRect(entry['rect']);
      if (rect == null) continue;
      final coversSecret = entry['coversSecret'] == true;

      if (type == 'pick-area') {
        picksAccepted++;
        out.add(AnnotatePickAreaEvent(rect: rect, coversSecret: coversSecret));
      } else if (type == 'pick-element') {
        final rawIdentity = entry['identity'];
        if (rawIdentity is! Map) continue;
        final identity = _parseIdentity(rawIdentity);
        picksAccepted++;
        out.add(
          AnnotatePickElementEvent(
            rect: rect,
            identity: identity,
            coversSecret: coversSecret,
          ),
        );
      }
      // Any other message type (e.g. spoofed 'add-to-chat', 'send', 'submit')
      // is intentionally ignored.
    }

    return out;
  }

  static AnnotateRect? _parseRect(Object? raw) {
    if (raw is! Map) return null;
    final x = _boundedCoord(raw['x']);
    final y = _boundedCoord(raw['y']);
    final width = _boundedCoord(raw['width']);
    final height = _boundedCoord(raw['height']);
    if (x == null || y == null || width == null || height == null) return null;
    if (width < 1.0 || height < 1.0) return null;
    return AnnotateRect(x: x, y: y, width: width, height: height);
  }

  static double? _boundedCoord(Object? value) {
    if (value is! num) return null;
    final d = value.toDouble();
    if (!d.isFinite) return null;
    return d.clamp(0.0, _maxCoord);
  }

  static AnnotateIdentity _parseIdentity(Map<dynamic, dynamic> raw) {
    final tag = raw['tag'] is String ? raw['tag'] as String : 'div';
    final selector = raw['selector'] is String ? raw['selector'] as String : '';
    final text = raw['text'] is String ? raw['text'] as String : '';
    final html = raw['html'] is String ? raw['html'] as String : '';
    final css = <String, String>{};
    final rawCss = raw['css'];
    if (rawCss is Map) {
      for (final key in annotateCssKeys) {
        final val = rawCss[key];
        if (val is String && val.isNotEmpty) {
          css[key] = val;
        }
      }
    }
    return compactAnnotateIdentity(
      tag: tag,
      selector: selector,
      text: text,
      html: html,
      css: css,
    );
  }
}
