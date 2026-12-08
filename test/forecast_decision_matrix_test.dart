import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inventory_plus/logic/forecast_portfolio.dart';
import 'package:inventory_plus/services/forecasting_api_service.dart';
import 'package:inventory_plus/ui/forecasting_page.dart';

void main() {
  testWidgets(
    'shows saved restock action and does not invent a stale quantity',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1400, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      ForecastSnapshotItem product(
        String id,
        String name,
        String status, {
        double? onHand,
        double? demand,
        String category = 'Grocery',
        String unit = 'pcs',
      }) {
        return ForecastSnapshotItem(
          status: status,
          product: {
            'product_id': id,
            'location_id': 'store',
            'name': name,
            'sku': id,
            'unit': unit,
            'category': category,
            'on_hand': onHand,
          },
          job: const {},
          snapshot: demand == null
              ? null
              : {
                  'summary': {'next_28_day_demand': demand},
                },
        );
      }

      final snapshots = ForecastSnapshotPage(
        page: 1,
        pageSize: 20,
        totalCount: 3,
        pageCount: 1,
        items: [
          product('rice', 'Rice', 'completed', onHand: 5, demand: 20),
          product('tuna', 'Tuna', 'stale', onHand: 8),
          product('water', 'Water', 'completed', onHand: 30, demand: 10,
            category: 'Beverages', unit: 'bottles'),
        ],
      );
      final priorities = StoreRestockPage(
        view: 'actionable',
        page: 1,
        pageCount: 1,
        totalProducts: 3,
        totalCount: 1,
        currentCount: 2,
        activeCount: 1,
        missingCount: 0,
        staleCount: 1,
        unavailableCount: 0,
        items: const [
          ReplenishmentPriority(
            productId: 'rice',
            productName: 'Rice',
            sku: 'rice',
            category: 'Grocery',
            status: 'recommend_order',
            inventoryUnit: 'pcs',
            suggestedQuantity: 12,
          ),
        ],
        unavailableItems: const [],
      );
      String? opened;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ForecastDecisionMatrix(
                snapshotPage: snapshots,
                priorityPage: priorities,
                loading: false,
                priorityLoading: false,
                error: null,
                priorityError: null,
                onOpenProduct: (id) => opened = id,
                onRefresh: () {},
                onShowAllPriorities: () {},
              ),
            ),
          ),
        ),
      );

      expect(find.text('12 pcs'), findsOneWidget);
      expect(find.text('Restock suggested'), findsOneWidget);
      expect(find.text('Review first'), findsOneWidget);
      expect(find.text('Check details'), findsOneWidget);
      expect(find.text('No order needed'), findsNothing);

      await tester.tap(find.text('Details →').first);
      expect(opened, 'rice');

      await tester.tap(find.byKey(const Key('forecast-category-All')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Beverages').last);
      await tester.pumpAndSettle();
      expect(find.text('Water'), findsOneWidget);
      expect(find.text('Rice'), findsNothing);

      await tester.tap(find.byKey(const Key('forecast-category-Beverages')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('All categories').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('forecast-unit-All')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('bottles').last);
      await tester.pumpAndSettle();
      expect(find.text('Water'), findsOneWidget);
      expect(find.text('Rice'), findsNothing);

      await tester.tap(find.byKey(const Key('forecast-unit-bottles')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('All units').last);
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('forecast-decision-search')),
        'tuna',
      );
      await tester.pump();
      expect(find.text('Tuna'), findsOneWidget);
      expect(find.text('Rice'), findsNothing);
    },
  );
}
