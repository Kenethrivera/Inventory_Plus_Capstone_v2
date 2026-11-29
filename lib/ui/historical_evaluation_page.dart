import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../logic/inventory_controller.dart';
import '../services/forecasting_api_service.dart';

/// Isolated, opt-in staging UI. Never calls an operational forecast or restock API.
const historicalEvaluationEnabled = bool.fromEnvironment(
  'FORECAST_HISTORICAL_EVALUATION',
);

class HistoricalEvaluationPage extends StatefulWidget {
  const HistoricalEvaluationPage({super.key, required this.controller,
    required this.productNames});

  final InventoryController controller;
  final Map<String, String> productNames;

  @override
  State<HistoricalEvaluationPage> createState() => _HistoricalEvaluationPageState();
}

class _HistoricalEvaluationPageState extends State<HistoricalEvaluationPage> {
  static const _prefix = '/v1/forecasting/historical-evaluation';
  static const _models = <String, String>{
    'blend': 'Calibrated Blend', 'mean28': 'Mean28', 'lightgbm': 'LightGBM',
    'seasonal_experimental': 'Seasonal Experimental',
  };
  final _client = http.Client();
  late final String _token;
  late final String? _location;
  late final String? _user;
  Timer? _scopeTimer;
  bool _invalid = false;
  bool _busy = false;
  String? _error;
  String? _progress;
  String _model = 'blend';
  String? _selected;
  Map<String, dynamic>? _protocol;
  final Map<String, Map<String, dynamic>> _frozen = {};
  final Map<String, Map<String, dynamic>> _evaluations = {};
  Map<String, dynamic>? _summary;

