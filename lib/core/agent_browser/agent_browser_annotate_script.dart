import 'dart:convert';

import 'agent_browser_annotate_models.dart';

/// Self-contained, ES5-compatible injected overlay script for Agent Browser
/// Annotate mode.
///
/// Mirrors Hermes Desktop's guest overlay
/// (`hermes-agent/apps/desktop/src/lib/preview-annotate/in-page.ts`, MIT
/// licence; see `NOTICE.md`), adapted for Ares's pull-only WebView boundary:
/// - No JavaScript channels, no Ares bridge object, no app credentials.
/// - Closed Shadow DOM overlay (`ares-annotate`) with CSP-safe `setProperty`
///   styles so page scripts cannot tamper with pin markers.
/// - Supports mouse click/drag, touch tap/drag, wheel scrolling, and Escape to
///   exit Annotate mode.
/// - Queues bounded pick events internally; Ares pulls them via `drain()` only
///   while Annotate mode is active.
abstract final class AgentBrowserAnnotateScript {
  /// Builds the install expression fenced by a monotonic [sessionId], matching
  /// Desktop's `overlayInstallScript` (`preview-annotate-host.ts`).
  static String buildInstallCall(int sessionId) {
    return '(function(){try{'
        'if((window.__aresAnnotateSession||0)>=$sessionId)return JSON.stringify({ok:true,stale:true});'
        'window.__aresAnnotateSession=$sessionId;'
        'if(window.__aresAnnotate&&window.__aresAnnotate.teardown){window.__aresAnnotate.teardown();}'
        'var factory=$source;'
        'var api=factory(document,window);'
        'window.__aresAnnotate=api;'
        'api.install();'
        'return JSON.stringify({ok:true,installed:api.isInstalled()});'
        '}catch(e){return JSON.stringify({ok:false,error:String(e)});}})()';
  }

  /// Tears down the overlay if no newer [sessionId] has taken ownership.
  static String buildTeardownCall(int sessionId) {
    return '(function(){try{'
        'if((window.__aresAnnotateSession||0)>$sessionId)return JSON.stringify({ok:true,stale:true});'
        'window.__aresAnnotateSession=$sessionId;'
        'if(window.__aresAnnotate&&window.__aresAnnotate.teardown){window.__aresAnnotate.teardown();}'
        'window.__aresAnnotate=null;'
        'return JSON.stringify({ok:true});'
        '}catch(e){return JSON.stringify({ok:false,error:String(e)});}})()';
  }

  /// Syncs the numbered blue pin markers rendered on the guest page.
  static String buildSyncPinsCall(List<AnnotatePin> pins) {
    final encoded = jsonEncode(
      pins.map((p) => p.toOverlayChromeJson()).toList(growable: false),
    );
    return '(function(){try{'
        'if(!window.__aresAnnotate)return JSON.stringify({ok:false});'
        'window.__aresAnnotate.showPins($encoded);'
        'return JSON.stringify({ok:true,markers:window.__aresAnnotate.getMarkerNumbers()});'
        '}catch(e){return JSON.stringify({ok:false,error:String(e)});}})()';
  }

  /// Drains queued pick/end events from the overlay as a JSON string.
  static String buildDrainCall() {
    return '(function(){try{'
        'if(!window.__aresAnnotate)return JSON.stringify({events:[]});'
        'return JSON.stringify({events:window.__aresAnnotate.drain()});'
        '}catch(e){return JSON.stringify({events:[],error:String(e)});}})()';
  }

  /// Dresses the overlay for one region capture: shows only the target marker
  /// and hides neighbouring saved pins and hover chrome.
  static String buildBeginCaptureCall(AnnotateRect rect, int number) {
    final rectJson = jsonEncode(rect.toJson());
    return '(function(){try{'
        'if(!window.__aresAnnotate)return JSON.stringify({ok:false});'
        'var ok=window.__aresAnnotate.beginCapture($rectJson,$number);'
        'return JSON.stringify({ok:!!ok});'
        '}catch(e){return JSON.stringify({ok:false,error:String(e)});}})()';
  }

