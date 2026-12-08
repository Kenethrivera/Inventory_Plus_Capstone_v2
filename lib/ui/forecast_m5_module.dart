part of 'forecasting_page.dart';

// Read-only historical benchmark data source. No inventory IDs, stock writes,
// operational snapshots or jobs are fabricated by this view.
class _M5ModulePage extends StatefulWidget {
  const _M5ModulePage({super.key, required this.api, required this.sessionToken,
    required this.active});
  final M5BenchmarkService api;
  final String sessionToken;
  final bool active;
  @override
  State<_M5ModulePage> createState() => _M5ModulePageState();
}

class _M5ModulePageState extends State<_M5ModulePage> {
  _ForecastingView _view = _ForecastingView.overview;
  String _model = 'lightgbm';
  String _dataset = 'm5';
  String _profile = 'deployed';
  String _origin = 'All cutoffs';
  bool get _stage => _dataset == 'stage6a';
  int get _expected => _stage ? 600 : 100;
  String get _scopeKey => '$_dataset/$_profile/$_model';
  String get _targetLabel => _stage ? 'Synthetic net demand' : 'Observed sales';
  String _category = 'All categories';
  String _query = '';
  String? _selected;
  List<Map<String, dynamic>> _catalog = [];
  final Map<String, Map<String, Map<String, dynamic>>> _results = {};
  bool _busy = false;
  bool _loading = false;
  bool _stop = false;
  String? _running;
  String? _error;
  String? _datasetHash;
  int _tablePage = 0;
  Map<String, Map<String, dynamic>> get _current => _results.putIfAbsent(_scopeKey, () => {});
  Map<String, dynamic>? get _result => _current[_selected];
  String get _normalizedModel => _model == 'calibrated_blend' ? 'blend' : _model;
  String _id(Map<String, dynamic> row) => row['series_id'].toString();
  String _label(Map<String, dynamic> row) => '${row['item_id']} · ${row['store_id']}${_stage ? " · ${row['origin']}" : ''}';
  String _text(Object? x) => x?.toString() ?? '—';
  String _num(Object? x) => x is num ? x.toStringAsFixed(2) : '—';
  String _pct(Object? x) => x is num ? '${x.toStringAsFixed(_stage ? 3 : 2)}%' : 'Undefined';
  Map<String, dynamic> _metrics(Map<String, dynamic> r) => Map<String, dynamic>.from(r['metrics'] as Map);
  List<ForecastDailyPoint> _points(Map<String, dynamic> r, String key) => _monitoringDailyPoints(r, key);

