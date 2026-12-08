part of 'forecasting_page.dart';

/// Owner-facing summary of the saved forecast page and the independently
/// ranked restock page. A missing priority is never interpreted as no order.
class ForecastDecisionMatrix extends StatefulWidget {
  const ForecastDecisionMatrix({
    super.key,
    required this.snapshotPage,
    required this.priorityPage,
    required this.loading,
    required this.priorityLoading,
    required this.error,
    required this.priorityError,
    required this.onOpenProduct,
    required this.onRefresh,
    required this.onShowAllPriorities,
    this.showAllProducts = true,
  });

  final ForecastSnapshotPage? snapshotPage;
  final StoreRestockPage? priorityPage;
  final bool loading;
  final bool priorityLoading;
  final String? error;
  final String? priorityError;
  final ValueChanged<String> onOpenProduct;
  final VoidCallback onRefresh;
  final VoidCallback onShowAllPriorities;
  final bool showAllProducts;

  @override
  State<ForecastDecisionMatrix> createState() => _ForecastDecisionMatrixState();
}

class _ForecastDecisionMatrixState extends State<ForecastDecisionMatrix> {
  final _search = TextEditingController();
  String _filter = 'All';
  String _categoryFilter = 'All';
  String _unitFilter = 'All';

  @override
  void didUpdateWidget(covariant ForecastDecisionMatrix oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.showAllProducts != widget.showAllProducts) {
      _filter = 'All';
      _categoryFilter = 'All';
      _unitFilter = 'All';
    }
  }

  Future<void> _printVisibleRows(List<_ForecastDecisionRow> rows) async {
    final regular = pw.Font.ttf(
      await rootBundle.load('assets/fonts/LibreFranklin-Regular.ttf'),
    );
    final bold = pw.Font.ttf(
      await rootBundle.load('assets/fonts/LibreFranklin-Bold.ttf'),
    );
    final document = pw.Document();
    document.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4.landscape,
        theme: pw.ThemeData.withFont(base: regular, bold: bold),
        build: (context) => [
          pw.Text(
            'Forecasting & restocking',
            style: pw.TextStyle(fontSize: 20, fontWeight: pw.FontWeight.bold),
          ),
          pw.SizedBox(height: 5),
          pw.Text(
            'Product decision list · ${_forecastMonthYear(widget.snapshotPage)} · Visible rows only',
            style: const pw.TextStyle(fontSize: 10),
          ),
          pw.SizedBox(height: 14),
          pw.TableHelper.fromTextArray(
            headers: const [
              'Product',
              'Stock',
              'Demand',
              'Decision',
              'Suggested purchase',
              'When',
            ],
            data: [
              for (final row in rows)
                [
                  '${row.productName}\n${row.sku}',
                  row.stockLabel,
                  row.demandLabel,
                  '${row.decisionLabel}\n${row.reason}',
                  row.suggestedLabel,
                  row.whenLabel,
                ],
            ],
            headerStyle: pw.TextStyle(
              fontSize: 9,
              fontWeight: pw.FontWeight.bold,
            ),
            cellStyle: const pw.TextStyle(fontSize: 8),
            cellPadding: const pw.EdgeInsets.all(7),
            headerDecoration: const pw.BoxDecoration(
              color: PdfColor.fromInt(0xFFF5F3F1),
            ),
            border: pw.TableBorder.all(color: PdfColors.grey300, width: .4),
          ),
          pw.SizedBox(height: 10),
          pw.Text(
            'A blank suggestion is not a decision to skip ordering. '
            'Confirm stock and supplier terms before purchasing.',
            style: const pw.TextStyle(fontSize: 8),
          ),
        ],
      ),
    );
    await Printing.layoutPdf(
      name: 'Forecast decisions - ${_forecastMonthYear(widget.snapshotPage)}',
      onLayout: (_) => document.save(),
    );
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<_ForecastDecisionRow> _rows() {
    final snapshots = <String, ForecastSnapshotItem>{
      for (final item
          in widget.snapshotPage?.items ?? const <ForecastSnapshotItem>[])
        item.productId: item,
    };
    final result = <_ForecastDecisionRow>[];
    final added = <String>{};
    for (final priority
        in widget.priorityPage?.items ?? const <ReplenishmentPriority>[]) {
      result.add(
        _ForecastDecisionRow(
          productId: priority.productId,
          productName: priority.productName,
          sku: priority.sku,
          category: priority.category,
          unit: priority.inventoryUnit,
          snapshot: snapshots[priority.productId],
          priority: priority,
        ),
      );
      added.add(priority.productId);
    }
    for (final unavailable
        in widget.priorityPage?.unavailableItems ??
            const <UnavailableRestockItem>[]) {
      if (!added.add(unavailable.productId)) continue;
      result.add(
        _ForecastDecisionRow(
          productId: unavailable.productId,
          productName: unavailable.productName,
          sku: unavailable.sku,
          category:
              snapshots[unavailable.productId]?.product['category']
                  ?.toString() ??
              '',
          unit: snapshots[unavailable.productId]?.unit ?? '',
          snapshot: snapshots[unavailable.productId],
          unavailable: unavailable,
        ),
      );
    }
    for (final item
        in widget.snapshotPage?.items ?? const <ForecastSnapshotItem>[]) {
      if (!added.add(item.productId)) continue;
      result.add(
        _ForecastDecisionRow(
          productId: item.productId,
          productName: item.productName,
          sku: item.sku ?? '',
          category: item.product['category']?.toString() ?? '',
          unit: item.unit,
          snapshot: item,
        ),
      );
    }
    return result;
  }

  Widget _buildDecisionTable(List<_ForecastDecisionRow> visible) {
    Widget header(String label, int flex) => Expanded(
      flex: flex,
      child: Text(
        label,
        style: const TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          letterSpacing: .5,
          color: _forecastMuted,
        ),
      ),
    );
    Widget cell(Widget child, int flex) => Expanded(flex: flex, child: child);

    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            key: const Key('forecast-decision-table'),
            width: max(constraints.maxWidth, 980),
            child: Column(
              children: [
                Container(
                  height: 52,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  color: _forecastBackground,
                  child: Row(
                    children: [
                      header('PRODUCT', 19),
                      header('CURRENT STOCK', 11),
                      header('EXPECTED DEMAND', 12),
                      header('DECISION', 28),
                      header('SUGGESTED PURCHASE', 14),
                      header('WHEN', 10),
                      header('', 8),
                    ],
                  ),
                ),
                for (final row in visible)
                  Container(
                    constraints: const BoxConstraints(minHeight: 82),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    decoration: const BoxDecoration(
                      border: Border(
                        bottom: BorderSide(color: _forecastHairline),
                      ),
                    ),
                    child: Row(
                      children: [
                        cell(
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                row.productName,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: _forecastInk,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                row.sku,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: _forecastMuted,
                                ),
                              ),
                            ],
                          ),
                          19,
                        ),
                        cell(
                          Text(
                            row.stockLabel,
                            style: const TextStyle(
                              fontSize: 12,
                              color: _forecastBody,
                            ),
                          ),
                          11,
                        ),
                        cell(
                          Text(
                            row.demandLabel,
                            style: const TextStyle(
                              fontSize: 12,
                              color: _forecastBody,
                            ),
                          ),
                          12,
                        ),
                        cell(
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 9,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color:
                                      row.priority?.status == 'recommend_order'
                                      ? _forecastAccentSoft
                                      : row.decisionLabel == 'Review first'
                                      ? const Color(0xFFFFF3E7)
                                      : _forecastBackground,
                                  borderRadius: BorderRadius.circular(18),
                                ),
                                child: Text(
                                  row.decisionLabel,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    color:
                                        row.priority?.status ==
                                                'recommend_order' ||
                                            row.decisionLabel == 'Review first'
                                        ? _forecastAccentDark
                                        : _forecastBody,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 5),
                              Text(
                                row.reason,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 11,
                                  height: 1.4,
                                  color: _forecastMuted,
                                ),
                              ),
                            ],
                          ),
                          28,
                        ),
                        cell(
                          Text(
                            row.suggestedLabel,
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: _forecastInk,
                            ),
                          ),
                          14,
                        ),
                        cell(
                          Text(
                            row.whenLabel,
                            style: const TextStyle(
                              fontSize: 11,
                              color: _forecastBody,
                            ),
                          ),
                          10,
                        ),
                        cell(
                          Align(
                            alignment: Alignment.centerRight,
                            child: TextButton(
                              onPressed: () =>
                                  widget.onOpenProduct(row.productId),
                              style: TextButton.styleFrom(
                                foregroundColor: _forecastAccentDark,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                ),
                              ),
                              child: const Text(
                                'Details →',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                          8,
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final page = widget.priorityPage;
    final rows = _rows();
    final categories = rows.map((row) => row.category)
        .where((value) => value.trim().isNotEmpty).toSet().toList()..sort();
    final units = rows.map((row) => row.unit)
        .where((value) => value.trim().isNotEmpty).toSet().toList()..sort();
    final selectedCategory = categories.contains(_categoryFilter)
        ? _categoryFilter : 'All';
    final selectedUnit = units.contains(_unitFilter) ? _unitFilter : 'All';
    final query = _search.text.trim().toLowerCase();
    final visible = rows
        .where((row) {
          if (!widget.showAllProducts &&
              row.priority == null &&
              row.unavailable == null &&
              row.snapshot?.status != 'stale' &&
              row.snapshot?.status != 'no_forecast') {
            return false;
          }
          if (selectedCategory != 'All' && row.category != selectedCategory) {
            return false;
          }
          if (selectedUnit != 'All' && row.unit != selectedUnit) {
            return false;
          }
          if (_filter == 'Needs action' && row.priority == null) return false;
          if (_filter == 'Review first' &&
              row.priority?.status != 'needs_review' &&
              row.unavailable == null &&
              row.snapshot?.status != 'stale' &&
              row.snapshot?.status != 'no_forecast') {
            return false;
          }
          if (_filter == 'Other products' &&
              (row.priority != null || row.unavailable != null)) {
            return false;
          }
          return query.isEmpty ||
              '${row.productName} ${row.sku} ${row.category}'
                  .toLowerCase()
                  .contains(query);
        })
        .toList(growable: false);
    final period = _forecastMonthYear(widget.snapshotPage);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          key: const Key('forecast-decision-headline'),
          padding: const EdgeInsets.symmetric(horizontal: 30, vertical: 28),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFF302522), Color(0xFF74391F)],
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
            ),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${period.toUpperCase()} · ALL PRODUCTS AT ONCE',
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1,
                        color: Color(0xFFFFC79C),
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Your purchasing decisions in one list',
                      style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 7),
                    const Text(
                      'Scan every product without opening forecasts one by one.',
                      style: const TextStyle(
                        fontSize: 13,
                        color: Color(0xFFF3E3D9),
                      ),
                    ),
                  ],
                ),
              ),
              if (page != null) ...[
                const SizedBox(width: 20),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${page.totalCount}',
                      style: const TextStyle(
                        fontSize: 42,
                        fontWeight: FontWeight.w800,
                        height: 1,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 5),
                    const Text(
                      'need attention',
                      style: TextStyle(fontSize: 11, color: Color(0xFFF3E3D9)),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 16),
        if (widget.error != null || widget.priorityError != null)
          _Notice(
            color: Colors.orange,
            icon: LucideIcons.triangleAlert,
            text: widget.priorityError ?? widget.error!,
          ),
        if (widget.loading || widget.priorityLoading)
          const LinearProgressIndicator(minHeight: 2),
        const SizedBox(height: 12),
        Container(
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: _forecastLine),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Product decision table',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                              color: _forecastInk,
                            ),
                          ),
                          SizedBox(height: 4),
                          Text(
                            'Suggested quantities come from current restock guidance.',
                            style: TextStyle(
                              fontSize: 12,
                              color: _forecastMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (page != null)
                      TextButton(
                        onPressed: widget.onShowAllPriorities,
                        child: Text('All priorities (${page.totalCount})'),
                      ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: visible.isEmpty
                          ? null
                          : () => _printVisibleRows(visible),
                      icon: const Icon(LucideIcons.printer, size: 15),
                      label: const Text('Print list'),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final search = TextField(
                      controller: _search,
                      key: const Key('forecast-decision-search'),
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: 'Search product or SKU',
                        prefixIcon: const Icon(LucideIcons.search, size: 17),
                        filled: true,
                        fillColor: Colors.white,
                        contentPadding: const EdgeInsets.symmetric(
                          vertical: 15,
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(9),
                          borderSide: const BorderSide(color: _forecastLine),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(9),
                          borderSide: const BorderSide(color: _forecastAccent),
                        ),
                      ),
                    );
                    final filter = AppStyledDropdown<String>(
                      key: const Key('forecast-decision-filter'),
                      initialValue: _filter,
                      decoration: InputDecoration(
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 14,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(9),
                          borderSide: const BorderSide(color: _forecastLine),
                        ),
                      ),
                      items: const [
                        DropdownMenuItem(
                          value: 'All',
                          child: Text('All products'),
                        ),
                        DropdownMenuItem(
                          value: 'Needs action',
                          child: Text('Needs action'),
                        ),
                        DropdownMenuItem(
                          value: 'Review first',
                          child: Text('Review first'),
                        ),
                        DropdownMenuItem(
                          value: 'Other products',
                          child: Text('Other products'),
                        ),
                      ],
                      onChanged: (value) =>
                          setState(() => _filter = value ?? 'All'),
                    );
                    InputDecoration selectorDecoration(String label) => InputDecoration(
                      labelText: label, isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 14),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(9),
                        borderSide: const BorderSide(color: _forecastLine)),
                    );
                    final category = AppStyledDropdown<String>(
                      key: ValueKey('forecast-category-$selectedCategory'),
                      initialValue: selectedCategory,
                      decoration: selectorDecoration('Category'),
                      items: [const DropdownMenuItem(value: 'All',
                        child: Text('All categories')),
                        for (final value in categories)
                          DropdownMenuItem(value: value, child: Text(value))],
                      onChanged: (value) => setState(() =>
                        _categoryFilter = value ?? 'All'),
                    );
                    final unit = AppStyledDropdown<String>(
                      key: ValueKey('forecast-unit-$selectedUnit'),
                      initialValue: selectedUnit,
                      decoration: selectorDecoration('Unit'),
                      items: [const DropdownMenuItem(value: 'All',
                        child: Text('All units')),
                        for (final value in units)
                          DropdownMenuItem(value: value, child: Text(value))],
                      onChanged: (value) => setState(() =>
                        _unitFilter = value ?? 'All'),
                    );
                    if (constraints.maxWidth < 900) {
                      return Column(children: [search,
                        const SizedBox(height: 9),
                        Row(children: [Expanded(child: filter),
                          const SizedBox(width: 9), Expanded(child: category)]),
                        const SizedBox(height: 9),
                        unit]);
                    }
                    return Row(children: [
                      Expanded(child: search), const SizedBox(width: 9),
                      SizedBox(width: 160, child: filter),
                      const SizedBox(width: 9),
                      SizedBox(width: 170, child: category),
                      const SizedBox(width: 9),
                      SizedBox(width: 145, child: unit),
                    ]);
                  },
                ),
                const SizedBox(height: 14),
                if (rows.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Text(
                      widget.loading || widget.priorityLoading
                          ? 'Loading saved forecasts and restock guidance…'
                          : 'No product decisions are available for this view.',
                      style: const TextStyle(color: _forecastMuted),
                    ),
                  )
                else if (visible.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Text(
                      'No visible products match this search or filter.',
                      style: TextStyle(color: _forecastMuted),
                    ),
                  )
                else
                  _buildDecisionTable(visible),
                const SizedBox(height: 12),
                Text(
                  'Showing ${visible.length} visible product${visible.length == 1 ? '' : 's'}'
                  '${widget.snapshotPage == null ? '' : ' · Saved forecast page ${widget.snapshotPage!.page} of ${widget.snapshotPage!.pageCount}'}'
                  '${page == null ? '' : ' · Restock priority page ${page.page} of ${page.pageCount}'}. '
                  'A blank suggestion means no current quantity is available here; it does not mean no order is needed.',
                  style: const TextStyle(fontSize: 11, color: _forecastMuted),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _ForecastDecisionRow {
  const _ForecastDecisionRow({
    required this.productId,
    required this.productName,
    required this.sku,
    required this.category,
    required this.unit,
    this.snapshot,
    this.priority,
    this.unavailable,
  });

  final String productId;
  final String productName;
  final String sku;
  final String category;
  final String unit;
  final ForecastSnapshotItem? snapshot;
  final ReplenishmentPriority? priority;
  final UnavailableRestockItem? unavailable;

  String get stockLabel {
    final value = snapshot?.onHand;
    return value == null ? '—' : '${_quantity(value)} $unit';
  }

  String get demandLabel {
    if (snapshot?.status != 'completed') return '—';
    final guidance = snapshot?.analysis?.preliminaryRestockingInsight;
    if (guidance?.reliability != PreliminaryReliability.normal ||
        guidance?.forecastModel != 'lightgbm' ||
        guidance?.inventoryUnit.toLowerCase() != unit.toLowerCase()) {
      return '—';
    }
    final value = guidance?.predictedDemand;
    return value == null ? '—' : '${_quantity(value)} $unit';
  }

  String get decisionLabel {
    if (priority?.status == 'recommend_order') return 'Restock suggested';
    if (priority?.status == 'needs_review' ||
        unavailable != null ||
        snapshot?.status == 'stale' ||
        snapshot?.status == 'no_forecast') {
      return 'Review first';
    }
    return 'Check details';
  }

  String get suggestedLabel {
    final value = priority?.status == 'recommend_order'
        ? priority?.suggestedQuantity
        : null;
    return value == null
        ? '—'
        : '${_quantity(value)} ${priority!.inventoryUnit}';
  }

  String get whenLabel {
    if (priority?.status == 'recommend_order') return 'Review now';
    if (decisionLabel == 'Review first') return 'Before ordering';
    return '—';
  }

  String get reason {
    if (unavailable != null) return unavailable!.reason;
    if (priority?.status == 'recommend_order') {
      final guidance = snapshot?.analysis?.preliminaryRestockingInsight;
      if (guidance?.reliability == PreliminaryReliability.normal &&
          guidance?.forecastModel == 'lightgbm' &&
          guidance?.predictedDemand != null &&
          guidance?.availableInventory != null &&
          guidance?.inventoryUnit.toLowerCase() == unit.toLowerCase()) {
        return 'Expected demand is ${_quantity(guidance!.predictedDemand)} $unit; '
            'available stock is ${_quantity(guidance.availableInventory)} $unit.';
      }
      return 'Current stock and forecast demand indicate a restock need.';
    }
    if (priority?.status == 'needs_review') {
      return 'Check stock and restocking inputs before ordering.';
    }
    if (snapshot?.status == 'stale') {
      return 'Saved forecast is outdated. Refresh before ordering.';
    }
    if (snapshot?.status == 'no_forecast') {
      return 'No saved forecast is available yet.';
    }
    return 'Open this product to review its forecast and stock guidance.';
  }
}
