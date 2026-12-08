part of 'forecasting_page.dart';

const _forecastMonths = [
  'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December',
];

({String current, String upcoming, String later}) forecastSeasonCalendar(DateTime date) {
  if (date.month == 12) {
    return (current: 'Christmas season · December',
      upcoming: 'Cool dry season · January–February',
      later: 'Summer (hot dry season) · March–May');
  }
  if (date.month <= 2) {
    return (current: 'Cool dry season · January–February',
      upcoming: 'Summer (hot dry season) · March–May',
      later: 'Rainy season · June–November');
  }
  if (date.month <= 5) {
    return (current: 'Summer (hot dry season) · March–May',
      upcoming: 'Rainy season · June–November',
      later: 'Christmas season · December');
  }
  return (current: 'Rainy season · June–November',
    upcoming: 'Christmas season · December',
    later: 'Cool dry season · January–February');
}

({String current, String upcoming, String later}) forecastHardwareSeasonThemes(DateTime date) {
  const christmas = 'Decorative lighting · extension cords · home refresh supplies';
  const summer = 'Fans & ventilation · outdoor repair supplies';
  const rainy = 'Leak repair · sealants · drainage supplies';
  const coolDry = 'Paint & finishing · outdoor repair supplies';
  if (date.month == 12) return (current: christmas, upcoming: coolDry, later: summer);
  if (date.month <= 2) return (current: coolDry, upcoming: summer, later: rainy);
  if (date.month <= 5) return (current: summer, upcoming: rainy, later: christmas);
  return (current: rainy, upcoming: christmas, later: coolDry);
}

String _forecastMonthYear(ForecastSnapshotPage? page) {
  for (final item in page?.items ?? const <ForecastSnapshotItem>[]) {
    if (item.status != 'completed') continue;
    final summary = item.forecastSummary;
    final daily = summary?['daily'];
    final firstDate = daily is List && daily.isNotEmpty && daily.first is Map
        ? (daily.first as Map)['date']?.toString()
        : null;
    final date = DateTime.tryParse(
      item.analysis?.forecast.periodStart.toString() ??
      firstDate ?? item.snapshot?['forecast_start_date']?.toString() ?? '',
    );
    if (date != null) return '${_forecastMonths[date.month - 1]} ${date.year}';
  }
  final now = DateTime.now();
  return '${_forecastMonths[now.month - 1]} ${now.year}';
}

class ForecastRestockBoard extends StatelessWidget {
  const ForecastRestockBoard({super.key, required this.snapshotPage,
    required this.priorityPage, required this.loading, required this.error,
    required this.onOpenProduct, required this.onSeeAllProducts,
    required this.onShowGuide});

  final ForecastSnapshotPage? snapshotPage;
  final StoreRestockPage? priorityPage;
  final bool loading;
  final String? error;
  final ValueChanged<String> onOpenProduct;
  final VoidCallback onSeeAllProducts;
  final VoidCallback onShowGuide;

