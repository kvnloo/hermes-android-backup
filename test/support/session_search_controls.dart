import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/session_search_preferences.dart';

// A held gateway request can keep a progress indicator animating: wait only
// for the menu's transition rather than settling the whole screen.
Future<void> chooseGatewaySearch(WidgetTester t, {required bool enable}) async {
  final from = enable ? 'On-device' : 'Full-text (gateway)';
  final to = enable ? 'Full-text (gateway)' : 'On-device';
  await t.tap(find.byTooltip('Search mode: $from'));
  await t.pump();
  await t.pump(const Duration(milliseconds: 350));
  // The mode menu items carry the SessionSearchMode value (tri-state menu
  // with the AI entry); the finder must pin the generic the widget builds.
  await t.tap(find.widgetWithText(CheckedPopupMenuItem<SessionSearchMode>, to));
  await t.pump();
  await t.pump(const Duration(milliseconds: 350));
}
