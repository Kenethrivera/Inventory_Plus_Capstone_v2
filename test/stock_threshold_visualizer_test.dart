import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_plus/ui/widgets/stock_threshold_preview.dart';

void main() {
  testWidgets('? button opens the threshold visualizer', (tester) async {
    tester.view.physicalSize = const Size(1200, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: StockThresholdPreview(lowPercent: 50, criticalPercent: 40),
        ),
      ),
    );

    await tester.tap(find.byKey(const Key('stock-threshold-help')));
    await tester.pumpAndSettle();

    expect(find.text('How stock thresholds work'), findsOneWidget);
    // 10 sold, 6 in stock, low 50% -> 5, critical 40% -> 4: OK.
    expect(
      find.textContaining('6 is above 5, so it is OK.', findRichText: true),
      findsOneWidget,
    );

    // Number boxes, in order: sold, stock, low %, critical %.
    final boxes = find.byType(TextField);
    await tester.enterText(boxes.at(0), '11');
    await tester.enterText(boxes.at(1), '4');
    await tester.pump();
    // 11 sold, 4 in stock: critical level ceil(4.4) = 5.
    expect(
      find.textContaining('4 ≤ 5, so it is critical.', findRichText: true),
      findsOneWidget,
    );

    await tester.enterText(boxes.at(1), '0');
    await tester.pump();
    expect(find.text('Out of stock'), findsWidgets);

    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.text('How stock thresholds work'), findsNothing);
  });
}