  @override
  void initState() {
    super.initState();
    if (widget.active) unawaited(_load());
  }
  @override
  void didUpdateWidget(covariant _M5ModulePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.active) _stop = true;
    if (widget.active && !oldWidget.active && _catalog.isEmpty && !_loading) {
      unawaited(_load());
    }
  }
  @override
  void dispose() { _stop = true; super.dispose(); }

  Future<void> _load() async {
    if (_loading || _busy) return;
    setState(() { _loading = true; _error = null; });
    try {
      final data = await widget.api.loadM5Catalog(sessionToken: widget.sessionToken, dataset: _dataset);
      final rows = (data['products'] as List).whereType<Map>()
          .map((r) => Map<String, dynamic>.from(r)).toList();
      if (rows.length != _expected || rows.map(_id).toSet().length != _expected ||
          (_stage ? data['dataset'] != 'stage6a' || rows.any((r) => !['2025-08-13','2025-10-08','2025-12-03'].contains(r['origin'])) :
          data['training_end'] != '2016-04-24' || data['forecast_end'] != '2016-05-22')) {
        throw const ForecastApiException('Unexpected benchmark catalog scope or dates.');
      }
      if (mounted) setState(() {
        _catalog = rows;
        _datasetHash = data['dataset_sha256']?.toString();
        if (!rows.any((r) => _id(r) == _selected)) _selected = _id(rows.first);
      });
    } catch (e) {
      if (mounted) setState(() => _error = e is ForecastApiException ? e.message : 'Unable to load benchmark catalog.');
    } finally { if (mounted) setState(() => _loading = false); }
  }

  Future<void> _run(List<String> ids, {bool rerun = false}) async {
    if (_busy || _loading || ids.isEmpty || !widget.active) return;
    final model = _model;
    final normalized = _normalizedModel;
    final results = _current;
    setState(() { _busy = true; _stop = false; _error = null; });
    try {
      for (final id in ids) {
        if (!mounted || _stop || !widget.active) break;
        if (!rerun && results.containsKey(id)) continue;
        setState(() => _running = id);
        final r = await widget.api.runM5Simulation(sessionToken: widget.sessionToken, seriesId: id, model: model, dataset: _dataset, profile: _profile);
        if (!mounted) return;
        final catalogRow = _catalog.firstWhere((row) => _id(row) == id);
        final cutoff = _stage ? catalogRow['origin'].toString() : '2016-04-24';
        final firstDay = _businessDate(DateTime.parse(cutoff)).add(const Duration(days: 1));
        if (r['product_id'] != id || r['requested_model'] != normalized ||
            r['training_end'] != cutoff || r['dataset'] != _dataset || r['profile'] != _profile ||
            r['persisted'] != false || r['metrics'] is! Map || r['evidence'] is! Map) {
          throw const ForecastApiException('Benchmark response scope did not match the request.');
        }
        final f = _points(r, 'forecast');
        final a = _points(r, 'actual_sales');
        if (f.length != 28 || a.length != 28 || List.generate(28, (i) => i).any((i) =>
            f[i].date != firstDay.add(Duration(days: i)) || a[i].date != f[i].date)) {
          throw const ForecastApiException('Benchmark response has incomplete evaluation dates.');
        }
        setState(() => results[id] = r);
      }
    } catch (e) {
      if (mounted) setState(() => _error = '${_running ?? 'Benchmark'}: ${e is ForecastApiException ? e.message : 'Simulation failed. Retry the remaining series.'}');
    } finally {
      if (mounted) setState(() { _busy = false; _running = null; });
    }
  }

  List<Map<String, dynamic>> get _filtered => _catalog.where((r) =>
      (_category == 'All categories' || r['category'] == _category) &&
      (!_stage || _origin == 'All cutoffs' || r['origin'] == _origin) &&
      '${_label(r)} ${_id(r)} ${r['category']} ${r['demand_stratum']}'.toLowerCase().contains(_query.toLowerCase().trim())).toList();

  List<ForecastDailyPoint> _sumPoints(List<Map<String, dynamic>> rows, String key) {
    final sum = <DateTime, double>{};
    for (final row in rows) {
      for (final p in _points(row, key)) {
        sum.update(p.date, (v) => v + p.quantity, ifAbsent: () => p.quantity);
      }
    }
    final dates = sum.keys.toList()..sort();
    return dates.map((d) => ForecastDailyPoint(date: d, quantity: sum[d]!)).toList();
  }

  // Pool absolute errors at series/day, series/week and series/horizon levels;
  // zero-actual series contribute errors to numerators, not denominators.
  Map<String, dynamic> _pooled(List<Map<String, dynamic>> rows) {
    double den = 0, forecast = 0, daily = 0, weekly = 0, horizon = 0;
    for (final row in rows) {
      final f = _points(row, 'forecast');
      final a = _points(row, 'actual_sales');
      double seriesDiff = 0, weekDiff = 0;
      for (var i = 0; i < 28; i++) {
        final diff = f[i].quantity - a[i].quantity;
        den += a[i].quantity; forecast += f[i].quantity;
        daily += diff.abs(); seriesDiff += diff; weekDiff += diff;
        if ((i + 1) % 7 == 0) { weekly += weekDiff.abs(); weekDiff = 0; }
      }
      horizon += seriesDiff.abs();
    }
    return {'actual_total': den, 'forecast_total': forecast,
      'daily_wape_pct': den > 0 ? 100 * daily / den : null,
      'weekly_wape_pct': den > 0 ? 100 * weekly / den : null,
      'wape_28day_pct': den > 0 ? 100 * horizon / den : null,
      'bias_pct': den > 0 ? 100 * (forecast - den) / den : null};
  }

  Widget _metricRow(Map<String, dynamic> m) => Wrap(spacing: 10, runSpacing: 8, children: [
    _MonitoringMetric(label: 'Daily WAPE', value: _pct(m['daily_wape_pct'])),
    _MonitoringMetric(label: 'Weekly WAPE', value: _pct(m['weekly_wape_pct'])),
    _MonitoringMetric(label: '28-day WAPE', value: _pct(m['wape_28day_pct'])),
    _MonitoringMetric(label: 'Bias', value: _pct(m['bias_pct'])),
    _MonitoringMetric(label: _stage ? 'Net demand units' : 'Actual units', value: _num(m['actual_total'])),
    _MonitoringMetric(label: 'Forecast units', value: _num(m['forecast_total'])),
  ]);

  Widget _chart(List<ForecastDailyPoint> actual, List<ForecastDailyPoint> forecast, String key) =>
      _OverviewForecastChart(key: ValueKey(key), actualPoints: actual,
        forecastPoints: forecast, unit: 'pcs', includesSimulation: true,
        completedBenchmark: true, actualLabel: _targetLabel, today: actual.isEmpty ? DateTime.utc(2016, 5, 23) : actual.last.date.add(const Duration(days: 1)),
        onViewForecastAccuracy: () => setState(() => _view = _ForecastingView.tracking),
        emptyMessage: 'Run the benchmark to display forecast results.');

  Widget _picker() => AppStyledDropdown<String>(
    key: ValueKey(_selected), value: _selected,
    decoration: const InputDecoration(labelText: 'Product / evaluation case', border: OutlineInputBorder(), isDense: true),
    items: _catalog.map((r) => DropdownMenuItem<String>(value: _id(r),
      child: Text('${_label(r)} · ${r['demand_stratum']}', overflow: TextOverflow.ellipsis))).toList(),
    onChanged: _busy ? null : (id) => setState(() => _selected = id),
  );
  Widget _method() => SizedBox(width: 210, child: AppStyledDropdown<String>(value: _model,
    items: <String, String>{'mean28':'Mean28','lightgbm':'LightGBM','calibrated_blend':'Calibrated Blend', if (!_stage && _profile == 'deployed') 'seasonal_experimental':'Seasonal Experimental'}.entries.map((e) => DropdownMenuItem(value: e.key, child: Text(e.value))).toList(),
    onChanged: _busy || _loading ? null : (v) { if (v != null) setState(() { _model = v; _error = null; }); }));
  void _changeDataset(String v) {
    if (v == _dataset || _busy || _loading) return;
    setState(() {
      _dataset = v; _profile = v == 'stage6a' ? 'manuscript' : 'deployed';
      _model = 'lightgbm'; _catalog = []; _selected = null;
      _origin = 'All cutoffs'; _query = ''; _category = 'All categories'; _error = null; _datasetHash = null; _tablePage = 0;
    });
    unawaited(_load());
  }
  Widget _experimentControls() => Wrap(spacing: 16, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
    SizedBox(width: 240, child: AppStyledDropdown<String>(value: _dataset, items: const [DropdownMenuItem(value: 'm5', child: Text('Walmart M5 · observed sales')), DropdownMenuItem(value: 'stage6a', child: Text('Stage 6A · manuscript dataset'))], onChanged: _busy || _loading ? null : (v) { if (v != null) _changeDataset(v); })),
    SizedBox(width: 220, child: AppStyledDropdown<String>(value: _profile, items: const [DropdownMenuItem(value: 'deployed', child: Text('Deployed configuration')), DropdownMenuItem(value: 'manuscript', child: Text('Manuscript configuration'))], onChanged: _busy || _loading ? null : (v) { if (v != null) setState(() { _profile = v; _error = null; if (_model == 'seasonal_experimental' && v == 'manuscript') _model = 'lightgbm'; }); })),
  ]);
  Widget _runSelected() => FilledButton(onPressed: _busy || _loading || _selected == null ? null :
    () => unawaited(_run([_selected!], rerun: true)), child: Text(_result == null ? 'Run forecast' : 'Run again'));
  Widget _runAll() => FilledButton(onPressed: _busy || _loading || _catalog.isEmpty || _current.length == _catalog.length ? null :
    () => unawaited(_run(_catalog.map(_id).toList())), child: Text(_current.isEmpty ? 'Evaluate all $_expected cases' : 'Resume remaining cases'));

  Widget _scopeControls() => Wrap(spacing: 12, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
    SizedBox(width: 220, child: TextFormField(key: ValueKey(_dataset), initialValue: _query, onChanged: (v) => setState(() { _query = v; _tablePage = 0; }),
      decoration: const InputDecoration(prefixIcon: Icon(LucideIcons.search, size: 17), hintText: 'Search benchmark products', isDense: true, border: OutlineInputBorder()))),
    SizedBox(width: 180, child: AppStyledDropdown<String>(value: _category, items: ['All categories', ...(_catalog.map((r) => r['category'].toString()).toSet().toList()..sort())]
        .map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) { if (v != null) setState(() { _category = v; _tablePage = 0; }); })),
    if (_stage) SizedBox(width: 170, child: AppStyledDropdown<String>(value: _origin, items: ['All cutoffs', '2025-08-13', '2025-10-08', '2025-12-03'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) { if (v != null) setState(() { _origin = v; _tablePage = 0; }); })),
  ]);

  Widget _table({required bool accuracy}) {
    final rows = _filtered;
    const pageSize = 50;
    final pages = max(1, (rows.length / pageSize).ceil());
    final page = min(_tablePage, pages - 1);
    final visible = rows.skip(page * pageSize).take(pageSize);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(mainAxisAlignment: MainAxisAlignment.end, children: [
        Text('Page ${page + 1} / $pages · ${rows.length} cases'),
        IconButton(tooltip: 'Previous page', onPressed: page == 0 ? null : () => setState(() => _tablePage = page - 1), icon: const Icon(Icons.chevron_left)),
        IconButton(tooltip: 'Next page', onPressed: page + 1 >= pages ? null : () => setState(() => _tablePage = page + 1), icon: const Icon(Icons.chevron_right)),
      ]),
      SingleChildScrollView(scrollDirection: Axis.horizontal, child: DataTable(
      columns: [const DataColumn(label: Text('Product / store')), const DataColumn(label: Text('Demand pattern')),
        const DataColumn(label: Text('Actual model')), const DataColumn(label: Text('Forecast units')),
        if (accuracy) ...const [DataColumn(label: Text('Daily WAPE')), DataColumn(label: Text('Weekly WAPE')), DataColumn(label: Text('28-day WAPE')), DataColumn(label: Text('Bias'))],
        const DataColumn(label: Text('Status'))],
      rows: visible.map((p) {
        final id = _id(p);
        final r = _current[id];
        final m = r == null ? <String, dynamic>{} : _metrics(r);
        return DataRow(cells: [DataCell(Text(_label(p)), onTap: () => setState(() { _selected = id; _view = _ForecastingView.product; })),
          DataCell(Text(_text(p['demand_stratum']))), DataCell(Text(r == null ? '—' : '${r['model']}${r['fallback_reason'] == null ? '' : ' (fallback)'}')),
          DataCell(Text(_num(m['forecast_total']))),
          if (accuracy) ...[for (final k in ['daily_wape_pct', 'weekly_wape_pct', 'wape_28day_pct', 'bias_pct']) DataCell(Text(r == null ? '—' : _pct(m[k])))],
          DataCell(Text(r == null ? (_running == id ? 'Running' : 'Not evaluated') : 'Completed'))]);
      }).toList())),
    ]);
  }

  Widget _evidence(Map<String, dynamic> r) => _Card(title: 'Dataset and evaluation evidence', icon: LucideIcons.info, children: [
    Text('Effective training: ${r['training_start']} – ${r['training_end']}'),
    Text('Requested: ${r['requested_model']} • Actual: ${r['model']} (v${r['model_version']})'),
    if (r['fallback_reason'] != null) Text('Fallback: ${r['fallback_reason']}'),
    if ((r['evidence'] as Map)['dependency_versions_match'] != true) const Text('Installed ML dependencies differ from the recorded reference environment.', style: TextStyle(color: Colors.red)),
    const SizedBox(height: 8), Text(_text(r['limitation'])),
    ExpansionTile(title: const Text('Source hashes, model configuration and prediction hash'), children: [
      Padding(padding: const EdgeInsets.all(8), child: SelectableText(const JsonEncoder.withIndent('  ').convert(r['evidence'])))])]);

  Widget _profileComparison() {
    final a = _pooled(_results['$_dataset/manuscript/$_model']!.values.toList());
    final b = _pooled(_results['$_dataset/deployed/$_model']!.values.toList());
    return Padding(padding: const EdgeInsets.only(top: 12), child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: DataTable(
      columns: const [DataColumn(label: Text('Configuration')), DataColumn(label: Text('Daily WAPE')), DataColumn(label: Text('Weekly WAPE')), DataColumn(label: Text('28-day WAPE')), DataColumn(label: Text('Bias'))],
      rows: [for (final entry in <String, Map<String, dynamic>>{'Manuscript': a, 'Deployed': b}.entries) DataRow(cells: [DataCell(Text(entry.key)), for (final k in ['daily_wape_pct','weekly_wape_pct','wape_28day_pct','bias_pct']) DataCell(Text(_pct(entry.value[k])))])],
    )));
  }
  Widget _referenceComparison(Map<String, dynamic> metrics) {
    const reference = <String, List<double>>{'mean28':[49.994,14.074,-1.253], 'lightgbm':[46.792,13.128,1.429], 'calibrated_blend':[48.528,12.927,-0.105]};
    final target = reference[_model];
    if (target == null) return const SizedBox.shrink();
    final keys = ['daily_wape_pct','wape_28day_pct','bias_pct'];
    final match = List.generate(3, (i) => metrics[keys[i]] is num && ((metrics[keys[i]] as num) - target[i]).abs() <= 0.0005).every((v) => v);
    return Padding(padding: const EdgeInsets.only(top: 12), child: Text('Manuscript Table 4.17: daily ${target[0].toStringAsFixed(3)}%, 28-day ${target[1].toStringAsFixed(3)}%, bias ${target[2].toStringAsFixed(3)}%. ${match ? "Matches the three reported values to rounding tolerance." : "Does not match all three reported values; investigate before claiming reproduction."}'));
  }
  Widget _overview() {
    final rows = _filtered.map((p) => _current[_id(p)]).whereType<Map<String, dynamic>>().toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _Card(title: '28-day demand outlook', icon: LucideIcons.history, children: [
        _scopeControls(), const SizedBox(height: 12),
        Text('${rows.length} of ${_filtered.length} matching cases evaluated. Totals include completed matching cases only.'),
        if (rows.isNotEmpty) ...[const SizedBox(height: 12), _metricRow(_pooled(rows))],
        if (_stage && _profile == 'manuscript' && rows.length == 600) _referenceComparison(_pooled(rows)),
        if (_model != 'seasonal_experimental' && _catalog.length == _expected && rows.length == _expected && _results['$_dataset/manuscript/$_model']?.length == _expected && _results['$_dataset/deployed/$_model']?.length == _expected) _profileComparison(),
        const SizedBox(height: 12),
        if (_stage && _origin == 'All cutoffs') const Text('Pooled metrics cover all three historical forecast windows. Choose a cutoff to view its date-aligned chart.') else _chart(_sumPoints(rows, 'actual_sales'), _sumPoints(rows, 'forecast'), 'overview-$_scopeKey-$_origin-$_category-$_query-${rows.length}'),
      ]), const SizedBox(height: 12),
      _Card(title: 'Benchmark product outlook', icon: LucideIcons.list, children: [
        const Text('Select a product name to open Product Forecast.'), _table(accuracy: false)]),
    ]);
  }
  Widget _product() {
    final r = _result;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _Card(title: 'Product Forecast', icon: LucideIcons.history, children: [
        _picker(), const SizedBox(height: 12), _runSelected(), const SizedBox(height: 12),
        if (r == null) const Text('Select a series and run a forecast to see its historical evaluation.') else ...[
          Text('Requested: ${r['requested_model']} • Actual: ${r['model']} (v${r['model_version']})'),
          if (r['fallback_reason'] != null) Text('Fallback: ${r['fallback_reason']}'),
          const SizedBox(height: 8),
          _chart(_points(r, 'actual_sales'), _points(r, 'forecast'), 'product-$_scopeKey-$_selected'),
          const SizedBox(height: 8), _metricRow(_metrics(r)),
        ]]),
      if (r != null) ...[const SizedBox(height: 12), _Card(title: 'Fulfilled sales history before cutoff (last 28 days)', icon: LucideIcons.history, children: [
        _OverviewForecastChart(key: ValueKey('history-$_scopeKey-$_selected'), forecastPoints: const [], actualPoints: _points(r, 'training_history'), unit: 'pcs', includesSimulation: true,
          today: _businessDate(DateTime.parse(r['training_end'].toString())).add(const Duration(days: 1)), emptyMessage: 'No training history returned.'),
      ]), const SizedBox(height: 12), _evidence(r)],
      const SizedBox(height: 12), _Card(title: 'Forecast and limitations', icon: LucideIcons.info, children: [
        Text(_stage ? 'Stage 6A uses simulated fulfilled sales and stockout flags for training; the target is generated underlying net demand. This does not establish real hardware-store accuracy.' : 'M5 records observed sales, not stock availability or unconstrained demand. No stock-on-hand, replenishment configuration, or restocking recommendation is inferred.')]),
    ]);
  }
  Widget _tracking() {
    final rows = _filtered.map((p) => _current[_id(p)]).whereType<Map<String, dynamic>>().toList();
    final r = _result;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _Card(title: 'Forecast Accuracy', icon: LucideIcons.history, children: [
        _scopeControls(), const SizedBox(height: 12),
        Text('Pooled evaluation: ${rows.length} of ${_filtered.length} matching cases. Absolute errors are summed per case before pooling; zero actual totals have undefined individual WAPE and Bias.'),
        if (rows.isNotEmpty) ...[const SizedBox(height: 12), _metricRow(_pooled(rows)), const SizedBox(height: 8),
          Text('Fallbacks: ${rows.where((r) => r['fallback_reason'] != null).length} of ${rows.length} • Dependency mismatches: ${rows.where((r) => (r['evidence'] as Map)['dependency_versions_match'] != true).length}')],
        _table(accuracy: true),
      ]), const SizedBox(height: 12),
      _Card(title: 'Selected product evaluation', icon: LucideIcons.history, children: [
        _picker(), const SizedBox(height: 12), _runSelected(),
        if (r != null) ...[const SizedBox(height: 12), _metricRow(_metrics(r)), _chart(_points(r, 'actual_sales'), _points(r, 'forecast'), 'tracking-$_scopeKey-$_selected')],
      ]), if (r != null) ...[const SizedBox(height: 12), _evidence(r)],
      const SizedBox(height: 12), const Text('Restock records are not applicable to this research benchmark. Results are held in this page session, not stored as operational forecasts.'),
    ]);
  }
  @override
  Widget build(BuildContext context) => Scaffold(backgroundColor: _forecastBackground,
    body: LayoutBuilder(builder: (context, box) => SingleChildScrollView(
      padding: EdgeInsets.symmetric(horizontal: box.maxWidth < 760 ? 16 : 40, vertical: 24),
      child: Align(alignment: Alignment.topCenter, child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 1280),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [const Expanded(child: Text('Forecasting & Restocking', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w600, color: _forecastInk))),
            IconButton(tooltip: 'Reload benchmark catalog', onPressed: _busy || _loading ? null : _load, icon: const Icon(LucideIcons.refreshCw, color: _forecastAccent))]),
          const Text('Historical research simulation · Reproduction and external validation', style: TextStyle(color: _forecastMuted)), const SizedBox(height: 20),
          _ForecastViewNavigation(selected: _view,
            legacyAllViews: true,
            onSelected: (v) => setState(() => _view = v)),
          const SizedBox(height: 16),
          _Card(title: 'Benchmark dataset and configuration', icon: LucideIcons.info, children: [
            _experimentControls(),
            Text(_stage ? 'Seed 2606 · 100 products per location × 2 locations × 3 cutoffs = 600 cases · 28 days per case' : 'Training cutoff: April 24, 2016 • Holdout: April 25 – May 22, 2016 • 28 days'),
            Text(_stage ? 'Both configurations use full history. Score: generated underlying net demand.' : 'Both nonseasonal configurations use the same maximum 365-day history. Score: observed sales.'),
            if (_stage && _datasetHash != null) SelectableText('Generated dataset SHA-256: $_datasetHash', style: const TextStyle(fontSize: 11, color: _forecastMuted)),
            if (_stage || _profile == 'manuscript') const Text('Seasonal Experimental requires its own seasonal dataset; not evaluated in this scope.'),
            const SizedBox(height: 8), Wrap(spacing: 16, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
              _method(), _runAll(), if (_busy) OutlinedButton(onPressed: _stop ? null : () => setState(() => _stop = true), child: Text(_stop ? 'Pausing…' : 'Pause after current series')),
              Text('${_current.length} / ${_catalog.isEmpty ? _expected : _catalog.length} completed'),
            ]),
            if (_loading || _busy) ...[const SizedBox(height: 8), LinearProgressIndicator(value: _loading ? null : _current.length / _expected), if (_running != null) Text('Running $_running')],
            if (_error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error!, style: const TextStyle(color: Colors.red))),
            const SizedBox(height: 6), const Text('Research only · no inventory or restock writes. Results are session-local; keep this page open during evaluation.', style: TextStyle(color: _forecastMuted, fontSize: 12)),
          ]), const SizedBox(height: 12),
          if (_catalog.isEmpty) const Text('Benchmark products will appear after the catalog loads.') else switch (_view) {
            _ForecastingView.overview => _overview(),
            _ForecastingView.product => _product(),
            _ForecastingView.tracking => _tracking(),
            _ForecastingView.jobs => _Card(title: 'Benchmark execution status', icon: LucideIcons.info, children: [
              Text('${_current.length} of ${_catalog.length} cases completed for $_scopeKey.'),
              const Text('Runs execute sequentially through the benchmark API, not through operational forecast jobs. Use Evaluate all cases or Resume above.'),
            ]),
          },
        ]))))));
}
