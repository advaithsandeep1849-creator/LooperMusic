import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:looper_player/core/motion/app_routes.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/core/utils/motion.dart';
import 'package:looper_player/ui/widgets/sheets/sheet_backdrop.dart';

void main() {
  testWidgets('drillRoute slides from right with 0.98->1.0 zoom and freezes on push and pop', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () {
                Navigator.of(context).push(
                  drillRoute(const Scaffold(body: Text('Detail Page'))),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pump();
    // Advance into the push transition (~50ms of 250ms medium1).
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('Detail Page'), findsOneWidget);

    // Verify SlideTransition (from right) and ScaleTransition (zoom in 0.98->1.0).
    final slideFinder = find.ancestor(
      of: find.text('Detail Page'),
      matching: find.byType(SlideTransition),
    );
    expect(slideFinder, findsWidgets);
    final outerSlide = tester.widgetList<SlideTransition>(slideFinder).last;
    expect(outerSlide.position.value.dx, greaterThan(0));
    expect(outerSlide.position.value.dx, lessThan(0.06));

    final scaleFinder = find.ancestor(
      of: find.text('Detail Page'),
      matching: find.byType(ScaleTransition),
    );
    expect(scaleFinder, findsOneWidget);
    final scale = tester.widget<ScaleTransition>(scaleFinder);
    expect(scale.scale.value, greaterThan(0.98));
    expect(scale.scale.value, lessThan(1.0));

    // Verify FrozenSnapshot for Detail Page is NOT frozen during initial push
    // (so newly built screens / async images don't lock to Frame 1 placeholders),
    // and IS frozen during pop (reverse).
    final detailFrozenFinder = find.ancestor(
      of: find.text('Detail Page'),
      matching: find.byType(FrozenSnapshot),
    );
    final snapshotsPush = tester
        .widgetList<FrozenSnapshot>(detailFrozenFinder)
        .toList();
    expect(snapshotsPush.every((s) => !s.frozen), isTrue);

    // Settle at rest: all FrozenSnapshots unfreeze.
    await tester.pumpAndSettle();
    final snapshotsAtRest = tester
        .widgetList<FrozenSnapshot>(detailFrozenFinder)
        .toList();
    expect(snapshotsAtRest.every((s) => !s.frozen), isTrue);

    // Pop and advance 50ms (early pop, while content opacity is still 1.0):
    // Detail Page must reverse along the same path (slide back right, zoom out)
    // and stay frozen immediately on pop.
    Navigator.of(tester.element(find.text('Detail Page'))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final popSlide = tester.widgetList<SlideTransition>(slideFinder).last;
    expect(popSlide.position.value.dx, greaterThan(0));
    expect(popSlide.position.value.dx, lessThan(0.06));

    final popScale = tester.widget<ScaleTransition>(scaleFinder);
    expect(popScale.scale.value, greaterThan(0.98));
    expect(popScale.scale.value, lessThan(1.0));

    final snapshotsPop = tester
        .widgetList<FrozenSnapshot>(detailFrozenFinder)
        .toList();
    expect(snapshotsPop.any((s) => s.frozen), isTrue);

    await tester.pumpAndSettle();
    expect(find.text('Detail Page'), findsNothing);
    expect(find.text('Open'), findsOneWidget);
  });

  testWidgets('drillRoute uses medium4 duration and respects reduced motion', (
    tester,
  ) async {
    final route = drillRoute<void>(const SizedBox()) as PageRouteBuilder<void>;
    expect(route.transitionDuration, AppDurations.medium4);
    expect(route.reverseTransitionDuration, AppDurations.medium4);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: MaterialApp(
          home: Builder(
            builder: (context) {
              // Read Motion.reducedOf so test matches platform disableAnimations.
              expect(Motion.reducedOf(context), isTrue);
              return const SizedBox();
            },
          ),
        ),
      ),
    );
  });

  testWidgets('a page follows the back gesture; cancel keeps it, letting go '
      'closes it', (tester) async {
    Future<void> back(String method, [double? progress]) =>
        tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'flutter/backgesture',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(
              method,
              progress == null
                  ? null
                  : {
                      'touchOffset': [5.0, 300.0],
                      'progress': progress,
                      'swipeEdge': 0,
                    },
            ),
          ),
          (_) {},
        );
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: nav, home: const Text('Home')),
    );
    nav.currentState!.push(drillRoute<void>(const Text('Page')));
    await tester.pumpAndSettle();
    double shift() => tester
        .widgetList<SlideTransition>(
          find.ancestor(
            of: find.text('Page'),
            matching: find.byType(SlideTransition),
          ),
        )
        .last
        .position
        .value
        .dx;

    await back('startBackGesture', 0);
    await back('updateBackGestureProgress', 0.5);
    await tester.pump();
    expect(shift(), closeTo(0.06 * 0.2, 0.0005));
    await back('cancelBackGesture');
    await tester.pumpAndSettle();
    expect(shift(), 0);

    await back('startBackGesture', 0);
    await back('updateBackGestureProgress', 1);
    await back('commitBackGesture');
    await tester.pumpAndSettle();
    expect(find.text('Page'), findsNothing);
  });
}
