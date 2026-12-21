// The history chart's weak points: which point a click or tap picks, and the
// details it opens (what the point was and which hop "Where it breaks"
// blamed then), with a mouse and with a finger.

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ir_net/data/path_check.dart';
import 'package:ir_net/data/path_history.dart';
import 'package:ir_net/data/quality.dart';
import 'package:ir_net/data/quality_report.dart';
import 'package:ir_net/quality_bloc.dart';
import 'package:ir_net/ui/charts.dart';
import 'package:ir_net/ui/quality_widgets.dart';

/// A minute of [sent] UDP probes at [rtt], the first [lost] of them lost.
QualityStats minute({double rtt = 80, int lost = 0, int sent = 30}) {
  final s = QualityStats()
    ..ticks = sent
    ..seconds = sent * 2.0;
  double? previous;
  for (var i = 0; i < sent; i++) {
    if (i < lost) {
      s.udp.addLost();
      continue;
    }
    s.udp.addReply(rtt, previous: previous);
    previous = rtt;
  }
  return s;
}

const from = 1796378400; // a minute start
const width = 800.0;

/// Ten minutes: minute 3 lost 30% of its probes, with the router blamed;
/// minute 7 lost 30% too, while "Where it breaks" wasn't open (or, without
/// [checkable], on a device that can't run it).
QualityDashboard dashboard({bool checkable = true, List<Outage> outages = const []}) => QualityDashboard(
      filter: const QualityFilter(range: QualityRange.hour1),
      rows: const [],
      bins: [
        for (var i = 0; i < 10; i++) QualityBin(from + i * 60, minute(lost: i == 3 || i == 7 ? 9 : 0)),
      ],
      pathBins: {
        from + 3 * 60: PathBin(from + 3 * 60, [
          PathMinute(
              start: from + 3 * 60,
              problem: PathProblem.localWeak,
              blame: PathHop.router,
              seconds: 50,
              reason: 'the Wi-Fi to the router lost 30% of pings'),
          PathMinute(start: from + 3 * 60, problem: PathProblem.fine, seconds: 8, reason: 'router and line looked fine'),
        ]),
      },
      pathCheckable: checkable,
      outages: outages,
      binSeconds: 60,
      from: from,
      to: from + 600,
      currentServer: '',
    );

/// Where minute [i]'s point is drawn, inside the chart.
double xOf(int i) {
  const plot = width - PanelPainter.leftPad - PanelPainter.rightPad;
  return PanelPainter.leftPad + (i * 60 + 30) / 600 * plot;
}

