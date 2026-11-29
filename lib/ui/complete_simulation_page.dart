import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:http/http.dart' as http;

import '../logic/inventory_controller.dart';

/// A local development-only research page, not a production forecasting API.
bool completeSimulationAllowed(InventoryController controller) {
  if (!kDebugMode || !kIsWeb ||
      !const bool.fromEnvironment('FORECAST_COMPLETE_SIMULATION', defaultValue: false)) {
    return false;
  }
  try {
    return Uri.base.origin == 'http://127.0.0.1:8780' &&
      dotenv.env['SUPABASE_URL']?.trim().replaceFirst(RegExp(r'/+$'), '') ==
          'https://skhguhocqjdhtsplncri.supabase.co' &&
      controller.activeLocationId == '5720f8c6-63e4-4422-924c-f12e096dcebb' &&
      controller.currentUserRole?.toLowerCase() == 'admin' &&
      (controller.currentUserId?.isNotEmpty ?? false) &&
      controller.currentSessionToken.isNotEmpty;
  } catch (_) {
    return false;
  }
}

const _orange = Color(0xFFC2410C);
const _datasets = <String, String>{
  'stage': 'Original manuscript simulation',
  'hybrid': 'Hybrid hardware — standard',
  'stress': 'Hybrid hardware — challenging',
  'm5': 'M5 — external retail sales',
  'seasonal': 'Dedicated seasonal simulation',
};
const _descriptions = <String, String>{
  'stage': 'Historical manuscript reproduction: synthetic data, 100 products per location, two locations, 731 days.',
  'hybrid': 'Supplemental simulation: external opening inventory; synthetic sales; 100 store–SKU series, three seeds and nine windows. Pooled research models.',
  'stress': 'Supplemental challenging simulation: external opening inventory; synthetic sales; 100 store–SKU series, three seeds and 12 windows. Pooled research models.',
  'm5': 'External observed Walmart sales: three independent 100-series samples and nine windows. Not client hardware demand. Pooled research models.',
  'seasonal': 'Historical seasonal manuscript reproduction: 24 products, four years of synthetic history, 18 evaluation origins, and three reference models. Up to 1,095 historical days per forecast.',
};
const _cases = <String, int>{'stage': 1800, 'hybrid': 3600, 'stress': 4800, 'm5': 3600, 'seasonal': 1296};
const _base = 'http://127.0.0.1:8765';

class CompleteSimulationPage extends StatefulWidget {
  const CompleteSimulationPage({super.key, required this.controller});
  final InventoryController controller;
  @override
  State<CompleteSimulationPage> createState() => _CompleteSimulationPageState();
}

class _CompleteSimulationPageState extends State<CompleteSimulationPage> {
  final _http = http.Client();
  String _dataset = 'stage'; // Next selection, not the identity of a saved result.
  String? _token, _runId, _runDataset, _connectionError, _runError, _logFile;
  String _phase = 'idle';
  int _done = 0, _total = 0;
  num? _elapsed;
  bool _busy = false, _submitting = false, _connected = false;
  bool _workerActive = false;
  bool _cacheHit = false, _cacheAvailable = false;
  DateTime? _cacheExpiresAt;
  String? _cacheWarning;
  bool get _matchingResult => _result != null && _runDataset == _dataset;
  Timer? _timer;
  Map<String, dynamic>? _result;
  late final String? _user = widget.controller.currentUserId;
  late final String _session = completeSimulationAllowed(widget.controller) ? widget.controller.currentSessionToken : '';
  bool get _allowed => completeSimulationAllowed(widget.controller) &&
      widget.controller.currentUserId == _user && widget.controller.currentSessionToken == _session;
  bool get _locked => !_connected || _workerActive || _submitting || _busy;
  static const _activePhases = {'starting', 'running', 'forecasting', 'predicting', 'scoring', 'generating', 'verifying', 'finalizing'};

  @override
  void initState() {
    super.initState();
    _user; _session;
    // Always recover the bridge's current run before allowing any dispatch.
    unawaited(_sync());
    _timer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!mounted) return;
      if (!_allowed) {
        _timer?.cancel();
        setState(() { _result = null; _token = null; _connected = false; });
      } else if (!_connected || _workerActive) {
        unawaited(_sync());
      } else if (_cacheExpiresAt != null &&
          !DateTime.now().isBefore(_cacheExpiresAt!)) {
        unawaited(_sync(dataset: _dataset));
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _http.close();
    super.dispose();
  }

  Future<Map<String, dynamic>> _request(String path, {bool post = false, bool authorize = true}) async {
    if (!mounted || !_allowed) throw const FormatException('Staging access required');
    final headers = <String, String>{if (authorize) 'X-Simulation-Token': _token!};
    final uri = Uri.parse('$_base$path');
    final response = await (post ? _http.post(uri, headers: headers) : _http.get(uri, headers: headers))
        .timeout(const Duration(seconds: 15));
    if (!mounted || !_allowed) throw const FormatException('Staging access required');
    final value = jsonDecode(response.body);
    if (value is! Map<String, dynamic>) throw const FormatException('Invalid local runner response');
    // Conflict is a synchronization response, never an instruction to retry POST.
    if (post && (response.statusCode == 409 || response.statusCode == 503) && value.containsKey('worker_active')) return value;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw FormatException('Local bridge rejected the request (${response.statusCode}).');
    }
    return value;
  }

  Future<void> _connect() async {
    final response = await _request('/session', authorize: false);
    if (response['mode'] != 'local_research_only' || response['protocol'] != 2 || response['cache_supported'] != true || response['seasonal_supported'] != true ||
        response['token'] is! String || (response['token'] as String).isEmpty) {
      throw const FormatException('Round37S seasonal bridge required. Start serve_seasonal_flutter.py.');
    }
    _token = response['token'] as String;
  }

  Future<void> _sync({String? dataset}) async {
    if (_busy || !mounted || !_allowed) return;
    setState(() => _busy = true);
    try {
      if (_token == null) await _connect();
      final state = await _request(dataset == null ? '/status' : '/status?dataset=$dataset');
      if (!mounted || !_allowed) return;
      _apply(state, recovered: !_workerActive);
    } catch (e) {
      _connectionLost(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _selectDataset(String dataset) {
    if (_locked || !_allowed) return;
    setState(() {
      _dataset = dataset;
      _result = null; _runId = null; _runDataset = null;
      _phase = 'idle'; _done = 0; _total = 0; _elapsed = null;
      _runError = null; _logFile = null;
      _cacheHit = false; _cacheAvailable = false;
      _cacheExpiresAt = null; _cacheWarning = null;
    });
    // GET only: choosing a dataset must never dispatch an evaluation.
    unawaited(_sync(dataset: dataset));
  }

  Future<void> _start({bool force = false}) async {
    if (_locked || !mounted || !_allowed) return;
    final selected = _dataset;
    setState(() { _busy = true; _submitting = true; _connectionError = null; });
    try {
      // If this request times out, do not send another automatically. The next
      // status poll will discover whether the first request was accepted.
      final state = await _request('/run?dataset=$selected${force ? '&force=1' : ''}', post: true);
      if (!mounted || !_allowed) return;
      _apply(state);
    } catch (e) {
      _connectionLost(e);
    } finally {
      if (mounted) setState(() { _busy = false; _submitting = false; });
    }
  }

  void _connectionLost(Object error) {
    if (!mounted || !_allowed) return;
    setState(() {
      _connected = false;
      _token = null;
      // Keep last known state/result; a network error is not a failed run.
      _connectionError = error is FormatException ? error.message :
          'Cannot reach the local bridge. Keep serve_flutter.py running.';
    });
  }

  void _apply(Map<String, dynamic> state, {bool recovered = false}) {
    final phase = state['phase'];
    final active = state['worker_active'];
    if (phase == 'idle' && active == false) {
      setState(() {
        _connected = true; _connectionError = null; _runError = null;
        _phase = 'idle'; _workerActive = false; _runId = null; _runDataset = null;
        _result = null; _done = 0; _total = 0; _elapsed = null; _logFile = null;
        _cacheHit = false; _cacheAvailable = false; _cacheExpiresAt = null; _cacheWarning = null;
      });
      return;
    }
    final id = state['run_id'];
    final dataset = state['dataset_key'];
    if (id is! String || id.isEmpty || dataset is! String || !_datasets.containsKey(dataset) ||
        phase is! String || active is! bool ||
        (active ? !_activePhases.contains(phase) : !const {'completed', 'failed'}.contains(phase))) {
      throw const FormatException('Invalid local runner state. Synchronizing again.');
    }
    final expected = _cases[dataset]!;
    final completed = state['completed'];
    if (state['total'] != expected || completed is! int || completed < 0 || completed > expected) {
      throw const FormatException('Invalid simulation progress. Synchronizing again.');
    }
    Map<String, dynamic>? result;
    String? resultError;
    if (phase == 'completed') {
      try {
        result = _validateResult(state, dataset, expected);
      } on FormatException catch (e) {
        // The process is terminal, but its payload must not be displayed.
        // Permit another explicit run instead of locking the UI forever.
        resultError = '${e.message}. Check the local run log.';
      }
    }
    final expires = state['cache_expires_at'] is String
        ? DateTime.tryParse(state['cache_expires_at'] as String) : null;
    final saved = result != null && state['cache_available'] == true &&
        expires != null && DateTime.now().isBefore(expires);
    final newRun = id != _runId;
    setState(() {
      _connected = true; _connectionError = null;
      // During a run, always follow the server's dataset. On a terminal state,
      // preserve a subsequent user's selection on manual status refresh.
      if (active || newRun) _dataset = dataset;
      _runId = id; _runDataset = dataset; _phase = resultError == null ? phase : 'failed'; _workerActive = active;
      _done = completed; _total = expected; _result = result;
      _cacheAvailable = saved;
      _cacheHit = saved && (state['cache_hit'] == true || recovered);
      _cacheExpiresAt = saved ? expires : null;
      _cacheWarning = state['cache_warning'] is String ? state['cache_warning'] as String : null;
      _elapsed = state['elapsed_seconds'] is num ? state['elapsed_seconds'] as num : null;
      _logFile = state['log_file'] is String ? state['log_file'] as String : null;
      _runError = resultError ?? (phase == 'failed' ? 'Simulation did not complete. Check the run log before retrying.' : null);
    });
  }

  Map<String, dynamic> _validateResult(Map<String, dynamic> state, String dataset, int expected) {
    final result = state['result'];
    if (result is! Map<String, dynamic> || result['dataset_key'] != dataset ||
        state['completed'] != expected || state['total'] != expected ||
        result['smoke'] != false || result['forecast_points'] != expected * 28 ||
        result['cases_per_model'] != expected ~/ (dataset == 'stage' || dataset == 'seasonal' ? 3 : 4)) {
      throw const FormatException('Incomplete or mismatched simulation result');
    }
    final metrics = result['metrics'];
    final example = result['example'];
    if (metrics is! List || metrics.length != (dataset == 'stage' || dataset == 'seasonal' ? 3 : 4) || example is! Map<String, dynamic> ||
        example['dates'] is! List || (example['dates'] as List).length != 28 ||
        !_validSeries(example['actual']) || example['predictions'] is! Map) {
      throw const FormatException('Invalid result structure');
    }
    final ids = <String>{};
    for (final row in metrics) {
      if (row is! Map || row['model'] is! String || row['label'] is! String ||
          !ids.add(row['model'] as String) ||
          !['daily','weekly','cumulative','bias'].every((key) => row[key] is num && (row[key] as num).isFinite)) {
        throw const FormatException('Invalid model metrics');
      }
      final prediction = (example['predictions'] as Map)[row['model']];
      if (prediction is! Map || !_validSeries(prediction['values'])) throw const FormatException('Invalid prediction series');
    }
    final required = dataset == 'stage' ? {'mean28','lightgbm','blend'} : dataset == 'seasonal' ? {'mean28','standard_lgbm_1095','seasonal_l1_1095'} : {'mean28','lightgbm_manuscript','blend_manuscript','fixed_poisson_direct_count'};
    if (ids.length != required.length || !ids.containsAll(required)) throw const FormatException('Unexpected model recipe');
    return result;
  }

  String get _phaseLabel => switch (_phase) {
    'starting' => 'Starting evaluation…',
    'verifying' => 'Verifying data and model inputs…',
    'generating' => 'Preparing evaluation data…',
    'forecasting' || 'predicting' || 'running' => 'Calculating forecasts…',
    'scoring' => 'Scoring forecasts against actuals…',
    'finalizing' => 'Finalizing evaluation and releasing the runner…',
    _ => 'Evaluation in progress…',
  };

  bool _validSeries(dynamic value) => value is List && value.length == 28 && value.every((x) => x is num && x.isFinite && x >= 0);
  String _percent(dynamic value) => '${(value as num).toStringAsFixed(3)}%';

  @override
  Widget build(BuildContext context) {
    if (!_allowed) return Scaffold(appBar: AppBar(title: const Text('Complete Simulation')), body: const Center(child: Text('Authorized local staging Admin access required.')));
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        backgroundColor: const Color(0xFFF7F7F6),
        appBar: AppBar(title: const Text('Complete Simulation'),
          bottom: const TabBar(tabs: [Tab(text: 'Evaluation'), Tab(text: 'Datasets')])),
        body: TabBarView(children: [
          _evaluationBody(),
          _DatasetsEvidenceTab(liveResult: _result),
        ]),
      ),
    );
  }

  Widget _evaluationBody() {
    return SingleChildScrollView(padding: const EdgeInsets.all(20), child: Center(child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1040),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _panel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Run forecasting evaluation', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 14),
            const Text('Evaluation dataset'), const SizedBox(height: 6),
            DropdownButtonFormField<String>(key: ValueKey(_dataset), value: _dataset, isExpanded: true,
              decoration: const InputDecoration(border: OutlineInputBorder()),
              items: _datasets.entries.map((e) => DropdownMenuItem(value: e.key, child: Text(e.value, overflow: TextOverflow.ellipsis))).toList(),
              onChanged: _locked ? null : (v) { if (v != null) _selectDataset(v); }),
            const SizedBox(height: 8), Text(_descriptions[_dataset]!),
            const SizedBox(height: 8), const Text('Evaluation horizon: 28 days'),
            const SizedBox(height: 14),
            Wrap(spacing: 10, runSpacing: 8, children: [
              FilledButton.icon(style: FilledButton.styleFrom(backgroundColor: _orange), onPressed: _locked ? null : () => _start(),
                icon: Icon(_matchingResult && _cacheAvailable ? Icons.history : Icons.play_arrow),
                label: Text(_submitting ? 'Starting…' : _workerActive ? 'Simulation running' : _matchingResult && _cacheAvailable ? 'Load saved result' : 'Run Full Simulation')),
              if (_matchingResult)
                OutlinedButton.icon(onPressed: _locked ? null : () => _start(force: true),
                  icon: const Icon(Icons.refresh), label: const Text('Run Again (recalculate)')),
              TextButton(onPressed: _busy ? null : () => _sync(dataset: _dataset), child: const Text('Refresh status')),
            ]),
            if (!_connected) ...[
              const SizedBox(height: 10),
              Text(_connectionError == null ? 'Connecting to the local runner…' : '$_connectionError Retrying status automatically. Do not start another bridge.',
                style: TextStyle(color: _connectionError == null ? Colors.black54 : Colors.red)),
              if (_workerActive) const Text('Last known run is active. Progress may be out of date.'),
            ],
            if (_submitting && !_workerActive) const Padding(padding: EdgeInsets.only(top: 10), child: Text('Submitting evaluation request…')),
            if (_workerActive) ...[
              const SizedBox(height: 12),
              Text('Running: ${_datasets[_runDataset] ?? _runDataset}'),
              const SizedBox(height: 6), Text(_phaseLabel), const SizedBox(height: 8),
              LinearProgressIndicator(value: _total > 0 && _done > 0 && _phase != 'finalizing' ? _done / _total : null),
              const SizedBox(height: 6), Text('$_done / $_total model cases forecasted${_elapsed == null ? '' : ' · ${_elapsed!.toStringAsFixed(0)}s elapsed (last update)'}'),
              const Text('Progress updates as cases or parallel evaluation windows finish. You can leave this page and return.'),
            ],
            if (_connected && _phase == 'idle' && !_submitting) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_busy ? 'Checking for saved results…' : 'No valid saved result for this dataset. Select Run Full Simulation to calculate.')),
            if (_phase == 'completed' && _result != null) ...[
              const SizedBox(height: 10),
              Text(_cacheHit ? 'Loaded from cache — no recalculation' : _cacheAvailable ? 'Evaluation complete — result saved for 24 hours' : 'Evaluation complete — result not cached',
                style: TextStyle(fontWeight: FontWeight.w600, color: _cacheAvailable ? Colors.green.shade800 : Colors.black87)),
              if (_cacheExpiresAt != null) Text('Cache expires: ${_cacheExpiresAt!.toLocal().toString().split('.').first} (local time)'),
              if (_cacheWarning != null) Text(_cacheWarning!, style: const TextStyle(color: Colors.orange)),
            ],
            if (_runError != null) Padding(padding: const EdgeInsets.only(top: 10), child: Text(_runError!, style: const TextStyle(color: Colors.red))),
            if (_logFile != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text('Run log: runs/$_logFile', style: Theme.of(context).textTheme.bodySmall)),
          ])),
          const SizedBox(height: 16),
          _panel(_result == null ? const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text('Simulation results', style: TextStyle(fontWeight: FontWeight.bold)), SizedBox(height: 12), Text('Results appear after actual evaluation completes.')]) : _results(_result!)),
          const SizedBox(height: 10), const Text('Local research evaluation only. No inventory or recommendation records are written. Experimental Fixed Blend is not approved for operational use.'),
        ]),
      )));
  }

  Widget _panel(Widget child) => Container(padding: const EdgeInsets.all(18), decoration: BoxDecoration(color: Colors.white, border: Border.all(color: const Color(0xFFE7E5E4)), borderRadius: BorderRadius.circular(12)), child: child);
  Widget _results(Map<String, dynamic> result) {
    final metrics = (result['metrics'] as List).cast<Map>();
    final example = result['example'] as Map;
    final dates = example['dates'] as List;
    final series = <List<double>>[(example['actual'] as List).map((v) => (v as num).toDouble()).toList()];
    final names = <String>['Actual'];
    for (final row in metrics) {
      names.add(row['label'] as String);
      series.add(((example['predictions'] as Map)[row['model']]['values'] as List).map((v) => (v as num).toDouble()).toList());
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('Simulation results — ${_datasets[result['dataset_key']]}', style: Theme.of(context).textTheme.titleMedium),
      Text('Run ID: $_runId'),
      if (_cacheAvailable) Text(_cacheHit ? 'Source: saved evaluation' : 'Source: new evaluation (saved)'),
      if (!_connected) const Text('Last received result (bridge currently disconnected).'),
      SingleChildScrollView(scrollDirection: Axis.horizontal, child: DataTable(columns: const [DataColumn(label: Text('Model / recipe')), DataColumn(label: Text('Daily WAPE')), DataColumn(label: Text('Weekly WAPE')), DataColumn(label: Text('28-day WAPE')), DataColumn(label: Text('Signed bias'))], rows: metrics.map((r) => DataRow(cells: [DataCell(Text('${r['label']}${(r['fallback_cases'] ?? 0) == 0 ? '' : ' (fallback cases: ${r['fallback_cases']})'}')), ...['daily','weekly','cumulative','bias'].map((key) => DataCell(Text(_percent(r[key]))))])).toList())),
      Text('${result['cases_per_model']} cases per model · ${result['forecast_points']} daily predictions · Target: ${result['target']}'),
      if (result['dataset_key'] == 'stage') const Text('Weekly WAPE is an additional reproduced metric, not an originally published manuscript figure.'),
      if (result['dataset_key'] == 'seasonal') ...[
        const SizedBox(height: 8),
        const Text('Historical reference only: Mean28, LightGBM and Seasonal Experimental. Calibrated Blend was not part of the original seasonal comparison.'),
        const Text('Synthetic demand; pooled mixed-unit WAPE is a diagnostic, not a physical-unit accuracy measure. The 18 forecast windows overlap; they are not independent observations.'),
        const Text('Computed using the original seasonal runner. The completed run is checked against the archived historical predictions before display.'),
        if (result['unit_metrics'] is List) ...[
          const SizedBox(height: 12),
          const Text('Unit-level accuracy (compatible units)', style: TextStyle(fontWeight: FontWeight.bold)),
          SingleChildScrollView(scrollDirection: Axis.horizontal, child: DataTable(
            columns: const [DataColumn(label: Text('Unit')), DataColumn(label: Text('Model')), DataColumn(label: Text('Daily WAPE')), DataColumn(label: Text('Weekly WAPE')), DataColumn(label: Text('28-day WAPE')), DataColumn(label: Text('Bias'))],
            rows: (result['unit_metrics'] as List).map((r) => DataRow(cells: [DataCell(Text('${r['unit']}')), DataCell(Text('${r['label']}')), ...['daily','weekly','cumulative','bias'].map((key) => DataCell(Text(r[key] is num ? _percent(r[key]) : 'N/A')))])).toList(),
          )),
        ],
      ],
      const SizedBox(height: 16), Text('Actual versus forecast — ${example['sku']}', style: const TextStyle(fontWeight: FontWeight.bold)),
      Text('${dates.first} to ${dates.last} · ${result['target']}'), const SizedBox(height: 12),
      SizedBox(height: 220, width: double.infinity, child: CustomPaint(painter: _SimulationChart(series))),
      Wrap(spacing: 14, runSpacing: 6, children: List.generate(names.length, (i) => Row(mainAxisSize: MainAxisSize.min, children: [Container(width: 12, height: 3, color: _SimulationChart.colors[i]), const SizedBox(width: 5), Text(names[i])]))),
    ]);
  }
}

class _SimulationChart extends CustomPainter {
  _SimulationChart(this.series);
  final List<List<double>> series;
  static const colors = [Color(0xFF1E293B), Color(0xFF64748B), Color(0xFF2563EB), Color(0xFFEA580C), Color(0xFF059669)];
  @override
  void paint(Canvas canvas, Size size) {
    if (size.width < 60 || size.height < 50) return;
    final maxValue = series.expand((v) => v).fold<double>(1, (a,b) => math.max(a,b));
    final plot = Rect.fromLTRB(36, 10, size.width-10, size.height-25);
    final grid = Paint()..color = const Color(0xFFE7E5E4)..strokeWidth = 1;
    for (var i=0; i<=4; i++) {
      final y=plot.bottom-plot.height*i/4;
      canvas.drawLine(Offset(plot.left,y),Offset(plot.right,y),grid);
      final label=TextPainter(text: TextSpan(text: (maxValue*i/4).toStringAsFixed(1), style: const TextStyle(fontSize: 10,color: Color(0xFF78716C))),textDirection:TextDirection.ltr)..layout(maxWidth:32);
      label.paint(canvas,Offset(0,y-6));
    }
    for (var s=0; s<series.length; s++) {
      final p=Path();
      for(var i=0;i<28;i++) {
        final x=plot.left+plot.width*i/27; final y=plot.bottom-plot.height*series[s][i]/maxValue;
        if(i==0) {p.moveTo(x,y);} else {p.lineTo(x,y);}
      }
      canvas.drawPath(p,Paint()..color=colors[s]..strokeWidth=(s==0?2.4:1.5)..style=PaintingStyle.stroke);
    }
    for(final i in [0,6,13,20,27]) {
      final label=TextPainter(text: TextSpan(text:'${i+1}',style:const TextStyle(fontSize:10,color:Color(0xFF78716C))),textDirection:TextDirection.ltr)..layout();
      label.paint(canvas,Offset(plot.left+plot.width*i/27-label.width/2,plot.bottom+6));
    }
  }
  @override
  bool shouldRepaint(covariant _SimulationChart oldDelegate) => oldDelegate.series != series;
}

/// Read-only research evidence. Imported from the completed sensitivity archive.
/// Does not dispatch any runs, change inputs, or write to inventory.
class _DatasetsEvidenceTab extends StatefulWidget {
  const _DatasetsEvidenceTab({required this.liveResult});
  final Map<String, dynamic>? liveResult;
  @override
  State<_DatasetsEvidenceTab> createState() => _DatasetsEvidenceTabState();
}

