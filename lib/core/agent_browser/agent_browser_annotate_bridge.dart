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

  /// Upper bound on raw array entries inspected per drain cycle so an untrusted
  /// page returning thousands of bogus items cannot stall the UI isolate.
  static const int _maxInspectedEntries = 64;

  static final RegExp _safeTagPattern = RegExp(r'^[a-z][a-z0-9-]{0,31}$');

  // Belt-and-suspenders secret detection on the Dart side in case an untrusted
  // page tampers with `coversSecret` or omits in-page clone redaction.
  static final RegExp _secretHtmlTagPattern = RegExp(
    r'<(?:input|textarea|select)\b[^>]*(?:type\s*=\s*["\x27]?(?:password|hidden)\b|(?:name|id|autocomplete)\s*=\s*["\x27]?[^"\x27>]*(?:key|token|secret|password|auth|session|credential|one-time-code|cc-number|cc-csc|cc-exp))[^>]*>',
    caseSensitive: false,
  );
  static final RegExp _secretTextareaBodyPattern = RegExp(
    r'(<textarea\b[^>]*(?:name|id|autocomplete)\s*=\s*["\x27]?[^"\x27>]*(?:key|token|secret|password|auth|session|credential|one-time-code|cc-number|cc-csc|cc-exp)[^>]*>)([\s\S]*?)(</textarea>)',
    caseSensitive: false,
  );
  static final RegExp _visibleSecretHtmlPattern = RegExp(
    r'<(?:input|textarea|select)\b[^>]*(?:type\s*=\s*["\x27]?password\b|(?:name|id|autocomplete)\s*=\s*["\x27]?[^"\x27>]*(?:key|token|secret|password|auth|session|credential|one-time-code|cc-number|cc-csc|cc-exp))|\bdata-secret\b',
    caseSensitive: false,
  );
  static final RegExp _secretAttrValuePattern = RegExp(
    r'([a-zA-Z0-9_-]*(?:key|token|secret|password|auth|session|credential)[a-zA-Z0-9_-]*)\s*=\s*("([^"]*)"|\x27([^\x27]*)\x27|([^\s>]+))',
    caseSensitive: false,
  );
  static final RegExp _inputValueAttrPattern = RegExp(
    r'\bvalue\s*=\s*("([^"]*)"|\x27([^\x27]*)\x27|([^\s>]+))',
    caseSensitive: false,
  );
  static final RegExp _secretSelectorPattern = RegExp(
    r'key|token|secret|password|auth|session|credential',
    caseSensitive: false,
  );

  /// True when a parsed element identity indicates a visible password or
  /// secret-looking control (even if the guest page sent `coversSecret: false`).
  static bool identityCoversSecret(AnnotateIdentity identity) {
    if (_visibleSecretHtmlPattern.hasMatch(identity.html)) return true;
    final tag = identity.tag;
    if ((tag == 'input' || tag == 'textarea' || tag == 'select') &&
        _secretSelectorPattern.hasMatch(identity.selector)) {
      return true;
    }
    return false;
  }

  /// Defensively scrubs secret attribute values and secret `<input>` `value`
  /// attributes in raw HTML received from an untrusted guest page.
  static String redactUntrustedHtml(String html) {
    if (html.isEmpty) return html;
    var scrubbed = html.replaceAllMapped(_secretAttrValuePattern, (m) {
      final attr = m.group(1)!;
      // Preserve structural attribute names like `type="password"` or `name="csrf_token"`.
      final lower = attr.toLowerCase();
      if (lower == 'type' ||
          lower == 'name' ||
          lower == 'id' ||
          lower == 'autocomplete') {
        return m.group(0)!;
      }
      return '$attr="[redacted]"';
    });
    scrubbed = scrubbed.replaceAllMapped(_secretHtmlTagPattern, (m) {
      final tagFragment = m.group(0)!;
      return tagFragment.replaceAll(
        _inputValueAttrPattern,
        'value="[redacted]"',
      );
    });
    scrubbed = scrubbed.replaceAllMapped(
      _secretTextareaBodyPattern,
      (m) => '${m.group(1)}[redacted]${m.group(3)}',
    );
    return scrubbed;
  }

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
    var inspected = 0;
    final out = <AnnotateBridgeEvent>[];

    for (final entry in rawEvents) {
      if (inspected >= _maxInspectedEntries) break;
      inspected++;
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
        final effectiveCoversSecret =
            coversSecret || identityCoversSecret(identity);
        picksAccepted++;
        out.add(
          AnnotatePickElementEvent(
            rect: rect,
            identity: identity,
            coversSecret: effectiveCoversSecret,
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
    final rawTag = raw['tag'] is String
        ? (raw['tag'] as String).trim().toLowerCase()
        : '';
    final tag = _safeTagPattern.hasMatch(rawTag) ? rawTag : 'div';
    final selector = raw['selector'] is String ? raw['selector'] as String : '';
    final text = raw['text'] is String ? raw['text'] as String : '';
    final rawHtml = raw['html'] is String ? raw['html'] as String : '';
    final html = redactUntrustedHtml(rawHtml);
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
