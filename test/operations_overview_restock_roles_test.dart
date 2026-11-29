import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_plus/data/inventory.dart';
import 'package:inventory_plus/logic/forecast_portfolio.dart';
import 'package:inventory_plus/logic/inventory_controller.dart'
    show StockStatus;
import 'package:inventory_plus/ui/widgets/operations_overview.dart';

InventoryItem _item(String id, String name, double quantity) => InventoryItem(
  id: id,
  name: name,
  sku: 'SKU-$id',
  price: 100,
  quantity: quantity,
  maxQuantity: 100,
  category: 'Paint',
  description: '',
  imageUrl: '',
);

final _items = [
  _item('out', 'Out Item', 0),
  _item('crit', 'Critical Item', 3),
  _item('low', 'Low Item', 8),
  _item('fine', 'Healthy Item', 50),
];

// Statuses come from the admin Low/Critical settings, not a fixed number.
StockStatus _status(InventoryItem item) => switch (item.id) {
  'out' => StockStatus.out,
  'crit' => StockStatus.critical,
  'low' => StockStatus.low,
  _ => StockStatus.ok,
};

Future<void> _pump(
  WidgetTester tester, {
  required Size size,
  OverviewRestockRecommendations? restock,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: OperationsOverview(
          name: 'Admin',
          orders: const [],
          items: _items,
          approvals: const [],
          approvalCount: 0,
          presence: null,
          onOrders: () {},
          onApprovals: () {},
          onInventory: () {},
          onStaff: () {},
          onPayments: () {},
          stockStatusFor: _status,
          restockRecommendations: restock,
          onForecasting: () {},
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  for (final size in const [Size(390, 1600), Size(1280, 1200)]) {
    testWidgets('alerts follow admin settings at ${size.width.toInt()}px', (
      tester,
    ) async {
      await _pump(
        tester,
        size: size,
        restock: const OverviewRestockRecommendations.loaded(
          totalCount: 2,
          items: [
            ReplenishmentPriority(
              productId: 'crit',
              productName: 'Critical Item',
              category: 'Paint',
              status: 'recommend_order',
              inventoryUnit: 'gal',
              suggestedQuantity: 12,
            ),
            ReplenishmentPriority(
              productId: 'other',
              productName: 'Review Item',
              category: 'Paint',
              status: 'needs_review',
              inventoryUnit: 'pcs',
            ),
          ],
        ),
      );

      expect(find.text('Stock alerts · 3'), findsOneWidget);
      expect(
        find.text('Warning only: below your Low/Critical settings.'),
        findsOneWidget,
      );
      expect(find.text('Out of stock'), findsOneWidget);
      expect(find.text('Critical'), findsOneWidget);
      expect(find.text('Low'), findsOneWidget);
      expect(find.text('Healthy Item'), findsNothing);

      expect(
        find.text('Alerts warn you. Restock recommendations decide.'),
        findsOneWidget,
      );
      expect(find.text('Restock recommendations · 2'), findsOneWidget);
      expect(
        find.text(
          'Decides whether to restock and how many, from the 28-day forecast.',
        ),
        findsOneWidget,
      );
      expect(find.text('Order 12 gal'), findsOneWidget);
      expect(find.text('Restock suggested'), findsOneWidget);
      expect(find.text('Review'), findsWidgets);
      expect(find.text('Quantity needs review'), findsOneWidget);
      // The alert row defers to the restocking module's quantity.
      expect(find.text('3 pcs on hand · restock 12'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('empty and unavailable recommendation states', (tester) async {
    await _pump(
      tester,
      size: const Size(1280, 1200),
      restock: const OverviewRestockRecommendations.loaded(
        totalCount: 0,
        items: [],
      ),
    );
    expect(find.text('No restock needed right now'), findsOneWidget);

    await _pump(
      tester,
      size: const Size(1280, 1200),
      restock: const OverviewRestockRecommendations.unavailable(),
    );
    expect(
      find.text('Recommendations unavailable. Open Forecasting.'),
      findsOneWidget,
    );
    // Alerts never claim a restock is needed on their own.
    expect(find.textContaining('· restock'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('without the forecast section the legacy layout still works', (
    tester,
  ) async {
    await _pump(tester, size: const Size(1280, 1200));
    expect(find.text('Restock recommendations'), findsNothing);
    expect(
      find.text('Alerts warn you. Restock recommendations decide.'),
      findsNothing,
    );
    expect(find.text('Stock alerts · 3'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
