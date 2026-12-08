import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inventory_plus/data/ai_insights_service.dart';
import 'package:inventory_plus/data/inventory.dart';
import 'package:inventory_plus/logic/history_pagination.dart';
import 'package:inventory_plus/logic/inventory_controller.dart';
import 'package:inventory_plus/services/forecasting_api_service.dart';
import 'package:inventory_plus/ui/forecasting_page.dart';

class _NavigationInventory extends Fake implements InventoryController {
  final product = InventoryItem(
    id: 'rice',
    name: 'Rice',
    sku: 'RICE-1',
    price: 10,
    quantity: 5,
    maxQuantity: 100,
    category: 'Grocery',
    description: '',
    imageUrl: '',
    unit: 'pcs',
  );

  @override
  String? get activeLocationId => 'store';
  @override
  String? get currentUserId => 'admin';
  @override
  String get currentSessionToken => 'test-session';
  @override
  List<InventoryItem> get allItems => [product];
  @override
  Stream<List<InventoryItem>> streamInventory() => const Stream.empty();
  @override
  Stream<HistoryInvalidation> get historyInvalidations => const Stream.empty();
}

void main() {
  test('season calendar is informational across the year', () {
    expect(forecastSeasonCalendar(DateTime(2026, 12, 8)).current,
      'Christmas season · December');
    expect(forecastSeasonCalendar(DateTime(2026, 12, 8)).upcoming,
      'Cool dry season · January–February');
    expect(forecastSeasonCalendar(DateTime(2026, 12, 8)).later,
      'Summer (hot dry season) · March–May');
    expect(forecastSeasonCalendar(DateTime(2027, 1, 8)).upcoming,
      'Summer (hot dry season) · March–May');
    expect(forecastSeasonCalendar(DateTime(2027, 4, 8)).current,
      'Summer (hot dry season) · March–May');
    expect(forecastSeasonCalendar(DateTime(2027, 8, 8)).upcoming,
      'Christmas season · December');
    expect(forecastHardwareSeasonThemes(DateTime(2026, 12, 8)).current,
      contains('Decorative lighting'));
    expect(forecastHardwareSeasonThemes(DateTime(2026, 12, 8)).upcoming,
      contains('Paint & finishing'));
    expect(forecastHardwareSeasonThemes(DateTime(2026, 12, 8)).later,
      contains('Fans & ventilation'));
    expect(forecastHardwareSeasonThemes(DateTime(2027, 4, 8)).current,
      contains('Fans & ventilation'));
    expect(forecastHardwareSeasonThemes(DateTime(2027, 8, 8)).current,
      contains('Leak repair'));
  });

  testWidgets('restock guidance cards fill the available width on narrow screens',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(620, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body:
      SingleChildScrollView(child: ForecastRestockBoard(
        snapshotPage: null, priorityPage: null, loading: false,
        error: null, onOpenProduct: (_) {},
        onSeeAllProducts: () {}, onShowGuide: () {},
      )))));
    await tester.pumpAndSettle();
    final actions = find.byKey(const Key('forecast-recommended-actions'));
    final numbers = find.byKey(const Key('forecast-numbers-card'));
    final beforeOrders = find.byKey(const Key('forecast-before-orders-card'));
    expect(tester.getSize(numbers).width, tester.getSize(actions).width);
    expect(tester.getSize(beforeOrders).width, tester.getSize(actions).width);
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty recommended actions aligns with guidance on desktop',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const emptyPage = StoreRestockPage(view: 'actionable', page: 1,
      pageCount: 2, totalProducts: 30, totalCount: 0,
      currentCount: 0, activeCount: 0, missingCount: 0,
      staleCount: 0, unavailableCount: 0, items: [],
      unavailableItems: []);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body:
      SingleChildScrollView(child: ForecastRestockBoard(
        snapshotPage: null, priorityPage: emptyPage, loading: false,
        error: null, onOpenProduct: (_) {},
        onSeeAllProducts: () {}, onShowGuide: () {},
      )))));
    await tester.pumpAndSettle();
    final actions = tester.getRect(
      find.byKey(const Key('forecast-recommended-actions')));
    final beforeOrders = tester.getRect(
      find.byKey(const Key('forecast-before-orders-card')));
    expect((actions.bottom - beforeOrders.bottom).abs(), lessThan(1));
    final status = tester.getRect(find.text('No current restock suggestions'));
    expect(status.center.dx, closeTo(actions.center.dx, 1));
    expect(status.center.dy, inInclusiveRange(
      actions.top + actions.height * .35,
      actions.top + actions.height * .75));
    expect(find.text('Showing suggestions on the first priority page. See all products for more.'),
      findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('option C tabs and detail panels use the existing forecast API', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final inventory = _NavigationInventory();
    final api = ForecastApiClient(
      baseUri: Uri.parse('https://forecast.example.test'),
      client: MockClient((request) async {
        if (request.url.path.endsWith('/overview')) {
          return http.Response(
            jsonEncode({
              'page': 1,
              'page_size': 25,
              'total_count': 1,
              'page_count': 1,
              'items': [
                {
                  'status': 'completed',
                  'product': {
                    'product_id': 'rice',
                    'location_id': 'store',
                    'name': 'Rice',
                    'sku': 'RICE-1',
                    'category': 'Grocery',
                    'unit': 'pcs',
                    'on_hand': 5,
                  },
                  'job': {'status': 'missing'},
                  'snapshot': {'summary': {'daily': [
                    for (var day = 0; day < 28; day++)
                      {'date': DateTime.utc(2027, 1, 1)
                          .add(Duration(days: day))
                          .toIso8601String().split('T').first,
                       'quantity': day < 7 ? 1 : 3},
                  ]}},
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path.endsWith('/restock-priorities')) {
          return http.Response(
            jsonEncode({
              'source_model': 'lightgbm',
              'scope': 'authorized_store',
              'view': 'actionable',
              'page': 1,
              'page_count': 1,
              'total_products': 2,
              'total_count': 2,
              'current_count': 1,
              'active_count': 0,
              'missing_count': 1,
              'stale_count': 0,
              'unavailable_count': 0,
              'unavailable_items': [],
              'items': [
                {
                  'product_id': 'rice',
                  'product_name': 'Rice',
                  'sku': 'RICE-1',
                  'category': 'Grocery',
                  'status': 'recommend_order',
                  'inventory_unit': 'pcs',
                  'suggested_quantity': 4,
                },
                {
                  'product_id': 'beans',
                  'product_name': 'Beans',
                  'sku': 'BEAN-1',
                  'category': 'Grocery',
                  'status': 'needs_review',
                  'inventory_unit': 'pcs',
                  'suggested_quantity': null,
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path.contains('/products/rice/')) {
          return http.Response(
            jsonEncode({
              'status': 'no_forecast',
              'product': {
                'product_id': 'rice',
                'location_id': 'store',
                'name': 'Rice',
                'unit': 'pcs',
              },
              'job': {'status': 'missing'},
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      }),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: ForecastingPage(
          controller: inventory,
          aiService: AIInsightsService(),
          isActive: true,
          forecastApi: api,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('forecast-view-overview')), findsOneWidget);
    expect(find.byKey(const Key('forecast-view-all-products')), findsOneWidget);
    expect(find.byKey(const Key('forecast-view-tracking')), findsOneWidget);
    expect(find.byKey(const Key('forecast-view-product')), findsNothing);
    expect(find.byKey(const Key('forecast-recommended-actions')), findsOneWidget);
    expect(find.byKey(const Key('forecast-decision-table')), findsNothing);
    expect(find.text('January 2027'), findsOneWidget);
    expect(find.text('PRODUCTS TO RESTOCK'), findsOneWidget);
    expect(find.text('REVIEW BEFORE BUYING'), findsOneWidget);
    expect(find.text('FORECASTS TO CHECK'), findsOneWidget);
    expect(find.text('Beans'), findsNothing);
    expect(find.byKey(const Key('forecast-category-outlook')), findsOneWidget);
    expect(find.byKey(const Key('forecast-season-calendar')), findsOneWidget);
    expect(find.text('Common hardware shopping themes'), findsOneWidget);
    expect(find.text('General examples · not a forecast'), findsOneWidget);
    expect(find.byKey(const Key('forecast-category-card-Grocery-pcs')),
      findsOneWidget);
    expect(find.text('Rising'), findsOneWidget);
    final numbers = find.byKey(const Key('forecast-numbers-card'));
    final beforeOrders = find.byKey(const Key('forecast-before-orders-card'));
    expect(tester.getSize(numbers).width, tester.getSize(beforeOrders).width);
    expect(tester.getTopLeft(numbers).dx, tester.getTopLeft(beforeOrders).dx);

    await tester.ensureVisible(find.text('Open restocking guide'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open restocking guide'));
    await tester.pumpAndSettle();
    expect(find.text('Before purchasing'), findsOneWidget);
    await tester.tap(find.byTooltip('Close panel'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('View decision →').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('View decision →').first);
    await tester.pumpAndSettle();
    final panel = find.byKey(const Key('forecast-side-panel'));
    expect(panel, findsOneWidget);
    expect(tester.getTopLeft(panel).dy, 0);
    expect(tester.getSize(panel).height, 900);
    expect(find.text('Suggested purchase'), findsOneWidget);
    expect(find.text('Current stock'), findsOneWidget);
    expect(find.text('Expected demand'), findsOneWidget);
    expect(find.text('When to act'), findsOneWidget);
    expect(find.text('Why this is suggested'), findsOneWidget);
    expect(find.text('Review restock decision'), findsOneWidget);
    expect(find.text('Advanced product analysis'), findsOneWidget);
    await tester.tap(find.text('Review restock decision'));
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    expect(find.text('Review before purchasing'), findsOneWidget);
    expect(find.text('Check before placing an order'), findsOneWidget);
    expect(find.text('Advanced product forecast'), findsNothing);
    await tester.ensureVisible(find.text('Advanced product analysis'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Advanced product analysis'));
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    expect(find.text('Explore the evidence'), findsOneWidget);
    expect(find.text('Product forecast'), findsOneWidget);
    expect(find.text('Compare models'), findsOneWidget);
    await tester.tap(find.text('Product forecast'));
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    expect(find.text('Saved demand forecast'), findsOneWidget);
    expect(find.text('A usable saved 28-day forecast is unavailable for this product and model.'),
      findsOneWidget);
    await tester.ensureVisible(find.text('Compare models'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Compare models'));
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    expect(find.text('Why estimates differ'), findsOneWidget);
    expect(find.text('Mean28'), findsOneWidget);
    expect(find.text('LightGBM'), findsOneWidget);
    expect(find.text('Restock Decision Support'), findsNothing);
    await tester.ensureVisible(find.text('Back to decision review'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Back to decision review'));
    await tester.pumpAndSettle();
    expect(find.text('Review before purchasing'), findsOneWidget);
    await tester.ensureVisible(find.text('Back to decision summary'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Back to decision summary'));
    await tester.pumpAndSettle();
    expect(find.text('Why this is suggested'), findsOneWidget);
    await tester.tap(find.byTooltip('Close panel'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.byKey(const Key('forecast-view-all-products')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('forecast-view-all-products')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Details →').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Details →').first);
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    await tester.tap(find.text('Review restock decision'));
    await tester.pumpAndSettle();
    expect(find.text('Review before purchasing'), findsOneWidget);
    await tester.tap(find.byTooltip('Close panel'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Advanced').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Advanced').first);
    await tester.pumpAndSettle();
    expect(find.text('Advanced forecasting'), findsOneWidget);
    expect(find.text('Charts and model details'), findsOneWidget);
    expect(find.text('Forecast jobs'), findsOneWidget);
    await tester.tap(find.text('Charts and model details').last);
    await tester.pumpAndSettle();
    expect(find.text('Back to purchasing decisions'), findsOneWidget);
    expect(find.byKey(const Key('forecast-advanced-details')), findsNothing);

    await tester.ensureVisible(find.byKey(const Key('forecast-view-all-products')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('forecast-view-all-products')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('forecast-decision-table')), findsOneWidget);
    await tester.ensureVisible(find.text('All priorities (2)'));
    await tester.tap(find.text('All priorities (2)'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('forecast-restock-guide-strip')),
      findsOneWidget);
    expect(find.text('Ranked priorities'), findsOneWidget);
    expect(find.text('View Restock Priorities'), findsNothing);
    await tester.tap(find.text('How to use this list'));
    await tester.pumpAndSettle();
    expect(find.text('Forecast models can disagree'), findsOneWidget);
  });
}