class _DatasetsEvidenceTabState extends State<_DatasetsEvidenceTab> with AutomaticKeepAliveClientMixin<_DatasetsEvidenceTab> {
  @override
  bool get wantKeepAlive => true;
  static final Map<String, dynamic> _evidence =
      jsonDecode(_datasetEvidenceJson) as Map<String, dynamic>;
  static const _models = {'mean28': 'Mean28', 'lightgbm': 'LightGBM', 'blend': 'Calibrated Blend'};
  static const _scenarios = {
    'baseline': 'Baseline (original)',
    'slow_base_higher': 'Higher slow-moving base demand',
    'slow_freq_05_25': 'Slow-moving frequency: 5–25%',
    'slow_freq_15_55': 'Slow-moving frequency: 15–55%',
    'variability_low': 'Lower variability',
    'variability_high': 'Higher variability',
    'weekly_phase_diverse': 'Diverse weekly phase',
    'annual_phase_diverse': 'Diverse annual phase',
    'spikes_none': 'No spikes',
    'spikes_high': 'Frequent spikes',
    'spike_multiplier_wider': 'Wider spike multiplier',
    'noise_floor_zero': 'Zero noise floor',
    'noise_laplace': 'Laplace noise',
  };
  // Scenario changes verified against the matching protocol.json.
  static const _scenarioPurpose = <String, String>{
    'baseline': 'Unchanged sensitivity protocol reference',
    'slow_base_higher': 'Higher demand for slow-moving items',
    'slow_freq_05_25': 'Less frequent slow-moving demand',
    'slow_freq_15_55': 'Lower minimum demand frequency',
    'variability_low': 'More stable day-to-day demand',
    'variability_high': 'More irregular day-to-day demand',
    'weekly_phase_diverse': 'Different peak days across products',
    'annual_phase_diverse': 'Different peak seasons across products',
    'spikes_none': 'Demand without sudden spikes',
    'spikes_high': 'More frequent sudden demand spikes',
    'spike_multiplier_wider': 'More varied sizes of demand spikes',
    'noise_floor_zero': 'Remove the minimum noise scale',
    'noise_laplace': 'Random noise with heavier tails',
  };
  static const _scenarioChanges = <String, String>{
    'baseline': 'All baseline settings unchanged.',
    'slow_base_higher': 'Slow base demand: 0.25–1.10 → 0.75–1.75 units.',
    'slow_freq_05_25': 'Slow demand-event probability: 25–55% → 5–25%.',
    'slow_freq_15_55': 'Slow demand-event probability: 25–55% → 15–55%. Only the lower bound decreases.',
    'variability_low': 'Noise variability coefficient: 15–55% → 15–35%.',
    'variability_high': 'Noise variability coefficient: 15–55% → 35–75%.',
    'weekly_phase_diverse': 'Weekly phase: fixed zero → per-series uniform phase from 0 to 2π.',
    'annual_phase_diverse': 'Annual phase: fixed zero → per-series uniform phase from 0 to 2π.',
    'spikes_none': 'Spike event probability: 1.5% → 0%.',
    'spikes_high': 'Spike event probability: 1.5% → 5%.',
    'spike_multiplier_wider': 'Spike multiplier: 2–4.5× → 2–6×.',
    'noise_floor_zero': 'Minimum noise scale: 0.25 → 0 units.',
    'noise_laplace': 'Standard normal → zero-centered, unit-variance Laplace innovations.',
  };
  static const _groups = {'all': 'All products', 'slow': 'Slow-moving', 'medium': 'Medium-moving', 'fast': 'Fast-moving'};
  static const _targets = {'observed': 'Observed sales', 'latent': 'Simulated underlying demand'};
  static const _metrics = {'daily': 'Daily WAPE', 'weekly': 'Weekly WAPE', '28d': '28-day WAPE', 'bias': 'Signed bias'};
  String _dataset = 'stage', _scenario = 'baseline', _group = 'all', _target = 'observed', _metric = '28d', _seed = 'all';
  static const _ink = Color(0xFF1F2937);
  static const _muted = Color(0xFF525B68);
  static const _line = Color(0xFFE2E5E9);
  static const _body = TextStyle(fontSize: 15, height: 1.45, color: _ink);
  static const _small = TextStyle(fontSize: 13, height: 1.45, color: _muted);
  static const _subhead = TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: _ink);

  // All top-level Datasets sections start collapsed. Evaluation is not affected.
  Widget _card(String heading, List<Widget> children, {String? subtitle, IconData? icon}) => Container(
    margin: const EdgeInsets.only(bottom: 12),
    decoration: BoxDecoration(color: Colors.white, border: Border.all(color: _line), borderRadius: BorderRadius.circular(14)),
    child: Theme(data: Theme.of(context).copyWith(dividerColor: Colors.transparent), child: ExpansionTile(
      key: ValueKey(heading), initiallyExpanded: false,
      tilePadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      childrenPadding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
      leading: icon == null ? null : Icon(icon, size: 24, color: _orange),
      title: Text(heading, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: _ink)),
      subtitle: subtitle == null ? null : Padding(padding: const EdgeInsets.only(top: 4), child: Text(subtitle, style: _small)),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch, children: children,
    )),
  );
  Widget _filter(String label, String value, Map<String, String> options, ValueChanged<String> change,
      {double? width, bool scenario = false}) => SizedBox(
    width: width, child: DropdownButtonFormField<String>(
      key: ValueKey('$label:$value'), value: value, isExpanded: true,
      style: _body, dropdownColor: Colors.white, menuMaxHeight: 440,
      itemHeight: scenario ? 70 : 52,
      decoration: InputDecoration(labelText: label, labelStyle: _small, filled: true, fillColor: Colors.white,
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: _line))),
      selectedItemBuilder: (_) => options.values.map((v) => Align(alignment: Alignment.centerLeft,
        child: Text(v, style: _body, maxLines: 1, overflow: TextOverflow.ellipsis))).toList(),
      items: options.entries.map((e) => DropdownMenuItem(value: e.key,
        child: scenario ? Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(e.value, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _ink), maxLines: 1, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 3), Text(_scenarioPurpose[e.key]!, style: _small, maxLines: 2, overflow: TextOverflow.ellipsis),
        ]) : Text(e.value, style: _body, overflow: TextOverflow.ellipsis))).toList(),
      onChanged: (v) { if (v != null) setState(() => change(v)); },
    ),
  );
  Widget _fact(String label, String value) => Padding(padding: const EdgeInsets.only(bottom: 13), child: Column(
    crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: _muted)),
      const SizedBox(height: 3), Text(value, style: _body),
    ],
  ));
  Widget _note(String value, {bool warning = false}) => Container(
    padding: const EdgeInsets.all(14), decoration: BoxDecoration(
      color: warning ? const Color(0xFFFFF7E8) : const Color(0xFFF1F5F9), borderRadius: BorderRadius.circular(9)),
    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Icon(warning ? Icons.info_outline : Icons.lightbulb_outline, size: 19, color: warning ? const Color(0xFF92400E) : _muted),
      const SizedBox(width: 9), Expanded(child: Text(value, style: _small)),
    ]),
  );
  Widget _stats(List<(String, String)> values) => LayoutBuilder(builder: (context, c) {
    final columns = c.maxWidth >= 640 ? 4 : 2;
    final width = (c.maxWidth - (columns - 1) * 10) / columns;
    return Wrap(spacing: 10, runSpacing: 10, children: [for (final v in values) SizedBox(width: width,
      child: Container(padding: const EdgeInsets.all(12), decoration: BoxDecoration(
        color: const Color(0xFFF7F8FA), border: Border.all(color: _line), borderRadius: BorderRadius.circular(9)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(v.$1, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: _ink)),
          const SizedBox(height: 4), Text(v.$2, style: _small),
        ]))) ]);
  });
  // Details are always visible once their top-level section is opened.
  Widget _detail(String title, String subtitle, List<Widget> children) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(border: Border.all(color: _line), borderRadius: BorderRadius.circular(9)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(title, style: _subhead),
      if (subtitle.isNotEmpty) ...[
        const SizedBox(height: 4), Text(subtitle, style: _small),
      ],
      const SizedBox(height: 12),
      ...children,
    ]),
  );
  Widget _table(List<String> headers, List<List<String>> rows, {bool scenarios = false}) => LayoutBuilder(builder: (context, c) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    child: ConstrainedBox(constraints: BoxConstraints(minWidth: c.maxWidth), child: DataTable(
      horizontalMargin: 14, columnSpacing: 24, headingRowHeight: 48, dataRowMinHeight: 49, dataRowMaxHeight: scenarios ? 80 : 62,
      headingRowColor: MaterialStateProperty.all(const Color(0xFFF1F5F9)),
      headingTextStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: _ink), dataTextStyle: _body,
      columns: [for (var i = 0; i < headers.length; i++) DataColumn(label: Text(headers[i]), numeric: i > 0)],
      rows: [for (var i = 0; i < rows.length; i++) DataRow(
        color: MaterialStateProperty.all(i.isEven ? Colors.white : const Color(0xFFF8FAFC)),
        cells: [for (var j = 0; j < rows[i].length; j++) DataCell(scenarios && j == 0 ? SizedBox(width: 220,
          child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(rows[i][j], style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _ink)),
            Text(_scenarioPurpose[_scenarios.keys.elementAt(i)]!, style: _small),
          ])) : Text(rows[i][j]))],
      )],
    )),
  ));
  String _pct(num n) => '${n.toStringAsFixed(3)}%';
  List<dynamic> _row(String scenario, String model) {
    final records = _evidence['records'] as Map<String, dynamic>;
    return records['$_seed/$scenario/$_group/$model'] as List<dynamic>;
  }
  num _value(String scenario, String model, String metric) {
    final index = (_target == 'observed' ? 0 : 4) + ['daily', 'weekly', '28d', 'bias'].indexOf(metric);
    return _row(scenario, model)[index] as num;
  }
  Widget _datasetDetails() {
    final source = switch (_dataset) {
      'stage' => ['Synthetic manuscript data', '100 products at each of two locations; 731 days.', 'Reproduction of historical manuscript conditions. The sensitivity archive below is a separate evaluation.', 'Not observed client sales. The manuscript reproduction evaluates simulated underlying net demand.'],
      'hybrid' => ['External opening inventory + synthetic sales', '100 store–SKU series; three seeds; nine evaluation windows.', 'Standard supplemental hardware simulation using pooled research models.', 'Opening inventory is not sales history. Generated sales must not be presented as real client transactions.'],
      'stress' => ['External opening inventory + synthetic sales', '100 store–SKU series; three seeds; 12 evaluation windows.', 'Challenging supplemental hardware simulation using pooled research models.', 'This is a stress scenario, not a measured distribution of client demand.'],
      'seasonal' => ['Synthetic dedicated seasonal fixture', '24 products; 1,461 days; eight products each in summer, rainy and neutral groups; 18 historical origins.', 'Reproduce the original three-model seasonal comparison using up to 1,095 days of historical data.', 'Hypothetical seasonal patterns, not measured client seasonality. Mixed-unit pooled WAPE is diagnostic; unit-level results are provided after a run.'],
      _ => ['Walmart M5 observed retail sales', 'Three independent 100-series samples; nine evaluation windows.', 'External benchmark using pooled research models.', 'Retail sales are not hardware-store demand or proof of client-specific accuracy.'],
    };
    final live = widget.liveResult;
    final matching = live != null && live['dataset_key'] == _dataset;
    return _card('Dataset sources', [
      _filter('Inspect dataset', _dataset, _datasets, (v) => _dataset = v), const SizedBox(height: 16),
      Text(_datasets[_dataset]!, style: _subhead), const SizedBox(height: 10),
      LayoutBuilder(builder: (context, c) {
        final wide = c.maxWidth >= 620;
        final w = wide ? (c.maxWidth - 20) / 2 : c.maxWidth;
        return Wrap(spacing: 20, children: [
          SizedBox(width: w, child: _fact('Source', source[0])),
          SizedBox(width: w, child: _fact('Coverage', source[1])),
          SizedBox(width: w, child: _fact('Purpose', source[2])),
          SizedBox(width: w, child: _fact('Forecast horizon', '28 days')),
        ]);
      }),
      _note(source[3], warning: true), const SizedBox(height: 16),
      _detail('Actual target example', matching ? 'View the loaded 28-day target series' : 'Requires a matching evaluation result', [
        if (matching) ..._actualExample(live!) else const Text('Open Evaluation, load or complete this dataset, then return here to view its actual evaluation target. This tab does not generate an example.'),
      ]),
    ], subtitle: 'Where each dataset comes from and what it is used to evaluate.', icon: Icons.storage_outlined);
  }
  List<Widget> _actualExample(Map<String, dynamic> result) {
    final example = result['example'] as Map;
    final dates = example['dates'] as List;
    final series = (example['actual'] as List).map((v) => (v as num).toDouble()).toList();
    return [Text('${example['sku']} · ${result['target']}'), Text('${dates.first} to ${dates.last}'), const SizedBox(height: 8),
      SizedBox(height: 190, child: CustomPaint(painter: _SimulationChart([series]))),
      const Text('One example from the currently loaded evaluation; not a representative sample of every product.')];
  }
  Widget _chart() {
    final models = _models.keys.toList();
    final vals = models.map((m) => _value(_scenario, m, _metric)).toList();
    final maxAbs = vals.fold<double>(1, (a, b) => math.max(a, b.abs().toDouble()));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text('${_metrics[_metric]} — ${_scenarios[_scenario]}', style: _subhead),
      const SizedBox(height: 8),
      for (var i = 0; i < models.length; i++) Padding(padding: const EdgeInsets.only(bottom: 12), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [Expanded(child: Text(_models[models[i]]!, style: _body)), Text(_pct(vals[i]), style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: _ink))]), const SizedBox(height: 7),
        LayoutBuilder(builder: (context, constraints) => _metric == 'bias'
          ? SizedBox(height: 11, child: Stack(children: [
              Container(color: const Color(0xFFF0F0F0)),
              Positioned(left: constraints.maxWidth / 2, top: 0, bottom: 0, child: Container(width: 1, color: Colors.black54)),
              Positioned(left: vals[i] < 0 ? constraints.maxWidth / 2 * (1 - vals[i].abs() / maxAbs) : constraints.maxWidth / 2,
                width: constraints.maxWidth / 2 * vals[i].abs() / maxAbs, top: 0, bottom: 0,
                child: Container(color: _SimulationChart.colors[i+1])),
            ]))
          : LinearProgressIndicator(value: (vals[i] / maxAbs).clamp(0.0, 1.0).toDouble(), minHeight: 13, color: _SimulationChart.colors[i+1], backgroundColor: const Color(0xFFF0F0F0))),
      ])),
      Text(_metric == 'bias' ? 'Zero is the center; signed bias must be interpreted with WAPE.' : 'Lower WAPE is better. Bars are scaled to the largest displayed value.', style: _small),
    ]);
  }
  String _pp(num n) => '${n > 0 ? '+' : ''}${n.toStringAsFixed(3)} pp';

  Widget _baselineComparison() {
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const Text('Change compared with baseline', style: _subhead),
      const SizedBox(height: 6),
      Text('${_metrics[_metric]} · ${_scenarios[_scenario]} · Same seed, product group and evaluation target', style: _small),
      const SizedBox(height: 10),
      _table(['Model', 'Baseline', 'Selected', 'Change (pp)'], [
        for (final m in _models.keys) [
          _models[m]!, _pct(_value('baseline', m, _metric)),
          _pct(_value(_scenario, m, _metric)),
          _pp(_value(_scenario, m, _metric) - _value('baseline', m, _metric)),
        ],
      ]),
      const SizedBox(height: 10),
      _note(_metric == 'bias'
        ? 'Signed bias: a shift toward zero can reduce systematic error. A negative change is not automatically better. Read bias together with WAPE.'
        : 'Negative change means lower WAPE; positive change means higher WAPE. Changes are in percentage points, not relative percentages. The baseline is a reference, not a target to optimize.'),
    ]);
  }

  Widget _seedStep(String number, String title, List<Widget> children) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: _detail('Step $number — $title', '', children),
  );

  Widget _seedFormula(String value) => Container(
    margin: const EdgeInsets.symmetric(vertical: 7), padding: const EdgeInsets.all(11),
    decoration: BoxDecoration(color: const Color(0xFFF1F5F9), borderRadius: BorderRadius.circular(8)),
    child: Text(value, style: const TextStyle(fontSize: 14, height: 1.5, fontWeight: FontWeight.w600, color: _ink)),
  );

  Widget _seedComparisonChart() {
    const first = [0, 5, 5, 0, 3, 0, 3];
    const second = [4, 6, 4, 0, 5, 0, 6];
    const blue = Color(0xFF2563EB);
    Widget bar(int n, Color color) => Row(children: [
      Expanded(child: FractionallySizedBox(alignment: Alignment.centerLeft, widthFactor: n / 6,
        child: Container(height: 12, decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(3))))),
      const SizedBox(width: 8), SizedBox(width: 18, child: Text('$n', style: _small, textAlign: TextAlign.right)),
    ]);
    Widget legend(Color color, String label) => Row(mainAxisSize: MainAxisSize.min, children: [
      Container(width: 12, height: 12, decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(3))),
      const SizedBox(width: 6), Text(label, style: _small),
    ]);
    return Container(padding: const EdgeInsets.all(14), decoration: BoxDecoration(border: Border.all(color: _line), borderRadius: BorderRadius.circular(9)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Text('Generated demand · Jan 1–7, 2024', style: _subhead), const SizedBox(height: 10),
        Wrap(spacing: 18, runSpacing: 6, children: [legend(_orange, 'Seed 2606'), legend(blue, 'Seed 2026123101')]),
        const SizedBox(height: 12),
        for (var i = 0; i < 7; i++) Padding(padding: const EdgeInsets.only(bottom: 7), child: Row(children: [
          SizedBox(width: 45, child: Text('Jan ${i + 1}', style: _small)),
          Expanded(child: Column(children: [bar(first[i], _orange), const SizedBox(height: 3), bar(second[i], blue)])),
        ])),
      ]));
  }

  Widget _lessonText(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 12), child: Text(text, style: _body),
  );
  Widget _lessonHeading(String text) => Padding(
    padding: const EdgeInsets.only(top: 12, bottom: 8), child: Text(text, style: _subhead),
  );
  Widget _lesson(String title, String subtitle, List<Widget> children) => Padding(
    padding: const EdgeInsets.only(bottom: 10), child: _detail(title, subtitle, children),
  );

  Widget _seedWalkthrough() => _card('Seeding & data generation', [
    _note('Source: Forecasting Study Guide — 08 SEEDING. The original Stage 6A examples are source-based replays or isolated teaching examples from the guide, not live-generated records or the separate NumPy sensitivity generator. All lessons and calculation steps are shown below.'),
    const SizedBox(height: 14),
    _lesson('1. What is a random number generator?', 'Start with the idea of random draws', [
      _lessonText('Forget the forecasting models for a moment. Imagine rolling a dice seven times. Each attempt can produce different numbers. A computer’s pseudorandom number generator does something similar, except it uses a mathematical algorithm to produce numbers that behave like random numbers.'),
      _lessonText('What if we want to repeat the exact same sequence tomorrow? That is where a seed comes in.'),
    ]),
    _lesson('2. What exactly is a seed?', 'Same seed, same sequence', [
      _lessonText('A seed is a number used to initialize the random number generator. In Python, random.Random(2606) creates a generator starting from seed 2606. Calling rng.random() returns a number from zero up to, but not including, one.'),
      _seedFormula('import random\nrng = random.Random(2606)\nprint(rng.random())'),
      _lessonText('A sequence is an ordered list of draws. Calling rng.random() again advances to the next number. Creating a new generator with the same seed restarts at the beginning.'),
      _table(['Seed', 'Draw 1', 'Draw 2', 'Draw 3', 'Draw 4', 'Draw 5'], [
        ['2606', '0.896795', '0.418542', '0.030824', '0.371975', '0.881257'],
        ['2026123101', '0.286433', '0.306906', '0.651130', '0.307911', '0.381796'],
        ['2026123102', '0.583494', '0.608689', '0.514634', '0.297055', '0.941146'],
      ]),
      _seedFormula('Same seed + same generator + same draw order = same sequence'),
      _lessonText('These are the first five Python draws verified in the study guide. Even a seed differing by one digit can produce a different sequence. These numbers are not sales quantities; the generation rules decide how to use them.'),
    ]),
    _lesson('3. What do our seed numbers mean?', 'Data seeds and model-training seeds', [
      _table(['Seed', 'Purpose in our project'], [
        ['2606', 'Original manuscript synthetic dataset'], ['2505', 'Operational LightGBM training'], ['26061110', 'Seasonal Experimental training'],
        ['2026123101', 'Hybrid standard scenario 1'], ['2026123102', 'Hybrid standard scenario 2'], ['2026123103', 'Hybrid standard scenario 3'],
        ['2026123201', 'Hybrid challenging scenario 1'], ['2026123202', 'Hybrid challenging scenario 2'], ['2026123203', 'Hybrid challenging scenario 3'],
      ]),
      _lessonText('These are integer identifiers used to initialize different random sequences. The 2026 portion does not tell Python to generate sales for 2026. Python does not interpret these numbers as dates. We could use seed 1, 123 or 9999. There is no documented special mathematical meaning behind the original choice of 2606. A bigger seed does not produce better forecasts or more accurate data.'),
      _note('The separate sensitivity experiment records model seed 2606. Do not confuse that archived recipe with the operational training seeds above.'),
    ]),
    _lesson('3A. Actual seeded assignment', 'Follow slow, medium and fast products through the original generator', [
      _lessonText('Before the one-product teaching example, follow the first three product-location policies in the original Stage 6A generator. The study guide reproduces the numbers using Python random.Random(2606), following the source draw order and formulas. This is a source-based replay, not a newly certified archive digest. All three products use the same original random stream; the generator does not restart for each product.'),
      _seedStep('01', 'Who decides the characteristics?', [
        _lessonText('Researchers define the ranges and assumptions in SimulationConfig. The program cycles through categories by product index: slow, medium, fast, then repeat. The seed determines the sequence of draws; the algorithm maps the draws into the allowed ranges. Each product-location gets its own fixed profile.'),
        _stats([('1', 'Slow-moving'), ('2', 'Medium-moving'), ('3', 'Fast-moving')]),
        _lessonText('These are hypothetical categories, not classifications measured from client sales. The source documents the ranges but not an empirical justification for each exact boundary.'),
      ]),
      _seedStep('02', 'Assign base demand', [
        _lessonText('Base demand is the quantity scale on a demand day, not the average of all calendar days. A random draw is mapped to the allowed interval using the same rule for each category.'),
        _seedFormula('Assigned value = minimum + random draw × (maximum − minimum)'),
        _table(['Category', 'Range', 'Draw', 'Calculation', 'Assigned base'], [
          ['Slow','0.25–1.10','0.896795','0.25 + 0.896795 × 0.85','1.012276'],
          ['Medium','1.80–4.20','0.879468','1.80 + 0.879468 × 2.40','3.910724'],
          ['Fast','5–10','0.007759','5 + 0.007759 × 5','5.038796'],
        ]),
        _lessonText('The calculations use full precision before six-decimal rounding. A fast product can have a smaller draw than a slow one but still have a larger assigned base because its allowed range is higher.'),
      ]),
      _seedStep('03', 'Assign demand frequency', [
        _lessonText('Frequency is the chance of a demand event. The generator assigns it once per product, then uses a separate daily draw to decide whether demand occurs.'),
        _table(['Category','Range','Calculation','Frequency'], [
          ['Slow','25–55%','0.25 + 0.418542 × 0.30','37.56%'],
          ['Medium','65–90%','0.65 + 0.570327 × 0.25','79.26%'],
          ['Fast','88–100%','0.88 + 0.138021 × 0.12','89.66%'],
        ]),
        _lessonText('For example, a daily draw of 0.70 would mean no demand for the slow product, but a demand event for medium and fast. Actual daily draws differ across products.'),
      ]),
      _seedStep('04', 'Assign launch and supplier assumptions', [
        _lessonText('The generator next draws whether launch is delayed (10% probability); if so, it selects an offset of 28–180 days. Then it draws lead time from 2–12 days and chooses a pack size from 1, 2, 4, 6 or 12.'),
        _fact('Launch offset','When the product becomes available, allowing simulation of new products and cold-start forecasting.'),
        _fact('Lead time','How many days simulated replenishment takes to arrive.'),
        _fact('Pack size','Quantity multiple used for replenishment. A pack of two means restocking in multiples of two.'),
        _table(['Setting','Slow','Medium','Fast'], [
          ['Launch offset','123 days','0 days','84 days'],['Launch (2024)','May 3','Jan 1','Mar 25'],['Lead time','11 days','8 days','8 days'],['Pack size','2','2','1'],
        ]),
        _lessonText('For example, the slow product becomes available May 3, takes 11 days to replenish and receives stock in multiples of two. These settings simulate limited sales history, shortages and replenishment. Pre-launch demand and sales are zero by design. They are synthetic supplier conditions, not procurement features of Inventory Plus.'),
      ]),
      _seedStep('05', 'Calculate opening inventory', [
        _lessonText('Use the assigned base demand and lead time to calculate three quantities. No additional random draw is needed.'),
        _table(['Input','Slow','Medium','Fast'], [['Base demand','1.012276','3.910724','5.038796'],['Lead time','11 days','8 days','8 days']]),
        _lessonHeading('1. Safety stock'),
        _lessonText('Safety stock provides extra inventory for unexpected demand.'),
        _seedFormula('Safety = ceil(Base × max(2, floor(Lead / 2)))'),
        _table(['Product','Calculation','Safety stock'], [['Slow','1.012276 × 5','6'],['Medium','3.910724 × 4','16'],['Fast','5.038796 × 4','21']]),
        _lessonHeading('2. Storage capacity'),
        _seedFormula('Capacity = ceil(Base × 70 + Safety)'),
        _table(['Product','Calculation','Capacity'], [['Slow','70 × 1.012276 + 6','77'],['Medium','70 × 3.910724 + 16','290'],['Fast','70 × 5.038796 + 21','374']]),
        _lessonHeading('3. Opening stock'),
        _seedFormula('Opening = min(Capacity, ceil(Base × max(12, Lead) + Safety))'),
        _table(['Product','Before capacity check','Opening stock'], [['Slow','1.012276 × 12 + 6','19'],['Medium','3.910724 × 12 + 16','63'],['Fast','5.038796 × 12 + 21','82']]),
        _lessonHeading('What do 2, 70 and 12 mean?'),
        _table(['Constant','Purpose'], [['2','Minimum safety-stock coverage days'],['70','Capacity coverage days'],['12','Minimum opening-stock coverage days']]),
        _lessonText('These constants are researcher-defined simulation assumptions, not randomly generated values. ceil rounds upward, floor rounds downward, max selects the larger value, and min selects the smaller value. The seed indirectly influences inventory through base demand and lead time.'),
      ]),
      _seedStep('06', 'Assign variability and seasonality', [
        _lessonHeading('1. Variability'),
        _lessonText('Variability determines how much random fluctuation is added to expected demand. Minimum 15%, maximum 55%, range 0.40.'),
        _table(['Product','Draw','Calculation','Assigned variability'], [['Slow','0.231219','0.15 + 0.231219 × 0.40','24.2488%'],['Medium','0.289947','0.15 + 0.289947 × 0.40','26.5979%'],['Fast','0.753121','0.15 + 0.753121 × 0.40','45.1248%']]),
        _lessonHeading('2. Weekly seasonality'),
        _lessonText('Weekly seasonality determines the strength of recurring demand patterns within a week. Minimum 5%, maximum 30%, range 0.25.'),
        _table(['Product','Draw','Calculation','Weekly amplitude'], [['Slow','0.188966','0.05 + 0.188966 × 0.25','9.7241%'],['Medium','0.864816','0.05 + 0.864816 × 0.25','26.6204%'],['Fast','0.059077','0.05 + 0.059077 × 0.25','6.4769%']]),
        _lessonHeading('3. Annual seasonality'),
        _lessonText('Annual seasonality determines the strength of recurring demand patterns throughout a year. Minimum 5%, maximum 25%, range 0.20.'),
        _table(['Product','Draw','Calculation','Annual amplitude'], [['Slow','0.735000','0.05 + 0.735000 × 0.20','19.7000%'],['Medium','0.482726','0.05 + 0.482726 × 0.20','14.6545%'],['Fast','0.413078','0.05 + 0.413078 × 0.20','13.2616%']]),
        _lessonHeading('Final assigned characteristics'),
        _table(['Parameter','Slow','Medium','Fast'], [['Variability','24.25%','26.60%','45.12%'],['Weekly','9.72%','26.62%','6.48%'],['Annual','19.70%','14.65%','13.26%']]),
        _lessonText('Minor rounding differences arise because the generator uses full precision. The fast-moving product does not necessarily have the strongest seasonality. All three draw from the same variability and seasonality ranges. We are not generating daily sales yet; these are fixed characteristics that later influence daily demand.'),
      ]),
      _seedStep('07', 'Complete the fixed product policy', [
        _lessonHeading('1. Minimum order quantity (MOQ)'),
        _lessonText('MOQ determines the minimum quantity allowed in simulated replenishment. The generator randomly chooses a multiplier from 1, 2 or 3.'),
        _table(['Product','Pack size','Multiplier','MOQ'], [['Slow','2','1','2'],['Medium','2','2','4'],['Fast','1','2','2']]),
        _lessonHeading('2. Manual daily estimate'),
        _lessonText('This simulates an owner’s estimated daily demand when sufficient history is unavailable, particularly cold-start scenarios. The generator randomly selects a multiplier between 0.80 and 1.20.'),
        _table(['Product','Base','Multiplier (approx.)','Manual estimate'], [['Slow','1.012276','1.0380','1.050769'],['Medium','3.910724','1.1189','4.375729'],['Fast','5.038796','1.1297','5.692577']]),
        _lessonText('The slow product receives an estimate approximately 3.8% higher than its base demand. This allows an owner’s estimate to be slightly higher or lower than the underlying demand scale.'),
        _lessonHeading('3. Demand spike probability'),
        _lessonText('All products have a fixed 1.5% probability of an unusual demand increase on a demand-occurrence day. If it occurs, multiply the calculated noisy demand by a randomly selected factor between 2 and 4.5.'),
        _note('MOQ multiplier 1–3, manual estimate 80–120%, spike probability 1.5% and spike multiplier 2–4.5 are researcher-defined assumptions. Their exact numerical boundaries still lack documented empirical justification. All product characteristics are now complete.'),
      ]),
      _seedStep('08', 'Decide whether demand occurs each active day', [
        _lessonText('Now replay the daily event order with the original seed after all 200 policies are assigned. Each day also consumes delivery-delay, return and cancellation draws where applicable.'),
        _seedFormula('Draw ≤ frequency → calculate quantity\nDraw > frequency → zero demand'),
        _table(['First active day','Draw','Frequency','Decision'], [['Slow · May 3','0.476987','0.375563','No demand'],['Medium · Jan 1','0.695204','0.792582','Demand'],['Fast · Mar 25','0.438596','0.896563','Demand']]),
        _lessonText('The slow product’s next day, May 4, has draw 0.046262 ≤ 0.375563. We use that day for a positive-demand calculation. A random draw decides whether demand occurs, not how many units.'),
      ]),
      _seedStep('09', 'Calculate expected quantity and add noise', [
        _lessonText('There are two different processes: seasonal factors, expected demand and noise SD are calculated from formulas; Gaussian noise is randomly generated from the seeded generator. Weekly and annual factors come from existing assigned characteristics and the date, not new random draws.'),
        _lessonHeading('1. Recall the assigned characteristics'),
        _table(['Parameter','Slow','Medium','Fast'], [['Base demand','1.012276','3.910724','5.038796'],['Variability','0.242488','0.265979','0.451248'],['Weekly amplitude','0.097241','0.266204','0.064769'],['Annual amplitude','0.197000','0.146545','0.132616'],['Date (2024)','May 4','Jan 1','Mar 25']]),
        _lessonHeading('2. Weekly factor'),
        _seedFormula('Weekly = 1 + a × sin(2π × weekday / 7)'),
        _lessonText('a is the assigned weekly amplitude. Weekday is Monday (0) through Sunday (6). Sine creates a seven-day pattern. May 4 is Saturday (5), while Jan 1 and Mar 25 are Mondays (0).'),
        _table(['Product','Calculation','Weekly factor'], [['Slow','1 + 0.097241 × sin(2π × 5 / 7)','0.905197'],['Medium','1 + 0.266204 × sin(0)','1.000000'],['Fast','1 + 0.064769 × sin(0)','1.000000']]),
        _lessonText('Since sin(0) = 0, both Monday factors equal 1.'),
        _lessonHeading('3. Annual factor'),
        _seedFormula('Annual = 1 + b × sin(2π × day of year / 365.25)'),
        _lessonText('b is the assigned annual amplitude. 365.25 approximates the length of a year, accounting for leap years. The date decides where we are in the annual cycle.'),
        _table(['Product','Day of year','Calculation','Annual factor'], [['Slow','125','1 + 0.197000 × 0.836733','1.164836'],['Medium','1','1 + 0.146545 × 0.017202','1.002521'],['Fast','85','1 + 0.132616 × 0.994110','1.131835']]),
        _lessonHeading('4. Expected demand'),
        _seedFormula('Expected = Base × Weekly factor × Annual factor'),
        _table(['Product','Calculation','Expected demand'], [['Slow','1.012276 × 0.905197 × 1.164836','1.067350'],['Medium','3.910724 × 1 × 1.002521','3.920582'],['Fast','5.038796 × 1 × 1.131835','5.703085']]),
        _lessonText('We have combined the quantity scale with recurring calendar patterns but have not yet introduced unpredictable fluctuations.'),
        _lessonHeading('5. Noise SD'),
        _lessonText('SD means standard deviation. It controls the strength of random fluctuations.'),
        _seedFormula('Noise SD = max(0.25, Expected × Variability)'),
        _table(['Product','Expected × variability','Noise SD'], [['Slow','1.067350 × 0.242488','0.258820'],['Medium','3.920582 × 0.265979','1.042793'],['Fast','5.703085 × 0.451248','2.573506']]),
        _lessonText('The minimum of 0.25 prevents the noise scale becoming extremely small. It is another researcher-defined assumption.'),
        _lessonHeading('6. Gaussian noise'),
        _seedFormula('noise = rng.gauss(0, noise_sd)\nConceptually: Noise = SD × Z'),
        _lessonText('The first argument, zero, means variation is centered around zero. SD controls how widely the values fluctuate. Unlike uniform draws between zero and one, Gaussian draws can be positive or negative. Z is a standard normal random value.'),
        _table(['Product','Noise SD','Implied Z (approx.)','Gaussian noise'], [['Slow','0.258820','−0.26242','−0.067920'],['Medium','1.042793','−0.24118','−0.251504'],['Fast','2.573506','+0.74370','+1.913932']]),
        _lessonText('These Z values are reconstructed from the earlier trace, rather than newly extracted internal random draws.'),
        _lessonHeading('7. Final noisy quantity'),
        _seedFormula('Noisy quantity = Expected demand + Gaussian noise'),
        _table(['Product','Expected','Noise','Noisy quantity'], [['Slow','1.067350','−0.067920','0.999430'],['Medium','3.920582','−0.251504','3.669078'],['Fast','5.703085','+1.913932','7.617017']]),
        _lessonText('These values are passed to Step 10 for spike checking and rounding.'),
        _seedFormula('Existing characteristics → calculated seasonal factors → expected demand → noise SD → seeded Gaussian noise → calculated noisy quantity'),
      ]),
      _seedStep('10', 'Check for spikes and round', [
        _lessonText('Compare the random spike draw with 0.015. If the draw is below that threshold, make another draw for a multiplier between 2 and 4.5. Otherwise use multiplier 1.'),
        _seedFormula('Gross demand = max(0, round(Noisy quantity × Spike multiplier))'),
        _table(['Product','Spike draw','Noisy quantity','Gross demand'], [['Slow','0.453683','0.999430','1'],['Medium','0.405657','3.669078','4'],['Fast','0.520518','7.617017','8']]),
        _lessonText('All three examples have no spike. Final quantities cannot be negative. A draw is a decision input, never itself the number of units sold.'),
      ]),
      _seedStep('11', 'Convert demand into sales and update stock', [
        _lessonText('In these three replayed examples there were no cancellations and enough stock. Net demand is gross demand less cancellations. Available stock limits fulfilled sales.'),
        _seedFormula('Net = Gross − Cancellations\nSales = min(Net, Available stock)\nUnmet = Net − Sales\nClosing = Available stock − Sales'),
        _table(['Parameter','Slow','Medium','Fast'], [['Available','19','63','82'],['Demand','1','4','8'],['Sales','1','4','8'],['Closing','18','59','74'],['Unmet','0','0','0']]),
        _lessonText('For comparison, if only three units were available for the fast product’s eight-unit demand, sales would be 3 and unmet demand 5. That is an illustrative stockout, not the replayed event.'),
      ]),
      _seedStep('12', 'First five active days and full dataset', [
        _table(['Product','First date (2024)','1','2','3','4','5','Total'], [['Slow','May 3','0','1','0','1','0','2'],['Medium','Jan 1','4','6','3','0','5','18'],['Fast','Mar 25','8','6','3','0','10','27']]),
        _lessonText('These are gross demand values on each product’s own first five active days, not the same calendar dates. Differences reflect both assigned profiles and daily random draws. Five days do not establish a long-run mean. The full generator continues the inventory ledger and seven-day replenishment review for 731 days per series.'),
        _lessonText('The hybrid keeps external product identities and opening stock. Standard hybrid assigns profiles with the same ranges but derives independent policy, demand and operations random streams from the scenario seed, product identity and purpose. The Stage 6A draw sequence is not the hybrid draw sequence. Challenging hybrid uses its frozen stress-demand procedure. Neither source stock nor the seed establishes actual customer demand.'),
        _note('Guide source: original forecasting_backend/app/simulation/generator.py and models.py. This is the documented replay; the separate sensitivity generator uses NumPy instead.'),
      ]),
    ]),
    _lesson('4. Generate synthetic data for one product', 'White Paint · detailed fixed-profile example', [
      _lessonText('Use one hypothetical medium-moving product, White Paint, from January 1–7, 2024, with seed 2606. The study guide uses the original Stage 6A demand formula but isolates demand generation so it is easier to understand. It fixes the profile and restarts the seed; this is not an exact row from the full dataset.'),
      _seedStep('01','Define product characteristics', [
        _table(['Parameter','Value','Meaning'], [['Base demand','4','Quantity scale on selling days'],['Demand frequency','65%','Chance of a demand event'],['Variability','20%','Strength of random variation'],['Weekly seasonality','10%','Strength of weekly pattern'],['Annual seasonality','10%','Strength of yearly pattern'],['Spike probability','1.5%','Chance of an unusual increase']]),
        _lessonText('These teaching values fall within the original medium-demand ranges. The full simulation assigns profiles using random draws; here we fix the values to isolate the seed.'),
      ]),
      _seedStep('02','Initialize the seed', [_seedFormula('rng = random.Random(2606)'),_lessonText('The generator is ready. The next call produces the first draw in its sequence.')]),
      _seedStep('03','Determine whether demand occurs today', [
        _lessonText('Imagine 100 tickets: tickets 1–65 mean demand occurs, and 66–100 mean no demand. A uniform decimal draw uses the same idea. The draw is not the quantity. Smaller does not mean more units; it is only a probability test. An occurrence can still round to zero.'),
        _seedFormula('0 to 0.65 → demand region (65%)\nAbove 0.65 to 1 → no demand (35%)'),
        LayoutBuilder(builder: (context, c) => Row(children: [Expanded(flex: 65, child: Container(height: 18, color: const Color(0xFF15803D))), Expanded(flex: 35, child: Container(height: 18, color: const Color(0xFFCBD5E1)))])),
        _seedFormula('Jan 1: 0.896795 > 0.65 → 0 cans'),
        _lessonText('The seed produced a random number. Our demand-frequency rule interpreted it. The seed did not directly generate zero cans.'),
      ]),
      _seedStep('04','Move to January 2', [_seedFormula('Jan 2: 0.418542 ≤ 0.65 → demand occurs'),_lessonText('Now the generator must decide how many cans customers demand.')]),
      _seedStep('05','Calculate expected quantity', [
        _table(['Component','Value'], [['Base','4'],['Weekly factor','1.078183'],['Annual factor','1.003440']]),
        _seedFormula('4 × 1.078183 × 1.003440 ≈ 4.327568 cans'),
        _lessonText('The seasonal factors come from the calendar and the defined seasonality formulas, not fresh random draws.'),
      ]),
      _seedStep('06','Add random variation', [_lessonText('Customers do not buy exactly the expected quantity every time. The generator adds Gaussian noise centered around zero.'),_seedFormula('4.327568 + 0.819220 = 5.146788 cans'),_lessonText('The seed controls random noise as well as the occurrence decision.')]),
      _seedStep('07','Check for a spike', [_seedFormula('0.881257 > 0.015 → no demand spike'),_lessonText('If the draw had been below 0.015, the noisy quantity would be multiplied by another random factor between 2 and 4.5.')]),
      _seedStep('08','Round the demand quantity', [_seedFormula('max(0, round(5.146788)) = 5 cans'),_lessonText('We have generated one day’s demand using mathematical rules and a seeded random generator.')]),
    ]),
    _lesson('5. Simulate seven days of demand', 'Compare two seeds under identical rules', [
      _lessonText('The study guide retains this completed seven-day fixed-profile comparison. The product, formulas and parameters are the same; only the seed changes. The values are the guide’s teaching example, not live generated records.'),
      _table(['Day','Seed 2606','Seed 2026123101'], [['Jan 1','0','4'],['Jan 2','5','6'],['Jan 3','5','4'],['Jan 4','0','0'],['Jan 5','3','5'],['Jan 6','0','0'],['Jan 7','3','6'],['Total','16','25']]),
      const SizedBox(height: 12), _seedComparisonChart(), const SizedBox(height: 12),
      _lessonText('Both datasets were generated using identical assumptions. The random sequences differ, so the resulting sales histories and forecasting performance can differ too.'),
    ]),
    _lesson('6. Turn generated demand into sales', 'Inventory ledger and stockout example', [
      _lessonText('Generating demand is only one part of the simulation. Suppose White Paint initially has 12 cans. Use the seed 2606 demand sequence and assume no cancellations, returns or deliveries in this simplified example.'),
      _table(['Day','Opening stock','Demand','Fulfilled sales','Unmet','Closing'], [['Jan 1','12','0','0','0','12'],['Jan 2','12','5','5','0','7'],['Jan 3','7','5','5','0','2'],['Jan 4','2','0','0','0','2'],['Jan 5','2','3','2','1','0'],['Jan 6','0','0','0','0','0'],['Jan 7','0','3','0','3','0'],['Total','','16','12','4','']]),
      const SizedBox(height: 12), _stats([('16','Demand'),('12','Fulfilled sales'),('4','Unmet demand')]),
      _lessonText('On January 7, three cans were demanded but sales were zero because the store had no stock. The full generator also simulates deliveries, cancellations, returns and inventory replenishment. This is why demand and recorded sales are not necessarily the same.'),
    ]),
    _lesson('7. Understanding the hybrid approach', 'Original synthetic, external inventory and M5', [
      _lessonText('The hybrid combines real external inventory data with synthetic transactions. Compare the two approaches using a hypothetical product and the same five-day demand sequence.'),
      _seedStep('01','Original synthetic dataset', [
        _lessonText('Synthetic Product A: base 4, frequency 65%, calculated opening stock 12 units. The seeded algorithm generates daily demand, sales and replenishment.'),
        _table(['Day','Demand','Sales','Closing stock'], [['1','0','0','12'],['2','5','5','7'],['3','5','5','2'],['4','0','0','2'],['5','3','2','0']]),
        _lessonText('Everything is simulated, including opening stock.'),
      ]),
      _seedStep('02','Hybrid dataset', [
        _lessonText('Instead of calculating opening stock, obtain it from an external inventory dataset. The guide illustrates a Home Depot drywall record with opening stock 35. This quantity is illustrative, not a verified external row. The hypothetical profile has base 4 and frequency 65%.'),
        _table(['Day','Demand','Sales','Closing stock'], [['1','0','0','35'],['2','5','5','30'],['3','5','5','25'],['4','0','0','25'],['5','3','3','22']]),
        _lessonText('The starting inventory is external in the hybrid method, but subsequent demand and transactions are simulated. Both examples assume no deliveries, cancellations or returns, isolating the difference in opening stock.'),
      ]),
      _seedStep('03','What changes in the generation algorithm?', [
        _seedFormula('Original: Opening = min(Capacity, ceil(Base × max(12, Lead) + Safety))\nHybrid: retain recorded external opening stock'),
        _table(['Generation step','Original synthetic','Standard hybrid'], [['Product identity','Artificial','External source'],['Demand category','Assigned','Assigned'],['Base demand','Seeded','Seeded'],['Demand frequency','Seeded','Seeded'],['Variability','Seeded','Seeded'],['Seasonality','Seeded','Seeded'],['Opening stock','Calculated','External recorded stock'],['Capacity','Calculated','Calculated with opening-stock floor'],['Daily demand','Seeded','Seeded'],['Subsequent sales','Simulated','Simulated'],['Restocks','Simulated','Simulated']]),
        _lessonText('The hybrid also uses separate random streams per product and generation purpose rather than one shared stream.'),
      ]),
      _seedStep('04','What is seeded selection?', [
        _seedFormula('1,429 external inventory candidates → fixed seeded selection → 100 selected store-product records (50 Home Depot and 50 Lowe’s)'),
        _lessonText('The seed determines which records are selected. It does not modify their recorded stock quantities. The guide describes a fixed hash-ordering and sampling rule, not selection based on forecasting performance.'),
      ]),
      _seedStep('05','Why use the hybrid approach?', [
        _lessonText('It reduces reliance on entirely artificial inventory assumptions by introducing external inventory observations. However, it does not solve the concern about the empirical basis of demand frequency, variability and seasonality. Those values remain simulated assumptions.'),
        _table(['Dataset','Opening inventory','Historical demand'], [['Original synthetic','Artificial','Artificial'],['Hybrid','Real recorded data','Artificial'],['M5','No inventory ledger provided','Real observed sales']]),
        _seedFormula('Original synthetic = generated inventory + generated demand\nHybrid = external opening inventory + generated demand'),
      ]),
    ]),
    _lesson('8. Why use multiple seeds?', 'Avoid relying on one favorable random sequence', [
      _lessonText('Imagine that LightGBM obtains good WAPE using only one generated dataset. How do we know it did not benefit from that particular random sequence? Multiple seeds help investigate this uncertainty while keeping the same generation rules and opening inventory.'),
      _table(['Replication','Process'], [['Seed 1','Generate different demand and evaluate'],['Seed 2','Generate different demand and evaluate'],['Seed 3','Generate different demand and evaluate'],['All seeds','Report every result, not only the lowest WAPE']]),
      _fact('Standard hybrid seeds','2026123101, 2026123102, 2026123103'),
      _fact('Challenging hybrid seeds','2026123201, 2026123202, 2026123203'),
      _lessonText('This improves the strength of a controlled evaluation, although it does not prove the assumed demand patterns represent real hardware customers.'),
    ]),
    _lesson('9. How much does a seed affect forecasting?', 'Dataset seed versus model seed', [
      _table(['Question','Dataset seed','Model seed'], [['Controls','Generated demand and inventory events','Random processes within model training'],['Changes historical data?','Yes, for synthetic data','No'],['Can affect WAPE?','Yes','Potentially'],['Has forecasting weight?','No','No'],['Higher number means better?','No','No']]),
      _lessonText('Changing the dataset seed may produce a different sales series, giving LightGBM different historical patterns to learn. Changing the model seed leaves history unchanged but can affect stochastic training operations when enabled. There is no established percentage showing how much the seed contributes to our forecasting accuracy.'),
    ]),
    _lesson('10. Why does seeded synthetic data improve credibility?', 'What the panel can verify, and what it cannot', [
      _lessonText('To make the dataset reproducible, provide the original generator source code, all formulas and parameter ranges, the exact seed, original input data, resulting dataset and its SHA-256 fingerprint, and chronological evaluation procedure. Reviewers can check whether the same rules and seed reproduce the result.'),
      _lessonText('A researcher could intentionally choose favorable assumptions or seeds. That is why the guide calls for freezing generation rules before evaluation, avoiding seed selection based on WAPE, and reporting all results. Reproducibility is evidence of consistency, not automatic proof of impartiality.'),
      _note('The exact numeric boundaries remain researcher-defined assumptions without documented empirical justification. The separate sensitivity experiment tests some, not all, of those assumptions.'),
      _lessonHeading('The most important thing to remember'),
      _seedFormula('Seed → random number generator → mathematical generation rules → synthetic demand, sales and inventory records'),
      _lessonText('The seed does not define demand behavior. The generation algorithm defines the behavior, while the seed controls reproducible randomness within that behavior.'),
    ]),
  ], subtitle: 'Full 08 SEEDING lesson, with all explanations and calculation steps.', icon: Icons.account_tree_outlined);

  List<Widget> _parameterEvidence() => [
    const Text('How the sensitivity data was generated', style: _subhead),
    const SizedBox(height: 10),
    _note('These are the rules used for the sensitivity experiment only (run_screen.py and protocol.json). The original manuscript, hybrid and M5 evaluations are separate. The source files match the recorded experiment references.'),
    const SizedBox(height: 18),
    const Text('How daily demand is generated', style: _subhead), const SizedBox(height: 10),
    _fact('1. Assign product demand characteristics', 'Each of two locations has 100 product indices. Index modulo 3 assigns slow, medium or fast demand (68 slow, 66 medium, 66 fast series). Base demand B, event probability f, variability v and seasonal amplitudes a and b are drawn uniformly from their configured ranges per series, then rounded to six decimal places.'),
    _fact('2. Apply weekly and annual seasonality', 'E = B × [1 + a sin(W + φw)] × [1 + b sin(Y + φy)]\nW = 2π × weekday / 7; Y = 2π × day-of-year / 365.25. Weekday is 0–6, day-of-year starts at 1. Baseline phases are zero; diverse-phase scenarios use uniform phases from 0 to 2π.'),
    _fact('3. Add random noise and occasional spikes', 'σ = max(noise floor, E × v)\nX = (E + σZ) × M\nZ is standard normal in the baseline (or unit-variance Laplace in the alternative). M is uniformly drawn from the spike range when a spike occurs, otherwise 1.'),
    _fact('4. Generate nonnegative whole-unit demand', 'Gross = max(0, round(X)) if a demand event occurs and the product has launched; otherwise 0. The event uses a uniform random draw ≤ f. Rounding or clipping may still yield zero even when the event occurs.'),
    _fact('5. Apply cancellations and stock availability', 'Net = Gross − cancellations. Cancellations are binomial draws. Observed sales = min(Net, available stock); unmet demand = Net − observed sales. Returned units enter stock from previous-day sales, not as a direct reduction of current net demand.'),
    _note('Illustrative calculation, not an archived product: B = 3, both seasonal factors = 1, v = 0.30, Z = 1, no spike, active demand event. E = 3; σ = max(0.25, 0.9) = 0.9; Gross = round(3.9) = 4 units. With no cancellation and only 2 units available: Net = 4, observed sales = 2, unmet = 2.'),
    const SizedBox(height: 18),
    _detail('Baseline demand assumptions', 'Exact values and their roles; tested changes are shown in the scenario selector', [
      _fact('Base demand by group', 'Slow: 0.25–1.10; medium: 1.80–4.20; fast: 5–10 units. Defines the conditional demand level before noise and event gating. Only the slow base range was varied.'),
      _fact('Demand-event probability', 'Slow: 25–55%; medium: 65–90%; fast: 88–100%. Controls intermittent versus regular demand. Only the slow range was varied.'),
      _fact('Variability coefficient', '15–55% of seasonal demand, subject to the noise floor. Lower and higher ranges were tested.'),
      _fact('Weekly / annual amplitudes', '5–30% weekly and 5–25% annual. Controls seasonal strength; baseline phases are zero. Phase diversity was tested, not amplitude ranges.'),
      _fact('Spike probability / multiplier', '1.5% per series-day; 2–4.5× multiplier. Zero and 5% probabilities and a 2–6× multiplier were tested.'),
      _fact('Noise floor / distribution', '0.25 units minimum scale; standard normal innovations. Zero floor and standardized Laplace alternatives were tested.'),
    ]), const SizedBox(height: 12),
    _detail('Inventory and stock availability assumptions', 'Exact baseline settings; held fixed in the completed three-recipe sensitivity run', [
      _fact('Product launch', '10% chance of delayed launch; offset 28–180 days (inclusive). Otherwise launch on day 0.'),
      _fact('Supplier lead time / delivery delay', '2–12 days lead time; 20% chance of an extra 1–4 days.'),
      _fact('Order packs / minimum order', 'Pack size chosen from 1, 2, 4, 6, 12 units; MOQ = pack × a choice of 1, 2 or 3 packs.'),
      _fact('Safety, capacity and opening stock', 'Safety minimum 2 days; capacity 70 days; opening 12 days. These are generator settings, not operational system defaults.'),
      _fact('Inventory equations', 'Safety = ceil(B × max(2, floor(lead / 2)))\nCapacity = ceil(B × 70 + Safety)\nOpening = min(Capacity, ceil(B × max(12, lead) + Safety))\nTarget = min(Capacity, ceil(B × (lead + 7) + Safety))'),
      _fact('Review and order logic', 'Review every 7 days from launch. Subtract on-hand and outstanding units from Target, round positive gaps up to pack multiples subject to MOQ, and cap the order by free capacity. Arrivals occur after lead time plus any delay.'),
      _fact('Cancellation and returns', '3% cancellation probability per gross demand unit; 1.5% return probability applied to previous-day fulfilled sales. Stock is capped after receipts and returns, with overflow recorded.'),
      _note('The protocol defines 22 additional operational alternatives, but the uploaded full_results.zip contains the baseline and 12 demand alternatives only. These operational alternatives are not evaluated by the three-recipe results shown here.', warning: true),
    ]), const SizedBox(height: 12),
    _detail('Why these values? What the evidence supports', 'Design intent versus empirical validation', [
      _fact('Design intent', 'The ranges construct distinct product groups and allow intermittent demand, seasonal patterns, noise, rare surges, stock limits and supplier delays. This explains what the assumptions accomplish, not how the exact endpoints were originally chosen.'),
      _fact('What was tested', 'The completed paired run changes one demand factor at a time while retaining common random draws within each seed. Compare all tested changes against the baseline using both WAPE and signed bias. The baseline was not replaced by the lowest-error scenario.'),
      _fact('What remains uncertain', 'There is no client sales history or documented empirical derivation of the exact numeric endpoints in these sources. Medium and fast ranges, amplitude ranges, operational assumptions, parameter interactions and the model seed are not validated by this run.'),
      _fact('Model hyperparameters', 'Trees, learning rate, leaves and blend settings are not varied here. Archived model recipes are called through runner.predict; their exact parameters and justification need the archived model and configuration source. Seasonal Experimental is not in this run.'),
      _note('Treat these as explicit, reproducible research assumptions. Do not claim optimal parameters, real hardware demand accuracy or validated recommendation policies from this evidence alone.', warning: true),
    ]),
  ];

  Widget _sensitivity() {
    final seeds = <String, String>{'all': 'Average of four seeds', for (final s in _evidence['seeds'] as List) '$s': '$s'};
    return _card('Sensitivity experiment', [
      Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(color: const Color(0xFFF8FAFC),
          border: Border.all(color: _line), borderRadius: BorderRadius.circular(10)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('Why we conducted this experiment', style: _subhead),
          const SizedBox(height: 14),
          _fact('The problem', 'The client has no historical sales records available for this study. Synthetic data lets us evaluate forecasting, but its assumptions may favor certain models or produce unrealistically low errors.'),
          _fact('The uncertainty', 'Would the accuracy and ranking of the models change if demand were less frequent, more variable, seasonal at different times, or affected by sudden spikes? Would a different random seed change the findings?'),
          _fact('Our approach', 'Keep the sensitivity protocol baseline as the reference. Compare it with 12 alternative demand scenarios across four data seeds, using the same three model recipes and evaluation cutoffs. Compare daily, weekly and 28-day WAPE together with signed bias.'),
          const Text('What this tells us', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: _muted)),
          const SizedBox(height: 3),
          const Text('Whether the findings remain consistent or change under the tested conditions. This is a robustness check, not proof that the synthetic data represent actual client demand or that the data were never adjusted.', style: _body),
        ]),
      ),
      const SizedBox(height: 18),
      _stats([('13', 'Demand scenarios'), ('4', 'Data seeds'), ('200', 'Product series'), ('3', 'Model recipes')]),
      const SizedBox(height: 20), const Text('Choose a demand scenario', style: _subhead), const SizedBox(height: 10),
      _filter('Scenario', _scenario, _scenarios, (v) => _scenario = v, scenario: true),
      const SizedBox(height: 9), _note(_scenarioPurpose[_scenario]! + "\n" + _scenarioChanges[_scenario]!), const SizedBox(height: 18),
      LayoutBuilder(builder: (context, c) {
        final columns = c.maxWidth >= 850 ? 4 : c.maxWidth >= 520 ? 2 : 1;
        final width = (c.maxWidth - (columns - 1) * 12) / columns;
        return Wrap(spacing: 12, runSpacing: 12, children: [
          _filter('Seed', _seed, seeds, (v) => _seed = v, width: width),
          _filter('Product group', _group, _groups, (v) => _group = v, width: width),
          _filter('Evaluation target', _target, _targets, (v) => _target = v, width: width),
          _filter('Chart metric', _metric, _metrics, (v) => _metric = v, width: width),
        ]);
      }),
      const SizedBox(height: 22), Container(padding: const EdgeInsets.all(16), decoration: BoxDecoration(
        border: Border.all(color: _line), borderRadius: BorderRadius.circular(10)), child: _chart()),
      const SizedBox(height: 22), const Text('Model accuracy', style: _subhead), const SizedBox(height: 8),
      _table(['Model', 'Daily WAPE', 'Weekly WAPE', '28-day WAPE', 'Signed bias'], [
        for (final m in _models.keys) [_models[m]!, for (final metric in _metrics.keys) _pct(_value(_scenario, m, metric))],
      ]), const SizedBox(height: 22),
      _baselineComparison(), const SizedBox(height: 18),
      _detail('Compare all 13 scenarios', 'Show ${_metrics[_metric]} for every demand variation', [
        _table(['Scenario', ..._models.values], [
          for (final s in _scenarios.keys) [_scenarios[s]!, for (final m in _models.keys) _pct(_value(s, m, _metric))],
        ], scenarios: true),
      ]), const SizedBox(height: 12),
      _note('The baseline stays fixed. All scenarios are retained, including those with higher error.'), const SizedBox(height: 12),
      _detail('How to interpret these results', 'Evaluation scope and limitations', [
        const Text('Separate synthetic-data experiment: three model recipes, 13 scenarios, four seeds, 200 series and three cutoffs. It is not a model hyperparameter search or a four-model operational evaluation.'),
        const SizedBox(height: 10), const Text('The four-seed result is the arithmetic mean of the reported per-seed metric, not a new pooled WAPE calculation.'),
        const SizedBox(height: 10), const Text('Seasonal Experimental was not evaluated here. Seven blend forecast cases used fallback across all scenarios and seeds (all-products rows only).'),
      ]),
      const SizedBox(height: 24), const Divider(), const SizedBox(height: 18),
      ..._parameterEvidence(),
    ], subtitle: 'Why we tested different demand assumptions, what changed and what the results show.', icon: Icons.bar_chart);
  }
  List<Widget> _generation() => [
    const Text('1. Can we repeat the experiment?', style: _subhead),
    const SizedBox(height: 10),
    _stats([('4', 'Data seeds'), ('3', 'Historical cutoffs'), ('200', 'Series'), ('28 days', 'Horizon')]),
    const SizedBox(height: 16),
    const Text('Evaluation workflow', style: _subhead), const SizedBox(height: 10),
    Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
      for (final step in ['Source data', 'Demand series', 'Historical cutoff', '28-day forecast', 'Compare with target']) ...[
        Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8), decoration: BoxDecoration(color: const Color(0xFFF1F5F9), borderRadius: BorderRadius.circular(7)), child: Text(step, style: _small)),
        if (step != 'Compare with target') const Icon(Icons.arrow_forward, size: 17, color: _muted),
      ],
    ]), const SizedBox(height: 14),
    const Text('A fixed seed reproduces the random sequence when the generator, inputs and software versions stay the same. Multiple seeds test whether results depend on a single random realization.'),
    const SizedBox(height: 14),
    _detail('Experiment configuration', 'Seeds, cutoffs and scenario factors', [
      _fact('Data seeds (sensitivity)', (_evidence['seeds'] as List).join(', ')),
      _fact('Model seed', '${_evidence['model_seed']}'),
      _fact('Cutoff indices', (_evidence['cutoffs'] as List).join(', ')),
      _fact('Series indices', '0–199'),
      _fact('Scenario factors', 'Slow-moving demand level and frequency; variability; weekly and annual phase; spike frequency and multiplier; noise floor and distribution.'),
    ]), const SizedBox(height: 12),
    _fact('Historical origins (inclusive)', 'Zero-based indices 590, 646 and 702 correspond to 13 Aug, 8 Oct and 3 Dec 2025. The generated series cover 1 Jan 2024 through 31 Dec 2025. Forecast windows start the day after each cutoff.'),
    _fact('Paired randomness and leakage control', 'For each seed, reuse 12 per-series and 8 per-day/per-series uniform random streams across scenarios. Forecast workers receive sales and stockout indicators only from launch through cutoff. Future observed sales and net demand are extracted for scoring after predictions are saved.'),
    _fact('Scoring', 'Observed sales and simulated net demand are separate targets. For daily, weekly or 28-day WAPE, sum signed errors inside each nonoverlapping period within a case, then sum absolute period errors across cases and divide by total target units × 100. Signed bias = 100 × sum(forecast − target) / sum(target). Four-seed summaries average per-seed metrics.'),
    _note('This is the verified sensitivity generator and evaluation protocol. It does not document the live Supabase seeding process or the separate Stage 6A/hybrid/M5 generators.', warning: true),
  ];
  List<Widget> _integrity() => [
    const Text('3. What we actually verified', style: _subhead),
    const SizedBox(height: 8),
    const Text('These checks were performed on the imported sensitivity archive. They are not live verification checks or independent proof of how the data was originally created.'),
    const SizedBox(height: 12),
    _stats([('52', 'Prediction files'), ('624', 'Detailed rows'), ('156', 'Aggregate rows'), ('93,600', 'Forecast cases')]),
    const SizedBox(height: 16),
    for (final line in [
      'All 624 prediction-hash references matched their 52 files.',
      'Aggregate metrics matched the arithmetic means of per-seed rows.',
      'Each case contained 28 finite, nonnegative forecasts per recipe.',
      'All three supplied source files matched their recorded SHA-256 hashes.',
    ]) Padding(padding: const EdgeInsets.only(bottom: 10), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Icon(Icons.check_circle_outline, color: Color(0xFF15803D), size: 20), const SizedBox(width: 10), Expanded(child: Text(line)),
    ])),
    const SizedBox(height: 8),
    _detail('Technical verification details', 'Archive and recorded source hashes', [
      _fact('Archive', 'full_results.zip (imported snapshot; not a live experiment)'),
      const Text('Archive SHA-256', style: _subhead), SelectableText('${_evidence['archive_sha256']}', style: _small), const SizedBox(height: 12),
      _fact('Verified source hashes', 'All three supplied files (run_models.py, run_screen.py, protocol.json) match design.json byte for byte by SHA-256.'),
      for (final e in (_evidence['source_hashes'] as Map).entries) Padding(padding: const EdgeInsets.only(bottom: 10), child: SelectableText('${e.key}\n${e.value}', style: _small)),
      const Text('Recorded manifest SHA-256', style: _subhead), SelectableText('${_evidence['archive_manifest_sha256']}', style: _small),
    ]), const SizedBox(height: 12),
    _note('Hash consistency confirms that supplied sources and archived predictions match recorded references. It does not establish when the protocol was fixed or independently prove that data were never adjusted. The generator can reconstruct targets in the matching environment; independent scoring reproduction has not been performed. M5 and hardware simulations are distinct evidence.', warning: true),
  ];
  Widget _credibility() => _card('Research credibility', [
    const Text('How can we show that our simulation is credible?', style: _subhead),
    const SizedBox(height: 8),
    const Text('We cannot prove that synthetic data represents real hardware demand simply by obtaining good forecasting results. Instead, we show how the data was generated, what assumptions were used, whether the results change under different conditions, and whether the files match their recorded references.'),
    const SizedBox(height: 14),
    _table(['Evidence', 'Why it matters'], [
      ['Generator source and parameters', 'Shows the rules used to generate data.'],
      ['Multiple seeds', 'Tests whether results depend on one random sequence.'],
      ['Sensitivity experiment', 'Shows how changing assumptions affects results.'],
      ['External M5 sales', 'Provides a separate evaluation using observed retail sales, not client hardware sales.'],
      ['SHA-256 fingerprints', 'Checks whether files match their recorded reference versions.'],
    ]), const SizedBox(height: 22),
    ..._generation(),
    const SizedBox(height: 22), const Divider(), const SizedBox(height: 18),
    const Text('2. How does SHA-256 work?', style: _subhead),
    const SizedBox(height: 8),
    const Text('SHA-256 creates a digital fingerprint from the exact bytes of a file. Save the fingerprint of a reference file, calculate the fingerprint again later, and compare the two. A different fingerprint means the file bytes differ.'),
    const SizedBox(height: 14),
    _detail('Example: change just one sales value', 'Actual SHA-256 values calculated for two small example CSV files. These are not research dataset records.', [
      _table(['Day', 'Original sales', 'Modified sales'], [['Monday','5','5'],['Tuesday','3','9'],['Wednesday','8','8']]),
      const SizedBox(height: 12),
      _fact('Original CSV', 'day,sales\nMonday,5\nTuesday,3\nWednesday,8'),
      const Text('Original fingerprint', style: _small),
      const SelectableText('62220f272bad031ac23553948d31b0f09650163f2d9b460118c53a791122dbcb', style: _body),
      const SizedBox(height: 12),
      _fact('Modified CSV', 'day,sales\nMonday,5\nTuesday,9\nWednesday,8'),
      const Text('Modified fingerprint', style: _small),
      const SelectableText('1e7bacfcae774542cd2505ffab8c02fb0fe220230aa83cfd57c6fd5f76f2f4b2', style: _body),
      const SizedBox(height: 10),
      const Text('Both examples use UTF-8, LF line endings, and a final newline. Only Tuesday changes from 3 to 9.'),
      const SizedBox(height: 10),
      _note('The fingerprints differ. The changed file does not match the original reference.'),
    ]), const SizedBox(height: 14),
    _table(['Question', 'Can a hash check answer it?'], [
      ['Does the file match a trusted reference?', 'Yes, with extremely high confidence.'],
      ['Was it changed before the reference hash was recorded?', 'No.'],
      ['Could both the file and its recorded hash be replaced?', 'Yes. A separate trusted record is needed to detect that.'],
      ['Were favorable assumptions or seeds selected?', 'A hash cannot establish this.'],
      ['Does the dataset reflect actual client demand?', 'A hash cannot establish this.'],
    ]), const SizedBox(height: 12),
    _note('A matching hash is evidence of file consistency, not proof that a researcher never manipulated the data. A reference recorded independently before evaluation is stronger evidence. Reporting all seeds and scenarios, documenting the rules and allowing independent reproduction help address different concerns.', warning: true),
    const SizedBox(height: 22), const Divider(), const SizedBox(height: 18),
    ..._integrity(),
  ], subtitle: 'How we repeat experiments, check files and explain what the evidence can and cannot prove.', icon: Icons.verified_outlined);
  // Review-only evidence: no new calculation, run dispatch or changes to the source datasets.
  Widget _challengingReview() => _card('Challenging dataset & forecast accuracy', [
    _note('Review material for the defense. The figures below are from the earlier Round 33 dataset audit and the Round 37D evaluation shown in the application. They are not new live results.'),
    const SizedBox(height: 18),
    Text('1. Why do we have a challenging dataset?', style: _subhead),
    const SizedBox(height: 8),
    const Text('The standard hybrid is a controlled simulation with more regular demand. The challenging hybrid is a robustness test with frequent, moderate, sparse and lumpy demand, simulated seasonal patterns and more stock restrictions. Both retain external opening inventory, but subsequent demand and transactions are synthetic. Neither is a measurement of the client’s sales.'),
    const SizedBox(height: 14),
    _table(['Dataset characteristic', 'Standard', 'Challenging'], [
      ['Historical days per series', '731', '1,461'],
      ['Seeds / evaluation windows', '3 / 9', '3 / 12'],
      ['Zero underlying demand days', '35.44%', '51.26%'],
      ['Zero fulfilled sales days', '35.64%', '56.80%'],
      ['Full-day censored days', '0.23%', '12.03%'],
      ['Demand fulfillment (units)', '99.26%', '80.74%'],
    ]), const SizedBox(height: 8),
    const Text('Source: Round 33 descriptive audit across the full simulated histories. The percentages are not restricted to the forecast scoring windows. Fulfillment = fulfilled units ÷ underlying net demand units.', style: _small),
    const SizedBox(height: 22),
    Text('2. Is every product intermittent?', style: _subhead), const SizedBox(height: 8),
    const Text('No. The challenging dataset deliberately includes a mixture of demand groups. A zero-demand day means no underlying demand was generated, not merely that a product was out of stock.'),
    const SizedBox(height: 10),
    for (final item in <(String, double, String)>[
      ('Frequent', 10.07, 'Demand on most days'),
      ('Moderate', 35.47, 'Demand on many days, with gaps'),
      ('Sparse', 75.74, 'Long stretches without demand'),
      ('Lumpy', 83.75, 'Infrequent and uneven order quantities'),
    ]) ...[
      Row(children: [Expanded(child: Text(item.$1, style: _body)), Text('${item.$2.toStringAsFixed(2)}% zero demand', style: _body)]),
      const SizedBox(height: 5),
      LinearProgressIndicator(value: item.$2 / 100, minHeight: 9, backgroundColor: Color(0xFFE2E5E9), valueColor: AlwaysStoppedAnimation<Color>(_orange)),
      const SizedBox(height: 4), Text(item.$3, style: _small), const SizedBox(height: 12),
    ],
    _note('The percentages are recorded zero-day rates for each group, not the share of products in that group. Group-specific challenging WAPE and bias are not available in the evidence currently inspected; they need the original per-case forecasts, actuals and group labels. No values are invented.'),
    const SizedBox(height: 22),
    Text('3. Why is daily WAPE so high?', style: _subhead), const SizedBox(height: 10),
    _fact('Timing uncertainty', 'Intermittent demand makes the exact day of a purchase difficult to predict. A forecast can get the total quantity right but miss its timing.'),
    _fact('Low total demand', 'Absolute forecast errors are divided by actual total demand. When the actual total is small, even a small error can produce a high WAPE. WAPE can exceed 100%.'),
    _fact('Stock restrictions', 'Sales can be lower than underlying demand when stock or access is limited. The challenging simulation scores against underlying net demand, while models learn from earlier observed sales and available stockout evidence. Partial restrictions may not be fully identifiable.'),
    _fact('Model limitations', 'The manuscript LightGBM uses L1 loss, which favors conditional median predictions and can underestimate intermittent demand. Recursive forecasting can also propagate errors through future lag inputs. These are plausible mechanisms, not a measured attribution of every error.'),
    _detail('Worked example: right quantity, wrong day', 'Illustrative example, not a record from the experiment.', [
      _table(['Day', 'Actual demand', 'Forecast'], [['Mon','0','0'],['Tue','0','10'],['Wed','10','0'],['Thu','0','0'],['Fri','0','0'],['Sat','0','0'],['Sun','0','0']]),
      const SizedBox(height: 10),
      _stats([('10 units','Actual total'),('10 units','Forecast total'),('200%','Daily WAPE'),('0%','Weekly WAPE')]),
      const SizedBox(height: 8),
      _seedFormula('Daily WAPE = (|0 − 10| + |10 − 0|) ÷ 10 × 100 = 200%'),
      _seedFormula('Weekly WAPE = |10 − 10| ÷ 10 × 100 = 0%'),
      const Text('Aggregation allows errors on different days to offset within a week. It does not guarantee that every product’s total is correct.'),
    ]),
    const SizedBox(height: 22),
    Text('4. What the actual challenging evaluation shows', style: _subhead), const SizedBox(height: 8),
    const Text('Round 37D, 1,200 cases per recipe, 28-day horizon, target: simulated underlying net demand. Signed bias is negative when total predicted demand is below actual demand.'), const SizedBox(height: 10),
    _table(['Model / recipe','Daily WAPE','Weekly WAPE','28-day WAPE','Bias'], [
      ['Mean28','91.154%','48.111%','33.752%','−20.571%'],
      ['LightGBM — manuscript','81.849%','58.145%','53.058%','−51.579%'],
      ['Calibrated Blend — manuscript','91.414%','49.923%','36.351%','−19.888%'],
      ['Fixed Blend — research variant','90.983%','47.052%','31.948%','−20.471%'],
    ]), const SizedBox(height: 10),
    _fact('Interpretation', 'LightGBM has the lowest daily WAPE, but its −51.579% bias means total forecast demand is only about 48.421% of actual demand. The Fixed Blend variant has lower 28-day WAPE than the other displayed recipes, but still underforecasts by 20.471%. Timing uncertainty does not explain all of the error.'),
    _table(['Same research variant','Daily WAPE','Weekly WAPE','28-day WAPE','Bias'], [
      ['Standard hybrid','46.352%','20.238%','12.106%','+0.320%'],
      ['Challenging hybrid','90.983%','47.052%','31.948%','−20.471%'],
    ]), const SizedBox(height: 10),
    _note('The two tracks have different histories, seeds and evaluation windows. This is a descriptive comparison, not an isolated causal experiment. The challenging variant failed two of seven previously defined latent-demand acceptance gates (daily error deterioration and absolute bias). Do not describe it as passing all targets. Fixed Blend is an experimental variant, not a fifth operational forecasting model.', warning: true),
    const SizedBox(height: 22),
    Text('5. Recommended interpretation for the panel', style: _subhead), const SizedBox(height: 8),
    const Text('The challenging scenario is a robustness test containing both regular and highly intermittent products. The higher daily WAPE is consistent with unpredictable purchase timing and constrained sales history; the negative bias also exposes genuine underforecasting. We retain the unfavorable results rather than regenerate data or select only favorable seeds. We cannot claim measured client accuracy from synthetic data.'),
    const SizedBox(height: 10),
    _note('Source record: InventoryPlus_Forecasting_Project_Handoff_Round37F(1).md — Round 33 and Round 37D sections; challenging evaluation values as displayed in the user’s completed simulation. Review whether to present this section; no acceptance criterion has been changed.'),
  ], subtitle: 'Review draft: dataset characteristics, high daily WAPE, and forecast limitations.', icon: Icons.analytics_outlined);
  @override
  Widget build(BuildContext context) {
    super.build(context);
    return DefaultTextStyle.merge(style: _body, child: SingleChildScrollView(
      padding: const EdgeInsets.all(20), child: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 1120),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('Datasets & research evidence', style: TextStyle(fontSize: 27, height: 1.2, fontWeight: FontWeight.w700, color: _ink)),
          const SizedBox(height: 6), const Text('Main sections start collapsed. Open any section to read all its contents without additional clicks.', style: _small),
          const SizedBox(height: 22), _datasetDetails(), _seedWalkthrough(), _sensitivity(), _challengingReview(), _credibility(),
        ]),
      )),
    ));
  }
}