  /// Restores saved pins and clears draft chrome after a region capture.
  static String buildEndCaptureCall() {
    return '(function(){try{'
        'if(window.__aresAnnotate)window.__aresAnnotate.endCapture();'
        'return JSON.stringify({ok:true});'
        '}catch(e){return JSON.stringify({ok:false,error:String(e)});}})()';
  }

  /// Single ES5 factory function constant `(function(doc, win) { ... })`.
  ///
  /// Exposed directly so unit tests can execute the exact injected source in
  /// Node against a fake DOM and fake bridge.
  static const String source = r'''(function (doc, win) {
  'use strict';

  // Guest-page overlay blue matching Desktop's ANNOTATE_BLUE (#2F80ED).
  var BLUE = 'rgb(47, 128, 237)';
  var FILL = 'rgba(47, 128, 237, 0.14)';
  var MARKER_SIZE = 22;
  var STROKE = '2px';
  var HTML_BUDGET = 600;
  var MAX_TEXT = 80;
  var MAX_SELECTOR = 180;
  var MAX_CSS_VALUE = 80;
  var MAX_QUEUE = 20;
  var CROP_PAD = 12;
  var SECRET_NAME = /key|token|secret|password|auth|session|credential/;
  var SECRET_AC_TOKENS = {
    'current-password': true,
    'new-password': true,
    'one-time-code': true,
    'cc-number': true,
    'cc-csc': true
  };
  var CSS_KEYS = [
    'color',
    'background-color',
    'font-size',
    'font-family',
    'font-weight',
    'line-height',
    'letter-spacing',
    'text-align',
    'display',
    'position',
    'width',
    'height',
    'max-width',
    'padding',
    'margin',
    'border',
    'border-radius',
    'box-shadow',
    'opacity',
    'overflow',
    'z-index',
    'transform',
    'flex-direction',
    'gap',
    'grid-template-columns',
    'justify-content',
    'align-items'
  ];

  var host = null;
  var shadow = null;
  var hoverBox = null;
  var draftBox = null;
  var marquee = null;
  var pinsLayer = null;
  var queued = [];
  var drag = null;
  var areaForced = false;
  var touchActive = false;
  var livePins = [];
  var raf = 0;

  function setStyle(el, props) {
    if (!el || !el.style || !el.style.setProperty) return;
    for (var name in props) {
      if (Object.prototype.hasOwnProperty.call(props, name)) {
        el.style.setProperty(name, props[name]);
      }
    }
  }

  function clip(value, max) {
    var trimmed = String(value || '').replace(/\s+/g, ' ').trim();
    if (trimmed.length <= max) return trimmed;
    return trimmed.slice(0, max - 1) + '\u2026';
  }

  function emit(event) {
    if (queued.length >= MAX_QUEUE) {
      if (event.type === 'end') {
        queued[queued.length - 1] = event;
      }
      return;
    }
    queued.push(event);
  }

  function box(el) {
    var r = el.getBoundingClientRect();
    return {
      x: isFinite(r.left) ? r.left : 0,
      y: isFinite(r.top) ? r.top : 0,
      width: isFinite(r.width) ? Math.max(1, r.width) : 1,
      height: isFinite(r.height) ? Math.max(1, r.height) : 1
    };
  }

  function pageOffset() {
    var scrolling = doc.scrollingElement || doc.documentElement || {};
    return {
      x: (win && typeof win.scrollX === 'number') ? win.scrollX : (scrolling.scrollLeft || 0),
      y: (win && typeof win.scrollY === 'number') ? win.scrollY : (scrolling.scrollTop || 0)
    };
  }

  function toPage(rect) {
    var off = pageOffset();
    return {
      x: rect.x + off.x,
      y: rect.y + off.y,
      width: rect.width,
      height: rect.height
    };
  }

  function toView(pageRect) {
    var off = pageOffset();
    return {
      x: pageRect.x - off.x,
      y: pageRect.y - off.y,
      width: pageRect.width,
      height: pageRect.height
    };
  }

  function cssEscape(value) {
    value = String(value || '');
    if (win && win.CSS && typeof win.CSS.escape === 'function') {
      return win.CSS.escape(value);
    }
    return value.replace(/([^\w-])/g, '\\$1');
  }

  function canScroll(node, axis) {
    if (!win || !win.getComputedStyle || !node) return false;
    var st = win.getComputedStyle(node);
    if (!st) return false;
    var overflow = axis === 'y' ? st.overflowY : st.overflowX;
    if (overflow !== 'auto' && overflow !== 'scroll' && overflow !== 'overlay') {
      return false;
    }
    return axis === 'y'
      ? node.scrollHeight > node.clientHeight + 1
      : node.scrollWidth > node.clientWidth + 1;
  }

  function cssPath(el) {
    var parts = [];
    var node = el;
    while (node && node.nodeType === 1 && parts.length < 5) {
      var tag = String(node.tagName || 'div').toLowerCase();
      if (node.id) {
        parts.unshift('#' + cssEscape(node.id));
        break;
      }
      var clsRaw = (node.getAttribute && node.getAttribute('class')) || '';
      var clsList = String(clsRaw).trim().split(/\s+/).filter(Boolean).slice(0, 2);
      var cls = '';
      for (var c = 0; c < clsList.length; c++) {
        cls += '.' + cssEscape(clsList[c]);
      }
      var sel = tag + cls;
      var parent = node.parentElement;
      if (parent && parent.children) {
        var same = [];
        for (var i = 0; i < parent.children.length; i++) {
          if (parent.children[i].tagName === node.tagName) {
            same.push(parent.children[i]);
          }
        }
        if (same.length > 1) {
          sel += ':nth-of-type(' + (same.indexOf(node) + 1) + ')';
        }
      }
      parts.unshift(sel);
      node = parent;
      if (node && (node === doc.documentElement || tag === 'body')) {
        break;
      }
    }
    return clip(parts.join('>'), MAX_SELECTOR);
  }

  function readCss(el) {
    var out = {};
    var computed = win && win.getComputedStyle ? win.getComputedStyle(el) : null;
    if (!computed) return out;
    for (var i = 0; i < CSS_KEYS.length; i++) {
      var key = CSS_KEYS[i];
      var val = '';
      if (typeof computed.getPropertyValue === 'function') {
        val = String(computed.getPropertyValue(key) || '').trim();
      } else if (computed[key] !== undefined) {
        val = String(computed[key] || '').trim();
      }
      if (!val || val === 'normal' || val === 'none' || val === 'auto' || val === '0px') {
        continue;
      }
      out[key] = clip(val, MAX_CSS_VALUE);
    }
    return out;
  }

  function looksSecret(value) {
    return SECRET_NAME.test(String(value || '').toLowerCase());
  }

  function hasSecretAutocomplete(ac) {
    var raw = String(ac || '').toLowerCase().trim();
    if (!raw) return false;
    if (looksSecret(raw)) return true;
    var parts = raw.split(/\s+/);
    for (var i = 0; i < parts.length; i++) {
      var tok = parts[i];
      if (!tok) continue;
      if (SECRET_AC_TOKENS[tok] || tok.indexOf('cc-exp') === 0) {
        return true;
      }
    }
    return false;
  }

  function isSecretControl(node) {
    if (!node || !node.tagName) return false;
    var tag = String(node.tagName).toLowerCase();
    var type = String((node.getAttribute && node.getAttribute('type')) || node.type || '').toLowerCase();
    if (tag === 'input' && (type === 'password' || type === 'hidden')) {
      return true;
    }
    if (tag === 'input' || tag === 'textarea' || tag === 'select') {
      return (
        looksSecret((node.getAttribute && node.getAttribute('name')) || '') ||
        looksSecret(node.id || '') ||
        hasSecretAutocomplete((node.getAttribute && node.getAttribute('autocomplete')) || '')
      );
    }
    return !!(node.hasAttribute && node.hasAttribute('data-secret'));
  }

  function isVisibleSecretControl(node) {
    if (!isSecretControl(node)) return false;
    var tag = String(node.tagName || '').toLowerCase();
    var type = String((node.getAttribute && node.getAttribute('type')) || node.type || '').toLowerCase();
    if (tag === 'input' && type === 'hidden') return false;
    if (win && win.getComputedStyle) {
      var st = win.getComputedStyle(node);
      if (st && (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0')) {
        return false;
      }
    }
    return true;
  }

  function clearControlValue(node) {
    var tag = String(node.tagName || '').toLowerCase();
    if (tag === 'input' || tag === 'select') {
      try { node.value = '[redacted]'; } catch (e) {}
      if (node.setAttribute) node.setAttribute('value', '[redacted]');
    }
    if (tag === 'textarea') {
      try { node.value = '[redacted]'; } catch (e) {}
      node.textContent = '[redacted]';
    }
    if (node.hasAttribute && node.hasAttribute('data-secret') &&
        tag !== 'input' && tag !== 'textarea' && tag !== 'select') {
      node.textContent = '[redacted]';
    }
  }

  function attrNamesOf(node) {
    if (typeof node.getAttributeNames === 'function') {
      return node.getAttributeNames();
    }
    var out = [];
    if (node.attributes && typeof node.attributes.length === 'number') {
      for (var i = 0; i < node.attributes.length; i++) {
        if (node.attributes[i] && node.attributes[i].name) {
          out.push(node.attributes[i].name);
        }
      }
    }
    return out;
  }

  function redactClone(el) {
    var clone = null;
    try {
      clone = el.cloneNode(true);
    } catch (e) {
      return null;
    }
    var nodes = [clone];
    if (clone && typeof clone.querySelectorAll === 'function') {
      var nested = clone.querySelectorAll('*');
      for (var i = 0; i < nested.length; i++) {
        nodes.push(nested[i]);
      }
    }
    for (var n = 0; n < nodes.length; n++) {
      var node = nodes[n];
      var names = attrNamesOf(node);
      for (var a = 0; a < names.length; a++) {
        if (looksSecret(names[a]) && node.setAttribute) {
          node.setAttribute(names[a], '[redacted]');
        }
      }
      if (isSecretControl(node)) {
        clearControlValue(node);
      }
    }
    return clone;
  }

  function rectsOverlap(a, b) {
    return (
      a.x < b.x + b.width &&
      a.x + a.width > b.x &&
      a.y < b.y + b.height &&
      a.y + a.height > b.y
    );
  }

  function rectCoversSecret(rect) {
    if (!rect || typeof doc.querySelectorAll !== 'function') return false;
    var padded = {
      x: Math.max(0, rect.x - CROP_PAD),
      y: Math.max(0, rect.y - CROP_PAD),
      width: rect.width + CROP_PAD * 2,
      height: rect.height + CROP_PAD * 2
    };
    var candidates = doc.querySelectorAll('input, textarea, select, [data-secret]');
    for (var i = 0; i < candidates.length; i++) {
      var node = candidates[i];
      if (!isVisibleSecretControl(node)) continue;
      if (typeof node.getBoundingClientRect !== 'function') continue;
      var r = node.getBoundingClientRect();
      if (!r || r.width <= 0 || r.height <= 0) continue;
      var nr = { x: r.left, y: r.top, width: r.width, height: r.height };
      if (rectsOverlap(padded, nr)) return true;
    }
    return false;
  }

  function budgetHtml(html) {
    html = String(html || '');
    if (html.length <= HTML_BUDGET) return html;
    return html.slice(0, HTML_BUDGET - 1) + '\u2026';
  }

  function identityOf(el) {
    var clone = redactClone(el);
    var rawHtml = clone && typeof clone.outerHTML === 'string' ? clone.outerHTML : '';
    var rawText = clone ? String(clone.textContent || '').replace(/\s+/g, ' ').trim() : '';
    return {
      tag: String(el.tagName || 'div').toLowerCase(),
      selector: cssPath(el),
      text: clip(rawText, MAX_TEXT),
      html: budgetHtml(rawHtml),
      css: readCss(el)
    };
  }

  function underPoint(x, y) {
    if (typeof doc.elementFromPoint !== 'function') return null;
    if (!host) return doc.elementFromPoint(x, y);
    var prev = host.style && host.style.getPropertyValue
      ? host.style.getPropertyValue('pointer-events')
      : 'auto';
    setStyle(host, { 'pointer-events': 'none' });
    var hit = doc.elementFromPoint(x, y);
    setStyle(host, { 'pointer-events': prev || 'auto' });
    if (!hit || hit === host || hit === doc.documentElement || hit === doc.body) {
      return null;
    }
    return hit;
  }

  function place(el, rect) {
    setStyle(el, {
      'left': rect.x + 'px',
      'top': rect.y + 'px',
      'width': Math.max(1, rect.width) + 'px',
      'height': Math.max(1, rect.height) + 'px'
    });
  }

  function paintOutline(el, heavy) {
    setStyle(el, {
      'background': heavy ? FILL : 'transparent',
      'border': STROKE + ' solid ' + BLUE,
      'border-radius': '4px',
      'box-shadow': heavy
        ? '0 0 0 1px ' + BLUE + ', 0 8px 24px rgba(15, 23, 42, 0.18)'
        : '0 0 0 1px ' + BLUE,
      'box-sizing': 'border-box',
      'pointer-events': 'none',
      'position': 'fixed'
    });
  }

  function makeMarker(number) {
    var mark = doc.createElement('div');
    mark.setAttribute('data-annotate-marker', String(number));
    mark.textContent = String(number);
    setStyle(mark, {
      'align-items': 'center',
      'background': BLUE,
      'border': '2px solid #fff',
      'border-radius': '999px',
      'box-shadow': '0 2px 8px rgba(15, 23, 42, 0.28)',
      'color': '#fff',
      'display': 'flex',
      'font-family': "-apple-system, 'Segoe UI', sans-serif",
      'font-size': '11px',
      'font-weight': '700',
      'height': MARKER_SIZE + 'px',
      'justify-content': 'center',
      'left': (-MARKER_SIZE / 2) + 'px',
      'letter-spacing': '0',
      'line-height': '1',
      'pointer-events': 'none',
      'position': 'absolute',
      'top': (-MARKER_SIZE / 2) + 'px',
      'width': MARKER_SIZE + 'px',
      'z-index': '2'
    });
    return mark;
  }

  function relocate() {
    for (var i = 0; i < livePins.length; i++) {
      var pin = livePins[i];
      if (pin.el && pin.el.isConnected) {
        pin.page = toPage(box(pin.el));
        place(pin.wrap, box(pin.el));
      } else {
        place(pin.wrap, toView(pin.page));
      }
    }
  }

  function loop() {
    if (!host || !host.isConnected) {
      raf = 0;
      return;
    }
    relocate();
    if (win && typeof win.requestAnimationFrame === 'function') {
      raf = win.requestAnimationFrame(loop);
    }
  }

  function ensureLoop() {
    if (win && typeof win.requestAnimationFrame === 'function' && !raf) {
      raf = win.requestAnimationFrame(loop);
    }
  }

  function ensure() {
    if (host && shadow && hoverBox && draftBox && marquee && pinsLayer) {
      return;
    }
    if (doc.querySelectorAll) {
      var stale = doc.querySelectorAll('ares-annotate');
      for (var i = 0; i < stale.length; i++) {
        if (stale[i].remove) stale[i].remove();
      }
    }
    host = doc.createElement('ares-annotate');
    host.setAttribute('aria-hidden', 'true');
    host.setAttribute('data-annotate-host', 'true');
    setStyle(host, {
      'background': 'transparent',
      'border': '0',
      'cursor': 'crosshair',
      'display': 'block',
      'height': '100%',
      'inset': '0',
      'margin': '0',
      'overflow': 'visible',
      'padding': '0',
      'pointer-events': 'auto',
      'position': 'fixed',
      'touch-action': 'none',
      'user-select': 'none',
      'width': '100%',
      'z-index': '2147483000'
    });
    shadow = host.attachShadow ? host.attachShadow({ mode: 'closed' }) : host;

    hoverBox = doc.createElement('div');
    hoverBox.setAttribute('data-annotate-outline', 'hover');
    paintOutline(hoverBox, false);
    setStyle(hoverBox, { 'display': 'none', 'opacity': '0.85' });

    draftBox = doc.createElement('div');
    draftBox.setAttribute('data-annotate-outline', 'draft');
    paintOutline(draftBox, true);
    setStyle(draftBox, { 'display': 'none' });

    marquee = doc.createElement('div');
    marquee.setAttribute('data-annotate-marquee', 'true');
    setStyle(marquee, {
      'background': FILL,
      'border': '1.5px dashed ' + BLUE,
      'border-radius': '2px',
      'display': 'none',
      'pointer-events': 'none',
      'position': 'fixed'
    });

    pinsLayer = doc.createElement('div');
    setStyle(pinsLayer, { 'inset': '0', 'pointer-events': 'none', 'position': 'fixed' });

    shadow.appendChild(hoverBox);
    shadow.appendChild(draftBox);
    shadow.appendChild(marquee);
    shadow.appendChild(pinsLayer);
    if (doc.documentElement && doc.documentElement.appendChild) {
      doc.documentElement.appendChild(host);
    }
  }

  function finishPick(start, endX, endY, forcedArea) {
    var width = Math.abs(endX - start.x);
    var height = Math.abs(endY - start.y);
    var isArea = forcedArea || width > 8 || height > 8;
    if (marquee) setStyle(marquee, { 'display': 'none' });

    if (isArea) {
      var areaRect = {
        x: Math.min(start.x, endX),
        y: Math.min(start.y, endY),
        width: Math.max(8, width),
        height: Math.max(8, height)
      };
      emit({
        type: 'pick-area',
        rect: areaRect,
        coversSecret: rectCoversSecret(areaRect)
      });
      return;
    }

    var hit = underPoint(endX, endY);
    if (!hit) return;
    var elRect = box(hit);
    emit({
      type: 'pick-element',
      rect: elRect,
      identity: identityOf(hit),
      coversSecret: isVisibleSecretControl(hit) || rectCoversSecret(elRect)
    });
  }

  function onMouseDown(event) {
    if (touchActive) return;
    if (event.button !== 0) return;
    if (event.preventDefault) event.preventDefault();
    if (event.stopPropagation) event.stopPropagation();
    drag = { x: event.clientX, y: event.clientY };
    areaForced = !!event.shiftKey;
  }

  function onMouseMove(event) {
    if (touchActive || !hoverBox) return;
    if (drag && marquee) {
      var x = Math.min(drag.x, event.clientX);
      var y = Math.min(drag.y, event.clientY);
      var w = Math.abs(event.clientX - drag.x);
      var h = Math.abs(event.clientY - drag.y);
      setStyle(marquee, { 'display': 'block' });
      place(marquee, { x: x, y: y, width: w, height: h });
      setStyle(hoverBox, { 'display': 'none' });
      return;
    }
    var hit = underPoint(event.clientX, event.clientY);
    if (!hit) {
      setStyle(hoverBox, { 'display': 'none' });
      return;
    }
    setStyle(hoverBox, { 'display': 'block' });
    place(hoverBox, box(hit));
  }

  function onMouseUp(event) {
    if (touchActive || !drag) return;
    if (event.preventDefault) event.preventDefault();
    if (event.stopPropagation) event.stopPropagation();
    var start = drag;
    var forced = areaForced;
    drag = null;
    areaForced = false;
    finishPick(start, event.clientX, event.clientY, forced);
  }

  function onTouchStart(event) {
    if (!event.touches || event.touches.length !== 1) return;
    touchActive = true;
    if (event.preventDefault) event.preventDefault();
    if (event.stopPropagation) event.stopPropagation();
    var t = event.touches[0];
    drag = { x: t.clientX, y: t.clientY };
    areaForced = false;
  }

  function onTouchMove(event) {
    if (!drag || !event.touches || event.touches.length !== 1) return;
    if (event.preventDefault) event.preventDefault();
    if (event.stopPropagation) event.stopPropagation();
    var t = event.touches[0];
    if (marquee) {
      var x = Math.min(drag.x, t.clientX);
      var y = Math.min(drag.y, t.clientY);
      var w = Math.abs(t.clientX - drag.x);
      var h = Math.abs(t.clientY - drag.y);
      if (w > 8 || h > 8) {
        setStyle(marquee, { 'display': 'block' });
        place(marquee, { x: x, y: y, width: w, height: h });
      }
    }
  }

  function onTouchEnd(event) {
    if (!drag) {
      touchActive = false;
      return;
    }
    if (event.preventDefault) event.preventDefault();
    if (event.stopPropagation) event.stopPropagation();
    var start = drag;
    drag = null;
    var t = (event.changedTouches && event.changedTouches[0]) || start;
    finishPick(start, t.clientX, t.clientY, false);
    touchActive = false;
  }

  function onTouchCancel() {
    drag = null;
    touchActive = false;
    if (marquee) setStyle(marquee, { 'display': 'none' });
  }

  function onWheel(event) {
    if (event.preventDefault) event.preventDefault();
    if (host) setStyle(host, { 'pointer-events': 'none' });
    var under = typeof doc.elementFromPoint === 'function'
      ? doc.elementFromPoint(event.clientX, event.clientY)
      : null;
    if (host) setStyle(host, { 'pointer-events': 'auto' });
    var scroller = under;
    while (scroller) {
      if (canScroll(scroller, 'y') || canScroll(scroller, 'x')) {
        scroller.scrollTop += event.deltaY || 0;
        scroller.scrollLeft += event.deltaX || 0;
        relocate();
        return;
      }
      scroller = scroller.parentElement;
    }
    if (win && typeof win.scrollBy === 'function') {
      win.scrollBy(event.deltaX || 0, event.deltaY || 0);
    }
    relocate();
  }

  function onKey(event) {
    if (event.key === 'Escape') {
      if (event.preventDefault) event.preventDefault();
      emit({ type: 'end' });
    }
  }

  function bind() {
    if (!host || !host.addEventListener) return;
    host.addEventListener('mousedown', onMouseDown, true);
    host.addEventListener('mousemove', onMouseMove, true);
    host.addEventListener('mouseup', onMouseUp, true);
    host.addEventListener('touchstart', onTouchStart, { passive: false });
    host.addEventListener('touchmove', onTouchMove, { passive: false });
    host.addEventListener('touchend', onTouchEnd, { passive: false });
    host.addEventListener('touchcancel', onTouchCancel, true);
    host.addEventListener('wheel', onWheel, { passive: false });
    if (win && win.addEventListener) {
      win.addEventListener('keydown', onKey, true);
      win.addEventListener('scroll', relocate, true);
      win.addEventListener('resize', relocate);
    }
    if (doc.addEventListener) {
      doc.addEventListener('scroll', relocate, true);
    }
  }

  function unbind() {
    if (host && host.removeEventListener) {
      host.removeEventListener('mousedown', onMouseDown, true);
      host.removeEventListener('mousemove', onMouseMove, true);
      host.removeEventListener('mouseup', onMouseUp, true);
      host.removeEventListener('touchstart', onTouchStart);
      host.removeEventListener('touchmove', onTouchMove);
      host.removeEventListener('touchend', onTouchEnd);
      host.removeEventListener('touchcancel', onTouchCancel, true);
      host.removeEventListener('wheel', onWheel);
    }
    if (win && win.removeEventListener) {
      win.removeEventListener('keydown', onKey, true);
      win.removeEventListener('scroll', relocate, true);
      win.removeEventListener('resize', relocate);
    }
    if (doc.removeEventListener) {
      doc.removeEventListener('scroll', relocate, true);
    }
    if (win && raf && typeof win.cancelAnimationFrame === 'function') {
      win.cancelAnimationFrame(raf);
      raf = 0;
    }
  }

  function clearChildren(node) {
    if (!node) return;
    if (typeof node.replaceChildren === 'function') {
      node.replaceChildren();
      return;
    }
    while (node.firstChild) {
      node.removeChild(node.firstChild);
    }
    if (node.children && node.children.length) {
      node.children.length = 0;
    }
  }

  function showPins(pins) {
    ensure();
    if (!pinsLayer) return;
    var previous = livePins;
    clearChildren(pinsLayer);
    livePins = [];
    pins = Array.isArray(pins) ? pins.slice(0, MAX_QUEUE) : [];
    for (var i = 0; i < pins.length; i++) {
      var pin = pins[i];
      var el = null;
      for (var j = 0; j < previous.length; j++) {
        if (previous[j].number === pin.number && previous[j].el && previous[j].el.isConnected) {
          el = previous[j].el;
          break;
        }
      }
      if (!el && pin.selector && typeof doc.querySelector === 'function') {
        try { el = doc.querySelector(pin.selector); } catch (e) { el = null; }
      }
      var page = el ? toPage(box(el)) : toPage(pin.rect);
      var wrap = doc.createElement('div');
      wrap.setAttribute('data-annotate-pin', String(pin.number));
      paintOutline(wrap, true);
      place(wrap, el ? box(el) : toView(page));
      wrap.appendChild(makeMarker(pin.number));
      pinsLayer.appendChild(wrap);
      livePins.push({ el: el, number: pin.number, page: page, wrap: wrap });
    }
    ensureLoop();
  }

  function beginCapture(rect, number) {
    if (!host || !host.isConnected) return false;
    if (pinsLayer) setStyle(pinsLayer, { 'display': 'none' });
    if (hoverBox) setStyle(hoverBox, { 'display': 'none' });
    if (draftBox && rect) {
      clearChildren(draftBox);
      draftBox.appendChild(makeMarker(number));
      setStyle(draftBox, { 'display': 'block' });
      place(draftBox, rect);
    }
    return true;
  }

  function endCapture() {
    if (draftBox) setStyle(draftBox, { 'display': 'none' });
    if (pinsLayer) setStyle(pinsLayer, { 'display': 'block' });
  }

  function drain() {
    if (!queued.length) return [];
    var out = queued.slice(0, MAX_QUEUE);
    queued.length = 0;
    return out;
  }

  function teardown() {
    unbind();
    if (host && host.remove) host.remove();
    host = null;
    shadow = null;
    hoverBox = null;
    draftBox = null;
    marquee = null;
    pinsLayer = null;
    drag = null;
    touchActive = false;
    livePins = [];
    queued.length = 0;
  }

  return {
    install: function () {
      ensure();
      bind();
      ensureLoop();
    },
    isInstalled: function () {
      return !!(host && host.isConnected);
    },
    showPins: showPins,
    beginCapture: beginCapture,
    endCapture: endCapture,
    drain: drain,
    relocate: relocate,
    getMarkerNumbers: function () {
      var out = [];
      for (var i = 0; i < livePins.length; i++) {
        out.push(livePins[i].number);
      }
      return out;
    },
    teardown: teardown
  };
})''';
}