  @override
  void initState() {
    super.initState();
    _token = widget.controller.currentSessionToken;
    _location = widget.controller.activeLocationId;
    _user = widget.controller.currentUserId;
    _scopeTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && !_scopeCurrent) _invalidate();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadProtocol());
    });
  }

  bool get _scopeCurrent => !_invalid && _token.trim().isNotEmpty &&
      _location != null && _user != null &&
      widget.controller.currentSessionToken == _token &&
      widget.controller.activeLocationId == _location &&
      widget.controller.currentUserId == _user;

  void _invalidate() {
    if (!mounted || _invalid) return;
    _scopeTimer?.cancel();
    _client.close();
    setState(() {
      _invalid = true;
      _busy = false;
      _progress = null;
      _protocol = null;
      _selected = null;
      _frozen.clear();
      _evaluations.clear();
      _summary = null;
      _error = 'Session or location changed. Close this screen and open it again.';
    });
  }

  @override
  void dispose() {
    _scopeTimer?.cancel();
    _client.close();
    super.dispose();
  }

  List<String> get _cohort => _protocol == null ? const [] :
      (_protocol!['cohort_product_ids'] as List).cast<String>();

  Future<Map<String, dynamic>> _request(String method, String path,
      {Map<String, String>? query, Map<String, dynamic>? body}) async {
    if (!_scopeCurrent) throw const FormatException('Session changed');
    final base = ForecastApiClient.resolveConfiguredBaseUri();
    // Stage D is local-only. Do not send an app session to an arbitrary host.
    if (!const {'127.0.0.1', 'localhost', '::1'}.contains(base.host) ||
        !const {'http', 'https'}.contains(base.scheme) || base.userInfo.isNotEmpty) {
      throw const _HistoricalError('Use the local staging FastAPI URL (localhost or 127.0.0.1).');
    }
    final uri = base.resolve('$_prefix$path').replace(queryParameters: query);
    final request = http.Request(method, uri)..followRedirects = false;
    request.headers.addAll({'Authorization': 'Bearer $_token',
      'Accept': 'application/json', 'Content-Type': 'application/json'});
    if (body != null) request.body = jsonEncode(body);
    final response = await _client.send(request).then(http.Response.fromStream)
        .timeout(const Duration(seconds: 180));
    if (!_scopeCurrent) throw const FormatException('Session changed');
    if (response.statusCode < 200 || response.statusCode >= 300) {
      String detail = 'Historical API request failed (${response.statusCode}).';
      if (response.statusCode == 401 || response.statusCode == 403) {
        detail = 'Admin session or staging location is not authorized.';
      } else if (response.statusCode == 404) {
        detail = 'Historical endpoint or snapshot unavailable. Check Stage E configuration.';
      } else if (response.statusCode == 409) {
        detail = 'Forecast cannot be frozen: verify training coverage and stock availability.';
        try {
          final value = _map(jsonDecode(response.body))['detail'];
          if (value is Map && value['reason'] == 'incomplete_training_coverage') {
            detail = 'Missing verified training dates: ${_list(value['missing_dates']).join(', ')}';
          }
        } catch (_) { /* Keep the safe message. */ }
      }
      throw _HistoricalError(detail);
    }
    return _map(jsonDecode(response.body));
  }

  Future<void> _run(Future<void> Function() work) async {
    if (_busy || _invalid) return;
    if (!_scopeCurrent) { _invalidate(); return; }
    setState(() { _busy = true; _error = null; });
    try { await work(); }
    on _HistoricalError catch (e) {
      if (mounted && _scopeCurrent) setState(() => _error = e.message);
    } on TimeoutException {
      if (mounted && _scopeCurrent) setState(() => _error =
          'Request timed out. A freeze may have completed on the server; retry uses the same immutable snapshot when inputs are unchanged.');
    } catch (_) {
      if (mounted && _scopeCurrent) setState(() => _error =
          'Historical evaluation unavailable or response failed validation. Check the local staging API.');
    } finally {
      if (mounted) {
        if (!_scopeCurrent) { _invalidate(); }
        else { setState(() { _busy = false; _progress = null; }); }
      }
    }
  }

  Future<void> _loadProtocol() => _run(() async {
    final result = await _request('GET', '/protocol');
    final ids = _list(result['cohort_product_ids']);
    if (result['staging_only'] != true || result['classification'] != 'simulation' ||
        result['evaluation_type'] != 'retrospective_backtest' ||
        result['training_start'] != '2026-10-13' || result['training_end'] != '2026-10-26' ||
        result['forecast_period_start'] != '2026-10-27' || result['forecast_period_end'] != '2026-11-23' ||
        ids.isEmpty || ids.length > 20 || ids.any((id) => id is! String || !_uuid.hasMatch(id)) ||
        ids.toSet().length != ids.length) {
      throw const FormatException('Unexpected protocol');
    }
    if (!mounted || !_scopeCurrent) return;
    setState(() { _protocol = result; _selected = ids.first as String;
      _frozen.clear(); _evaluations.clear(); _summary = null; });
  });

  void _validateSnapshot(Map<String, dynamic> raw, String id) {
    final s = _map(raw['snapshot']);
    if (raw['snapshot_id'] is! String || !_uuid.hasMatch(raw['snapshot_id'] as String) ||
        s['product_id'] != id || s['location_id'] != _location ||
        s['requested_model'] != _model || s['data_provenance'] != 'synthetic' ||
        s['evaluation_type'] != 'retrospective_backtest' || s['cold_start'] != true ||
        !const {'mean28','mean28_fallback'}.contains(s['actual_model']) ||
        s['training_end'] != '2026-10-26' || s['forecast_period_start'] != '2026-10-27' ||
        s['forecast_period_end'] != '2026-11-23' || _list(s['predictions']).length != 28) {
      throw const FormatException('Unexpected snapshot');
    }
  }

  Future<void> _freezeOne(String id) async {
    final result = await _request('POST', '/products/$id/freeze', query: {'model': _model});
    _validateSnapshot(result, id);
    if (!mounted || !_scopeCurrent) return;
    setState(() { _frozen[id] = result; _evaluations.remove(id); _summary = null; });
  }

  Future<void> _freezeSelected() => _run(() async {
    final id = _selected; if (id == null) return;
    await _freezeOne(id);
  });

  Future<void> _freezeAll() => _run(() async {
    final ids = List<String>.of(_cohort);
    for (var i = 0; i < ids.length; i++) {
      if (!mounted || !_scopeCurrent) return;
      setState(() => _progress = 'Freezing ${i + 1} of ${ids.length}');
      // Retain successful results on a partial failure. Retry remaining products.
      if (!_frozen.containsKey(ids[i])) await _freezeOne(ids[i]);
    }
  });

  Future<void> _scoreSelected() => _run(() async {
    final id = _selected; final saved = _frozen[id];
    if (id == null || saved == null) return;
    final result = await _request('GET', '/snapshots/${saved['snapshot_id']}');
    _validateSnapshot(result, id);
    if (result['snapshot_id'] != saved['snapshot_id'] ||
        result['snapshot_digest'] != saved['snapshot_digest'] ||
        result['target'] != 'observed_completed_sales' ||
        _list(result['actual_rows']).length != 28) {
      throw const FormatException('Unexpected evaluation');
    }
    if (!mounted || !_scopeCurrent) return;
    setState(() { _evaluations[id] = result; _summary = null; });
  });

  Future<void> _scoreCohort() => _run(() async {
    if (_cohort.isEmpty || !_cohort.every(_frozen.containsKey)) return;
    setState(() { _summary = null; _progress = 'Evaluating the saved cohort'; });
    final result = await _request('POST', '/summary', body: {'snapshot_ids':
      [for (final id in _cohort) _frozen[id]!['snapshot_id']]});
    if (result['classification'] != 'simulation' || result['target'] != 'observed_completed_sales') {
      throw const FormatException('Unexpected summary');
    }
    _list(result['summaries']);
    if (mounted && _scopeCurrent) setState(() => _summary = result);
  });

  static final _uuid = RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');
  static Map<String, dynamic> _map(dynamic v) {
    if (v is! Map<String, dynamic>) throw const FormatException('Expected object');
    return v;
  }
  static List<dynamic> _list(dynamic v) {
    if (v is! List) throw const FormatException('Expected array');
    return v;
  }
  static String _fmt(dynamic v, {bool percent = false}) {
    if (v == null) return 'Not available';
    final n = double.tryParse(v.toString());
    if (n == null || !n.isFinite) return 'Not available';
    return '${n.toStringAsFixed(percent ? 3 : 2)}${percent ? '%' : ''}';
  }
  static String _label(dynamic v) => v == null ? '—' : v.toString().replaceAll('_', ' ');
  String _name(String id) => widget.productNames[id] ?? id;

  Widget _section(String title, List<Widget> children) => Card(
    elevation: 0, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12),
      side: BorderSide(color: Theme.of(context).dividerColor)),
    child: Padding(padding: const EdgeInsets.all(16), child: Column(
      crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
        const SizedBox(height: 12), ...children,
      ])),
  );

  Widget _metrics(Map<String, dynamic> m, String title) => _section(title, [
    Text('Status: ${_label(m['status'])} · Verified days: ${m['verified_days']}/${m['horizon_days']}'),
    const SizedBox(height: 8),
    Wrap(spacing: 24, runSpacing: 12, children: [
      _metric('Daily WAPE', m['daily_wape']), _metric('Cumulative WAPE', m['cumulative_wape']),
      _metric('Signed Bias', m['signed_bias']),
    ]),
    const SizedBox(height: 8),
    Text('Predicted: ${_fmt(m['predicted_total'])} · Actual: ${_fmt(m['actual_total'])}'),
    Text('Unknown availability: ${m['unknown_availability_days']} · Stockout days: ${m['stockout_days']}'),
    if (m['missing_dates'] is List && (m['missing_dates'] as List).isNotEmpty)
      Text('Missing dates: ${(m['missing_dates'] as List).join(', ')}'),
  ]);
  Widget _metric(String name, dynamic value) => SizedBox(width: 145, child: Column(
    crossAxisAlignment: CrossAxisAlignment.start, children: [Text(name),
      Text(_fmt(value, percent: true), style: Theme.of(context).textTheme.titleLarge)]));

  Widget _dailyTable(Map<String, dynamic> s, Map<String, dynamic>? evaluation) {
    final predictions = _list(s['predictions']);
    final actual = <String, Map<String, dynamic>>{
      if (evaluation != null) for (final row in _list(evaluation['actual_rows']))
        _map(row)['business_date'] as String: _map(row),
    };
    return _section('Daily forecast and observed sales (${s['unit']})', [
      const Text('No verified actual quantity is displayed as unavailable, never as zero.'),
      SingleChildScrollView(scrollDirection: Axis.horizontal, child: DataTable(
        columns: const [DataColumn(label: Text('Date')), DataColumn(label: Text('Forecast'), numeric: true),
          DataColumn(label: Text('Actual'), numeric: true), DataColumn(label: Text('Availability'))],
        rows: [for (final p in predictions) DataRow(cells: [
          DataCell(Text(_map(p)['date'].toString())),
          DataCell(Text(_fmt(_map(p)['quantity']))),
          DataCell(Text(_fmt(actual[_map(p)['date']]?['quantity']))),
          DataCell(Text(_label(actual[_map(p)['date']]?['availability']))),
        ])],
      )),
    ]);
  }

  Widget _summaryView(Map<String, dynamic> summary) => _section('Cohort accuracy by inventory unit', [
    const Text('Computed by the server from saved forecasts. Incomplete products are excluded; active-only results also exclude complete zero-sales products. Do not pool different units.'),
    const SizedBox(height: 12),
    for (final item in _list(summary['summaries'])) ...[
      Text('${_map(item)['unit']} · ${_map(item)['horizon_days']} days · ${_label(_map(item)['scope'])}',
        style: const TextStyle(fontWeight: FontWeight.w600)),
      Text('Included ${_map(item)['included_count']}/${_map(item)['product_count']} · Incomplete ${_map(item)['incomplete_count']} · Zero sales ${_map(item)['zero_sales_count']}'),
      Text('Daily WAPE ${_fmt(_map(item)['daily_wape'], percent: true)} · Cumulative WAPE ${_fmt(_map(item)['cumulative_wape'], percent: true)} · Bias ${_fmt(_map(item)['signed_bias'], percent: true)}'),
      const Divider(),
    ],
    const Text('Evaluation results are recalculated from current verified actual records; the frozen forecasts are immutable.'),
  ]);

  @override
  Widget build(BuildContext context) {
    final permitted = _scopeCurrent;
    final saved = permitted ? _frozen[_selected] : null;
    final result = permitted ? _evaluations[_selected] : null;
    final s = saved == null ? null : _map(saved['snapshot']);
    final enabled = permitted && !_busy;
    return Scaffold(appBar: AppBar(title: const Text('Historical Forecast Evaluation')),
      body: SafeArea(child: SingleChildScrollView(padding: const EdgeInsets.all(16),
        child: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 1050),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _section('Staging simulation only', [
              const Text('Retrospective backtest · Not official client results or a forecast issued on October 26.'),
              const SizedBox(height: 8),
              const Text('Training: Oct 13–26, 2026\nFirst evaluation: Oct 27–Nov 9, 2026\nFull evaluation: Oct 27–Nov 23, 2026'),
              const SizedBox(height: 8),
              const Text('Uses observed completed sales, not unmet demand. With 14 training days the actual model is Mean28 or Mean28 fallback. This screen does not approve or apply stock changes.'),
            ]),
            if (_busy) ...[const LinearProgressIndicator(), if (_progress != null) Text(_progress!)],
            if (_error != null) Padding(padding: const EdgeInsets.all(8), child: Text(_error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error))),
            if (_protocol == null || !permitted)
              OutlinedButton(onPressed: enabled ? _loadProtocol : null, child: const Text('Load staging protocol'))
            else ...[
              _section('Evaluation controls', [
                DropdownButtonFormField<String>(value: _selected, isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Cohort product'),
                  items: [for (final id in _cohort) DropdownMenuItem(value: id,
                    child: Text(_name(id), overflow: TextOverflow.ellipsis))],
                  onChanged: enabled ? (id) => setState(() => _selected = id) : null),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(value: _model, isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Requested model'),
                  items: [for (final e in _models.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                  onChanged: enabled ? (v) { if (v != null && v != _model) setState(() {
                    _model = v; _frozen.clear(); _evaluations.clear(); _summary = null;
                  }); } : null),
                const SizedBox(height: 12),
                Text('Saved in this session: ${_frozen.length}/${_cohort.length}'),
                const SizedBox(height: 8),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  FilledButton(onPressed: enabled && _selected != null ? _freezeSelected : null,
                    child: Text(saved == null ? 'Freeze selected forecast' : 'Freeze / retrieve again')),
                  OutlinedButton(onPressed: enabled && saved != null ? _scoreSelected : null,
                    child: const Text('Evaluate saved forecast')),
                  OutlinedButton(onPressed: enabled && _frozen.length < _cohort.length ? _freezeAll : null,
                    child: const Text('Freeze remaining cohort')),
                  OutlinedButton(onPressed: enabled && _frozen.length == _cohort.length ? _scoreCohort : null,
                    child: const Text('Evaluate cohort')),
                ]),
              ]),
              if (s != null && saved != null) ...[
                _section('Frozen forecast', [
                  Text('${s['product_name']} · ${s['unit']}'),
                  Text('Requested: ${_models[_model]} · Actual: ${_label(s['actual_model'])}'),
                  Text('Fallback: ${_label(s['fallback_reason'])}'),
                  if (s['experimental_fallback_reason'] != null)
                    Text('Experimental fallback: ${_label(s['experimental_fallback_reason'])}'),
                  Text('Usable training days: ${s['history_sample_days']}/14 · Unknown availability: ${s['training_unknown_availability_days']}'),
                  Text('Actual generation time: ${s['generated_at']}'),
                  const SizedBox(height: 8), SelectableText('Snapshot: ${saved['snapshot_id']}'),
                  SelectableText('Digest: ${saved['snapshot_digest']}'),
                ]),
                if (result != null) ...[
                  _metrics(_map(result['first_14_days']), 'First 14 days'),
                  _metrics(_map(result['full_28_days']), 'Full 28 days'),
                  _section('Evaluation evidence', [Text('Evaluated at: ${result['evaluated_at']}'),
                    SelectableText('Actual-input digest: ${result['actual_input_digest']}'),
                    const Text('Scores are not saved permanently in Stage C. Corrected actual records can change a subsequent evaluation.')]),
                ],
                _dailyTable(s, result),
              ],
              if (_summary != null) _summaryView(_summary!),
            ],
          ]),
        )),
      )),
    );
  }
}

class _HistoricalError implements Exception {
  const _HistoricalError(this.message);
  final String message;
}