  @override
  Widget build(BuildContext context) {
    final page = priorityPage;
    final suggestions = page?.items.where((item) =>
      item.status == 'recommend_order' &&
      (item.suggestedQuantity ?? 0) > 0).toList(growable: false) ??
      const <ReplenishmentPriority>[];
    final reviewCount = page?.items.where((item) =>
      item.status == 'needs_review').length ?? 0;
    final forecastCheckCount = (page?.missingCount ?? 0) +
      (page?.staleCount ?? 0) + (page?.unavailableCount ?? 0);
    final month = _forecastMonthYear(snapshotPage);
    final partial = (page?.pageCount ?? 0) > 1;
    final panel = BoxDecoration(color: Colors.white,
      border: Border.all(color: _forecastLine),
      borderRadius: BorderRadius.circular(14));
    Widget card(String title, String count, String caption) => Container(
      padding: const EdgeInsets.all(18), decoration: panel,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title.toUpperCase(), style: const TextStyle(fontSize: 11,
          letterSpacing: .5, color: _forecastMuted)),
        const SizedBox(height: 13),
        Text(count, style: const TextStyle(fontSize: 22,
          fontWeight: FontWeight.w800, color: _forecastInk)),
        const SizedBox(height: 10),
        Text(caption, style: const TextStyle(fontSize: 12,
          color: _forecastMuted)),
      ]));
    Widget info(Key key, String title, Widget body) => Container(
      key: key,
      width: double.infinity,
      padding: const EdgeInsets.all(21), decoration: panel,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: const TextStyle(fontSize: 17,
          fontWeight: FontWeight.w700, color: _forecastInk)),
        const SizedBox(height: 12), body,
      ]));
    Widget emptySuggestions() {
      final unavailable = error != null || (page == null && !loading);
      final title = loading ? 'Finding restock suggestions…'
        : error != null ? 'Could not load restock suggestions'
        : unavailable ? 'Restock suggestions unavailable'
        : 'No current restock suggestions';
      final detail = loading ? 'Checking the saved recommendations for this view.'
        : error != null ? 'Please refresh the forecast and try again.'
        : unavailable ? 'Suggestions will appear when forecast data is available.'
        : partial ? 'No suggested quantities on this page. See all products to review the rest.'
        : 'No products in this view have a suggested purchase quantity.';
      return Center(child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 370),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(width: 48, height: 48,
            decoration: BoxDecoration(color: _forecastAccentSoft,
              borderRadius: BorderRadius.circular(14)),
            child: Icon(error != null ? LucideIcons.triangleAlert
              : LucideIcons.packageSearch,
              size: 23, color: _forecastAccentDark)),
          const SizedBox(height: 14),
          Text(title, textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700,
              color: _forecastInk)),
          const SizedBox(height: 7),
          Text(detail, textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 12, height: 1.5,
              color: _forecastMuted)),
        ])));
    }
    Widget recommended({bool stretchEmpty = false}) => Container(
      key: const Key('forecast-recommended-actions'),
      padding: const EdgeInsets.all(21), decoration: panel,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Expanded(child: Text('Recommended actions',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700,
              color: _forecastInk))),
          TextButton(onPressed: onSeeAllProducts,
            child: const Text('See all products →')),
        ]),
        if (suggestions.isEmpty && stretchEmpty)
          Expanded(child: emptySuggestions())
        else if (suggestions.isEmpty)
          Padding(padding: const EdgeInsets.symmetric(vertical: 28),
            child: emptySuggestions())
        else ...[
          const SizedBox(height: 4),
          const Text('Every product below has a suggested quantity and a plain-language reason.',
            style: TextStyle(fontSize: 12, color: _forecastMuted)),
          const SizedBox(height: 16),
          const Divider(height: 1, color: _forecastLine),
          for (final suggestion in suggestions) Builder(builder: (context) {
            final snapshot = snapshotPage?.items.where((item) =>
              item.productId == suggestion.productId).firstOrNull;
            final row = _ForecastDecisionRow(productId: suggestion.productId,
              productName: suggestion.productName, sku: suggestion.sku,
              category: suggestion.category, unit: suggestion.inventoryUnit,
              snapshot: snapshot, priority: suggestion);
            return Column(children: [
              Padding(padding: const EdgeInsets.symmetric(vertical: 15),
                child: LayoutBuilder(builder: (context, constraints) {
                  final narrow = constraints.maxWidth < 620;
                  final name = Column(crossAxisAlignment: CrossAxisAlignment.start,
                    children: [Text(row.productName, style: const TextStyle(
                      fontSize: 13, fontWeight: FontWeight.w700,
                      color: _forecastInk)),
                      const SizedBox(height: 3),
                      Text('${row.sku} · ${row.category}', style: const TextStyle(
                        fontSize: 11, color: _forecastMuted))]);
                  final quantity = Text(row.suggestedLabel,
                    style: const TextStyle(fontSize: 13,
                      fontWeight: FontWeight.w800, color: _forecastInk));
                  final reason = Text(row.reason, style: const TextStyle(
                    fontSize: 12, height: 1.4, color: _forecastMuted));
                  final details = TextButton(onPressed: () =>
                    onOpenProduct(row.productId),
                    child: const Text('View decision →'));
                  if (narrow) return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [name, const SizedBox(height: 9), quantity,
                      const SizedBox(height: 6), reason, details]);
                  return Row(children: [
                    Expanded(flex: 3, child: name),
                    Expanded(flex: 2, child: quantity),
                    Expanded(flex: 4, child: reason),
                    details,
                  ]);
                })),
              const Divider(height: 1, color: _forecastLine),
            ]);
          }),
        ],
      ]));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Container(key: const Key('forecast-decision-headline'),
        padding: const EdgeInsets.symmetric(horizontal: 30, vertical: 28),
        decoration: BoxDecoration(gradient: const LinearGradient(
            colors: [Color(0xFF302522), Color(0xFF74391F)]),
          borderRadius: BorderRadius.circular(16)),
        child: Row(children: [
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start,
            children: [Text('${month.toUpperCase()} · RESTOCK RECOMMENDATIONS',
              style: const TextStyle(fontSize: 11, letterSpacing: 1,
                fontWeight: FontWeight.w800, color: Color(0xFFFFC79C))),
              const SizedBox(height: 8),
              Text(page == null && loading
                  ? 'Finding products that need ordering…'
                  : suggestions.isEmpty
                  ? partial ? 'No restock suggestions on this page'
                    : 'No current restock suggestions'
                  : 'Start with ${suggestions.length} product${suggestions.length == 1 ? '' : 's'} that need ordering',
                style: const TextStyle(fontSize: 24,
                  fontWeight: FontWeight.w700, color: Colors.white)),
              const SizedBox(height: 7),
              const Text('Review suggested quantities, confirm stock and supplier terms, then decide what to buy.',
                style: TextStyle(fontSize: 13, color: Colors.white)),
            ])),
          const SizedBox(width: 20),
          Column(children: [Text(page == null ? '—' : '${suggestions.length}',
            style: const TextStyle(fontSize: 42, fontWeight: FontWeight.w800,
              height: 1, color: Colors.white)),
            const SizedBox(height: 4),
            const Text('restock suggested', style: TextStyle(fontSize: 11,
              color: Colors.white))]),
        ])),
      if (error != null) Padding(padding: const EdgeInsets.only(top: 12),
        child: _Notice(color: Colors.orange, icon: LucideIcons.triangleAlert,
          text: error!)),
      if (loading) const LinearProgressIndicator(minHeight: 2),
      const SizedBox(height: 16),
      LayoutBuilder(builder: (context, constraints) {
        final cards = [
          card('Products to restock', page == null ? '—' : '${suggestions.length} product${suggestions.length == 1 ? '' : 's'}',
            partial ? 'Suggestions on this page' : 'Current suggested quantities'),
          card('Review before buying', page == null ? '—' : '$reviewCount product${reviewCount == 1 ? '' : 's'}',
            partial ? 'For review on this page' : 'No usable purchase quantity yet'),
          card('Forecasts to check', page == null ? '—' : '$forecastCheckCount product${forecastCheckCount == 1 ? '' : 's'}',
            'Missing, outdated, or unavailable'),
        ];
        if (constraints.maxWidth < 740) return Column(children: [
          for (final item in cards) Padding(padding: const EdgeInsets.only(bottom: 10),
            child: SizedBox(width: double.infinity, child: item))]);
        return Row(children: [for (var i = 0; i < cards.length; i++) ...[
          if (i > 0) const SizedBox(width: 12), Expanded(child: cards[i])]]);
      }),
      const SizedBox(height: 12),
      LayoutBuilder(builder: (context, constraints) {
        final side = Column(crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
          info(const Key('forecast-numbers-card'), 'What these numbers mean', Column(
            crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Suggested quantities compare expected demand with stock and restocking rules. They are a starting point for review.',
              style: TextStyle(fontSize: 12, height: 1.5,
                color: _forecastMuted)),
            const SizedBox(height: 14),
            Container(padding: const EdgeInsets.only(left: 12),
              decoration: const BoxDecoration(border: Border(left:
                BorderSide(color: _forecastAccent, width: 3))),
              child: const Text('A forecast is not a purchase order. Confirm stock, supplier availability, and price before ordering.',
                style: TextStyle(fontSize: 12, height: 1.5,
                  color: _forecastBody))),
          ])),
          const SizedBox(height: 12),
          ConstrainedBox(constraints: const BoxConstraints(minHeight: 164),
            child: info(const Key('forecast-before-orders-card'), 'Before you place orders', Column(
            crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('✓ Check current shelf count\n✓ Confirm supplier delivery date\n✓ Review products with outdated data',
              style: TextStyle(fontSize: 12, height: 1.7,
                color: _forecastMuted)),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: onShowGuide,
              child: const Text('Open restocking guide')),
          ]))),
        ]);
        if (constraints.maxWidth < 840) return Column(children: [
          recommended(), const SizedBox(height: 12), side]);
        final columns = Row(
          crossAxisAlignment: suggestions.isEmpty
              ? CrossAxisAlignment.stretch : CrossAxisAlignment.start,
          children: [
          Expanded(flex: 7, child: recommended(stretchEmpty: suggestions.isEmpty)),
            const SizedBox(width: 18), Expanded(flex: 3, child: side),
          ]);
        // The empty state has no product rows to determine its height. Match
        // the guidance stack so the outlook starts below one aligned row.
        return suggestions.isEmpty ? IntrinsicHeight(child: columns) : columns;
      }),
      const SizedBox(height: 16),
      _CategorySeasonOutlook(snapshotPage: snapshotPage),
    ]);
  }
}