const _datasetEvidenceJson = r'''
{"seeds":[2606,2026123101,2026123102,2026123103],"cutoffs":[590,646,702],"model_seed":2606,"source_hashes":{"run_models.py":"cdde8b96c4c05f6943bae697372e82c3f4b57148110ad7c171e2d9d7f53617fb","run_screen.py":"dbe77cacab8a2593ec4c1df3ed0e81f6426397f514e45b96be5b013bca170422","protocol.json":"2e28bc171ea66d370aa204145a271f715f23d981d12bb8100c03fdb3db880cfc"},"archive_manifest_sha256":"b52a4aecaf561bdad34662cf1a048fbd1dca5f4f55960b09dd87344f00cba790","archive_sha256":"a5de5cfe9d677d577ee6dd4f77924120fba13591920bdfa14c6bb383d1da2b52","records":{
"2606/baseline/all/mean28":[48.991952524145326,21.370433267407922,13.912941181951814,-0.2302909624124798,48.877400393644756,21.461612557531605,14.055560201445802,-0.5118788266053699],
"2606/baseline/all/lightgbm":[45.44103005362985,21.18301489986131,13.732875686802673,0.998325264536237,45.33516821242079,21.290505441636242,13.906578049390468,0.713269780535727],
"2606/baseline/all/blend":[47.64975406326416,20.906497097800784,12.865409634272806,-0.021896793776155814,47.545165353502924,21.00042699546642,13.033282076671512,-0.304072825153481],
"2606/baseline/slow/mean28":[143.84286685442362,60.129163834126444,39.08905506458192,-2.515295717199186,143.84286685442362,60.129163834126444,39.08905506458192,-2.515295717199186],
"2606/baseline/slow/lightgbm":[105.29522898877333,88.25658501992713,85.796014686034,-83.83808829210503,105.29522898877333,88.25658501992713,85.796014686034,-83.83808829210503],
"2606/baseline/slow/blend":[140.88625342667322,62.46452600772353,42.675412390557604,-9.481711522697546,140.88625342667322,62.46452600772353,42.675412390557604,-9.481711522697546],
"2606/baseline/medium/mean28":[63.34806268097816,25.90254563302558,16.98238352966147,-0.27194099543669753,63.34806268097816,25.90254563302558,16.98238352966147,-0.27194099543669753],
"2606/baseline/medium/lightgbm":[61.83126296907681,26.572255278962217,16.703438059532147,4.3236389954464,61.83126296907681,26.572255278962217,16.703438059532147,4.3236389954464],
"2606/baseline/medium/blend":[62.95494398323016,26.191534201033043,16.7079158951782,-0.4201093574690042,62.95494398323016,26.191534201033043,16.7079158951782,-0.4201093574690042],
"2606/baseline/fast/mean28":[40.438848148215484,18.30041433983473,11.878780771758125,-0.12114641443182758,40.31596608600559,18.436115767971536,12.080422137819914,-0.5042807091509963],
"2606/baseline/fast/lightgbm":[37.70836852606674,16.65188767639118,9.762879735906669,3.498674987709681,37.59415052014253,16.815363076878413,10.014193373865087,3.1016550938858862],
"2606/baseline/fast/blend":[38.862052209485995,17.47917223912675,10.390550144961198,0.5018816698431348,38.75361168395424,17.61998273328933,10.628204811965203,0.11635744555339468],
"2606/slow_base_higher/all/mean28":[50.1978834414058,21.70812400162694,14.155822318565935,-0.24508043179181696,50.08281923738545,21.79613843153428,14.294276533743028,-0.5197248446830375],
"2606/slow_base_higher/all/lightgbm":[46.944868039405726,21.90647465396259,14.34164721068158,0.3488836703319873,46.83746089911956,22.009338391927567,14.50941543786223,0.07260396042672113],
"2606/slow_base_higher/all/blend":[48.95232594428813,21.38736603033542,13.295194876812568,0.08122097795067797,48.84671485057279,21.477669443462034,13.45776887968959,-0.1943218052614472],
"2606/slow_base_higher/slow/mean28":[123.25102880658436,48.87766554433221,32.210998877665546,-1.7583239805462045,123.25102880658436,48.87766554433221,32.210998877665546,-1.7583239805462045],
"2606/slow_base_higher/slow/lightgbm":[105.890599937674,71.32954694715467,64.5271877758502,-57.56935481657597,105.890599937674,71.32954694715467,64.5271877758502,-57.56935481657597],
"2606/slow_base_higher/slow/blend":[122.78830736433613,52.573489412992544,37.13274320308936,-3.341399804091498,122.78830736433613,52.573489412992544,37.13274320308936,-3.341399804091498],
"2606/slow_base_higher/medium/mean28":[63.34806268097816,25.90254563302558,16.98238352966147,-0.27194099543669753,63.34806268097816,25.90254563302558,16.98238352966147,-0.27194099543669753],
"2606/slow_base_higher/medium/lightgbm":[61.83126296907681,26.572255278962217,16.703438059532147,4.3236389954464,61.83126296907681,26.572255278962217,16.703438059532147,4.3236389954464],
"2606/slow_base_higher/medium/blend":[62.95494398323016,26.191534201033043,16.7079158951782,-0.4201093574690042,62.95494398323016,26.191534201033043,16.7079158951782,-0.4201093574690042],
"2606/slow_base_higher/fast/mean28":[40.438848148215484,18.30041433983473,11.878780771758125,-0.12114641443182758,40.31596608600559,18.436115767971536,12.080422137819914,-0.5042807091509963],
"2606/slow_base_higher/fast/lightgbm":[37.70836852606674,16.65188767639118,9.762879735906669,3.498674987709681,37.59415052014253,16.815363076878413,10.014193373865087,3.1016550938858862],
"2606/slow_base_higher/fast/blend":[38.862052209485995,17.47917223912675,10.390550144961198,0.5018816698431348,38.75361168395424,17.61998273328933,10.628204811965203,0.11635744555339468],
"2606/slow_freq_05_25/all/mean28":[47.45341677176875,21.05922424017703,13.710089536345768,-0.14726480916824716,47.34097371943453,21.15314730284228,13.856182661907676,-0.4347977482656041],
"2606/slow_freq_05_25/all/lightgbm":[44.16782956393988,19.951843436249856,12.42593180375791,2.5448252940353697,44.06348884633817,20.065057372126446,12.606917444974382,2.249540293082023],
"2606/slow_freq_05_25/all/blend":[46.07276498357251,20.4954035521654,12.512858813645334,0.1531225021557048,45.970597976202086,20.59242058415643,12.685148157649417,-0.13527542322697983],
"2606/slow_freq_05_25/slow/mean28":[178.7496572525363,102.87907869481766,66.79462571976967,0.767754318618032,178.7496572525363,102.87907869481766,66.79462571976967,0.767754318618032],
"2606/slow_freq_05_25/slow/lightgbm":[100.1957773512476,100.09213051823417,99.93090211132437,-99.76967370441457,100.1957773512476,100.09213051823417,99.93090211132437,-99.76967370441457],
"2606/slow_freq_05_25/slow/blend":[169.39904783529755,101.35653653864372,65.39865501358649,-11.027195141792781,169.39904783529755,101.35653653864372,65.39865501358649,-11.027195141792781],
"2606/slow_freq_05_25/medium/mean28":[63.34806268097816,25.90254563302558,16.98238352966147,-0.27194099543669753,63.34806268097816,25.90254563302558,16.98238352966147,-0.27194099543669753],
"2606/slow_freq_05_25/medium/lightgbm":[61.83126296907681,26.572255278962217,16.703438059532147,4.3236389954464,61.83126296907681,26.572255278962217,16.703438059532147,4.3236389954464],
"2606/slow_freq_05_25/medium/blend":[62.95494398323016,26.191534201033043,16.7079158951782,-0.4201093574690042,62.95494398323016,26.191534201033043,16.7079158951782,-0.4201093574690042],
"2606/slow_freq_05_25/fast/mean28":[40.438848148215484,18.30041433983473,11.878780771758125,-0.12114641443182758,40.31596608600559,18.436115767971536,12.080422137819914,-0.5042807091509963],
"2606/slow_freq_05_25/fast/lightgbm":[37.70836852606674,16.65188767639118,9.762879735906669,3.498674987709681,37.59415052014253,16.815363076878413,10.014193373865087,3.1016550938858862],
"2606/slow_freq_05_25/fast/blend":[38.862052209485995,17.47917223912675,10.390550144961198,0.5018816698431348,38.75361168395424,17.61998273328933,10.628204811965203,0.11635744555339468],
"2606/slow_freq_15_55/all/mean28":[48.744425324579765,21.338514014256226,13.899584563628162,-0.26057163368586395,48.63016571872683,21.430108930633455,14.042750106070992,-0.5430780922787138],
"2606/slow_freq_15_55/all/lightgbm":[45.194369153385054,21.00300267705054,13.53748625108072,1.2022900029059822,45.08882837945239,21.111386488981594,13.712361602117648,0.9156400689881374],
"2606/slow_freq_15_55/all/blend":[47.352886602271255,20.815523976914623,12.780310132992131,-0.08874435318415246,47.248765708098425,20.910046578493702,12.94902237959294,-0.37173750312163184],
"2606/slow_freq_15_55/slow/mean28":[147.1944657955419,64.02767102229055,41.89085318985396,-3.92006149116065,147.1944657955419,64.02767102229055,41.89085318985396,-3.92006149116065],
"2606/slow_freq_15_55/slow/lightgbm":[104.10549894499138,90.44495243490296,88.07461569934082,-87.47249120073695,104.10549894499138,90.44495243490296,88.07461569934082,-87.47249120073695],
"2606/slow_freq_15_55/slow/blend":[142.22444333687264,64.5715094038268,43.46186625005164,-13.159830246679475,142.22444333687264,64.5715094038268,43.46186625005164,-13.159830246679475],
"2606/slow_freq_15_55/medium/mean28":[63.34806268097816,25.90254563302558,16.98238352966147,-0.27194099543669753,63.34806268097816,25.90254563302558,16.98238352966147,-0.27194099543669753],
"2606/slow_freq_15_55/medium/lightgbm":[61.83126296907681,26.572255278962217,16.703438059532147,4.3236389954464,61.83126296907681,26.572255278962217,16.703438059532147,4.3236389954464],
"2606/slow_freq_15_55/medium/blend":[62.95494398323016,26.191534201033043,16.7079158951782,-0.4201093574690042,62.95494398323016,26.191534201033043,16.7079158951782,-0.4201093574690042],
"2606/slow_freq_15_55/fast/mean28":[40.438848148215484,18.30041433983473,11.878780771758125,-0.12114641443182758,40.31596608600559,18.436115767971536,12.080422137819914,-0.5042807091509963],
"2606/slow_freq_15_55/fast/lightgbm":[37.70836852606674,16.65188767639118,9.762879735906669,3.498674987709681,37.59415052014253,16.815363076878413,10.014193373865087,3.1016550938858862],
"2606/slow_freq_15_55/fast/blend":[38.862052209485995,17.47917223912675,10.390550144961198,0.5018816698431348,38.75361168395424,17.61998273328933,10.628204811965203,0.11635744555339468],
"2606/variability_low/all/mean28":[42.77150222025998,18.90780173388869,12.330339178165264,-0.36918547788113026,42.69865264170838,18.98882467508687,12.440117319320098,-0.5986246102646892],
"2606/variability_low/all/lightgbm":[38.69401920791312,19.28145687849245,13.098723981476143,2.8889098787279957,38.620499068358114,19.363007899510663,13.194171378411989,2.651967700470237],
"2606/variability_low/all/blend":[41.08480064432103,18.554437159016253,11.585560644374803,0.11655470964029525,41.016290434892625,18.621657599351742,11.705428088354179,-0.11400303055273818],
"2606/variability_low/slow/mean28":[141.7795155445356,58.14419225634179,37.583444592790386,-2.87049399198932,141.7795155445356,58.14419225634179,37.583444592790386,-2.87049399198932],
"2606/variability_low/slow/lightgbm":[105.3878821645037,87.85230713990083,84.76743229151313,-81.86655250315259,105.3878821645037,87.85230713990083,84.76743229151313,-81.86655250315259],
"2606/variability_low/slow/blend":[138.87266378265892,62.192159704974465,43.15422467166005,-10.061711856709787,138.87266378265892,62.192159704974465,43.15422467166005,-10.061711856709787],
"2606/variability_low/medium/mean28":[58.47120508616205,24.118129897362323,16.33925615274252,-0.9698156936320491,58.47120508616205,24.118129897362323,16.33925615274252,-0.9698156936320491],
"2606/variability_low/medium/lightgbm":[56.26477140269163,26.039462973586524,17.53648740187108,9.893937699354904,56.26477140269163,26.039462973586524,17.53648740187108,9.893937699354904],
"2606/variability_low/medium/blend":[57.841286119890405,24.381731629571277,16.112104368741413,0.11563533373373194,57.841286119890405,24.381731629571277,16.112104368741413,0.11563533373373194],
"2606/variability_low/fast/mean28":[33.5331690682202,15.568897183763207,9.972554969412652,-0.07080267721300701,33.46301539689169,15.68956643167829,10.129264701539448,-0.38382841207764334],
"2606/variability_low/fast/lightgbm":[30.242427046993775,14.19420276022476,8.618073158397818,4.284202468353368,30.16889680868977,14.321066982316266,8.76193954274046,3.9575347877656335],
"2606/variability_low/fast/blend":[31.5620175498578,14.830638487089299,8.792614454378526,0.5524027413063647,31.49865747117099,14.93373876636305,8.96441113993549,0.23742483090815023],
"2606/variability_high/all/mean28":[61.22558655639011,25.638106901106777,16.55974227459987,-0.2225303959176607,60.862707796248564,25.754253795863416,16.78984357963823,-0.7358017599876137],
"2606/variability_high/all/lightgbm":[58.628450884031494,25.407462036870285,16.084087313089572,-2.840274816914002,58.307672088546155,25.52036810211447,16.32585668786567,-3.340080082323779],
"2606/variability_high/all/blend":[60.43176082501489,25.410950381423937,15.875042416366401,0.09273361707386737,60.09683565091266,25.538578513953663,16.110036219129448,-0.4221595158245835],
"2606/variability_high/slow/mean28":[146.6366395770097,63.26250856751199,40.16449623029472,-3.564084989718988,146.6366395770097,63.26250856751199,40.16449623029472,-3.564084989718988],
"2606/variability_high/slow/lightgbm":[103.98952600553612,91.17212583003183,89.40932127014969,-89.32198098685126,103.98952600553612,91.17212583003183,89.40932127014969,-89.32198098685126],
"2606/variability_high/slow/blend":[142.88937277628398,64.67740973680743,42.85211682806314,-10.627643969800028,142.88937277628398,64.67740973680743,42.85211682806314,-10.627643969800028],
"2606/variability_high/medium/mean28":[73.83969498944657,29.403177881708757,18.918824649839554,-0.3718464328826288,73.81286706581503,29.44699185057373,18.969145443123633,-0.4336778962189017],
"2606/variability_high/medium/lightgbm":[73.58357682327387,30.266493837779652,18.156037775893328,-4.5779457914777675,73.5523346400281,30.293502597804434,18.176310126764925,-4.637166855353967],
"2606/variability_high/medium/blend":[73.77081928051369,29.9961868230629,19.00160115712122,-0.8675606716680478,73.73949062199232,30.024516470099574,19.001118369057938,-0.9290844836459115],
"2606/variability_high/fast/mean28":[53.65268324355492,22.875372884909943,14.827435142952726,-0.03637563105077455,53.21698686510369,23.037323929182296,15.135469314427365,-0.7155376031108998],
"2606/variability_high/fast/lightgbm":[51.965114952907896,21.129364596148392,12.38460271259357,1.2970995558605771,51.58139858316012,21.30233420208294,12.731471280702355,0.6088778318821604],
"2606/variability_high/fast/blend":[52.74922207370824,22.317806577113558,13.757528814922962,0.8439319401969089,52.353550324888616,22.5023682928916,14.090832024906458,0.15878907828927866],
"2606/weekly_phase_diverse/all/mean28":[48.890103686669015,21.3940611401562,14.028585489704065,-0.07316515890583794,48.75914874071981,21.458825611325032,14.196762037351764,-0.3221922650625719],
"2606/weekly_phase_diverse/all/lightgbm":[45.41551100528421,20.988243962857883,13.64833095197956,0.919335773104233,45.306293512878085,21.057689764955224,13.771138341844157,0.66783526092649],
"2606/weekly_phase_diverse/all/blend":[47.60954350608925,21.005745826356424,13.231386481467386,0.34838146861464536,47.49075554341923,21.06846208144771,13.40465495836132,0.09830382846543086],
"2606/weekly_phase_diverse/slow/mean28":[145.09081983308786,60.79037800687285,36.76975945017182,-1.7182130584192472,145.09081983308786,60.79037800687285,36.76975945017182,-1.7182130584192472],
"2606/weekly_phase_diverse/slow/lightgbm":[106.66017955113485,86.98294349862259,83.0712551978084,-81.46547633563347,106.66017955113485,86.98294349862259,83.0712551978084,-81.46547633563347],
"2606/weekly_phase_diverse/slow/blend":[142.62349354396997,64.68655486509097,42.19443164625302,-6.366334610215691,142.62349354396997,64.68655486509097,42.19443164625302,-6.366334610215691],
"2606/weekly_phase_diverse/medium/mean28":[63.2834807895189,25.501187742890938,17.144248640804683,-0.5953623361262682,63.280375954794565,25.507851321804814,17.151659709799244,-0.6042536275094412],
"2606/weekly_phase_diverse/medium/lightgbm":[61.70409373787907,26.42790147543849,17.05014438436328,4.582592338899678,61.7018007768941,26.434482164036393,17.039674782897773,4.573237903091189],
"2606/weekly_phase_diverse/medium/blend":[62.85385959928918,25.863315841876283,16.7582151427827,-0.3789559996501091,62.850417100853726,25.86994703008363,16.761034446567514,-0.38786664759289535],
"2606/weekly_phase_diverse/fast/mean28":[40.29316658666907,18.444315173728285,12.087948696783485,0.16202505019008814,40.144559901081145,18.540055928596765,12.320709320253686,-0.1745485617224995],
"2606/weekly_phase_diverse/fast/lightgbm":[37.66646651411641,16.507067348260588,9.67555458937888,3.1742748115974626,37.54425696551042,16.614308309088564,9.859135054556099,2.8275791620995556],
"2606/weekly_phase_diverse/fast/blend":[38.79013934267995,17.63817189770749,10.900749064483355,0.8598626233214807,38.658908237264804,17.73252043872216,11.143194434411337,0.5209440736702692],
"2606/annual_phase_diverse/all/mean28":[48.69722579142636,20.683359113204727,13.367906194754775,0.7012676310282083,48.31626086471211,20.80449183642369,13.598548393467814,-0.020442735288610542],
"2606/annual_phase_diverse/all/lightgbm":[45.54928603110754,20.570784803085918,13.120111138694623,-2.147330670436511,45.199576637232994,20.710099398084527,13.368174297839792,-2.8486255745451254],
"2606/annual_phase_diverse/all/blend":[47.6392734166545,20.656010868179077,13.047317690735516,1.1347176896474922,47.25469432684006,20.721832982310193,13.279366158187674,0.4099008539887738],
"2606/annual_phase_diverse/slow/mean28":[138.7015321407173,56.23127621330138,36.069502696225285,-2.9958058717795097,138.7015321407173,56.23127621330138,36.069502696225285,-2.9958058717795097],
"2606/annual_phase_diverse/slow/lightgbm":[105.83179977697333,84.73940461541869,80.49293404374146,-78.1560372882444,105.83179977697333,84.73940461541869,80.49293404374146,-78.1560372882444],
"2606/annual_phase_diverse/slow/blend":[138.59712344854066,59.78523554759457,40.94015925953626,-0.6344080073917299,138.59712344854066,59.78523554759457,40.94015925953626,-0.6344080073917299],
"2606/annual_phase_diverse/medium/mean28":[62.83644225682544,25.355289599694682,16.64113251876897,0.6802029851458281,62.7804587292672,25.37217422830838,16.80302881715062,0.3489915334575523],
"2606/annual_phase_diverse/medium/lightgbm":[61.573062349412304,25.691899457069855,16.299138629613445,1.521087244790388,61.527482386948215,25.81885618146849,16.486660817311098,1.187109504516264],
"2606/annual_phase_diverse/medium/blend":[62.30521932022266,25.550638414759838,16.683509643824458,0.8568610449909203,62.25251815146009,25.577096909266068,16.877361533787,0.5250684346367017],
"2606/annual_phase_diverse/fast/mean28":[40.304969321091704,17.660690056255113,11.344907792625934,0.8669233616179118,39.86262876418356,17.84157910505277,11.621437355359589,-0.011210388702793483],
"2606/annual_phase_diverse/fast/lightgbm":[37.83168881085845,16.17416605634202,9.207081342652675,-0.05375273693046236,37.4207242340844,16.356264829955524,9.515716448313873,-0.9238712060439631],
"2606/annual_phase_diverse/fast/blend":[39.03751613537961,17.408155213147385,10.68505517349025,1.299655518747173,38.590485576799004,17.512458905792776,10.955904235436385,0.4177544609746287],
"2606/spikes_none/all/mean28":[47.32931833715055,19.75371649892115,12.979815275540997,-0.4191102212549127,47.25661778466987,19.715716472799574,12.986232665822126,-0.48567211661782395],
"2606/spikes_none/all/lightgbm":[43.900067137254474,20.040618580641414,13.601447751724683,3.361495794065148,43.825965156556364,20.002447268486776,13.603137240699985,3.2924068646241196],
"2606/spikes_none/all/blend":[46.092353110200804,19.404538227296875,12.430682289484174,-0.1841744019275362,46.018280962392105,19.35935360728792,12.449431042384994,-0.2508933331781345],
"2606/spikes_none/slow/mean28":[144.2284508740205,59.07172995780591,38.25597749648382,-1.9690576652601988,144.2284508740205,59.07172995780591,38.25597749648382,-1.9690576652601988],
"2606/spikes_none/slow/lightgbm":[106.26239886612416,86.3241992025511,83.43465515164392,-79.61808720120153,106.26239886612416,86.3241992025511,83.43465515164392,-79.61808720120153],
"2606/spikes_none/slow/blend":[142.0326402551916,63.51338099938415,45.7563095932092,-4.835452298974981,142.0326402551916,63.51338099938415,45.7563095932092,-4.835452298974981],
"2606/spikes_none/medium/mean28":[62.23477523774204,24.01260893751159,15.325421843129984,0.472835156684591,62.23477523774204,24.01260893751159,15.325421843129984,0.472835156684591],
"2606/spikes_none/medium/lightgbm":[60.790109159258634,25.487410811573245,16.501036393895347,8.003582723978028,60.790109159258634,25.487410811573245,16.501036393895347,8.003582723978028],
"2606/spikes_none/medium/blend":[61.951766445622496,24.20623371107488,15.657817021911196,0.21860774822487256,61.951766445622496,24.20623371107488,15.657817021911196,0.21860774822487256],
"2606/spikes_none/fast/mean28":[38.58387105992483,16.770423813688115,11.185901712865011,-0.6363543579044911,38.49313072169379,16.721553953043564,11.196239349590243,-0.7264998953614697],
"2606/spikes_none/fast/lightgbm":[35.966172501565396,15.558813236396231,9.776561726441637,5.35122652411667,35.87279377967162,15.511070387422388,9.782324869153966,5.255648882259847],
"2606/spikes_none/fast/blend":[37.085448380828666,16.05019680224231,10.022969197423631,-0.11769006149408529,36.99308361569956,15.991912116184409,10.050600709506984,-0.2083061460154105],
"2606/spikes_high/all/mean28":[53.05005989651126,25.057077316191876,16.461553919686835,0.4729790168093884,52.480150490313335,25.006689793192454,16.618928976202305,-0.5559211414016907],
"2606/spikes_high/all/lightgbm":[49.1049441587903,24.058433868787606,14.445118521319143,-3.143615409160358,48.6218994585542,24.110132086957105,15.013199838151502,-4.135479593983577],
"2606/spikes_high/all/blend":[51.5284122322052,24.316534313501222,14.837173320378074,0.5626592058733035,50.9694614898331,24.275717397665925,15.10308867311977,-0.467159328219721],
"2606/spikes_high/slow/mean28":[144.90187129164767,61.853035143769965,40.447284345047926,0.06389776357827329,144.90187129164767,61.853035143769965,40.447284345047926,0.06389776357827329],
"2606/spikes_high/slow/lightgbm":[106.1100899570582,85.59146529208834,81.89877070956472,-80.08684077586867,106.1100899570582,85.59146529208834,81.89877070956472,-80.08684077586867],
"2606/spikes_high/slow/blend":[142.35808431124104,64.23155588014323,44.04319100279279,-3.7842436267917265,142.35808431124104,64.23155588014323,44.04319100279279,-3.7842436267917265],
"2606/spikes_high/medium/mean28":[66.43938704692953,29.94419354800623,20.226626192643597,-0.5454736511512315,66.169123444701,29.985700920519403,20.159591172792492,-0.9967936964636639],
"2606/spikes_high/medium/lightgbm":[64.53292766779929,29.334799228395728,17.333486903551417,-0.42076885651971846,64.27723867582444,29.38953357941736,17.453160991110213,-0.8726548064282511],
"2606/spikes_high/medium/blend":[65.64150589650383,29.766097842316814,19.057189579869345,-1.165141496959422,65.3727278173752,29.827754704191005,18.992559881223706,-1.6136495182190944],
"2606/spikes_high/fast/mean28":[44.8664299031274,21.93286524443206,14.237635809811124,0.819523544359357,44.259530926524064,21.882827513581674,14.49583286018154,-0.44015337844916713],
"2606/spikes_high/fast/lightgbm":[41.72385116293231,19.770575880819834,10.68119598529886,-0.7963428172480365,41.21761300268227,19.869333914665802,11.459496590471133,-2.035830499971888],
"2606/spikes_high/fast/blend":[43.153585483419405,20.87956895424764,12.247120677468516,1.3038150405549178,42.56247357111765,20.83919307386676,12.656318119921846,0.0380871982397015],
"2606/spike_multiplier_wider/all/mean28":[49.76457510683161,22.225932167869473,14.536332735678064,-0.20788780095132872,49.495593097627975,22.380073160033387,14.782120629020831,-0.7058462464028211],
"2606/spike_multiplier_wider/all/lightgbm":[46.13289538874976,21.748089726217103,13.92200639142561,0.3804016345619803,45.88471288895757,21.88989581413941,14.22176666480285,-0.12049235044597952],
"2606/spike_multiplier_wider/all/blend":[48.42884338896861,21.817747321303802,13.508810273240458,0.09434290368177631,48.17123689392062,21.938143693602353,13.791320092155694,-0.4051236602825963],
"2606/spike_multiplier_wider/slow/mean28":[143.5867895545315,60.719086021505376,39.784946236559136,-2.95698924731183,143.5867895545315,60.719086021505376,39.784946236559136,-2.95698924731183],
"2606/spike_multiplier_wider/slow/lightgbm":[105.62213688654043,87.04647268968135,82.79932233093845,-81.40669974554622,105.62213688654043,87.04647268968135,82.79932233093845,-81.40669974554622],
"2606/spike_multiplier_wider/slow/blend":[140.6315865557582,63.00535125833426,43.01841287569885,-8.112614540338777,140.6315865557582,63.00535125833426,43.01841287569885,-8.112614540338777],
"2606/spike_multiplier_wider/medium/mean28":[63.92266220941389,27.15293281782832,18.364655208084184,-0.649840090506048,63.90758125189289,27.172281308447754,18.386337902584028,-0.6762279151832045],
"2606/spike_multiplier_wider/medium/lightgbm":[62.327957684936756,27.244154490804934,17.0216590022211,3.405867233708227,62.31615949992545,27.263478752560367,17.04369840222051,3.3784021959303496],
"2606/spike_multiplier_wider/medium/blend":[63.44752899138058,27.183478375504844,17.451394656226476,-0.48180396977526685,63.4332991317293,27.20281875309435,17.47331991660995,-0.5082364255601871],
"2606/spike_multiplier_wider/fast/mean28":[41.27493414242134,19.02507310580049,12.24584191337052,0.04954468022103563,40.9696285053462,19.24957695644577,12.588229808248366,-0.6209455949913484],
"2606/spike_multiplier_wider/fast/lightgbm":[38.439431424659254,17.234381903012643,10.024435141876404,2.861852176234551,38.155860144144675,17.450868791549137,10.450940460901785,2.1725149903939296],
"2606/spike_multiplier_wider/fast/blend":[39.73203310280753,18.362792402312433,11.002008154940873,0.6249530400855496,39.44324248966136,18.543073871749467,11.395698588548017,-0.04939338170699334],
"2606/noise_floor_zero/all/mean28":[48.85964358209899,21.3421942404104,13.918269791302322,-0.22632084017183726,48.74535257448306,21.43354299156329,14.061014032762492,-0.5081968825821502],
"2606/noise_floor_zero/all/lightgbm":[45.39138004480714,21.063901130173385,13.582768575639093,1.1509294954948301,45.28555434976643,21.17183391144547,13.757065862806755,0.865162508325388],
"2606/noise_floor_zero/all/blend":[47.515272500021275,20.873134064315956,12.88158354165813,-0.007724203853604863,47.410960850879064,20.967250604541196,13.049575404948236,-0.2902178154990953],
"2606/noise_floor_zero/slow/mean28":[142.54614767255214,60.46348314606742,40.098314606741575,-2.4578651685393282,142.54614767255214,60.46348314606742,40.098314606741575,-2.4578651685393282],
"2606/noise_floor_zero/slow/lightgbm":[105.60936131289525,86.484595321903,83.15160716217122,-81.5317117696227,105.60936131289525,86.484595321903,83.15160716217122,-81.5317117696227],
"2606/noise_floor_zero/slow/blend":[139.4635490597892,62.719777983295415,44.20052251447336,-9.31969423509204,139.4635490597892,62.719777983295415,44.20052251447336,-9.31969423509204],
"2606/noise_floor_zero/medium/mean28":[63.34806268097816,25.90254563302558,16.98238352966147,-0.27194099543669753,63.34806268097816,25.90254563302558,16.98238352966147,-0.27194099543669753],
"2606/noise_floor_zero/medium/lightgbm":[61.83126296907681,26.572255278962217,16.703438059532147,4.3236389954464,61.83126296907681,26.572255278962217,16.703438059532147,4.3236389954464],
"2606/noise_floor_zero/medium/blend":[62.95494398323016,26.191534201033043,16.7079158951782,-0.4201093574690042,62.95494398323016,26.191534201033043,16.7079158951782,-0.4201093574690042],
"2606/noise_floor_zero/fast/mean28":[40.438848148215484,18.30041433983473,11.878780771758125,-0.12114641443182758,40.31596608600559,18.436115767971536,12.080422137819914,-0.5042807091509963],
"2606/noise_floor_zero/fast/lightgbm":[37.70836852606674,16.65188767639118,9.762879735906669,3.498674987709681,37.59415052014253,16.815363076878413,10.014193373865087,3.1016550938858862],
"2606/noise_floor_zero/fast/blend":[38.862052209485995,17.47917223912675,10.390550144961198,0.5018816698431348,38.75361168395424,17.61998273328933,10.628204811965203,0.11635744555339468],
"2606/noise_laplace/all/mean28":[47.124854257698594,20.974600454633055,13.714248342338536,-0.28928562859559886,46.952955222985636,21.047837512943136,13.84458826561239,-0.5987914083826755],
"2606/noise_laplace/all/lightgbm":[42.87479805119124,20.756090837272136,13.471075926568831,2.2192754940473916,42.69033953486676,20.842131839713417,13.609116484343074,1.901983046886585],
"2606/noise_laplace/all/blend":[45.38194707658445,20.3760909712747,12.513659908423849,0.07231244660295656,45.206846789476096,20.438115740062006,12.681932803478068,-0.23831574710863557],
"2606/noise_laplace/slow/mean28":[141.67140959969643,58.56573705179283,38.114209827357236,-3.1872509960159374,141.67140959969643,58.56573705179283,38.114209827357236,-3.1872509960159374],
"2606/noise_laplace/slow/lightgbm":[105.70515514410056,86.08862885025809,82.42193120879233,-79.80505530682986,105.70515514410056,86.08862885025809,82.42193120879233,-79.80505530682986],
"2606/noise_laplace/slow/blend":[138.12994256359124,60.07278416125288,40.38748613206522,-9.671069518335328,138.12994256359124,60.07278416125288,40.38748613206522,-9.671069518335328],
"2606/noise_laplace/medium/mean28":[62.042117741253286,25.699828694214226,17.26722712374615,-0.7089881076156802,62.02533346345161,25.713069391230313,17.281970556496084,-0.7266823091468901],
"2606/noise_laplace/medium/lightgbm":[59.79925977378386,26.906572519550025,17.514097325649317,7.378114283227127,59.77321874316375,26.91655289401504,17.493155670597076,7.358978915806076],
"2606/noise_laplace/medium/blend":[61.366050535187824,26.125943114602528,16.99138763364854,-0.02314405948177493,61.34338120853718,26.13910787569767,16.97053912832311,-0.040960482174552074],
"2606/noise_laplace/fast/mean28":[38.305924522060714,17.853435568461475,11.533119921720957,-0.030963663088015618,38.1132394833526,17.961628399016767,11.714693118543087,-0.44758397725256244],
"2606/noise_laplace/fast/lightgbm":[34.77447627327364,15.99023770271662,9.223318391577351,4.088014096015601,34.56453606869651,16.123665817818274,9.435310151954301,3.6542279686061296],
"2606/noise_laplace/fast/blend":[36.29932719067598,16.83733589399893,9.88818120041411,0.5205459686087024,36.1051965748377,16.931976614369486,10.134500146868533,0.10162724161112695],
"2026123101/baseline/all/mean28":[47.20256404428376,20.806216418650898,13.40855325438285,-1.0696116342755517,47.09369415666979,20.748472442436682,13.404431560426517,-1.324856216642832],
"2026123101/baseline/all/lightgbm":[44.25055537263269,20.414267380779094,12.748338435633062,0.1622761091696011,44.12857782348101,20.379361838523142,12.795023436549371,-0.09614679563018239],
"2026123101/baseline/all/blend":[45.99873107350782,20.265715006989737,12.996722464632441,-0.5102391560001693,45.883058480856214,20.2187101574271,13.016768148895355,-0.7669269429981374],
"2026123101/baseline/slow/mean28":[140.67280319897205,60.651055801090685,38.843658732004855,-0.7934661807655544,139.83877442524056,61.45793777372724,40.09771904508746,-2.82777651198704],
"2026123101/baseline/slow/lightgbm":[108.265953515416,83.66884596489045,79.47938842196096,-72.3788310459778,108.09645344332955,84.00372950628025,79.90018018364324,-72.94522548796049],
"2026123101/baseline/slow/blend":[139.0959677362917,67.18022492038892,50.214586769352664,-4.223123732059135,138.29427325092686,67.85322099174117,51.235476992810916,-6.187106157239057],
"2026123101/baseline/medium/mean28":[60.432053366546526,25.02087565996673,15.594282370422968,0.7531675115555818,60.39568211899386,25.031962479828305,15.616752612049442,0.7263452999543157],
"2026123101/baseline/medium/lightgbm":[58.602023312129134,25.37295737538435,15.68368179960956,6.960408595895002,58.56143174380804,25.339580955815077,15.654941892053358,6.9319339108486195],
"2026123101/baseline/medium/blend":[59.52680970910916,24.631067726326652,15.32785631134169,2.363140750878727,59.48706939118366,24.6111239376693,15.325246106144103,2.3358899369420305],
"2026123101/baseline/fast/mean28":[39.42778852328589,17.93298146487046,11.730633303541035,-1.6446747226818754,39.267700657263106,17.79361666552546,11.651090402890679,-1.898028898283868],
"2026123101/baseline/fast/lightgbm":[37.2881480056077,16.389089827335102,9.212562487257678,0.914065931629018,37.10707083948441,16.296846242483145,9.221548006425708,0.6541206779412749],
"2026123101/baseline/fast/blend":[38.1462206595715,17.067502016112474,10.809905786087182,-1.253437530454951,37.977183051800715,16.952586068855606,10.77166760250479,-1.5077994966978874],
"2026123101/slow_base_higher/all/mean28":[48.69964887593436,21.26069467531503,13.638664366622423,-0.89310548581223,48.55917260546681,21.15640422814103,13.582717828044549,-1.083627677890319],
"2026123101/slow_base_higher/all/lightgbm":[45.736160282809806,21.412723311977583,13.676732944018049,-1.056680543670999,45.581163852222964,21.329433989850077,13.668615665704603,-1.2468882805464976],
"2026123101/slow_base_higher/all/blend":[47.52955181575219,20.829455569000913,13.327404194352942,-0.44333443188093713,47.38165860990823,20.735110210501237,13.294595805362372,-0.6347212597399001],
"2026123101/slow_base_higher/slow/mean28":[124.82122993802639,50.46347793845013,31.21987393400074,2.3730070448646643,124.82122993802639,50.46347793845013,31.21987393400074,2.3730070448646643],
"2026123101/slow_base_higher/slow/lightgbm":[106.00458370783409,72.6675303626548,65.54050397778519,-61.142611746607805,106.00458370783409,72.6675303626548,65.54050397778519,-61.142611746607805],
"2026123101/slow_base_higher/slow/blend":[124.04915878501625,55.719564153947815,38.94654157442786,-1.2337003299430174,124.04915878501625,55.719564153947815,38.94654157442786,-1.2337003299430174],
"2026123101/slow_base_higher/medium/mean28":[60.432053366546526,25.02087565996673,15.594282370422968,0.7531675115555818,60.39568211899386,25.031962479828305,15.616752612049442,0.7263452999543157],
"2026123101/slow_base_higher/medium/lightgbm":[58.602023312129134,25.37295737538435,15.68368179960956,6.960408595895002,58.56143174380804,25.339580955815077,15.654941892053358,6.9319339108486195],
"2026123101/slow_base_higher/medium/blend":[59.52680970910916,24.631067726326652,15.32785631134169,2.363140750878727,59.48706939118366,24.6111239376693,15.325246106144103,2.3358899369420305],
"2026123101/slow_base_higher/fast/mean28":[39.42778852328589,17.93298146487046,11.730633303541035,-1.6446747226818754,39.267700657263106,17.79361666552546,11.651090402890679,-1.898028898283868],
"2026123101/slow_base_higher/fast/lightgbm":[37.2881480056077,16.389089827335102,9.212562487257678,0.914065931629018,37.10707083948441,16.296846242483145,9.221548006425708,0.6541206779412749],
"2026123101/slow_base_higher/fast/blend":[38.1462206595715,17.067502016112474,10.809905786087182,-1.253437530454951,37.977183051800715,16.952586068855606,10.77166760250479,-1.5077994966978874],
"2026123101/slow_freq_05_25/all/mean28":[45.867458201577946,20.52499158978511,13.168570341577928,-1.0781515322752482,45.74101560810818,20.43894545826863,13.134453149161256,-1.3033461376446547],
"2026123101/slow_freq_05_25/all/lightgbm":[42.980261475680486,19.43455360560927,11.751860787504798,1.1852340804975339,42.83927987159433,19.37322539055826,11.770990687749096,0.9548869002646132],
"2026123101/slow_freq_05_25/all/blend":[44.59038392786773,19.766439033080882,12.416753641933326,-0.5331605430623506,44.45675455935755,19.69163917375508,12.407885049519285,-0.7595958150048826],
"2026123101/slow_freq_05_25/slow/mean28":[174.63369963369962,100.54945054945055,58.97435897435897,-1.098901098901107,172.8980322003578,100.53667262969589,59.92844364937388,-3.398926654740616],
"2026123101/slow_freq_05_25/slow/lightgbm":[100.0989010989011,99.9230769230769,99.9010989010989,-99.9010989010989,100.09660107334525,99.92486583184257,99.90339892665475,-99.90339892665475],
"2026123101/slow_freq_05_25/slow/blend":[165.98394031611045,99.31039999555215,59.46724005866134,-12.27874404200801,164.4494300762009,99.32643720495791,60.409862382878515,-14.318773250333404],
"2026123101/slow_freq_05_25/medium/mean28":[60.432053366546526,25.02087565996673,15.594282370422968,0.7531675115555818,60.39568211899386,25.031962479828305,15.616752612049442,0.7263452999543157],
"2026123101/slow_freq_05_25/medium/lightgbm":[58.602023312129134,25.37295737538435,15.68368179960956,6.960408595895002,58.56143174380804,25.339580955815077,15.654941892053358,6.9319339108486195],
"2026123101/slow_freq_05_25/medium/blend":[59.52680970910916,24.631067726326652,15.32785631134169,2.363140750878727,59.48706939118366,24.6111239376693,15.325246106144103,2.3358899369420305],
"2026123101/slow_freq_05_25/fast/mean28":[39.42778852328589,17.93298146487046,11.730633303541035,-1.6446747226818754,39.267700657263106,17.79361666552546,11.651090402890679,-1.898028898283868],
"2026123101/slow_freq_05_25/fast/lightgbm":[37.2881480056077,16.389089827335102,9.212562487257678,0.914065931629018,37.10707083948441,16.296846242483145,9.221548006425708,0.6541206779412749],
"2026123101/slow_freq_05_25/fast/blend":[38.1462206595715,17.067502016112474,10.809905786087182,-1.253437530454951,37.977183051800715,16.952586068855606,10.77166760250479,-1.5077994966978874],
"2026123101/slow_freq_15_55/all/mean28":[47.02654867920946,20.747919743254567,13.345633822782371,-1.0324458195908677,46.915617747566735,20.686906556781935,13.338129099715136,-1.284589884824366],
"2026123101/slow_freq_15_55/all/lightgbm":[43.94729902038629,20.29821834533609,12.661471170580132,0.10598187876159718,43.8234212565996,20.26024969792735,12.704973964337292,-0.14906260964810455],
"2026123101/slow_freq_15_55/all/blend":[45.733959950679164,20.09928292454594,12.797070589756249,-0.6195189177704206,45.616381045023545,20.049297573577753,12.814144121571394,-0.8727150153445334],
"2026123101/slow_freq_15_55/slow/mean28":[145.57698537290375,63.384499098784815,39.6011396011396,0.6686435257863802,144.59683514983055,64.17192922569266,40.90003982477101,-1.4962735392842943],
"2026123101/slow_freq_15_55/slow/lightgbm":[104.60636869474762,87.10547885214633,84.47085367366107,-83.59465764360365,104.50730700238745,87.3827803822077,84.80481380971136,-83.94746070503153],
"2026123101/slow_freq_15_55/slow/blend":[140.54423415732307,66.64219809589584,47.19031437669908,-8.884255309065379,139.6723151431871,67.35957017985506,48.32600654064103,-10.843733689515588],
"2026123101/slow_freq_15_55/medium/mean28":[60.432053366546526,25.02087565996673,15.594282370422968,0.7531675115555818,60.39568211899386,25.031962479828305,15.616752612049442,0.7263452999543157],
"2026123101/slow_freq_15_55/medium/lightgbm":[58.602023312129134,25.37295737538435,15.68368179960956,6.960408595895002,58.56143174380804,25.339580955815077,15.654941892053358,6.9319339108486195],
"2026123101/slow_freq_15_55/medium/blend":[59.52680970910916,24.631067726326652,15.32785631134169,2.363140750878727,59.48706939118366,24.6111239376693,15.325246106144103,2.3358899369420305],
"2026123101/slow_freq_15_55/fast/mean28":[39.42778852328589,17.93298146487046,11.730633303541035,-1.6446747226818754,39.267700657263106,17.79361666552546,11.651090402890679,-1.898028898283868],
"2026123101/slow_freq_15_55/fast/lightgbm":[37.2881480056077,16.389089827335102,9.212562487257678,0.914065931629018,37.10707083948441,16.296846242483145,9.221548006425708,0.6541206779412749],
"2026123101/slow_freq_15_55/fast/blend":[38.1462206595715,17.067502016112474,10.809905786087182,-1.253437530454951,37.977183051800715,16.952586068855606,10.77166760250479,-1.5077994966978874],
"2026123101/variability_low/all/mean28":[40.88091229336666,18.52907428814286,12.359789505029397,-1.093805290816077,40.802379124663744,18.507536530203684,12.360337701850744,-1.3010925177530797],
"2026123101/variability_low/all/lightgbm":[37.20664997436903,18.30659766191757,11.7527712161864,2.081450579486897,37.1238686388389,18.266541565929995,11.780040506391925,1.8675086633658058],
"2026123101/variability_low/all/blend":[39.25021966445702,17.838736695761863,11.4541142968225,-0.5667932324711359,39.16798019554777,17.807243797229173,11.47244079792966,-0.7751849692768876],
"2026123101/variability_low/slow/mean28":[139.12543661847283,59.13158980707726,37.9268544310327,0.8795006705870188,138.32477966175102,59.96791470870597,39.197109797382645,-1.1848820170784722],
"2026123101/variability_low/slow/lightgbm":[106.9031639432166,81.4525706059315,77.7338564495684,-74.73300126732599,106.76189865106346,81.83212236706522,78.18950740899061,-75.25006126867675],
"2026123101/variability_low/slow/blend":[135.6139711535325,61.75005316256319,43.743401098037545,-8.273309529644617,134.8851722895448,62.532794230177856,44.89462754214319,-10.150390507892002],
"2026123101/variability_low/medium/mean28":[55.20952380952381,23.191111111111113,14.577777777777778,0.5511111111111122,55.202712139873285,23.197937961070128,14.585370189316505,0.5421740289752033],
"2026123101/variability_low/medium/lightgbm":[52.29886334444039,23.940728452309408,15.621860158049103,10.966577701074579,52.28976968737769,23.94748867553825,15.629359770513947,10.956714881973959],
"2026123101/variability_low/medium/blend":[54.028666782521604,22.606981518871823,14.2569940983851,1.5612439548016794,54.02111975685897,22.613860286846325,14.2646150214943,1.5522170910602517],
"2026123101/variability_low/fast/mean28":[32.566804515287615,15.48280736448077,10.663646443111196,-1.6807342696167402,32.43031329959327,15.390442431865475,10.593159124109741,-1.875057120438547],
"2026123101/variability_low/fast/lightgbm":[29.78382646108224,14.06913063934937,7.9494846691365355,2.3660690225422067,29.637500506443523,13.9539478251008,7.9186946138380145,2.1637478781346458],
"2026123101/variability_low/fast/blend":[30.871203870619826,14.628917274293817,9.311478391381344,-0.9208890311915494,30.72871266654307,14.522857757003381,9.2650873719135,-1.1167136761105483],
"2026123101/variability_high/all/mean28":[59.298920493802896,25.08807320433748,16.233463007978298,-0.8143978954068565,59.0318158139018,25.033187446947014,16.276558031762484,-1.290568814234757],
"2026123101/variability_high/all/lightgbm":[56.89653018067875,24.53718997295329,15.35346629465593,-3.5866056093721794,56.64779602013925,24.520858803183152,15.42766303840996,-4.049467694394256],
"2026123101/variability_high/all/blend":[58.49577240788558,24.696642814786635,16.198132409689123,-0.4320789702157053,58.24187492581517,24.634360567037415,16.21308011473702,-0.9100853283617195],
"2026123101/variability_high/slow/mean28":[145.44023684648687,64.6209693084693,41.25449203574203,-0.6489170551670567,144.49224859516934,65.3590575704623,42.48005896128288,-2.7216100234180916],
"2026123101/variability_high/slow/lightgbm":[106.35667520891047,89.35244914673855,86.19390518947954,-83.56288848967482,106.22406028800135,89.5745816402002,86.48193220221641,-83.90580458516143],
"2026123101/variability_high/slow/blend":[142.40295164402204,67.64174488979359,47.19191381362746,-7.369747905198616,141.51832817439708,68.31681279890776,48.29361241278683,-9.302228825117977],
"2026123101/variability_high/medium/mean28":[71.9945279659288,29.16876965778016,18.329808858540435,0.7557691113168209,71.90684444100046,29.21577712234389,18.44498938372892,0.613671949061989],
"2026123101/variability_high/medium/lightgbm":[71.1918001462577,28.675619450907114,17.556535515660382,-0.6419771751994967,71.0870847700093,28.641665871741978,17.57554031181247,-0.7821030778171086],
"2026123101/variability_high/medium/blend":[71.71745582206854,29.027121170124143,18.826203074741844,2.6313588740212484,71.63146297017705,29.02240034061209,18.893911774899404,2.486616543304251],
"2026123101/variability_high/fast/mean28":[52.05532731139051,22.30412435636836,14.622011887428851,-1.3067863938284459,51.721549937790236,22.1673448424408,14.583758292017176,-1.8218194720080756],
"2026123101/variability_high/fast/lightgbm":[50.56890729434557,20.762759577531746,11.946310306440873,-1.4213894682595085,50.257700377487005,20.707589352421287,11.988227652339477,-1.935824487342303],
"2026123101/variability_high/fast/blend":[51.175287168438615,21.704110218906074,14.192322115122801,-1.1134300488196538,50.85830197151133,21.573975767607266,14.132577814532144,-1.6294721620678227],
"2026123101/weekly_phase_diverse/all/mean28":[47.25348219127627,20.741465134315728,13.458511305338885,-1.35718092923511,47.17009085864411,20.692013716773335,13.439831125070897,-1.5536925522086014],
"2026123101/weekly_phase_diverse/all/lightgbm":[44.09367325190399,20.141802328415228,12.421838529157936,-0.05364565655462127,44.00811215825007,20.13112624955489,12.450471835587313,-0.2527541216951422],
"2026123101/weekly_phase_diverse/all/blend":[45.95570677348546,20.13222461740254,12.704134809711551,-0.8867412048081548,45.8703309308319,20.08896104930309,12.722908951744927,-1.08419001585706],
"2026123101/weekly_phase_diverse/slow/mean28":[142.19128329297823,62.25282485875706,39.40677966101695,1.694915254237285,141.28739263500842,63.06150656530753,40.704906703524536,-0.4837595024188007],
"2026123101/weekly_phase_diverse/slow/lightgbm":[106.0710183949152,84.06267155332046,79.21265444433216,-77.27750229630693,105.94095511209393,84.40410706254441,79.65799495036237,-77.7643007958332],
"2026123101/weekly_phase_diverse/slow/blend":[138.05491425580522,64.2135767811382,44.974802127687894,-6.15164749063571,137.23963965875618,64.980252053968,46.15364188860128,-8.16222035020053],
"2026123101/weekly_phase_diverse/medium/mean28":[60.38912496065471,24.950326565942714,15.0308860560277,-0.12492130941139477,60.32707990152917,24.912756691930362,15.012730150304247,-0.18677440600823794],
"2026123101/weekly_phase_diverse/medium/lightgbm":[58.52254735402852,24.759663579975733,14.52322083587009,6.31473754863788,58.44004191452995,24.747129112808803,14.571022168813634,6.248896341627311],
"2026123101/weekly_phase_diverse/medium/blend":[59.612576585959886,24.45897593153543,14.538350940506088,1.2428995460437533,59.54322171073343,24.440271305766306,14.591277733695193,1.180199351686299],
"2026123101/weekly_phase_diverse/fast/mean28":[39.480287372737145,17.819128215934416,11.96044096547079,-1.8585517029845426,39.35237050570585,17.700610319686685,11.86940492403819,-2.020132442710167],
"2026123101/weekly_phase_diverse/fast/lightgbm":[37.20175992479785,16.220319451244755,9.169962381712503,0.9746292057721466,37.0728728588114,16.1474343581147,9.12424001154603,0.8083838979669075],
"2026123101/weekly_phase_diverse/fast/blend":[38.13116016664502,17.073263632648814,10.87870616623219,-1.3430343807664686,38.001712150420495,16.95693136150149,10.81602853844155,-1.5054638716742976],
"2026123101/annual_phase_diverse/all/mean28":[47.42867917719009,21.067017094147683,13.828397205149559,-0.042811552034006654,46.85991886535364,20.765201050033827,13.71290979428103,-1.0185841059308176],
"2026123101/annual_phase_diverse/all/lightgbm":[44.47928311580387,20.441405833241593,12.740794925560154,-2.639202273778275,43.935154081544866,20.27005235505801,12.984580818094448,-3.589629108724725],
"2026123101/annual_phase_diverse/all/blend":[46.19173592220951,20.54378445379523,13.041612909224854,0.4437171259547459,45.62538476775882,20.230397859777753,13.02474272704392,-0.5368048745605267],
"2026123101/annual_phase_diverse/slow/mean28":[138.3696733918393,60.10132995566814,36.66877770740975,1.3299556681443927,137.4911598302687,61.01485148514851,38.118811881188115,-0.9900990099009932],
"2026123101/annual_phase_diverse/slow/lightgbm":[106.0734187751578,81.89409352787513,77.58856308344855,-75.18393216278504,105.93436153835036,82.30864707952651,78.10169623067158,-75.75212183480049],
"2026123101/annual_phase_diverse/slow/blend":[135.95274799594736,63.41144875481694,43.1303877255285,-3.3640909283727516,135.12957245396095,64.24918167317819,44.43247662042668,-5.5766705296414445],
"2026123101/annual_phase_diverse/medium/mean28":[60.25550184861958,25.282389422424476,15.440844724578993,1.7015886243224139,59.87728532440109,25.06801188972101,15.384631660756392,1.306176592060905],
"2026123101/annual_phase_diverse/medium/lightgbm":[58.55607313301089,24.932156422898636,15.190840476653545,2.3842955222307305,58.21268690263593,24.802371495042085,15.221904660296962,1.9862291506851224],
"2026123101/annual_phase_diverse/medium/blend":[59.45039328607078,25.032805516826546,15.38417365573655,2.914522277135874,59.09651243896181,24.85403076860367,15.354599121345018,2.514394403488357],
"2026123101/annual_phase_diverse/fast/mean28":[39.80049863724775,18.198409786652128,12.418380002465483,-0.6454759296230329,39.170214428052,17.811540662333595,12.21446625757736,-1.7452870353276588],
"2026123101/annual_phase_diverse/fast/lightgbm":[37.61853382742463,16.599800264744054,9.406480863113812,-1.3499966554168628,36.99796913331653,16.37279406041547,9.680396897686263,-2.442009024972561],
"2026123101/annual_phase_diverse/fast/blend":[38.47445684647588,17.4375789057257,11.115467693452544,-0.18246504838653646,37.83916378905413,17.02577191707232,11.040688887141908,-1.287401481941209],
"2026123101/spikes_none/all/mean28":[45.331239726456104,18.714138590554658,11.965459874831653,-0.8847471492756177,45.35042329871582,18.75288780610745,12.0091698950858,-0.9576045830088759],
"2026123101/spikes_none/all/lightgbm":[42.59077791895325,18.707911436958184,12.603738339881469,2.5190179817410305,42.613372630853334,18.74666522995408,12.646979175730257,2.4436585154210206],
"2026123101/spikes_none/all/blend":[44.24574684573653,18.223800259842534,11.569034611736473,-0.5844381518160684,44.265728339843285,18.262909912274708,11.613036035447761,-0.6575163360620137],
"2026123101/spikes_none/slow/mean28":[139.49156031288595,58.28530259365994,36.023054755043226,-2.881844380403459,138.65605480556115,59.16784203102962,37.37658674188999,-4.9365303244005645],
"2026123101/spikes_none/slow/lightgbm":[107.72074176039293,83.24359112562679,78.87620883504881,-73.34271134680937,107.55739743541987,83.5980990707828,79.32311555927204,-73.90668783453555],
"2026123101/spikes_none/slow/blend":[136.86350947662044,64.32173188370666,45.27366256013753,-8.841119029423608,136.08360448064116,65.07656125147028,46.43148352148863,-10.769727230493631],
"2026123101/spikes_none/medium/mean28":[59.11084059792142,23.45153014476819,14.861645592816567,0.604727872457394,59.11084059792142,23.45153014476819,14.861645592816567,0.604727872457394],
"2026123101/spikes_none/medium/lightgbm":[57.5348267460571,24.450707694987123,16.391949296913385,9.611148364081904,57.5348267460571,24.450707694987123,16.391949296913385,9.611148364081904],
"2026123101/spikes_none/medium/blend":[58.52612651123373,23.101430366321697,14.432134635367555,2.3062999148250545,58.52612651123373,23.101430366321697,14.432134635367555,2.3062999148250545],
"2026123101/spikes_none/fast/mean28":[37.36329775618831,15.691527057289452,10.122873696306813,-1.2669837178723986,37.343831272180005,15.675131795249703,10.107267597772672,-1.2809756990925856],
"2026123101/spikes_none/fast/lightgbm":[35.404800122912484,14.392000169900331,8.824201433899141,3.3096909220466033,35.387496053952674,14.375789070732216,8.808779377123178,3.2950503559049378],
"2026123101/spikes_none/fast/blend":[36.1835670061554,14.90100115345489,9.357114741841349,-1.153909541140613,36.16426770807052,14.884717921048358,9.341617163084214,-1.167917546704195],
"2026123101/spikes_high/all/mean28":[51.560750405981885,24.467606324102203,16.057350942777227,-0.5405747639321503,51.10061370590655,24.436103078236794,16.235533955309528,-1.225867364286376],
"2026123101/spikes_high/all/lightgbm":[47.93377916301038,22.693398370268486,13.357846823096587,-4.630824156066014,47.49581383600938,22.682036780678267,13.705147520746975,-5.28793423238715],
"2026123101/spikes_high/all/blend":[50.06024360816991,23.283266664572896,14.389987603373179,-1.210561080087172,49.613072504560435,23.26400329954855,14.645308667017845,-1.8912373591253455],
"2026123101/spikes_high/slow/mean28":[140.2150736998239,62.794722041964086,41.38005624053645,-0.9301319489509006,139.29703777516085,63.6440498837455,42.71824138659902,-3.1917142253223445],
"2026123101/spikes_high/slow/lightgbm":[106.45116770387115,84.43539567426232,80.29940361637452,-77.68969637595427,106.30389944937568,84.7907068700306,80.74913187877814,-78.19899943902696],
"2026123101/spikes_high/slow/blend":[137.21023011828458,65.8975761751299,47.43233503555865,-7.303395158490642,136.3607892278228,66.6760715826729,48.63235782485471,-9.419487596216918],
"2026123101/spikes_high/medium/mean28":[63.691224193479215,29.115150410763373,18.588849991064013,-0.0994873196595223,63.39639377207851,28.988574871985882,18.69765559978952,-0.393528563751768],
"2026123101/spikes_high/medium/lightgbm":[61.46345516240949,27.233838317359773,14.914926866381236,0.6220949017865187,61.17610406111288,27.08678256257807,14.983325515761688,0.3259297953794944],
"2026123101/spikes_high/medium/blend":[62.6647407642889,27.9636444047076,17.45665803585183,0.48154647534689937,62.38217332658833,27.829809484113163,17.56879607122991,0.18579505084256706],
"2026123101/spikes_high/fast/mean28":[44.240825521503176,21.49024709126557,14.25934410621446,-0.6635072301886983,43.70962543172579,21.43574014554945,14.400334050984904,-1.4066413868948897],
"2026123101/spikes_high/fast/lightgbm":[41.369590791798004,18.82142854544836,10.215677961771306,-3.3825445228929594,40.85576939043109,18.80572011853955,10.60649669121013,-4.105337620344636],
"2026123101/spikes_high/fast/blend":[42.651245793981204,20.12565450454637,12.118068705498693,-1.4998671363138278,42.13260420484111,20.09019930818112,12.363871937129002,-2.236744502627979],
"2026123101/spike_multiplier_wider/all/mean28":[48.21524224623592,22.02625612316536,14.441218713408363,-1.0357099840380544,47.88837523950656,21.842003786028673,14.471951463826366,-1.5685456824525068],
"2026123101/spike_multiplier_wider/all/lightgbm":[45.07904877494754,21.34622656438589,13.06408494872866,-0.4116810948414091,44.75742106780858,21.168320807921134,13.224461590827236,-0.9478766402163388],
"2026123101/spike_multiplier_wider/all/blend":[46.923109405257904,21.362289319343127,13.667861666466093,-0.34726278864343263,46.5990235371937,21.14354334766061,13.747143498444009,-0.8838051699646229],
"2026123101/spike_multiplier_wider/slow/mean28":[140.90765588003157,61.761049723756905,39.76519337016574,-0.42817679558011296,140.07732456988208,62.53721244925575,40.98782138024357,-2.449255751014887],
"2026123101/spike_multiplier_wider/slow/lightgbm":[107.21774542613697,83.58887536360488,79.9517667523849,-76.31442356599217,107.07124179773095,83.9219834414749,80.35869976823636,-76.79518628116148],
"2026123101/spike_multiplier_wider/slow/blend":[138.80178865828424,66.63900780944029,48.68658386038573,-6.445425704040278,138.01420160838668,67.31615920708357,49.72812816633189,-8.344368348748526],
"2026123101/spike_multiplier_wider/medium/mean28":[60.94504628547181,26.046960704600934,16.326285219902243,0.7293096616114023,60.86382409578195,25.988422392812204,16.39114733021669,0.5878110703396041],
"2026123101/spike_multiplier_wider/medium/lightgbm":[59.19296193623273,26.16291644310951,15.661694111749624,6.452833083695726,59.10093854057691,26.075418538579942,15.746861914909589,6.303294424403441],
"2026123101/spike_multiplier_wider/medium/blend":[60.08151783898173,25.54113646324226,16.020412876195344,2.492514423104118,60.00221033455416,25.468958123930232,16.022050741727984,2.3485389858109076],
"2026123101/spike_multiplier_wider/fast/mean28":[40.60995941125786,19.211354660948036,12.857239491147935,-1.6069099378761396,40.19233021990996,18.932736788751274,12.817835915580718,-2.1987400558394943],
"2026123101/spike_multiplier_wider/fast/lightgbm":[38.250599746779294,17.396153344578014,9.618667899393909,0.4559574275252959,37.835548003604174,17.140962063892843,9.75761040090883,-0.14828074709567018],
"2026123101/spike_multiplier_wider/fast/blend":[39.217061728117926,18.279617570218953,11.556292479412281,-0.9870023651827668,38.80196244444527,17.959691593516844,11.604218147838644,-1.5825611999863174],
"2026123101/noise_floor_zero/all/mean28":[47.023686581256364,20.685391921706355,13.333947161532086,-1.059644568437367,46.89574232561383,20.598845518674157,13.2982806730431,-1.2790155890032693],
"2026123101/noise_floor_zero/all/lightgbm":[44.170304630979764,20.29881744915635,12.612327178843996,0.2672574622443674,44.02793638070221,20.234983321359806,12.627426908384406,0.04494442826652652],
"2026123101/noise_floor_zero/all/blend":[45.812863284558524,20.115532142193246,12.859361514333186,-0.5355291711635224,45.67768232907829,20.039605820261574,12.847881725681688,-0.7560622628488661],
"2026123101/noise_floor_zero/slow/mean28":[137.3816385343763,57.67291066282421,37.03170028818444,-0.43227665706052126,137.0612244897959,58.035714285714285,37.57142857142857,-1.2857142857142876],
"2026123101/noise_floor_zero/slow/lightgbm":[107.5053148532158,81.6395995602264,76.83621340853706,-71.02062102505433,107.44098358304537,81.79697442113876,77.0347601507496,-71.26901570198243],
"2026123101/noise_floor_zero/slow/blend":[135.5456715304447,63.39375738588261,46.56687391606249,-5.237248825514071,135.24099434589806,63.707525179717905,47.0248721396391,-6.049500978438236],
"2026123101/noise_floor_zero/medium/mean28":[60.432053366546526,25.02087565996673,15.594282370422968,0.7531675115555818,60.39568211899386,25.031962479828305,15.616752612049442,0.7263452999543157],
"2026123101/noise_floor_zero/medium/lightgbm":[58.602023312129134,25.37295737538435,15.68368179960956,6.960408595895002,58.56143174380804,25.339580955815077,15.654941892053358,6.9319339108486195],
"2026123101/noise_floor_zero/medium/blend":[59.52680970910916,24.631067726326652,15.32785631134169,2.363140750878727,59.48706939118366,24.6111239376693,15.325246106144103,2.3358899369420305],
"2026123101/noise_floor_zero/fast/mean28":[39.42778852328589,17.93298146487046,11.730633303541035,-1.6446747226818754,39.267700657263106,17.79361666552546,11.651090402890679,-1.898028898283868],
"2026123101/noise_floor_zero/fast/lightgbm":[37.2881480056077,16.389089827335102,9.212562487257678,0.914065931629018,37.10707083948441,16.296846242483145,9.221548006425708,0.6541206779412749],
"2026123101/noise_floor_zero/fast/blend":[38.1462206595715,17.067502016112474,10.809905786087182,-1.253437530454951,37.977183051800715,16.952586068855606,10.77166760250479,-1.5077994966978874],
"2026123101/noise_laplace/all/mean28":[45.045633864946794,20.477051884549798,13.405739556919634,-0.7941083593434586,44.90647560852505,20.391131698141226,13.375493112783143,-1.0480019337086754],
"2026123101/noise_laplace/all/lightgbm":[41.328456386939656,19.96525764004696,12.444538168796008,1.5355626188021576,41.19575224663453,19.845380716675972,12.477796159515314,1.2757068129408642],
"2026123101/noise_laplace/all/blend":[43.43223190183962,19.767122428173415,12.50246751650166,-0.15597953612051996,43.29639425074268,19.645804973221637,12.499076204620295,-0.4115062474411548],
"2026123101/noise_laplace/slow/mean28":[139.25833748133397,59.23344947735192,37.70034843205575,1.3240418118466857,138.58610567514674,59.93150684931507,38.76712328767123,-0.4109589041095932],
"2026123101/noise_laplace/slow/lightgbm":[107.56868359846031,83.36223233540812,77.94027152438797,-74.18870776582679,107.43908285191134,83.64712561733606,78.31800660102516,-74.6306819479188],
"2026123101/noise_laplace/slow/blend":[136.8544263734488,64.9764423946388,46.56706244546275,-6.157071756253376,136.22335742869797,65.5761608467854,47.48201000632812,-7.7639712124819145],
"2026123101/noise_laplace/medium/mean28":[58.86471203854016,24.838883627946128,15.765730218855218,0.7266677188552185,58.82875166180394,24.858896350864043,15.788158798720614,0.6998478020045426],
"2026123101/noise_laplace/medium/lightgbm":[56.433376982949405,25.21663194578448,15.895151567353674,9.30282194781747,56.39172435749908,25.20018732132621,15.864292824591443,9.27371850716393],
"2026123101/noise_laplace/medium/blend":[57.866883409678614,24.152877422182687,15.053046219724484,2.579306276499234,57.82616961872494,24.161010832977734,15.04096615706706,2.5519930681181657],
"2026123101/noise_laplace/fast/mean28":[37.05691363211689,17.600016526845796,11.718041837960538,-1.3480955940305537,36.86301578850748,17.430871684364263,11.615363700116891,-1.6129256666702565],
"2026123101/noise_laplace/fast/lightgbm":[34.04443771955925,15.841819415819574,8.795502608297545,2.1171358697336573,33.856457871550575,15.641053932871717,8.799431913363529,1.8430034171167209],
"2026123101/noise_laplace/fast/blend":[35.28422147415731,16.628347477492294,10.370726903555024,-0.7656997090895996,35.09554109479924,16.415345761111983,10.315474674879676,-1.0320932177870525],
"2026123102/baseline/all/mean28":[48.92910028307973,21.598806323488976,14.616100109471054,-0.830202530061486,48.87380774134689,21.65829881259188,14.725630710513006,-1.0554842202310186],
"2026123102/baseline/all/lightgbm":[46.09252830976108,20.852894451420003,13.317007122174527,0.7031272168945847,46.052444389981154,20.910874561916707,13.411096082202393,0.4743622976997415],
"2026123102/baseline/all/blend":[47.64861625839928,20.675599172528504,13.601190012381425,-0.21326057704585596,47.603281104873666,20.72344186839126,13.699810713093832,-0.43994375970057764],
"2026123102/baseline/slow/mean28":[134.0898691315091,54.96476617552851,34.52914798206278,-4.804612427930815,133.59487734487732,55.61868686868687,35.47979797979798,-6.1868686868686895],
"2026123102/baseline/slow/lightgbm":[104.90624990727272,80.40718825210922,74.03491950069645,-72.98692779039237,104.83501016745753,80.69167983683239,74.41193771501713,-73.37916305606217],
"2026123102/baseline/slow/blend":[132.51602649473432,58.77731530099891,40.60265828560289,-10.024519474391132,132.04388722113652,59.37587701064349,41.46511968675891,-11.330981628487725],
"2026123102/baseline/medium/mean28":[62.099632099632096,25.869657536324205,15.48882215548882,0.4519671186337854,62.08374912942692,25.873323388876763,15.530330592544082,0.40262921729850354],
"2026123102/baseline/medium/lightgbm":[61.352134004599094,25.13268436527873,14.296958904844843,4.9629784128617285,61.35127368895946,25.13671218893691,14.339052736423996,4.911424887118672],
"2026123102/baseline/medium/blend":[61.89391088892345,25.511178020198862,15.304526904385074,1.7509486746316916,61.88239970146087,25.515019943240677,15.346125859736556,1.7009727666382575],
"2026123102/baseline/fast/mean28":[40.73734497332479,18.692106286183087,13.452090965016591,-1.0937692095560407,40.65048697655882,18.729105509173948,13.537504657778422,-1.3249163977817675],
"2026123102/baseline/fast/lightgbm":[38.336372116122455,16.8031304459795,10.340184776618953,2.4604933666370785,38.26227431770445,16.840106178444398,10.407416599845618,2.221039747217511],
"2026123102/baseline/fast/blend":[39.103674268449225,17.370454115315603,11.845785917848302,-0.4549745072789044,39.02893748124543,17.391517014381073,11.916664196507208,-0.6876145802107292],
"2026123102/slow_base_higher/all/mean28":[50.23250429398228,22.050879674425275,14.86825959970614,-0.7370863122435448,50.153195799615254,22.07276354394267,14.936179094232852,-0.9123592616627736],
"2026123102/slow_base_higher/all/lightgbm":[47.508386709606576,21.855531588811377,14.280417303200917,-0.2447503182679853,47.4424421632759,21.874630742557787,14.331424785762891,-0.42089260728811245],
"2026123102/slow_base_higher/all/blend":[49.09247032546874,21.366314920583555,14.142754081579088,-0.08802578673791728,49.02205370326121,21.375991467256974,14.199057321123805,-0.26444481124632596],
"2026123102/slow_base_higher/slow/mean28":[119.81247141332521,48.31020988971896,30.23834934187122,-1.351832088224832,119.81247141332521,48.31020988971896,30.23834934187122,-1.351832088224832],
"2026123102/slow_base_higher/slow/lightgbm":[104.38035997032829,72.07254232525449,64.47281332405841,-57.375202507561646,104.38035997032829,72.07254232525449,64.47281332405841,-57.375202507561646],
"2026123102/slow_base_higher/slow/blend":[120.91127094050995,54.33635909340477,38.3980850018072,-3.3948432906310764,120.91127094050995,54.33635909340477,38.3980850018072,-3.3948432906310764],
"2026123102/slow_base_higher/medium/mean28":[62.099632099632096,25.869657536324205,15.48882215548882,0.4519671186337854,62.08374912942692,25.873323388876763,15.530330592544082,0.40262921729850354],
"2026123102/slow_base_higher/medium/lightgbm":[61.352134004599094,25.13268436527873,14.296958904844843,4.9629784128617285,61.35127368895946,25.13671218893691,14.339052736423996,4.911424887118672],
"2026123102/slow_base_higher/medium/blend":[61.89391088892345,25.511178020198862,15.304526904385074,1.7509486746316916,61.88239970146087,25.515019943240677,15.346125859736556,1.7009727666382575],
"2026123102/slow_base_higher/fast/mean28":[40.73734497332479,18.692106286183087,13.452090965016591,-1.0937692095560407,40.65048697655882,18.729105509173948,13.537504657778422,-1.3249163977817675],
"2026123102/slow_base_higher/fast/lightgbm":[38.336372116122455,16.8031304459795,10.340184776618953,2.4604933666370785,38.26227431770445,16.840106178444398,10.407416599845618,2.221039747217511],
"2026123102/slow_base_higher/fast/blend":[39.103674268449225,17.370454115315603,11.845785917848302,-0.4549745072789044,39.02893748124543,17.391517014381073,11.916664196507208,-0.6876145802107292],
"2026123102/slow_freq_05_25/all/mean28":[47.69819706042183,21.385120724506198,14.52302514855916,-0.7784865175598,47.62966343301268,21.423714469730825,14.6103890059452,-0.9798296998575757],
"2026123102/slow_freq_05_25/all/lightgbm":[44.89699729040641,19.947063147606702,12.464235004542747,1.7935564879854977,44.84308453794448,19.985305352657946,12.53702344568531,1.5869940411797796],
"2026123102/slow_freq_05_25/all/blend":[46.368909029008734,20.32655481644369,13.326481890567546,-0.08783436901541815,46.31025949330256,20.353280235099657,13.40279939891547,-0.29057904274955776],
"2026123102/slow_freq_05_25/slow/mean28":[166.87052850219246,88.93376413570275,57.51211631663974,-6.7851373182552575,165.91219290263874,89.09235668789809,58.12101910828026,-8.121019108280262],
"2026123102/slow_freq_05_25/slow/lightgbm":[100.37395826674836,99.78849720233083,99.36045196808207,-99.36045196808205,100.36859899222489,99.79152829338024,99.36961746535478,-99.36961746535476],
"2026123102/slow_freq_05_25/slow/blend":[161.01152707318454,89.30646713292381,60.086332079626196,-15.089874344687255,160.1371580546198,89.45971840012714,60.65834324409015,-16.306739202804795],
"2026123102/slow_freq_05_25/medium/mean28":[62.099632099632096,25.869657536324205,15.48882215548882,0.4519671186337854,62.08374912942692,25.873323388876763,15.530330592544082,0.40262921729850354],
"2026123102/slow_freq_05_25/medium/lightgbm":[61.352134004599094,25.13268436527873,14.296958904844843,4.9629784128617285,61.35127368895946,25.13671218893691,14.339052736423996,4.911424887118672],
"2026123102/slow_freq_05_25/medium/blend":[61.89391088892345,25.511178020198862,15.304526904385074,1.7509486746316916,61.88239970146087,25.515019943240677,15.346125859736556,1.7009727666382575],
"2026123102/slow_freq_05_25/fast/mean28":[40.73734497332479,18.692106286183087,13.452090965016591,-1.0937692095560407,40.65048697655882,18.729105509173948,13.537504657778422,-1.3249163977817675],
"2026123102/slow_freq_05_25/fast/lightgbm":[38.336372116122455,16.8031304459795,10.340184776618953,2.4604933666370785,38.26227431770445,16.840106178444398,10.407416599845618,2.221039747217511],
"2026123102/slow_freq_05_25/fast/blend":[39.103674268449225,17.370454115315603,11.845785917848302,-0.4549745072789044,39.02893748124543,17.391517014381073,11.916664196507208,-0.6876145802107292],
"2026123102/slow_freq_15_55/all/mean28":[48.7156045825192,21.580869134758206,14.624374361922873,-0.8550887687368927,48.66062239255746,21.640592070883493,14.734235120158282,-1.0810315935656258],
"2026123102/slow_freq_15_55/all/lightgbm":[45.89513536674974,20.73076066718442,13.248029365059878,0.8595836887842773,45.85537356340089,20.78920386077232,13.342575329065527,0.6297332711815218],
"2026123102/slow_freq_15_55/all/blend":[47.421521213221176,20.63449431169609,13.601748849704935,-0.22060103246021012,47.37655913191192,20.682583130281852,13.700682526561238,-0.4479898009049413],
"2026123102/slow_freq_15_55/slow/mean28":[136.15212300173098,58.08980755523877,37.063435495367074,-6.1297220242337875,135.56902424363855,58.76577840112202,38.07854137447406,-7.643758765778403],
"2026123102/slow_freq_15_55/slow/lightgbm":[104.56921807245423,82.80731358839282,78.4404523273754,-75.7686912357412,104.49552100676948,83.08461498212841,78.78818696725644,-76.15951879645506],
"2026123102/slow_freq_15_55/slow/blend":[134.06570913357243,61.618748995366026,43.6631563520588,-11.38825854498235,133.5162622120632,62.23780143092464,44.57181512057398,-12.817480181353602],
"2026123102/slow_freq_15_55/medium/mean28":[62.099632099632096,25.869657536324205,15.48882215548882,0.4519671186337854,62.08374912942692,25.873323388876763,15.530330592544082,0.40262921729850354],
"2026123102/slow_freq_15_55/medium/lightgbm":[61.352134004599094,25.13268436527873,14.296958904844843,4.9629784128617285,61.35127368895946,25.13671218893691,14.339052736423996,4.911424887118672],
"2026123102/slow_freq_15_55/medium/blend":[61.89391088892345,25.511178020198862,15.304526904385074,1.7509486746316916,61.88239970146087,25.515019943240677,15.346125859736556,1.7009727666382575],
"2026123102/slow_freq_15_55/fast/mean28":[40.73734497332479,18.692106286183087,13.452090965016591,-1.0937692095560407,40.65048697655882,18.729105509173948,13.537504657778422,-1.3249163977817675],
"2026123102/slow_freq_15_55/fast/lightgbm":[38.336372116122455,16.8031304459795,10.340184776618953,2.4604933666370785,38.26227431770445,16.840106178444398,10.407416599845618,2.221039747217511],
"2026123102/slow_freq_15_55/fast/blend":[39.103674268449225,17.370454115315603,11.845785917848302,-0.4549745072789044,39.02893748124543,17.391517014381073,11.916664196507208,-0.6876145802107292],
"2026123102/variability_low/all/mean28":[42.31178959413493,19.13119678827965,13.376876000038655,-0.7888484386626857,42.27556244617168,19.150783764493003,13.423476204043691,-0.9068926426298324],
"2026123102/variability_low/all/lightgbm":[38.7103289039098,18.891329672759916,12.684158078040966,2.827534808329118,38.682351833742,18.90727627677805,12.71948255166098,2.705187730391525],
"2026123102/variability_low/all/blend":[40.57862316621164,18.328817901367195,12.22284286749146,-0.0552025999885262,40.54547944714431,18.33807164450201,12.270816172406418,-0.17411971630128306],
"2026123102/variability_low/slow/mean28":[132.49682337992377,53.335451080050824,33.54510800508259,-3.176620076238883,132.02880400751408,54.00751408891672,34.50219160926738,-4.5710707576706335],
"2026123102/variability_low/slow/lightgbm":[104.99556966995816,81.24526373673903,75.20746822035503,-67.59755370972857,104.92362345680284,81.5153695188649,75.56453035619212,-68.06421386293849],
"2026123102/variability_low/slow/blend":[131.1225009023471,60.0050614244444,43.93824386558464,-6.244112180540633,130.67427452742285,60.58106868007231,44.745645488059,-7.594384829161527],
"2026123102/variability_low/medium/mean28":[56.077586038115605,23.647086771007498,14.71278860473828,0.7172290290454918,56.077586038115605,23.647086771007498,14.71278860473828,0.7172290290454918],
"2026123102/variability_low/medium/lightgbm":[54.060092546137824,24.117182830856667,14.602326351524061,9.956009358514867,54.060092546137824,24.117182830856667,14.602326351524061,9.956009358514867],
"2026123102/variability_low/medium/blend":[55.26414742664771,23.30143501966253,13.777325787893805,2.2562083312109587,55.26414742664771,23.30143501966253,13.777325787893805,2.2562083312109587],
"2026123102/variability_low/fast/mean28":[33.66884003041911,16.092746970292858,12.036087847000598,-1.1955496240132908,33.59035393700051,16.070995347559023,12.046322596435635,-1.2948256354435714],
"2026123102/variability_low/fast/lightgbm":[30.580207242721986,14.373778965294276,9.282975317785324,3.5025190321330437,30.51031198932898,14.348321281892266,9.279230108277932,3.398522529714422],
"2026123102/variability_low/fast/blend":[31.607407451188024,14.80660953434255,10.30000577738972,-0.5683678740512733,31.532406041747958,14.770527803726855,10.311984894641498,-0.6682740605631536],
"2026123102/variability_high/all/mean28":[60.960876807136124,25.778803766187778,17.074830998226858,-0.8567512056351491,60.75132111840758,25.910414761095357,17.335734271165357,-1.3305729370989183],
"2026123102/variability_high/all/lightgbm":[58.970862178969796,25.315757074608932,15.974850644777323,-3.0896900346207854,58.76643764773683,25.449336468023837,16.215982371525765,-3.552840187786802],
"2026123102/variability_high/all/blend":[60.212288889023974,25.143783622986607,16.224710347727996,-0.04528102299800773,60.00478303377164,25.265354163804336,16.438120221156247,-0.5229809026124983],
"2026123102/variability_high/slow/mean28":[138.55083317730762,58.322411533420706,36.566186107470514,-5.766710353866319,137.97841925666327,58.94125242091672,37.50806972240155,-7.165913492575858],
"2026123102/variability_high/slow/lightgbm":[104.76043577040821,86.90880039998055,84.3228940158133,-82.39688876410251,104.68975144328142,87.10318231786334,84.55567221958108,-82.65826485088473],
"2026123102/variability_high/slow/blend":[136.70390243335126,63.0527049416782,45.113614524298,-11.759862034470073,136.15891227456038,63.601309064558386,45.928583450018564,-13.070077123693565],
"2026123102/variability_high/medium/mean28":[72.92126989268458,29.462124688458807,17.411516302114734,0.06598225077454214,72.85706585973382,29.576180594856318,17.52888793069891,-0.09581899791294196],
"2026123102/variability_high/medium/lightgbm":[72.97143035826993,29.631071916810654,16.655139690831145,-2.923856555245218,72.90797718397229,29.744854644732378,16.78990379513896,-3.080823397261153],
"2026123102/variability_high/medium/blend":[73.31596984004747,30.074227317753426,18.204555112753916,1.8376304678779203,73.25260786601835,30.187293487504007,18.336813896628517,1.6729645604191477],
"2026123102/variability_high/fast/mean28":[53.59026584310765,23.14337525548445,16.13580834874019,-0.9648374531215773,53.330915285855994,23.25183004669171,16.409120903982565,-1.502301007439347],
"2026123102/variability_high/fast/lightgbm":[52.24654825085544,21.236295337333186,12.8532263029243,0.20573991924399623,51.988147961979394,21.354761494219176,13.10421890972661,-0.33807635524887075],
"2026123102/variability_high/fast/blend":[52.49704200281417,21.854997009159533,14.326431235832835,-0.19417788412645828,52.241006407214016,21.95235522066083,14.532729873678992,-0.7358238058021355],
"2026123102/weekly_phase_diverse/all/mean28":[48.81154619151836,21.435581754365646,14.488014814056628,-0.8866752123541302,48.717266334507585,21.497922241556335,14.584657926546177,-1.1199158696644518],
"2026123102/weekly_phase_diverse/all/lightgbm":[45.96061269965574,20.726290847239934,13.341851952267426,0.10993857711476868,45.887963165724614,20.812001134797654,13.458258073475172,-0.12564738397623315],
"2026123102/weekly_phase_diverse/all/blend":[47.575875239544764,20.49765750177342,13.34655790368344,-0.5253623278771319,47.492789825537265,20.564527162455846,13.432320926308856,-0.759453252846728],
"2026123102/weekly_phase_diverse/slow/mean28":[134.17617526243725,54.85623003194888,34.63258785942492,-3.9616613418530386,133.61767082697318,55.59396605908234,35.700817096165935,-5.531112507856697],
"2026123102/weekly_phase_diverse/slow/lightgbm":[105.03588174541967,79.93543825741651,74.5219861675285,-72.65400723722483,104.95358575209414,80.26333178683647,74.9383459158907,-73.10089335402694],
"2026123102/weekly_phase_diverse/slow/blend":[133.4064334412763,60.06408588397382,42.723096592267474,-7.947425453817199,132.86050806762879,60.71671553011881,43.659111355687365,-9.45174156833684],
"2026123102/weekly_phase_diverse/medium/mean28":[62.429513484555606,25.789312662625818,15.582393549188346,0.23930039469419562,62.39745028465911,25.837836201546864,15.637591003344985,0.17375773812226641],
"2026123102/weekly_phase_diverse/medium/lightgbm":[61.12413207834544,25.61084335602863,14.853093154610248,4.544768679309356,61.09163509034097,25.65948358922453,14.908767470487904,4.476410841186391],
"2026123102/weekly_phase_diverse/medium/blend":[61.989294068659966,25.507388752917972,15.47254265924963,1.5571300416843006,61.95559631215066,25.55609663113429,15.527811940714772,1.4907257065528356],
"2026123102/weekly_phase_diverse/fast/mean28":[40.43090080661641,18.488379029639606,13.233938307858272,-1.1367506250915451,40.29049730024878,18.507126158469077,13.289705139476677,-1.3653712006548298],
"2026123102/weekly_phase_diverse/fast/lightgbm":[38.20119055718152,16.470775774998717,10.152015424357424,1.7757462662406382,38.08705122065065,16.524248574413544,10.238548883969603,1.5403905619026803],
"2026123102/weekly_phase_diverse/fast/blend":[38.90325953932132,17.05786738124819,11.336764313972989,-0.9120557683678306,38.778522660517694,17.083138993999576,11.378126227367662,-1.1411959492222126],
"2026123102/annual_phase_diverse/all/mean28":[49.42778530000442,21.66129016759978,14.502713164147025,0.8530463477860121,48.632270927428706,21.47729675686855,14.523807531904094,-0.20916227924037098],
"2026123102/annual_phase_diverse/all/lightgbm":[46.53670921130743,20.797896103574676,13.26888502162673,-2.148801970860383,45.86133874076254,20.804708977370797,13.780410346167367,-3.1793944068389],
"2026123102/annual_phase_diverse/all/blend":[48.26445339405658,21.026882238945195,13.91838154325777,1.6049092834034235,47.493205778777074,20.837090467436933,13.981513938935262,0.534781854462023],
"2026123102/annual_phase_diverse/slow/mean28":[132.11549793753682,54.1838538597525,35.41543901001768,-1.8267530936947574,131.64924506387922,54.84901277584204,36.35307781649245,-3.252032520325205],
"2026123102/annual_phase_diverse/slow/lightgbm":[104.41607071855638,78.74607765707525,73.20679533809434,-69.61703484577248,104.35195819360638,79.05464215102015,73.59577914561329,-70.05813480445755],
"2026123102/annual_phase_diverse/slow/blend":[131.66787734650364,59.72423738526562,42.96522021540972,-2.817566017743637,131.20812302962642,60.3089610004621,43.793251280807375,-4.228460820041203],
"2026123102/annual_phase_diverse/medium/mean28":[62.67953557690636,26.106493292032578,16.319210893456486,1.1580383674796573,62.416333642293395,26.36203893573761,16.468522717872982,0.5646259496411711],
"2026123102/annual_phase_diverse/medium/lightgbm":[61.47720855773099,25.04240417947519,14.984735586680811,1.8288183889047278,61.23610524382152,25.415888151066156,15.438898049638576,1.2314710470525356],
"2026123102/annual_phase_diverse/medium/blend":[62.3559141804911,25.77069058283491,16.45746121455775,2.4049459775458883,62.078828695304246,25.949539177501403,16.50242514568062,1.804218960970101],
"2026123102/annual_phase_diverse/fast/mean28":[41.36425162187389,18.750337725830175,12.984893466643278,0.8648316105140177,40.39292283204127,18.38680232588806,12.924522606139195,-0.33907159526844655],
"2026123102/annual_phase_diverse/fast/lightgbm":[38.96781565411222,16.860135007837023,10.104575784696731,-0.594614329702365,38.14386564160275,16.732363569718355,10.637558817198142,-1.7810978697991975],
"2026123102/annual_phase_diverse/fast/blend":[39.88479428695862,17.748547100601343,11.804746281203004,1.5235482369326907,38.953043508896585,17.40630040133093,11.842975249769179,0.3117827163514476],
"2026123102/spikes_none/all/mean28":[47.18754895545739,19.528175126218834,13.080929112895817,-0.5673539256057463,47.17949110646138,19.595109478370034,13.14074950872622,-0.6500593912529863],
"2026123102/spikes_none/all/lightgbm":[44.53693844128419,19.8458886481312,13.370662109565412,3.083175200614979,44.536764594791954,19.883446652998632,13.413606037941735,2.9974333206394204],
"2026123102/spikes_none/all/blend":[46.001210593946595,19.045161641904205,12.357799426090885,-0.2683567185821184,45.99573378869537,19.105992870520137,12.430697908581141,-0.3513108822597378],
"2026123102/spikes_none/slow/mean28":[134.09542743538768,52.75016567263088,32.471835652750165,-4.638833664678597,133.5835509138381,53.45953002610966,33.485639686684074,-6.070496083550916],
"2026123102/spikes_none/slow/lightgbm":[104.57379385324903,81.26631008787074,76.48642618637732,-73.73254794703264,104.50512723534777,81.54756000169512,76.83943675929723,-74.12690264495579],
"2026123102/spikes_none/slow/blend":[131.94720743892213,56.83853951023729,40.20078450084382,-11.357824060610827,131.46758226196704,57.48652488312536,41.09855340194081,-12.688613908264843],
"2026123102/spikes_none/medium/mean28":[60.83353510895884,24.088983050847457,14.694915254237289,0.7457627118644081,60.83353510895884,24.088983050847457,14.694915254237289,0.7457627118644081],
"2026123102/spikes_none/medium/lightgbm":[60.0375036980146,24.649604830855186,15.021730495564121,7.449829328480508,60.0375036980146,24.649604830855186,15.021730495564121,7.449829328480508],
"2026123102/spikes_none/medium/blend":[60.6378567232603,24.090992725915818,14.366397246967642,1.6674664754053221,60.6378567232603,24.090992725915818,14.366397246967642,1.6674664754053221],
"2026123102/spikes_none/fast/mean28":[38.77769819590723,16.536047172355858,11.690470737015167,-0.8365146692771112,38.73571589343498,16.576869060786432,11.716400364654005,-0.8850151368132838],
"2026123102/spikes_none/fast/lightgbm":[36.66433014428427,15.546436504879422,10.068388284785069,4.936559027245964,36.631239162276884,15.54746391092744,10.072094982499513,4.885234972252489],
"2026123102/spikes_none/fast/blend":[37.296655930437495,15.689731055719243,10.466186669861996,-0.4441924017786433,37.25760379016499,15.721966938735212,10.509977303000046,-0.4928847525804663],
"2026123102/spikes_high/all/mean28":[53.47202017430145,25.377157297919766,16.597080851430636,-0.9724962806554703,53.0050248758763,25.55343462786417,16.985608294635874,-1.9894549903213423],
"2026123102/spikes_high/all/lightgbm":[50.08142790779614,24.169138916127704,14.715411425782854,-4.718619538016167,49.653671260973105,24.379585911467327,15.21143666122834,-5.697107595277715],
"2026123102/spikes_high/all/blend":[52.00490889946472,24.42908811180174,15.138703560747784,-0.4133580709919262,51.55220701722365,24.589544496684915,15.572486717019443,-1.4360588265629017],
"2026123102/spikes_high/slow/mean28":[133.23701878133764,56.692444973230224,35.21713265913147,-5.82986317668055,132.7307724495774,57.35207967193907,36.203866432337435,-7.264206209724665],
"2026123102/spikes_high/slow/lightgbm":[105.13825900903574,83.34743592606976,78.23074760317151,-75.3006642233836,105.05999613016348,83.60107779245652,78.56232379667915,-75.67686968922546],
"2026123102/spikes_high/slow/blend":[131.96592278917288,60.92868369659529,41.341163895050265,-11.091621205014137,131.4790370290566,61.523794548316744,42.23462009817193,-12.445820296209003],
"2026123102/spikes_high/medium/mean28":[65.38961664083541,29.340362523025536,18.003179737183395,1.2101222067705921,65.12719969229497,29.3122507555059,18.22255701736458,0.8643805003024623],
"2026123102/spikes_high/medium/lightgbm":[63.656722965919016,26.995674162727592,14.185056146528837,-0.5813039121751068,63.42882292188482,27.016036272436178,14.447841576833719,-0.9209259666768999],
"2026123102/spikes_high/medium/blend":[64.64184800514448,28.42424391141396,16.490445969197147,1.989480004939031,64.39265597895262,28.354762805778943,16.667693289800187,1.6410759511758595],
"2026123102/spikes_high/fast/mean28":[45.92299923031813,22.65753880914732,15.304187841819411,-1.5048365968846176,45.41495944014557,22.88990279641712,15.72563518355882,-2.7231041623931405],
"2026123102/spikes_high/fast/lightgbm":[43.04614309463271,20.620265998231375,12.122151987319382,-3.047048940670019,42.570126151247486,20.894224540996152,12.694535373192098,-4.2462411809275835],
"2026123102/spikes_high/fast/blend":[44.2019572293433,21.472135750865654,13.533174157050805,-0.7665759869773306,43.71052945292755,21.69888818977863,14.034355949874586,-1.9939749547280283],
"2026123102/spike_multiplier_wider/all/mean28":[49.75387391473974,22.593723246803773,15.455971205115226,-0.6818964051928569,49.575362616120515,22.795568139066372,15.752721586265766,-1.1994148145689527],
"2026123102/spike_multiplier_wider/all/lightgbm":[46.87647880205068,21.46548787240956,13.572970825645486,-0.316486868586144,46.73198785125114,21.712092339269823,13.909905569955281,-0.8359093231998237],
"2026123102/spike_multiplier_wider/all/blend":[48.45853273525301,21.523043956647683,14.11545878616099,-0.23744056285965032,48.296391170117786,21.72620218396529,14.427738768620086,-0.7572749053057188],
"2026123102/spike_multiplier_wider/slow/mean28":[134.03148466479692,55.95313489550348,35.718809373020896,-4.939835338822041,133.54289281255575,56.585518102372035,36.64169787765293,-6.304619225967541],
"2026123102/spike_multiplier_wider/slow/lightgbm":[105.95907338361292,81.5453173978774,75.16999095953676,-72.68830398895943,105.87351864714407,81.81027226669688,75.52647673227749,-73.08041947476089],
"2026123102/spike_multiplier_wider/slow/blend":[132.88995845854956,60.094408570202184,42.16071219396986,-9.769816650546478,132.41775555933194,60.66733528860752,42.991113953981525,-11.065256236712164],
"2026123102/spike_multiplier_wider/medium/mean28":[62.90431119695455,27.04336635717932,16.49101012390817,0.5610888001998393,62.764370860456275,27.116439972311863,16.5656473485655,0.2764205611180702],
"2026123102/spike_multiplier_wider/medium/lightgbm":[61.682844880072935,25.750683355067288,14.219685504872414,3.4895658330466053,61.58978801045254,25.927194577747215,14.405687884547882,3.196607663833031],
"2026123102/spike_multiplier_wider/medium/blend":[62.44200191726763,26.377387535831666,15.631560774274748,1.6408532775683424,62.30589759574832,26.423152833889166,15.708630927372482,1.3531284421821494],
"2026123102/spike_multiplier_wider/fast/mean28":[41.57891092211238,19.61584501299366,14.21657001719683,-0.9200919417630451,41.3808181769726,19.833850964690416,14.554452161954151,-1.476674655349176],
"2026123102/spike_multiplier_wider/fast/lightgbm":[39.237833950891115,17.37537056947138,10.658760749170085,1.5486034217586055,39.064451750373095,17.625824727531622,11.022955286610573,0.9781527788276194],
"2026123102/spike_multiplier_wider/fast/blend":[39.9924306399872,18.179093727837575,12.37151714670529,-0.46191130352535414,39.81570927013108,18.409203889340606,12.731594539024501,-1.021067852997496],
"2026123102/noise_floor_zero/all/mean28":[48.77733369824836,21.564945108782826,14.617217463160356,-0.8328551291932478,48.70892908701811,21.604056142533164,14.70452081689303,-1.0324187307202677],
"2026123102/noise_floor_zero/all/lightgbm":[46.063060465954074,20.775631660974632,13.260464559195091,0.9169241954335791,46.00889189215536,20.813120965960355,13.332086600721944,0.7138393443600992],
"2026123102/noise_floor_zero/all/blend":[47.51420820907582,20.690519945099517,13.66498689954507,-0.14953295500395766,47.4554012839061,20.71762953884271,13.740977507630518,-0.3504716715881082],
"2026123102/noise_floor_zero/slow/mean28":[131.2728637088453,54.69468154957321,35.062376887721605,-4.99015101772817,131.06886590252537,54.99021526418787,35.48597521200261,-5.609915198956298],
"2026123102/noise_floor_zero/slow/lightgbm":[105.41416330886702,79.37727811465648,73.70873557890242,-67.8638827021265,105.37884587045302,79.51180337157325,73.88023762992067,-68.07351164731811],
"2026123102/noise_floor_zero/slow/blend":[130.25693102981737,60.213832810009755,43.35372264712749,-8.194215866904134,130.05956031207558,60.47336423329736,43.723235219553274,-8.793079429416174],
"2026123102/noise_floor_zero/medium/mean28":[62.099632099632096,25.869657536324205,15.48882215548882,0.4519671186337854,62.08374912942692,25.873323388876763,15.530330592544082,0.40262921729850354],
"2026123102/noise_floor_zero/medium/lightgbm":[61.352134004599094,25.13268436527873,14.296958904844843,4.9629784128617285,61.35127368895946,25.13671218893691,14.339052736423996,4.911424887118672],
"2026123102/noise_floor_zero/medium/blend":[61.89391088892345,25.511178020198862,15.304526904385074,1.7509486746316916,61.88239970146087,25.515019943240677,15.346125859736556,1.7009727666382575],
"2026123102/noise_floor_zero/fast/mean28":[40.73734497332479,18.692106286183087,13.452090965016591,-1.0937692095560407,40.65048697655882,18.729105509173948,13.537504657778422,-1.3249163977817675],
"2026123102/noise_floor_zero/fast/lightgbm":[38.336372116122455,16.8031304459795,10.340184776618953,2.4604933666370785,38.26227431770445,16.840106178444398,10.407416599845618,2.221039747217511],
"2026123102/noise_floor_zero/fast/blend":[39.103674268449225,17.370454115315603,11.845785917848302,-0.4549745072789044,39.02893748124543,17.391517014381073,11.916664196507208,-0.6876145802107292],
"2026123102/noise_laplace/all/mean28":[46.884466999988575,21.032890177402802,14.53507156611472,-0.5418824626550213,46.83993388710748,21.104460540143855,14.629149915563918,-0.7634950177908267],
"2026123102/noise_laplace/all/lightgbm":[43.23071905863185,20.61441107431151,13.28525844675344,1.8116833382726336,43.20184021243143,20.686801772403438,13.395641602439655,1.5848265683483471],
"2026123102/noise_laplace/all/blend":[45.128742550210085,20.14490985295834,13.191374689933655,0.0859997996193094,45.092467305552844,20.204931794474515,13.272387966981539,-0.13701180263213078],
"2026123102/noise_laplace/slow/mean28":[132.72562358276645,54.317460317460316,34.666666666666664,-2.920634920634923,132.35584252533405,54.83364720652856,35.40489642184557,-4.017576898932833],
"2026123102/noise_laplace/slow/lightgbm":[105.08095443998297,81.15208863225075,74.49339454830537,-72.0929840764209,105.0235425254069,81.36505938216882,74.78160477939797,-72.40831758968169],
"2026123102/noise_laplace/slow/blend":[131.34194875687547,58.864582673487696,41.30092047978077,-8.513073311452427,130.98780244323845,59.32938964892851,41.96418691503749,-9.546823895503811],
"2026123102/noise_laplace/medium/mean28":[60.48868186647054,25.59859442673858,15.902590504208549,0.6537550053117595,60.4500163345312,25.60846128716106,15.950669715779156,0.5962103887618425],
"2026123102/noise_laplace/medium/lightgbm":[58.6660709954944,25.559891959078747,15.119331603044767,7.573416512991108,58.63784827234343,25.569780946034516,15.167858610458902,7.511915866503772],
"2026123102/noise_laplace/medium/blend":[59.804528028626194,25.293269844676725,15.174222270052018,2.4342619266582366,59.769924560949995,25.303311261786106,15.222717896000209,2.3756993790033354],
"2026123102/noise_laplace/fast/mean28":[38.479636004000085,18.01576369397393,13.185460457296193,-0.8451304657250107,38.42200420737902,18.078318081875715,13.259560637975826,-1.0821386866301956],
"2026123102/noise_laplace/fast/lightgbm":[35.25433028151612,16.27192948345393,9.974129046216255,3.0903037466840892,35.211611065703266,16.338496889713667,10.074624776316574,2.8438887234145476],
"2026123102/noise_laplace/fast/blend":[36.342255305486155,16.690643954008912,11.281903749724766,-0.3372622152202793,36.294500282861385,16.737636439964703,11.338318777310961,-0.5754843850830064],
"2026123103/baseline/all/mean28":[47.55320810686213,21.291836508302744,13.83068355223767,-0.19399119399119413,47.559427192983875,21.34942787458068,13.90792985525074,-0.28832777733195736],
"2026123103/baseline/all/lightgbm":[43.941523838979705,20.53169519185585,12.760336910358696,1.112083469178466,43.94818080774381,20.594205929665225,12.838594904415153,1.0165123848012885],
"2026123103/baseline/all/blend":[45.86835976305985,20.222710205414955,12.080789196849093,0.7321276507967587,45.87636953273338,20.2822667572381,12.159689499021828,0.6369157004452316],
"2026123103/baseline/slow/mean28":[147.85320894683602,60.89693154996066,38.78835562549174,3.6978756884343014,147.1483942414175,61.47286821705426,39.689922480620154,2.170542635658913],
"2026123103/baseline/slow/lightgbm":[104.8743396332994,88.65863118345226,84.61715901527941,-83.50886649435888,104.80254703404924,88.82567460013009,84.84372799102336,-83.75175915839546],
"2026123103/baseline/slow/blend":[143.19504185942085,61.414982725423904,40.2257734443159,-5.983732390788821,142.55883581653018,61.98328918140603,41.106169029244576,-7.368468115265574],
"2026123103/baseline/medium/mean28":[62.98434354402224,25.71665991294036,16.046007925864732,-0.5435319326876127,62.94166258813606,25.683738301580476,16.0679930844037,-0.5695767479985359],
"2026123103/baseline/medium/lightgbm":[62.28604458797132,26.845177628996936,16.60880888398209,5.3299323389058495,62.243546496686065,26.811960491000516,16.63064666098524,5.302349430646709],
"2026123103/baseline/medium/blend":[62.44060228444312,26.062345092432214,15.78894565816799,1.9382390289638414,62.39806371890076,26.02933295597295,15.810998133990745,1.9115443085477368],
"2026123103/baseline/fast/mean28":[38.821460252975754,18.392422666418078,12.191954756133862,-0.2210656121103883,38.819827727093305,18.440524501563427,12.244147196274096,-0.2868922905638049],
"2026123103/baseline/fast/lightgbm":[35.68821141036947,15.970913044958726,8.873810779208782,2.812605980621297,35.684582099530054,16.026349152005334,8.92819228258136,2.7447779125389666],
"2026123103/baseline/fast/blend":[36.86996405290263,16.800301573556744,9.835043188524876,0.5806427052946828,36.8698895940353,16.85075744077414,9.888790542644255,0.5142871196531207],
"2026123103/slow_base_higher/all/mean28":[49.026913065712975,21.7372785038023,14.114033846946096,-0.16051098478348658,49.01177192931482,21.762588117832127,14.155703795499651,-0.2137161481275934],
"2026123103/slow_base_higher/all/lightgbm":[45.49478154120154,21.52440636224839,13.762491977056102,-0.07934882141955604,45.47861879711113,21.553928702009024,13.804349264735631,-0.13259723664928183],
"2026123103/slow_base_higher/all/blend":[47.4032788246123,20.73840729376999,12.49798352002516,0.7182525166814623,47.389196307329414,20.76518077232773,12.540514673122772,0.6645790541092897],
"2026123103/slow_base_higher/slow/mean28":[128.2591093117409,50.465587044534416,32.26720647773279,2.469635627530363,128.2591093117409,50.465587044534416,32.26720647773279,2.469635627530363],
"2026123103/slow_base_higher/slow/lightgbm":[105.96059841712683,75.18631480609488,69.52070468878776,-65.95311498834677,105.96059841712683,75.18631480609488,69.52070468878776,-65.95311498834677],
"2026123103/slow_base_higher/slow/blend":[126.25276103551218,51.600165870349315,34.79978586064057,-2.99760970860384,126.25276103551218,51.600165870349315,34.79978586064057,-2.99760970860384],
"2026123103/slow_base_higher/medium/mean28":[62.98434354402224,25.71665991294036,16.046007925864732,-0.5435319326876127,62.94166258813606,25.683738301580476,16.0679930844037,-0.5695767479985359],
"2026123103/slow_base_higher/medium/lightgbm":[62.28604458797132,26.845177628996936,16.60880888398209,5.3299323389058495,62.243546496686065,26.811960491000516,16.63064666098524,5.302349430646709],
"2026123103/slow_base_higher/medium/blend":[62.44060228444312,26.062345092432214,15.78894565816799,1.9382390289638414,62.39806371890076,26.02933295597295,15.810998133990745,1.9115443085477368],
"2026123103/slow_base_higher/fast/mean28":[38.821460252975754,18.392422666418078,12.191954756133862,-0.2210656121103883,38.819827727093305,18.440524501563427,12.244147196274096,-0.2868922905638049],
"2026123103/slow_base_higher/fast/lightgbm":[35.68821141036947,15.970913044958726,8.873810779208782,2.812605980621297,35.684582099530054,16.026349152005334,8.92819228258136,2.7447779125389666],
"2026123103/slow_base_higher/fast/blend":[36.86996405290263,16.800301573556744,9.835043188524876,0.5806427052946828,36.8698895940353,16.85075744077414,9.888790542644255,0.5142871196531207],
"2026123103/slow_freq_05_25/all/mean28":[46.174236065442294,21.057667793555193,13.684627103866019,-0.2080685608461607,46.17038604350506,21.099626190169964,13.744926309820292,-0.28272480230414593],
"2026123103/slow_freq_05_25/all/lightgbm":[42.83367460701421,19.453941899746813,11.65494183182273,2.429191799660628,42.82929536597878,19.501375039997946,11.716759483923582,2.3525625735793154],
"2026123103/slow_freq_05_25/all/blend":[44.46946748235597,19.915099229987163,11.820532059493733,0.8491089366675146,44.467094490560534,19.958883886321427,11.882225830396557,0.7736618006213586],
"2026123103/slow_freq_05_25/slow/mean28":[185.74561403508773,107.67543859649123,68.42105263157895,9.210526315789462,184.08602150537635,107.52688172043011,69.03225806451613,7.0967741935483755],
"2026123103/slow_freq_05_25/slow/lightgbm":[100.20197368421053,99.92960526315788,99.72065789473685,-99.72065789473685,100.19806451612902,99.93096774193548,99.72606451612904,-99.72606451612904],
"2026123103/slow_freq_05_25/slow/blend":[173.73107404781643,103.50094021124286,63.84726740804367,-5.993968795877146,172.30402100172967,103.43318007812204,64.54699771627509,-7.813440367569848],
"2026123103/slow_freq_05_25/medium/mean28":[62.98434354402224,25.71665991294036,16.046007925864732,-0.5435319326876127,62.94166258813606,25.683738301580476,16.0679930844037,-0.5695767479985359],
"2026123103/slow_freq_05_25/medium/lightgbm":[62.28604458797132,26.845177628996936,16.60880888398209,5.3299323389058495,62.243546496686065,26.811960491000516,16.63064666098524,5.302349430646709],
"2026123103/slow_freq_05_25/medium/blend":[62.44060228444312,26.062345092432214,15.78894565816799,1.9382390289638414,62.39806371890076,26.02933295597295,15.810998133990745,1.9115443085477368],
"2026123103/slow_freq_05_25/fast/mean28":[38.821460252975754,18.392422666418078,12.191954756133862,-0.2210656121103883,38.819827727093305,18.440524501563427,12.244147196274096,-0.2868922905638049],
"2026123103/slow_freq_05_25/fast/lightgbm":[35.68821141036947,15.970913044958726,8.873810779208782,2.812605980621297,35.684582099530054,16.026349152005334,8.92819228258136,2.7447779125389666],
"2026123103/slow_freq_05_25/fast/blend":[36.86996405290263,16.800301573556744,9.835043188524876,0.5806427052946828,36.8698895940353,16.85075744077414,9.888790542644255,0.5142871196531207],
"2026123103/slow_freq_15_55/all/mean28":[47.31358038656385,21.252212953107318,13.781273887922556,-0.23470716231431737,47.316716497411974,21.305056094434388,13.853374762458008,-0.3230136385879275],
"2026123103/slow_freq_15_55/all/lightgbm":[43.7231799544839,20.30458157641608,12.556693627682062,1.3481181771850759,43.726508229311214,20.3624784694359,12.6298784299505,1.2584106753211817],
"2026123103/slow_freq_15_55/all/blend":[45.61660008294591,20.152163408150887,12.012081821445413,0.7245503025676621,45.62143709264541,20.20693809670409,12.085748682636124,0.6353947469784558],
"2026123103/slow_freq_15_55/slow/mean28":[151.69762972453557,64.75336322869956,40.17937219730942,2.5112107623318347,150.96627510420615,65.25198938992042,41.02564102564103,1.0610079575596782],
"2026123103/slow_freq_15_55/slow/lightgbm":[104.11583953261479,88.53378789548839,86.01208592400921,-85.31239542452431,104.05761368599954,88.69599779263443,86.20996976593304,-85.52017762895191],
"2026123103/slow_freq_15_55/slow/blend":[146.1076333322375,64.17867057154612,41.24222034069909,-7.245527091535328,145.45535912064085,64.68542677919886,42.07345329785985,-8.557703542937126],
"2026123103/slow_freq_15_55/medium/mean28":[62.98434354402224,25.71665991294036,16.046007925864732,-0.5435319326876127,62.94166258813606,25.683738301580476,16.0679930844037,-0.5695767479985359],
"2026123103/slow_freq_15_55/medium/lightgbm":[62.28604458797132,26.845177628996936,16.60880888398209,5.3299323389058495,62.243546496686065,26.811960491000516,16.63064666098524,5.302349430646709],
"2026123103/slow_freq_15_55/medium/blend":[62.44060228444312,26.062345092432214,15.78894565816799,1.9382390289638414,62.39806371890076,26.02933295597295,15.810998133990745,1.9115443085477368],
"2026123103/slow_freq_15_55/fast/mean28":[38.821460252975754,18.392422666418078,12.191954756133862,-0.2210656121103883,38.819827727093305,18.440524501563427,12.244147196274096,-0.2868922905638049],
"2026123103/slow_freq_15_55/fast/lightgbm":[35.68821141036947,15.970913044958726,8.873810779208782,2.812605980621297,35.684582099530054,16.026349152005334,8.92819228258136,2.7447779125389666],
"2026123103/slow_freq_15_55/fast/blend":[36.86996405290263,16.800301573556744,9.835043188524876,0.5806427052946828,36.8698895940353,16.85075744077414,9.888790542644255,0.5142871196531207],
"2026123103/variability_low/all/mean28":[41.40604901941538,18.987581882968307,12.505237125278265,-0.21454147989557917,41.42206662636185,19.049650302392486,12.576802229871586,-0.29615958526845454],
"2026123103/variability_low/all/lightgbm":[37.087833082775006,18.26851505140263,11.88665182459443,3.1236435013082273,37.10265663785124,18.331171621377994,11.958722892291014,3.0392949747137554],
"2026123103/variability_low/all/blend":[39.35029571550772,17.79407570956092,10.679646041831196,0.899668586263566,39.36460114415332,17.857120340489953,10.752704362847295,0.8171391285159458],
"2026123103/variability_low/slow/mean28":[146.54000445732115,61.31045241809672,39.54758190327613,5.226209048361932,145.86032722081916,61.87548039969254,40.4304381245196,3.6894696387394297],
"2026123103/variability_low/slow/lightgbm":[106.01769051507054,86.47331961227843,81.7368293847057,-79.96462702557638,105.92980725620325,86.67086529050034,82.00354747977917,-80.25722663089078],
"2026123103/variability_low/slow/blend":[142.2477978636707,62.817970997442096,41.17479209172443,-5.945807156538015,141.63080465889766,63.36098295059244,42.03388429023114,-7.319388758402563],
"2026123103/variability_low/medium/mean28":[57.25691120725965,23.661551862771375,15.127981774323237,-0.6385687483248457,57.24321406317749,23.650780888826354,15.135374163333399,-0.6472231713935396],
"2026123103/variability_low/medium/lightgbm":[54.90325761699935,24.642244482095737,16.221890789569958,10.475930336858667,54.88976547714942,24.631388089405025,16.22918789863802,10.466307836176073],
"2026123103/variability_low/medium/blend":[55.909187321476246,23.11831934694506,13.859414113963508,1.7411245814985015,55.89560756471974,23.107595688784016,13.866916995758304,1.7322628861251455],
"2026123103/variability_low/fast/mean28":[32.324924340864705,15.893685799419742,10.64808705141274,-0.2749545858490812,32.32390419318411,15.93947564926676,10.696732753181362,-0.3292477135280654],
"2026123103/variability_low/fast/lightgbm":[28.690781738706825,13.663899990869378,7.892486946441284,3.757671882711525,28.685283087363885,13.710903799006388,7.942632874634574,3.7011832794343102],
"2026123103/variability_low/fast/blend":[30.11833833619396,14.386881021595512,8.512257432196963,0.8743241217272867,30.113882914771228,14.433491218466187,8.562065939855872,0.8194052943020649],
"2026123103/variability_high/all/mean28":[60.01244581592819,25.94861867595807,16.93543414311968,-0.47358717789929305,59.986035368544,25.988571501805104,17.02187529897541,-0.617270041896049],
"2026123103/variability_high/all/lightgbm":[57.505703855513374,25.155199689183295,15.249822416056693,-2.479906171799176,57.48417725320618,25.229774251824708,15.372173336723963,-2.620692581970656],
"2026123103/variability_high/all/blend":[58.990490683315734,24.975363060950347,15.04122653369814,0.8171121988575614,58.96550202389045,25.026876784378445,15.130402292023799,0.6715659964991311],
"2026123103/variability_high/slow/mean28":[152.66129032258064,64.71774193548387,42.096774193548384,4.3548387096774155,151.86656076250992,65.25019857029389,42.970611596505165,2.779984114376486],
"2026123103/variability_high/slow/lightgbm":[103.7711052222447,92.15861687972455,89.47954403905365,-89.37338408509802,103.7141941823538,92.27695387677397,89.63831184148255,-89.53375398373436],
"2026123103/variability_high/slow/blend":[147.08928819843513,64.51233276236547,42.28475542563618,-5.989974143720866,146.37864762991228,65.04788929732581,43.15575593946692,-7.408711626857723],
"2026123103/variability_high/medium/mean28":[73.98437568702458,29.70520095926952,18.53020801272186,-0.6353044526520993,73.95876669578642,29.660304731869285,18.558408009948334,-0.6696986013358474],
"2026123103/variability_high/medium/lightgbm":[74.1563241054773,30.46121735593865,18.994645266852956,-3.422092594440088,74.13105733301036,30.416059440619875,19.02268450352071,-3.455522122790922],
"2026123103/variability_high/medium/blend":[74.43090068260929,31.115213529068313,19.732818208114352,3.0439199738453118,74.40513713097114,31.069829239165554,19.760601933206733,3.008252296457342],
"2026123103/variability_high/fast/mean28":[52.1035804967791,23.330259731129942,15.514958692149968,-0.5914978134592267,52.06303752152809,23.362472654296553,15.580319238180873,-0.7222236882614245],
"2026123103/variability_high/fast/lightgbm":[50.35745106962197,21.022281803953174,11.376660213477127,0.9159846556708651,50.32079996572722,21.103270226966842,11.493203198902515,0.7832763853975414],
"2026123103/variability_high/fast/blend":[50.75753352895073,21.54164819756644,12.522784819355111,0.32237079072046787,50.71868745512527,21.590089668274366,12.592080185230174,0.19044314474067534],
"2026123103/weekly_phase_diverse/all/mean28":[47.27165292905528,21.27705477577235,13.70492078602914,-0.28026315332374313,47.28033247500676,21.337821568826655,13.799157085729389,-0.3891595016799774],
"2026123103/weekly_phase_diverse/all/lightgbm":[44.04600457084105,20.53879775131169,12.67898263889768,1.2459739329045358,44.05692750420632,20.60037073877298,12.774339287702277,1.1354108969830137],
"2026123103/weekly_phase_diverse/all/blend":[45.819335280259345,20.232033751322533,12.262775308936055,1.0220583616643877,45.82879631393786,20.293941732441674,12.358586466144155,0.911739846926126],
"2026123103/weekly_phase_diverse/slow/mean28":[146.61157941437446,59.78260869565217,37.267080745341616,1.7080745341614894,145.93398185594054,60.3672532517215,38.17903596021423,0.22953328232593626],
"2026123103/weekly_phase_diverse/slow/lightgbm":[104.7116621848287,88.26072658123023,84.39259499007022,-83.70145864245997,104.6431682433507,88.43138166535924,84.61948152043645,-83.93839229647163],
"2026123103/weekly_phase_diverse/slow/blend":[142.2813682082028,60.62814122175223,39.40926448993386,-7.284221537319007,141.66671939721897,61.20049418027305,40.29007854861118,-8.632040811068768],
"2026123103/weekly_phase_diverse/medium/mean28":[63.293774727460224,26.39382358669881,17.006778353150484,-0.2987311203499102,63.22447999295892,26.3276430350346,17.050234093606115,-0.3509352929023057],
"2026123103/weekly_phase_diverse/medium/lightgbm":[62.3152580998541,26.177225978384907,16.422921690026854,5.788284235333678,62.24803418897549,26.11115883850618,16.466683141275638,5.732892865631958],
"2026123103/weekly_phase_diverse/medium/blend":[62.830956092724186,26.020770249470374,16.267272246421328,2.1169879081068856,62.76598236083928,25.954785030734286,16.311115196637008,2.0635188508201554],
"2026123103/weekly_phase_diverse/fast/mean28":[38.32833099739058,18.170162984233336,11.747584483262875,-0.3477280582808224,38.33839783283144,18.23355692430638,11.815954023574822,-0.4249291182609216],
"2026123103/weekly_phase_diverse/fast/lightgbm":[35.79402674816761,16.179780872127065,8.7953798632798,2.8939053977530222,35.803796890559134,16.244716770108603,8.866036489691238,2.814193029861959],
"2026123103/weekly_phase_diverse/fast/blend":[36.65703257885659,16.83422799295352,9.941793787323881,0.9691728028556204,36.66595399839522,16.898656887828714,10.01156228175009,0.8909515338989722],
"2026123103/annual_phase_diverse/all/mean28":[48.004047558042075,21.00302633306027,13.62614460441859,1.143577450886127,47.39775015260382,20.86323175725345,13.888082841027014,0.3696111806582008],
"2026123103/annual_phase_diverse/all/lightgbm":[44.623643282951846,20.450770533450516,12.4885521731252,-1.3607204963875745,44.117675537498066,20.406959817888403,12.978162763811456,-2.1155234920839856],
"2026123103/annual_phase_diverse/all/blend":[46.56710018221623,20.57852985972021,12.586262513383721,2.4984852444295056,45.957912851206835,20.41679099939451,12.852123180628942,1.7141510105809459],
"2026123103/annual_phase_diverse/slow/mean28":[145.21276595744678,59.290780141843975,37.94326241134752,4.893617021276594,144.61161651504548,59.83205038488453,38.76836948915325,3.4989503149055263],
"2026123103/annual_phase_diverse/slow/lightgbm":[105.39076925154326,87.64301575981293,84.40775907584637,-80.82109101930726,105.31909352321624,87.80731436062717,84.61507368575464,-81.07609400785391],
"2026123103/annual_phase_diverse/slow/blend":[142.46950784746033,61.85935575328916,42.29690697562611,-0.6918154423847612,141.90483279560465,62.36647418624053,43.064127946559,-2.012218176180905],
"2026123103/annual_phase_diverse/medium/mean28":[63.17362218298256,25.711612522471913,16.352666667053157,0.06677078677349922,63.090704156986575,25.650196474654564,16.46087597722731,-0.08131462836387102],
"2026123103/annual_phase_diverse/medium/lightgbm":[62.00873486725313,25.62187305981155,15.599419694227308,1.6786533460874646,61.93530454290171,25.560589814376826,15.708743709011147,1.52818256070109],
"2026123103/annual_phase_diverse/medium/blend":[62.549720331445656,26.174511529242988,16.12267318787235,2.494472656660315,62.46855799315944,26.112410452908723,16.2312228575842,2.3427945679870112],
"2026123103/annual_phase_diverse/fast/mean28":[39.461449268042145,18.056625719335912,11.842038730913183,1.363033921890335,38.70985419552771,17.873357026501353,12.137591003252377,0.4032400017499272],
"2026123103/annual_phase_diverse/fast/lightgbm":[36.6731531585907,16.3014636497319,8.84806252217529,0.5221537570725331,36.04699420976348,16.259986484729765,9.470669987647609,-0.4296779737121307],
"2026123103/annual_phase_diverse/fast/blend":[37.803390181672164,17.230257519776526,10.338677006073596,2.6157170234454585,37.04828008078051,17.02044696943938,10.642960179099054,1.6440616033260569],
"2026123103/spikes_none/all/mean28":[45.853970248042536,19.176015274608954,12.25114700814081,-0.8293155506220683,45.87618520302606,19.209175622477282,12.28714848097271,-0.8700031559889044],
"2026123103/spikes_none/all/lightgbm":[42.67082806808235,19.535845261123853,13.065799026131307,3.261425949600356,42.69434899804794,19.568857978464358,13.101466264708364,3.219060000711511],
"2026123103/spikes_none/all/blend":[44.39030576979416,18.618846496063544,11.07717928785804,-0.5060224874770521,44.41312123492855,18.65223543833465,11.113662414472826,-0.5468427330555004],
"2026123103/spikes_none/slow/mean28":[147.42047426257952,59.91902834008097,37.89473684210526,2.26720647773279,146.70198222829802,60.526315789473685,38.83572567783094,0.7177033492822938],
"2026123103/spikes_none/slow/lightgbm":[104.22873952411483,89.28239245035196,86.09037869907725,-85.35607920744657,104.1646677131434,89.44478044352844,86.30113053696999,-85.57795679521253],
"2026123103/spikes_none/slow/blend":[142.2721024030603,60.877141830590276,40.43968463967225,-8.926363086456961,141.63161600301393,61.46991240891467,41.34211366028327,-10.306266676056099],
"2026123103/spikes_none/medium/mean28":[61.94211776920242,23.601951395790046,14.107801902543976,-0.7264197976999498,61.94211776920242,23.601951395790046,14.107801902543976,-0.7264197976999498],
"2026123103/spikes_none/medium/lightgbm":[61.268464869367286,25.887224204211723,16.952405795128918,7.239904318454839,61.268464869367286,25.887224204211723,16.952405795128918,7.239904318454839],
"2026123103/spikes_none/medium/blend":[61.58429726037646,24.292351337107018,14.83917386086131,1.0957875540126873,61.58429726037646,24.292351337107018,14.83917386086131,1.0957875540126873],
"2026123103/spikes_none/fast/mean28":[36.923663443391575,16.254065468470973,10.714643448806513,-0.9753466152677613,36.923663443391575,16.254065468470973,10.714643448806513,-0.9753466152677613],
"2026123103/spikes_none/fast/lightgbm":[34.37703154583494,14.932897095656575,9.146470864713036,5.185833570281873,34.37703154583494,14.932897095656575,9.146470864713036,5.185833570281873],
"2026123103/spikes_none/fast/blend":[35.23373676837187,15.23552287751378,8.785002513265885,-0.7217318678139383,35.23373676837187,15.23552287751378,8.785002513265885,-0.7217318678139383],
"2026123103/spikes_high/all/mean28":[51.57857750926748,25.302815687334817,15.951683981988788,0.08935832514928044,51.36180734547541,25.18933591196535,15.964084938206613,-0.4672017915266416],
"2026123103/spikes_high/all/lightgbm":[47.695424805988694,23.559383495086895,13.857209913598979,-4.048266494420453,47.54980315740936,23.53660852449131,14.202454382034547,-4.581818800966752],
"2026123103/spikes_high/all/blend":[50.15775227973773,24.4658214148748,14.807820112311049,1.0435382184826911,49.96240659972502,24.35712409292188,14.985513185385821,0.4816722582920344],
"2026123103/spikes_high/slow/mean28":[146.58626571983973,63.354623715634546,38.58928075534573,1.6995279089141886,145.79274522496667,63.97881749194737,39.635311459300105,-0.03275645575148959],
"2026123103/spikes_high/slow/lightgbm":[104.71024975021801,88.20507451335155,84.97955307723343,-84.58134393626494,104.63001838470684,88.4059816898452,85.23540171182988,-84.8439754093165],
"2026123103/spikes_high/slow/blend":[141.91080091928384,63.7309942412898,41.19331910200965,-9.112922642890558,141.19691928545643,64.34877716407833,42.19499429118763,-10.661034677362258],
"2026123103/spikes_high/medium/mean28":[65.09743693811879,28.489339704714233,17.539929701870367,0.6601832122238609,65.03073901321383,28.411016548761204,17.600706102876277,0.5859925931992097],
"2026123103/spikes_high/medium/lightgbm":[63.97022780329361,27.635064348056577,15.52869224817043,0.5968765648681371,63.909107277335565,27.557370827531436,15.590951012380279,0.5227326053984939],
"2026123103/spikes_high/medium/blend":[64.50946399627676,28.348114578341512,17.193010862056667,2.2472749453959957,64.4439279774323,28.269895511008365,17.254042956253826,2.1719145756876537],
"2026123103/spikes_high/fast/mean28":[43.683402564579346,22.864484479154342,14.600969237444211,-0.15545770641617337,43.42896636308955,22.703568535610426,14.553524040896109,-0.8234996285137774],
"2026123103/spikes_high/fast/lightgbm":[40.30589661853203,19.85156294587942,10.691611598155033,-2.587715997947737,40.13993126510562,19.82099550059987,11.107213191416681,-3.2394841161218895],
"2026123103/spikes_high/fast/blend":[42.112023879019375,21.75671583592896,13.060002923037125,1.0269967581846562,41.886261202179746,21.60338619951185,13.239045676588741,0.3510432453763439],
"2026123103/spike_multiplier_wider/all/mean28":[48.27604421803842,22.313189196113072,14.722709643204748,-0.07254624879705776,48.2182101734238,22.347434438173174,14.863210966442415,-0.32013863233151996],
"2026123103/spike_multiplier_wider/all/lightgbm":[44.4113549494645,21.161794467762178,13.169429008866585,0.26643414971434953,44.37548851008584,21.207938266019536,13.34086300995101,0.01800186721630652],
"2026123103/spike_multiplier_wider/all/blend":[46.42353787271629,21.08178198914958,12.733116558073425,0.7582517919319278,46.37995538671792,21.11823114493346,12.8785475385346,0.5086009223716733],
"2026123103/spike_multiplier_wider/slow/mean28":[147.87885536131833,61.379579111457524,39.75058456742011,4.053000779423225,147.18016238753566,61.9431643625192,40.62980030721966,2.5345622119815645],
"2026123103/spike_multiplier_wider/slow/lightgbm":[104.03546657274329,89.83276589370448,87.30941048535739,-86.07974201176432,103.9765772755988,89.98113566944917,87.49460341990286,-86.28287941712259],
"2026123103/spike_multiplier_wider/slow/blend":[142.21950754654083,61.64501622923077,40.748907522932285,-8.508309455196816,141.60340106160666,62.2047279739655,41.6135548017835,-9.843441652087185],
"2026123103/spike_multiplier_wider/medium/mean28":[63.671088479875124,27.032364504819753,17.18477617846294,-0.3193317520049334,63.52243137862473,26.84292022177219,17.32477919305714,-0.5086260723722955],
"2026123103/spike_multiplier_wider/medium/lightgbm":[62.7430273416008,27.65940109802477,16.762710788309832,4.118180074950047,62.6176105352908,27.482174745909923,16.920779011240967,3.9204588870649455],
"2026123103/spike_multiplier_wider/medium/blend":[62.98125497815075,27.132357529399357,16.467265094369854,2.3823835153966244,62.8603238795358,26.94272335886446,16.60863066777718,2.1879586179137815],
"2026123103/spike_multiplier_wider/fast/mean28":[39.55450574453511,19.327420655030956,12.994972744623375,-0.14212090195320404,39.50622518594403,19.398348095596322,13.097029946351253,-0.36376839546925793],
"2026123103/spike_multiplier_wider/fast/lightgbm":[36.184253358529936,16.506269218775774,9.271567632200583,2.1557307267806802,36.15330925409718,16.591401097504257,9.413214482911329,1.9289828540198337],
"2026123103/spike_multiplier_wider/fast/blend":[37.45787287024486,17.602175723230168,10.476543551396599,0.56172448284953,37.41874212420403,17.675774721673154,10.584190732836827,0.33851471335912675],
"2026123103/noise_floor_zero/all/mean28":[47.30070172312604,21.177527507913595,13.76452849308729,-0.2531892794197539,47.30273462103595,21.22867533981683,13.834689280832773,-0.33920865639520326],
"2026123103/noise_floor_zero/all/lightgbm":[43.885051977747004,20.412712611364054,12.648311800392998,1.2817190557144689,43.88705044371584,20.4687267203377,12.71943518798284,1.194376008761515],
"2026123103/noise_floor_zero/all/blend":[45.634837894970566,20.102526293176556,12.038824213028322,0.6968208554848199,45.63850583683437,20.155557154859064,12.110473208827194,0.6099822114136658],
"2026123103/noise_floor_zero/slow/mean28":[143.07574146283824,58.436724565756826,37.468982630272954,1.5715467328370538,142.54785247432307,58.94607843137255,38.23529411764706,0.32679738562091365],
"2026123103/noise_floor_zero/slow/lightgbm":[105.7803017730611,87.47745623966203,83.90062154374459,-81.18336547376839,105.70946474152848,87.63091878574461,84.09791784835556,-81.41396148511926],
"2026123103/noise_floor_zero/slow/blend":[139.0110042349354,58.80534227636863,40.02028821841741,-7.71535084693937,138.5329282026445,59.310178768079794,40.755333705936806,-8.846290174795506],
"2026123103/noise_floor_zero/medium/mean28":[62.98434354402224,25.71665991294036,16.046007925864732,-0.5435319326876127,62.94166258813606,25.683738301580476,16.0679930844037,-0.5695767479985359],
"2026123103/noise_floor_zero/medium/lightgbm":[62.28604458797132,26.845177628996936,16.60880888398209,5.3299323389058495,62.243546496686065,26.811960491000516,16.63064666098524,5.302349430646709],
"2026123103/noise_floor_zero/medium/blend":[62.44060228444312,26.062345092432214,15.78894565816799,1.9382390289638414,62.39806371890076,26.02933295597295,15.810998133990745,1.9115443085477368],
"2026123103/noise_floor_zero/fast/mean28":[38.821460252975754,18.392422666418078,12.191954756133862,-0.2210656121103883,38.819827727093305,18.440524501563427,12.244147196274096,-0.2868922905638049],
"2026123103/noise_floor_zero/fast/lightgbm":[35.68821141036947,15.970913044958726,8.873810779208782,2.812605980621297,35.684582099530054,16.026349152005334,8.92819228258136,2.7447779125389666],
"2026123103/noise_floor_zero/fast/blend":[36.86996405290263,16.800301573556744,9.835043188524876,0.5806427052946828,36.8698895940353,16.85075744077414,9.888790542644255,0.5142871196531207],
"2026123103/noise_laplace/all/mean28":[45.70715276195962,20.916243567680283,13.741126773968977,-0.11678326183806895,45.70994100156055,20.967389733733913,13.81518578059182,-0.2025396777668841],
"2026123103/noise_laplace/all/lightgbm":[41.37782351744686,19.95611414513857,12.500122452718868,2.6564497765197146,41.37457109659162,19.99974203087805,12.575246944477433,2.568312354715524],
"2026123103/noise_laplace/all/blend":[43.6657828707031,19.799461986803703,11.930234143197447,1.1339371439658097,43.66552239800196,19.851566984469677,12.0058479221506,1.0471069009934388],
"2026123103/noise_laplace/slow/mean28":[145.45505117935025,60.63084112149533,38.70716510903427,4.439252336448597,144.89560439560438,61.11538461538461,39.46153846153846,3.1538461538461524],
"2026123103/noise_laplace/slow/lightgbm":[105.41938529896746,86.21639566688653,81.69593855139217,-80.73659213219668,105.35268517221094,86.38604002790946,81.92121930768273,-80.97368022903119],
"2026123103/noise_laplace/slow/blend":[141.19158715278286,62.42376389191709,42.33014515290649,-5.520237192172801,140.6846137724409,62.886240644016574,43.03992798179379,-6.683065042115289],
"2026123103/noise_laplace/medium/mean28":[61.739285506921796,25.15305760385015,16.104111427225867,-0.3390169476217204,61.70037229587986,25.109473046091537,16.13332817407343,-0.3737238893080788],
"2026123103/noise_laplace/medium/lightgbm":[60.042040153447715,26.17604084769405,16.233476415822743,8.773367838039078,60.00376199817995,26.132100035976237,16.262648111307396,8.73548750795444],
"2026123103/noise_laplace/medium/blend":[60.731155459533326,24.968466105748245,14.990965118506638,2.29452904798691,60.692593329824284,24.924945831986886,15.020569518604669,2.258904973792939],
"2026123103/noise_laplace/fast/mean28":[36.77484813651008,18.065050560486505,12.047471152287017,-0.2111622508223078,36.77012584888357,18.114256518454642,12.10029096199309,-0.2710903448720885],
"2026123103/noise_laplace/fast/lightgbm":[32.89263449572727,15.478035916029732,8.731163798898647,3.7106808300701353,32.87690365796348,15.5174024220157,8.785975213913035,3.648397476791953],
"2026123103/noise_laplace/fast/blend":[34.475645211872894,16.53508710655971,9.807682885722798,0.9971026118352032,34.46574673140159,16.5852118826625,9.861847798197056,0.9364488954416851],
"all/baseline/all/mean28":[48.16920623959274,21.266823129462637,13.942069524510847,-0.5810240801851779,48.101082371161326,21.304452921785213,14.023388081909015,-0.7951367602027944],
"all/baseline/all/lightgbm":[44.93140939375083,20.745467980979065,13.139639538742239,0.7439530149447222,44.86609280840669,20.79373694293533,13.237823118139346,0.5269994168516436],
"all/baseline/all/blend":[46.791365289557774,20.517630370683495,12.886027827033942,-0.0033172190063556206,46.726968617991545,20.55621144463072,12.977387609420632,-0.2185069568517411],
"all/baseline/slow/mean28":[141.6146870329352,59.16047934017658,37.812554351035324,-1.1038746593653135,141.10622821648974,59.6696641733987,38.589123642521876,-2.3398495700990005],
"all/baseline/slow/lightgbm":[105.83544301119036,85.24781260509477,80.98187040599271,-78.17817840570852,105.75730990840242,85.44441724079246,81.23796514392943,-78.47855899863079],
"all/baseline/slow/blend":[138.92332237928002,62.45926223863381,43.42960772245726,-7.428271779984159,138.44581242881668,62.919228297878554,44.120544524843,-8.592066855922475],
"all/baseline/medium/mean28":[62.21602292279476,25.627434685564218,16.0278739953595,0.09741542551626425,62.19228912938375,25.62289245082778,16.049364954664675,0.07186419345439649],
"all/baseline/medium/lightgbm":[61.01786621844409,25.98076866215556,15.82322191199216,5.394239585777245,60.996878724632595,25.965127228678682,15.832019837248685,5.3673368060151],
"all/baseline/medium/blend":[61.704066716426475,25.599031259997695,15.782311192268239,1.408054774251314,61.68061919869386,25.586752759478994,15.797571498762402,1.3820744136647551],
"all/baseline/fast/mean28":[39.85636047445048,18.32948118932659,12.313364949112403,-0.770163989695033,39.76349536173021,18.349840611058593,12.378291098690777,-1.003529573945109],
"all/baseline/fast/lightgbm":[37.255275014541596,16.453755248666127,9.54735944474802,2.4214600666492685,37.16201944421536,16.494666162452823,9.642837565679443,2.1803983578959096],
"all/baseline/fast/blend":[38.245477797602334,17.179357486027893,10.720321259355389,-0.15647191564900947,38.15740545275892,17.203710814325035,10.801331788405363,-0.3911923779255253],
"all/slow_base_higher/all/mean28":[49.53923741925885,21.689244213792385,14.194195032960149,-0.5089458036577696,49.45173989294558,21.696973580362528,14.242219312880021,-0.6823569830909308],
"all/slow_base_higher/all/lightgbm":[46.421049143255914,21.674783979249984,14.015322358739162,-0.2579740032566382,46.334921427932386,21.691832956586115,14.078451288516339,-0.43194354101429266],
"all/slow_base_higher/all/blend":[48.24440672753034,21.08038595342247,13.31583416819244,0.06702831900332146,48.15990586776791,21.088487973386993,13.372984169824635,-0.10722720553459592],
"all/slow_base_higher/slow/mean28":[124.03595986741922,49.52923510425893,31.484107157817576,0.4331216509059977,124.03595986741922,49.52923510425893,31.484107157817576,0.4331216509059977],
"all/slow_base_higher/slow/lightgbm":[105.5590355082408,72.81398361028971,66.01530244162039,-60.51007101477305,105.5590355082408,72.81398361028971,66.01530244162039,-60.51007101477305],
"all/slow_base_higher/slow/blend":[123.50037453134362,53.55739463267361,37.31928890999125,-2.741888283317358,123.50037453134362,53.55739463267361,37.31928890999125,-2.741888283317358],
"all/slow_base_higher/medium/mean28":[62.21602292279476,25.627434685564218,16.0278739953595,0.09741542551626425,62.19228912938375,25.62289245082778,16.049364954664675,0.07186419345439649],
"all/slow_base_higher/medium/lightgbm":[61.01786621844409,25.98076866215556,15.82322191199216,5.394239585777245,60.996878724632595,25.965127228678682,15.832019837248685,5.3673368060151],
"all/slow_base_higher/medium/blend":[61.704066716426475,25.599031259997695,15.782311192268239,1.408054774251314,61.68061919869386,25.586752759478994,15.797571498762402,1.3820744136647551],
"all/slow_base_higher/fast/mean28":[39.85636047445048,18.32948118932659,12.313364949112403,-0.770163989695033,39.76349536173021,18.349840611058593,12.378291098690777,-1.003529573945109],
"all/slow_base_higher/fast/lightgbm":[37.255275014541596,16.453755248666127,9.54735944474802,2.4214600666492685,37.16201944421536,16.494666162452823,9.642837565679443,2.1803983578959096],
"all/slow_base_higher/fast/blend":[38.245477797602334,17.179357486027893,10.720321259355389,-0.15647191564900947,38.15740545275892,17.203710814325035,10.801331788405363,-0.3911923779255253],
"all/slow_freq_05_25/all/mean28":[46.7983270248027,21.00675108700588,13.771578032587218,-0.552992854962364,46.72050970101511,21.028858355252925,13.836487781708605,-0.750174597017995],
"all/slow_freq_05_25/all/lightgbm":[43.71969073426025,19.69685052230316,12.074242356907046,1.9882019155447572,43.64378715546394,19.73124078883515,12.157922765583093,1.7859959520264328],
"all/slow_freq_05_25/all/blend":[45.375381355701236,20.125874157919284,12.519156601409986,0.09530913168636267,45.30117662985568,20.14905596983315,12.594514609120182,-0.10294712009001539],
"all/slow_freq_05_25/slow/mean28":[176.49987485587903,100.00943299411554,62.92553841058683,0.5235605543127824,175.41147596522728,100.00874743321043,63.469086635484985,-0.9138543127136174],
"all/slow_freq_05_25/slow/lightgbm":[100.21765260027689,99.93332747669994,99.72827771881055,-99.6879706170831,100.21476048323669,99.93487309634811,99.73249575486574,-99.69218865313829],
"all/slow_freq_05_25/slow/blend":[167.53139731810225,98.36858596959064,62.19987363997942,-11.097445581091298,166.57241424196198,98.39396805546271,62.75346458920756,-12.366536990625207],
"all/slow_freq_05_25/medium/mean28":[62.21602292279476,25.627434685564218,16.0278739953595,0.09741542551626425,62.19228912938375,25.62289245082778,16.049364954664675,0.07186419345439649],
"all/slow_freq_05_25/medium/lightgbm":[61.01786621844409,25.98076866215556,15.82322191199216,5.394239585777245,60.996878724632595,25.965127228678682,15.832019837248685,5.3673368060151],
"all/slow_freq_05_25/medium/blend":[61.704066716426475,25.599031259997695,15.782311192268239,1.408054774251314,61.68061919869386,25.586752759478994,15.797571498762402,1.3820744136647551],
"all/slow_freq_05_25/fast/mean28":[39.85636047445048,18.32948118932659,12.313364949112403,-0.770163989695033,39.76349536173021,18.349840611058593,12.378291098690777,-1.003529573945109],
"all/slow_freq_05_25/fast/lightgbm":[37.255275014541596,16.453755248666127,9.54735944474802,2.4214600666492685,37.16201944421536,16.494666162452823,9.642837565679443,2.1803983578959096],
"all/slow_freq_05_25/fast/blend":[38.245477797602334,17.179357486027893,10.720321259355389,-0.15647191564900947,38.15740545275892,17.203710814325035,10.801331788405363,-0.3911923779255253],
"all/slow_freq_15_55/all/mean28":[47.95003974321807,21.229878961344077,13.91271665906399,-0.5957033460819854,47.88078058906575,21.26566591318332,13.992122272100605,-0.8079283023141584],
"all/slow_freq_15_55/all/lightgbm":[44.68999587375124,20.58414081649678,13.000920103600698,0.8789934369092332,44.62353285719102,20.63082962927929,13.097447331367741,0.663680351460684],
"all/slow_freq_15_55/all/blend":[46.531241962279374,20.425366155326884,12.797802848474682,-0.05107850021178026,46.465785744419826,20.46221634476435,12.887399427590424,-0.2642618930981627],
"all/slow_freq_15_55/slow/mean28":[145.15530097367804,62.563835226253424,39.683700120917514,-1.7174823068190554,144.58165007330427,63.05434200975641,40.473768853685016,-2.9997714596659173],
"all/slow_freq_15_55/slow/lightgbm":[104.349231311202,87.22288319273262,84.24950190609663,-83.03705887615153,104.29148516003696,87.40208639796838,84.46939656056041,-83.27491208279386],
"all/slow_freq_15_55/slow/blend":[140.7355049900014,64.2527817666587,43.889389329877154,-10.169467798065632,140.21709495319095,64.71357694845133,44.60828530228163,-11.344686915121448],
"all/slow_freq_15_55/medium/mean28":[62.21602292279476,25.627434685564218,16.0278739953595,0.09741542551626425,62.19228912938375,25.62289245082778,16.049364954664675,0.07186419345439649],
"all/slow_freq_15_55/medium/lightgbm":[61.01786621844409,25.98076866215556,15.82322191199216,5.394239585777245,60.996878724632595,25.965127228678682,15.832019837248685,5.3673368060151],
"all/slow_freq_15_55/medium/blend":[61.704066716426475,25.599031259997695,15.782311192268239,1.408054774251314,61.68061919869386,25.586752759478994,15.797571498762402,1.3820744136647551],
"all/slow_freq_15_55/fast/mean28":[39.85636047445048,18.32948118932659,12.313364949112403,-0.770163989695033,39.76349536173021,18.349840611058593,12.378291098690777,-1.003529573945109],
"all/slow_freq_15_55/fast/lightgbm":[37.255275014541596,16.453755248666127,9.54735944474802,2.4214600666492685,37.16201944421536,16.494666162452823,9.642837565679443,2.1803983578959096],
"all/slow_freq_15_55/fast/blend":[38.245477797602334,17.179357486027893,10.720321259355389,-0.15647191564900947,38.15740545275892,17.203710814325035,10.801331788405363,-0.3911923779255253],
"all/variability_low/all/mean28":[41.84256328179424,18.888913673319877,12.643060452127894,-0.616595171813868,41.79966520972641,18.92419881804401,12.70018336377153,-0.7756923389790139],
"all/variability_low/all/lightgbm":[37.92470779224174,18.68697481614314,12.355576275074485,2.730384691963059,37.88234404469756,18.716999340899175,12.413104332188977,2.565989767235331],
"all/variability_low/all/blend":[40.06598479762435,18.129016866426557,11.48554096262999,0.09855686586104981,40.0235878054345,18.15602334539322,11.550347355384389,-0.06154214690374077],
"all/variability_low/slow/mean28":[139.98544500006335,57.98042139039165,37.15074723304545,0.014648912680186976,139.49835660865497,58.49877536341425,37.92829603099,-1.2342442819997492],
"all/variability_low/slow/lightgbm":[105.82607657318725,84.25586527371244,79.86139658653556,-76.04043362644589,105.75080288214332,84.46766607908282,80.13125438411876,-76.35951356641465],
"all/variability_low/slow/blend":[136.96423342555232,61.691311322356036,43.002665431751666,-7.631235180858263,136.51572881463107,62.16675139145427,43.70709549802335,-8.78146898804147],
"all/variability_low/medium/mean28":[56.75380653526528,23.654469910563076,15.189451077395454,-0.08501107545007269,56.74867933183211,23.653483879566576,15.193197277532676,-0.0894089517512234],
"all/variability_low/medium/lightgbm":[54.3817462275673,24.684904684712084,15.995641175253551,10.323113773950755,54.37609977833914,24.683880642346615,15.999340355636777,10.318242444004952],
"all/variability_low/medium/blend":[55.76082191263399,23.352116878762672,14.501459592245956,1.4185530503112178,55.75554021702921,23.351155656216037,14.505240543471956,1.414080910532522],
"all/variability_low/fast/mean28":[33.02343448869791,15.759534329489144,10.830094077734296,-0.8055102891730298,32.9518967066674,15.772619965092387,10.866369793816546,-0.9707397203719569],
"all/variability_low/fast/lightgbm":[29.824310622376206,14.075253088934446,8.43575502294024,3.477615601435036,29.750498097956537,14.08355997207893,8.475624284872746,3.305247118762253],
"all/variability_low/fast/blend":[31.0397418019649,14.663261579330294,9.229089013836639,-0.01563251055229284,30.96841477355831,14.665153886389868,9.27588733658659,-0.1820394028658717],
"all/variability_high/all/mean28":[60.37445741831433,25.613400636897527,16.700867605981177,-0.5918166687147398,60.157970024275485,25.671606876427724,16.856002795385372,-0.9935533883043345],
"all/variability_high/all/lightgbm":[58.00038677479836,25.10390219340395,15.66555666714488,-2.9991191581765357,57.8015207524071,25.180084406286543,15.83541885863134,-3.390770136618873],
"all/variability_high/all/blend":[59.532578201310045,25.056684970036883,15.834777926870416,0.10812145567942893,59.32724890859748,25.116292507293466,15.972909711761629,-0.29591493757491755],
"all/variability_high/slow/mean28":[145.8222499808462,62.73090783622146,40.020487141763915,-1.406218422268737,145.24346704783807,63.20325428229622,40.78080912762108,-2.6679060978341127],
"all/variability_high/slow/lightgbm":[104.71943555177488,89.89799806411887,87.35141612862404,-86.16378558143165,104.65438297979317,90.03171091621734,87.52130938335743,-86.35495110165795],
"all/variability_high/slow/blend":[142.2713787630231,64.97104808266117,44.3606001479062,-8.936807013297395,141.73631521378843,65.41085522439985,45.05751715758386,-10.102165386367323],
"all/variability_high/medium/mean28":[73.18496713377112,29.43481829680431,18.297589455804147,-0.04634988086084127,73.13388601558393,29.474813574910804,18.37535769187495,-0.1463808866014255],
"all/variability_high/medium/lightgbm":[72.9757828583197,29.758600640359017,17.840589562309454,-2.8914680290906425,72.91961348175502,29.774020638724664,17.891109684309267,-2.9889038633057874],
"all/variability_high/medium/blend":[73.30878640630975,30.053187210002196,18.941294388182833,1.661337161019108,73.25717464728972,30.076009884345307,18.99811149344815,1.5596872291337074],
"all/variability_high/fast/mean28":[52.850464223708045,22.913283056973174,15.275053517817934,-0.7248743228650061,52.5831224025695,22.95474286815284,15.427166937151995,-1.1904704427049366],
"all/variability_high/fast/lightgbm":[51.28450539193272,21.037675328741624,12.140199883858967,0.24935866562898248,51.03701172208844,21.11698881892256,12.32928026041774,-0.22043665632786796],
"all/variability_high/fast/blend":[51.79477119347794,21.8546405006864,13.699766746308427,-0.03532630050718383,51.54288653968481,21.904697237358516,13.837054974586941,-0.5040159362100011],
"all/weekly_phase_diverse/all/mean28":[48.05669624962973,21.212040701152482,13.92000809878218,-0.6493211134547053,47.98170960221957,21.24664578462034,14.005102043674556,-0.8462400471539007],
"all/weekly_phase_diverse/all/lightgbm":[44.87895038192124,20.598783722456183,13.02275101807565,0.555400656642229,44.814824085264775,20.650296972020186,13.11355188465223,0.3562111630595321],
"all/weekly_phase_diverse/all/blend":[46.74011519984471,20.46691542421373,12.886213625949608,-0.010415925601563403,46.67066815343156,20.50397300641208,12.979617825639814,-0.20839989832805783],
"all/weekly_phase_diverse/slow/mean28":[142.01746445071944,59.42051039830774,37.01905192898883,-0.5692211529683779,141.48246628775252,59.953275970746056,37.83862980251913,-1.8758879465922023],
"all/weekly_phase_diverse/slow/lightgbm":[105.6196854690746,84.81044497264745,80.29962269993482,-78.7746111279063,105.5494721646684,85.02044100334068,80.57176939612448,-79.0672656954913],
"all/weekly_phase_diverse/slow/blend":[139.09155236231356,62.3980896879888,42.325398714035565,-6.937407272996902,138.59759016689347,62.89600415736271,43.074315859788214,-8.153084334955457],
"all/weekly_phase_diverse/medium/mean28":[62.34897349054736,25.65866263953957,16.191076649792805,-0.1949285927983444,62.30734653348544,25.64652181257916,16.21305373926365,-0.2420513970744296],
"all/weekly_phase_diverse/medium/lightgbm":[60.91650781752678,25.74390859745694,15.712345016217618,5.307595700545148,60.87037799268513,25.738063426143977,15.746536890868738,5.257859487884212],
"all/weekly_phase_diverse/medium/blend":[61.821671586658304,25.462612693950014,15.759095247239937,1.1345153740462077,61.778804371144275,25.455274999429626,15.797809829403622,1.0866443153665988],
"all/weekly_phase_diverse/fast/mean28":[39.6331714408533,18.23049635088391,12.257478113343856,-0.7952513340417056,39.5314563849668,18.245337332764727,12.323943351835844,-0.9962453308371044],
"all/weekly_phase_diverse/fast/lightgbm":[37.215860936065845,16.34448586165778,9.448228064682151,2.2046389203408174,37.1269944838829,16.382677002931352,9.521990109940742,1.9976366629577758],
"all/weekly_phase_diverse/fast/blend":[38.120397906875716,17.150882726139503,10.764503333003104,-0.10651368073929957,38.026274261649554,17.167811920512985,10.83722787049266,-0.3086910533318172],
"all/annual_phase_diverse/all/mean28":[48.38943445666574,21.103673177003117,13.831290292117487,0.6637699694165852,47.80155020252457,20.97755535014488,13.930837140169988,-0.21964448495039957],
"all/annual_phase_diverse/all/lightgbm":[45.29723041029267,20.565214318338175,12.904585814751677,-2.074013852865686,44.77843624925961,20.547955137100434,13.277832056478266,-2.933293145548184],
"all/annual_phase_diverse/all/blend":[47.165640728784204,20.701301855159926,13.148393664150465,1.4204573358587917,46.582799431145695,20.551528077229847,13.28443650119895,0.530507211117804],
"all/annual_phase_diverse/slow/mean28":[138.59986735688506,57.4518100426415,36.52424545625006,0.3502534309866798,138.11338838747767,57.98179771479411,37.32744047076478,-0.9347467717750454],
"all/annual_phase_diverse/slow/lightgbm":[105.4280146305577,83.2556478900455,78.92401288528268,-75.9445238290273,105.35930325803658,83.47750205164813,79.20137077644524,-76.2605969838391],
"all/annual_phase_diverse/slow/blend":[137.171814159613,61.19506936024157,42.33316854402515,-1.8769700989732199,136.70991293193316,61.677463101868845,43.05750377683233,-3.1129393833138206],
"all/annual_phase_diverse/medium/mean28":[62.23627546633349,25.613946209155912,16.1884637009644,0.9016501909303496,62.04119546323707,25.613105382105392,16.279264793251826,0.5346198616989393],
"all/annual_phase_diverse/medium/lightgbm":[60.90376972685183,25.322083279813807,15.518533596793777,1.8532136255033278,60.72789476907684,25.39942641048839,15.714051809064445,1.483248065738753],
"all/annual_phase_diverse/medium/blend":[61.66531177955755,25.63216151091607,16.161954425497775,2.1677004890832494,61.4741043197214,25.623269327069966,16.241402164599208,1.796619091770543],
"all/annual_phase_diverse/fast/mean28":[40.23279221206387,18.166515822018333,12.147554998161969,0.6123282410998079,39.533905054951134,17.978319779943945,12.22450430558213,-0.4230822543872429],
"all/annual_phase_diverse/fast/lightgbm":[37.7727978627465,16.48389124466375,9.391550128159627,-0.3690524912442893,37.15238830469179,16.43035223620478,9.82608553771147,-1.394164018631963],
"all/annual_phase_diverse/fast/blend":[38.80003936262157,17.45613468481274,10.985986538554847,1.3141139326846965,38.107743238882556,17.24124454840885,11.120632137861632,0.2715493246777311],
"all/spikes_none/all/mean28":[46.425519316776644,19.293011372575897,12.569337817852318,-0.6751317116895863,46.41567934821828,19.318222344938583,12.605825137651713,-0.7408348117171476],
"all/spikes_none/all/lightgbm":[43.42465289139356,19.532565981713663,13.160411806825717,3.0562787315053783,43.4176128450624,19.55035428247596,13.191297179770086,2.988139675349018],
"all/spikes_none/all/blend":[45.18240407991952,18.82308665627679,11.858673903792393,-0.3857479399506938,45.17321608146483,18.845122957104355,11.90170685022168,-0.45164082113884657],
"all/spikes_none/slow/mean28":[141.3089782212184,57.506556641044426,36.16140118659562,-1.805632308152366,140.79250970542944,58.05635445110472,36.988482400722205,-3.064595180982346],
"all/spikes_none/slow/lightgbm":[105.69641850097024,85.02912321660014,81.22191721803682,-78.01235642562253,105.62239781250881,85.22865967963936,81.47458450179579,-78.30740861897635],
"all/spikes_none/slow/blend":[138.27886489344863,61.38769855597959,42.9176103234657,-8.490189618866594,137.80386075020343,61.88659488572361,43.65711504423048,-9.650015028447388],
"all/spikes_none/medium/mean28":[61.03031717845618,23.78876838222932,14.747446148181954,0.2742264858266108,61.03031717845618,23.78876838222932,14.747446148181954,0.2742264858266108],
"all/spikes_none/medium/lightgbm":[59.90772611817441,25.11873688540682,16.216780495375442,8.07611618374882,59.90772611817441,25.11873688540682,16.216780495375442,8.07611618374882],
"all/spikes_none/medium/blend":[60.67501173512325,23.922752035104853,14.823880691276926,1.3220404231169842,60.67501173512325,23.922752035104853,14.823880691276926,1.3220404231169842],
"all/spikes_none/fast/mean28":[37.91213261385299,16.3130158779511,10.928472398748376,-0.9287998400804406,37.87408533267509,16.306905069387668,10.933637690205858,-0.9669593366337752],
"all/spikes_none/fast/lightgbm":[35.603083578649276,15.107536751708139,9.453905577459722,4.695827510922777,35.56714013543403,15.091805116184656,9.452417523372423,4.655441945174787],
"all/spikes_none/fast/blend":[36.44985202144836,15.469112972232557,9.657818280598216,-0.60938096805682,36.412172970576734,15.45852996337044,9.671799422214281,-0.6477100782785026],
"all/spikes_high/all/mean28":[52.41535199651552,25.051164156387166,16.26691742397087,-0.23768342565723796,51.9868991043929,25.046390852814692,16.45103904108858,-1.0596113218840126],
"all/spikes_high/all/lightgbm":[48.70389400889638,23.620088662567674,14.093896670949391,-4.1353313994157475,48.330296928236514,23.677090825898503,14.53305960054034,-4.925585055653799],
"all/spikes_high/all/blend":[50.93782925489439,24.123677626187664,14.793421149202521,-0.0044304316807758926,50.524286902835556,24.121597321705316,15.07659931063572,-0.8281958139039834],
"all/spikes_high/slow/mean28":[141.23505737316225,61.173706468649705,38.90843850001539,-1.2491423632847471,140.68060668533815,61.706995547850475,39.75117590582112,-2.6061947818050566],
"all/spikes_high/slow/lightgbm":[105.60244160504577,85.394842851443,81.35211875158605,-79.41463632786787,105.52600098032605,85.59730791110516,81.61140702421298,-79.7016713283594],
"all/spikes_high/slow/blend":[138.3612595344956,63.697202498289556,43.50250225885284,-7.823045658296765,137.84870746339422,64.19504979380281,44.276290804251765,-9.077646549144976],
"all/spikes_high/medium/mean28":[65.15441620484074,29.222261546627344,18.589646405690342,0.3063361120459248,64.93086398057207,29.174385774193098,18.670127473205717,0.015012708321560014],
"all/spikes_high/medium/lightgbm":[63.405833399855354,27.79984401413492,15.49054054115798,0.054224674489957644,63.197818234039424,27.762430810490763,15.618819774021475,-0.23622959308179067],
"all/spikes_high/medium/blend":[64.36438966555349,28.62552518419497,17.549326111743746,0.888289982180626,64.14787127508711,28.57055562627287,17.62077304962691,0.5962840148717464],
"all/spikes_high/fast/mean28":[44.67841430488201,22.236283905999823,14.600534248822301,-0.376069497282533,44.20327054037124,22.228009747789667,14.793831533905344,-1.3483496390627436],
"all/spikes_high/fast/lightgbm":[41.61137041697376,19.765958342594747,10.927659383136145,-2.453413069689688,41.19585995236662,19.847568518700342,11.466935461572511,-3.406723354341499],
"all/spikes_high/fast/blend":[43.02970309644082,21.058518761397156,12.739591615763786,0.01609216886210388,42.572967107766516,21.05791669283459,13.073397920878543,-0.9603972534349905],
"all/spike_multiplier_wider/all/mean28":[49.00243387146142,22.28977518348792,14.789058074351601,-0.49951010974482446,48.79438528166971,22.3412698808254,14.967501161388844,-0.9484863439389501],
"all/spike_multiplier_wider/all/lightgbm":[45.624944478803116,21.430399657693684,13.432122793666585,-0.020333044787805815,45.43740257952578,21.494561806837474,13.674249208884094,-0.4715691116614589],
"all/spike_multiplier_wider/all/blend":[47.558505850548954,21.446215646611048,13.506311820985243,0.0669728360276553,47.361651746987505,21.481530092540428,13.711187474438598,-0.38440070329531617],
"all/spike_multiplier_wider/slow/mean28":[141.60119636516959,59.95321243805582,38.75488338679147,-1.06800015057269,141.09679233112624,60.44624523391309,39.511066450418824,-2.2940755030781737],
"all/spike_multiplier_wider/slow/lightgbm":[105.7086055672584,85.50335783621702,81.30762263205438,-79.12229232806554,105.63586865175355,85.68996601682558,81.5447755628388,-79.39129622964779],
"all/spike_multiplier_wider/slow/blend":[138.6357103047832,62.84594596680188,43.65365411324668,-8.209041587530587,138.16673619627088,63.29839343199771,44.337802449448944,-9.341420194471663],
"all/spike_multiplier_wider/medium/mean28":[62.860777042928845,26.81890609610708,17.091681682589382,0.08030665482506506,62.764551896688964,26.780015973836,17.16697794360584,-0.08015558902445642],
"all/spike_multiplier_wider/medium/lightgbm":[61.486697960710806,26.704288846751624,15.916437351788243,4.366611556350151,61.406124146561424,26.68706665369936,16.029256803229735,4.199690792807941],
"all/spike_multiplier_wider/medium/blend":[62.238075931445174,26.558589975994533,16.392658350266608,1.5084868115734544,62.150432735391895,26.50941326744455,16.453158063371898,1.3453474050866627],
"all/spike_multiplier_wider/fast/mean28":[40.754577555081674,19.294923358693286,13.078656041584665,-0.6548945253428383,40.5122505220432,19.353628201370945,13.264386958033622,-1.1650321754123192],
"all/spike_multiplier_wider/fast/lightgbm":[38.0280296202149,17.128043758959453,9.893357855660245,1.7555359380747833,37.80229228805478,17.202264170119463,10.16118015783313,1.2328424690364281],
"all/spike_multiplier_wider/fast/blend":[39.09984958528938,18.10591985589978,11.35159033311376,-0.06555903644326033,38.869914082110434,18.14693601907002,11.578925502061997,-0.57862693033292],
"all/noise_floor_zero/all/mean28":[47.99034139618244,21.192514694703295,13.908490727270514,-0.5930024543055514,47.91318965203774,21.21627999814686,13.974626200882849,-0.7897099646752226],
"all/noise_floor_zero/all/lightgbm":[44.877449279871996,20.637765712917105,13.025968028517795,0.9042075522218114,44.80235826658496,20.672166229775833,13.109003639973986,0.7045805724283822],
"all/noise_floor_zero/all/blend":[46.619295472156544,20.445428111196318,12.861189042141177,0.0010086313659337376,46.54563757517445,20.470010779626136,12.93722696177191,-0.19669238463060096],
"all/noise_floor_zero/slow/mean28":[138.569097844653,57.816949981055416,37.41534360323014,-1.5771865276227415,138.30602263479912,58.10887278183553,37.847753126954956,-2.25667431689725],
"all/noise_floor_zero/slow/lightgbm":[106.07728531200979,83.74473230911198,79.39929442333883,-75.39989524264298,106.03466387698053,83.8560729750899,79.54113069779926,-75.57205015101063],
"all/noise_floor_zero/slow/blend":[136.06928896374666,61.2831776138891,43.53535182402019,-7.616627443612404,135.82425798010183,61.55271154109762,43.925990894900636,-8.252141204435489],
"all/noise_floor_zero/medium/mean28":[62.21602292279476,25.627434685564218,16.0278739953595,0.09741542551626425,62.19228912938375,25.62289245082778,16.049364954664675,0.07186419345439649],
"all/noise_floor_zero/medium/lightgbm":[61.01786621844409,25.98076866215556,15.82322191199216,5.394239585777245,60.996878724632595,25.965127228678682,15.832019837248685,5.3673368060151],
"all/noise_floor_zero/medium/blend":[61.704066716426475,25.599031259997695,15.782311192268239,1.408054774251314,61.68061919869386,25.586752759478994,15.797571498762402,1.3820744136647551],
"all/noise_floor_zero/fast/mean28":[39.85636047445048,18.32948118932659,12.313364949112403,-0.770163989695033,39.76349536173021,18.349840611058593,12.378291098690777,-1.003529573945109],
"all/noise_floor_zero/fast/lightgbm":[37.255275014541596,16.453755248666127,9.54735944474802,2.4214600666492685,37.16201944421536,16.494666162452823,9.642837565679443,2.1803983578959096],
"all/noise_floor_zero/fast/blend":[38.245477797602334,17.179357486027893,10.720321259355389,-0.15647191564900947,38.15740545275892,17.203710814325035,10.801331788405363,-0.3911923779255253],
"all/noise_laplace/all/mean28":[46.190526971148394,20.850196521066486,13.849046559835466,-0.43551492810803694,46.10232643004468,20.87770487124053,13.916104268637818,-0.6532070094122655],
"all/noise_laplace/all/lightgbm":[42.202949253552404,20.322968424192293,12.925248748709286,2.0557428069104744,42.115625772631084,20.34351408991772,13.01445029769387,1.83270719572283],
"all/noise_laplace/all/blend":[44.402176099834314,20.02189630980254,12.534434064514153,0.28406746351688894,44.315307685943395,20.03510487305696,12.614811224307626,0.06506827595287942],
"all/noise_laplace/slow/mean28":[139.7776054607868,58.1868719920251,37.29709750877848,-0.08614794208889442,139.3772405489454,58.61156893075527,37.93694199960312,-1.1154851613030528],
"all/noise_laplace/slow/lightgbm":[105.94354462037782,84.20483637120087,79.13788395821946,-76.70583482031856,105.88011642340743,84.37171346941811,79.36069047422455,-76.95443376836539],
"all/noise_laplace/slow/blend":[136.87947621167459,61.584393280324115,42.64640355255381,-7.465362944553482,136.50642905199214,61.966143825245844,43.21840275880615,-8.416232417109086],
"all/noise_laplace/medium/mean28":[60.78369928829645,25.32259108818727,16.259914818508946,0.08310441723239434,60.75111843891665,25.322475018836737,16.28853181126732,0.04891299807785403],
"all/noise_laplace/medium/lightgbm":[58.735186976418845,25.964784318026826,16.190514227967626,8.256930145518696,58.70163834279656,25.954655299338,16.196988804238703,8.220025199357055],
"all/noise_laplace/medium/blend":[59.94215435825649,25.135139121802546,15.55240531048292,1.8212382979156514,59.9080171795091,25.1320939506121,15.563698174998763,1.786409234684972],
"all/noise_laplace/fast/mean28":[37.65433057367194,17.883566587441926,12.121023342316176,-0.6088379934164719,37.54209633203067,17.896268670927846,12.172477104657224,-0.8534346688562757],
"all/noise_laplace/fast/lightgbm":[34.24146969251907,15.895505629504964,9.18102846124745,3.251533635625871,34.12737716597846,15.90515476560484,9.27383551388686,2.9973793964823376],
"all/noise_laplace/fast/blend":[35.60036229554809,16.67285360801496,10.337123684854173,0.10367166403350667,35.49024617097498,16.66754267452717,10.412535349314057,-0.14237536645431173]
}}
''';