void main() {
  group('chartHit', () {
    final times = [for (var i = 0; i < 10; i++) from + i * 60 + 30.0];
    ({double t, bool inReach})? hit(double dx, {List<double>? at}) =>
        chartHit(at ?? times, dx: dx, width: width, from: from.toDouble(), to: from + 600.0, step: 60);

    test('picks the nearest point, within half a step of it', () {
      expect(hit(xOf(3)), (t: times[3], inReach: true));
      expect(hit(xOf(3) + 30), (t: times[3], inReach: true), reason: 'a point is 74 px wide here');
      expect(hit(xOf(3) + 40), (t: times[4], inReach: true));
      expect(hit(0), (t: times[0], inReach: false), reason: 'over the y labels: the tooltip, but not a click');
    });

    test('a click in a gap is not on a point', () {
      final sparse = [times[0], times[9]];
      expect(hit(xOf(5), at: sparse)!.inReach, isFalse);
      expect(hit(xOf(9) - 20, at: sparse), (t: times[9], inReach: true));
    });

    test('crowded points still take a few pixels', () {
      final many = [for (var i = 0; i < 600; i++) from + i + 0.5];
      final h = chartHit(many, dx: 400, width: width, from: from.toDouble(), to: from + 600.0, step: 1);
      expect(h!.inReach, isTrue);
      expect(chartHit(const [], dx: 400, width: width, from: 0, to: 1, step: 1), isNull);
      expect(chartHit(many, dx: 10, width: 40, from: from.toDouble(), to: from + 600.0, step: 1), isNull);
    });
  });

  group('outage summary', () {
    testWidgets('counts the range\'s outages, their time down and the hop blamed most', (tester) async {
      final data = dashboard(outages: [Outage(from + 120, from + 180, 90), Outage(from + 420, from + 420, 30)]);
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: QualityOutageSummary(data))));
      expect(find.text('2 outages · 2m down · longest 1m · most often broke at Router (Wi-Fi / LAN)'), findsOneWidget);
      expect(find.byIcon(Icons.wifi_off), findsOneWidget);
    });

    testWidgets('says so when there were none', (tester) async {
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: QualityOutageSummary(dashboard(checkable: false)))));
      expect(find.textContaining('No outages · most often broke at Router'), findsOneWidget);
      expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
    });

    test('a single outage, and no hop blamed', () {
      final one = QualityDashboard(
        filter: const QualityFilter(range: QualityRange.hour1),
        rows: const [],
        bins: const [],
        outages: [Outage(from, from + 60, 75)],
        binSeconds: 60,
        from: from,
        to: from + 600,
        currentServer: '',
      );
      expect(QualityOutageSummary.text(one), '1 outage · 1m down');
      expect(mostBlamedHop(const {'Line': 2, 'VPN': 3, 'Not checked': 9}), PathHop.vpn);
      expect(mostBlamedHop(const {'None': 2, 'Not checked': 1}), isNull);
    });
  });

  group('weak points', () {
    Future<Offset> pump(WidgetTester tester, {bool checkable = true}) async {
      tester.view.physicalSize = const Size(1000, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(width: width, child: QualityHistoryChart(data: dashboard(checkable: checkable))),
          ),
        ),
      ));
      return tester.getTopLeft(find.byType(TimeChart));
    }

    testWidgets('a tap on a weak point says which hop was to blame, and closes', (tester) async {
      final origin = await pump(tester);
      expect(find.text('Weak · click for why'), findsOneWidget, reason: 'the legend says the dots open details');

      await tester.tapAt(origin + Offset(xOf(3), 60));
      await tester.pumpAndSettle();
      expect(find.byType(QualityPointDetails), findsOneWidget);
      expect(find.byType(ChartTooltip), findsNothing, reason: 'the details replace the tooltip');
      expect(find.text('WHERE IT BROKE'), findsOneWidget);
      expect(find.text('Router (Wi-Fi / LAN)'), findsOneWidget);
      expect(find.text('The Wi-Fi to the router lost 30% of pings.'), findsOneWidget);
      expect(find.text('Checked 58s of 1m · Router 50s · None 8s'), findsOneWidget);
      expect(find.descendant(of: find.byType(QualityPointDetails), matching: find.text('30.0%')), findsOneWidget,
          reason: 'the loss of that minute');

      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(QualityPointDetails), findsNothing);

      // A weak minute while the check wasn't open: no guess.
      await tester.tapAt(origin + Offset(xOf(7), 60));
      await tester.pumpAndSettle();
      expect(find.descendant(of: find.byType(QualityPointDetails), matching: find.text('Not checked')), findsOneWidget);
      expect(find.textContaining('check runs only while its card is on screen, plus a minute.'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(QualityPointDetails), findsNothing, reason: 'Escape closes it');

      // A good point only shows the tooltip.
      await tester.tapAt(origin + Offset(xOf(5), 60));
      await tester.pumpAndSettle();
      expect(find.byType(QualityPointDetails), findsNothing);
      expect(find.byType(ChartTooltip), findsOneWidget);
    });

    testWidgets('where the check can\'t run (iOS, the web), an unchecked point says so', (tester) async {
      final origin = await pump(tester, checkable: false);
      await tester.tapAt(origin + Offset(xOf(7), 60));
      await tester.pumpAndSettle();
      final details = find.byType(QualityPointDetails);
      expect(find.descendant(of: details, matching: find.text('Not checked')), findsOneWidget);
      expect(find.descendant(of: details, matching: find.text('This device can\'t run the “Where it breaks” check.')),
          findsOneWidget);
      expect(find.textContaining('while its card is on screen'), findsNothing, reason: 'there is no card to open');

      // A checked point reads the same as anywhere.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tapAt(origin + Offset(xOf(3), 60));
      await tester.pumpAndSettle();
      expect(find.text('Router (Wi-Fi / LAN)'), findsOneWidget);
    });

    testWidgets('with a mouse: the hand cursor and the tooltip mark weak points; a click opens them', (tester) async {
      final origin = await pump(tester);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: origin + Offset(xOf(5), 60));
      addTearDown(mouse.removePointer);
      await tester.pump();
      MouseCursor cursor() => RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1)!; // a test mouse is device 1
      expect(cursor(), isNot(SystemMouseCursors.click));
      expect(find.text('weak · click for why'), findsNothing);

      await mouse.moveTo(origin + Offset(xOf(3), 60));
      await tester.pump();
      expect(cursor(), SystemMouseCursors.click);
      final tooltip = find.byType(ChartTooltip);
      expect(find.descendant(of: tooltip, matching: find.text('weak · click for why')), findsOneWidget);
      expect(find.descendant(of: tooltip, matching: find.text('Router')), findsOneWidget);

      await mouse.down(origin + Offset(xOf(3), 60));
      await mouse.up();
      await tester.pumpAndSettle();
      expect(find.text('Router (Wi-Fi / LAN)'), findsOneWidget);
      expect(find.byType(ChartTooltip), findsNothing);

      // A click outside closes it.
      await tester.tapAt(const Offset(990, 890), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(find.byType(QualityPointDetails), findsNothing);
    });
  });
}