class _CategorySeasonOutlook extends StatelessWidget {
  const _CategorySeasonOutlook({required this.snapshotPage});

  final ForecastSnapshotPage? snapshotPage;

  @override
  Widget build(BuildContext context) {
    final current = snapshotPage?.items.where((item) =>
      item.status == 'completed' && item.snapshot != null).toList() ??
      const <ForecastSnapshotItem>[];
    final groups = <String, List<ForecastSnapshotItem>>{};
    for (final item in current) {
      final category = item.product['category']?.toString().trim();
      final label = category == null || category.isEmpty
          ? 'Uncategorized' : category;
      groups.putIfAbsent('$label\u0000${item.unit}', () => []).add(item);
    }
    final rows = <({String category, String unit, UnitDemandForecast forecast})>[];
    for (final entry in groups.entries) {
      final daily = _snapshotDailyPageSeries(entry.value, 28);
      if (daily.isEmpty) continue;
      final parts = entry.key.split('\u0000');
      rows.add((category: parts.first, unit: parts.last,
        forecast: UnitDemandForecast(unit: parts.last, daily: daily,
          productCount: entry.value.length)));
    }
    rows.sort((a, b) {
      final rising = (b.forecast.direction == DemandDirection.rising ? 1 : 0)
          .compareTo(a.forecast.direction == DemandDirection.rising ? 1 : 0);
      return rising != 0 ? rising : a.category.compareTo(b.category);
    });
    final calendar = forecastSeasonCalendar(DateTime.now());
    final themes = forecastHardwareSeasonThemes(DateTime.now());
    Widget seasonStep(String label, String value, bool active) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 17, vertical: 15),
      decoration: BoxDecoration(
        color: active ? _forecastAccentSoft : Colors.white,
        border: Border.all(color: active ? _forecastAccentSoft : _forecastLine),
        borderRadius: BorderRadius.circular(13)),
      child: Row(children: [
        Icon(active ? LucideIcons.circleDot : LucideIcons.circle,
          size: 19, color: active ? _forecastAccentDark : _forecastFaint),
        const SizedBox(width: 13),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start,
          children: [Text(label, style: TextStyle(fontSize: 11,
            fontWeight: FontWeight.w800,
            color: active ? _forecastAccentDark : _forecastMuted)),
            const SizedBox(height: 4), Text(value,
              style: const TextStyle(fontSize: 16,
                fontWeight: FontWeight.w700, color: _forecastInk))])),
      ]));
    Widget themeCard(String title, String examples, IconData icon) => Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: _forecastBackground,
        borderRadius: BorderRadius.circular(11)),
      child: Row(children: [
        Container(width: 40, height: 40,
          decoration: BoxDecoration(color: _forecastAccentSoft,
            borderRadius: BorderRadius.circular(9)),
          child: Icon(icon, color: _forecastAccentDark, size: 20)),
        const SizedBox(width: 12),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start,
          children: [Text(title, style: const TextStyle(fontSize: 14,
            fontWeight: FontWeight.w700, color: _forecastInk)),
            const SizedBox(height: 3),
            Text(examples, style: const TextStyle(fontSize: 12,
              height: 1.4, color: _forecastMuted))])),
      ]));
    Widget categoryCard(({String category, String unit,
      UnitDemandForecast forecast}) row) {
      final rising = row.forecast.direction == DemandDirection.rising;
      return Container(
        key: Key('forecast-category-card-${row.category}-${row.unit}'),
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(color: Colors.white,
          border: Border.all(color: _forecastLine),
          borderRadius: BorderRadius.circular(12)),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(width: 4, height: 74,
            decoration: BoxDecoration(
              color: rising ? _forecastAccent : _forecastFaint,
              borderRadius: BorderRadius.circular(4))),
          const SizedBox(width: 14),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start,
            children: [Text(row.category, maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 16,
                fontWeight: FontWeight.w700, color: _forecastInk)),
              const SizedBox(height: 8),
              Text('${_quantity(row.forecast.quantityFor(ForecastWindow.next28Days))} ${row.unit} forecast',
                style: const TextStyle(fontSize: 15,
                  fontWeight: FontWeight.w700, color: _forecastInk)),
              const SizedBox(height: 10),
              Container(padding: const EdgeInsets.symmetric(
                horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: rising ? _forecastAccentSoft : _forecastBackground,
                  borderRadius: BorderRadius.circular(16)),
                child: Text(row.forecast.direction.label,
                  style: TextStyle(fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: rising ? _forecastAccentDark : _forecastMuted))),
            ])),
        ]));
    }
    return Container(
      key: const Key('forecast-category-outlook'),
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(14)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Text('Season & category outlook', style: TextStyle(
          fontSize: 21, fontWeight: FontWeight.w700, color: _forecastInk)),
        const SizedBox(height: 5),
        const Text('Calendar context and saved forecast signals',
          style: TextStyle(fontSize: 12, color: _forecastMuted)),
        const SizedBox(height: 20),
        LayoutBuilder(key: const Key('forecast-season-calendar'),
          builder: (context, constraints) {
          final now = seasonStep('NOW', calendar.current, true);
          final next = seasonStep('NEXT', calendar.upcoming, false);
          final later = seasonStep('THEN', calendar.later, false);
          if (constraints.maxWidth < 680) return Column(children: [
            now, const SizedBox(height: 9), next,
            const SizedBox(height: 9), later]);
          return Row(children: [Expanded(child: now),
            Container(width: 16, height: 1, color: _forecastLine),
            Expanded(child: next),
            Container(width: 16, height: 1, color: _forecastLine),
            Expanded(child: later)]);
        }),
        const SizedBox(height: 22),
        Wrap(crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 10, runSpacing: 5, children: [
          const Text('Common hardware shopping themes', style: TextStyle(
            fontSize: 16, fontWeight: FontWeight.w700,
            color: _forecastInk)),
          Container(padding: const EdgeInsets.symmetric(
            horizontal: 9, vertical: 4),
            decoration: BoxDecoration(color: _forecastBackground,
              borderRadius: BorderRadius.circular(14)),
            child: const Text('General examples · not a forecast',
              style: TextStyle(fontSize: 11, color: _forecastMuted))),
        ]),
        const SizedBox(height: 12),
        LayoutBuilder(builder: (context, constraints) {
          final first = themeCard('Current season', themes.current,
            LucideIcons.house);
          final second = themeCard('Upcoming season', themes.upcoming,
            LucideIcons.sun);
          final third = themeCard('Following season', themes.later,
            LucideIcons.calendarDays);
          if (constraints.maxWidth < 720) return Column(children: [
            first, const SizedBox(height: 9), second,
            const SizedBox(height: 9), third]);
          return Row(children: [Expanded(child: first),
            const SizedBox(width: 12), Expanded(child: second),
            const SizedBox(width: 12), Expanded(child: third)]);
        }),
        const SizedBox(height: 10),
        const Text('Check your own sales and stock before purchasing.',
          style: TextStyle(fontSize: 11, color: _forecastMuted)),
        const SizedBox(height: 20),
        const Divider(height: 1, color: _forecastLine),
        const SizedBox(height: 16),
        Text('Category forecast snapshot · ${_forecastMonthYear(snapshotPage)}',
          style: const TextStyle(fontSize: 16,
            fontWeight: FontWeight.w700, color: _forecastInk)),
        const SizedBox(height: 5),
        const Text('Saved demand by category and unit for products on this page.',
          style: TextStyle(fontSize: 12, color: _forecastMuted)),
        const SizedBox(height: 14),
        if (rows.isEmpty)
          const Padding(padding: EdgeInsets.symmetric(vertical: 16),
            child: Text('No current category forecast is available on this page.',
              style: TextStyle(color: _forecastMuted)))
        else LayoutBuilder(builder: (context, constraints) {
          final width = constraints.maxWidth >= 900
              ? (constraints.maxWidth - 24) / 3
              : constraints.maxWidth >= 560
              ? (constraints.maxWidth - 12) / 2
              : constraints.maxWidth;
          return Wrap(spacing: 12, runSpacing: 12,
            children: [for (final row in rows)
              SizedBox(width: width, child: categoryCard(row))]);
        }),
        const SizedBox(height: 14),
        const Text('Category figures come from saved forecasts. Season examples are general information.',
          style: TextStyle(fontSize: 11, color: _forecastMuted)),
      ]),
    );
  }
}
