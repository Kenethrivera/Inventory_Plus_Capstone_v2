part of '../forecasting_page.dart';

// Reuses the existing Tracking & Accuracy styles and table card.
class _TrackingVerifiedAccuracy extends StatelessWidget {
  const _TrackingVerifiedAccuracy({required this.report, this.error, this.onRetry, required this.loading, this.onPageChanged});
  final VerifiedForecastPerformance report;
  final String? error;
  final VoidCallback? onRetry;
  final bool loading;
  final ValueChanged<int>? onPageChanged;

  String _model(String key) => switch (key) {
    'mean28' => 'Mean28', 'mean28_fallback' => 'Mean28 fallback',
    'lightgbm' => 'LightGBM',
    'blend' || 'calibrated_lightgbm_mean28_blend' => 'Calibrated Blend',
    'seasonal_experimental' || 'product_specific_seasonal_lightgbm_experimental' => 'Seasonal Experimental',
    _ => _readable(key),
  };
  String _percent(double? n, {bool signed = false}) => n == null ? '—' : '${signed && n > 0 ? '+' : ''}${n.toStringAsFixed(3)}%';
  String _qty(double? n) => n == null ? '—' : _quantity(n);
  String _status(String status) => switch (status) {
    'completed_evaluable' => 'Completed', 'completed_zero_sales' => 'Zero sales; WAPE undefined',
    'awaiting_completion' => 'Awaiting period end',
    'incomplete_verified_coverage' => 'Incomplete verified sales',
    'unknown_training_demand' => 'Unknown training demand',
    'actual_data_unavailable' => 'Actual data unavailable',
    _ => _readable(status),
  };
  DataCell _cell(String value) => DataCell(Text(value, style: _trackingTableValueStyle));
  DataColumn _column(String value, {bool numeric = false}) => DataColumn(label: Text(value, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: _trackingMuted)), numeric: numeric);

  @override
  Widget build(BuildContext context) {
    final records = report.records;
    final completed = report.completed28;
    final interim = report.completed14;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (loading) const LinearProgressIndicator(minHeight: 3, color: _trackingAccent),
      if (error != null) ...[
        _TrackingInfoNotice(text: 'Last loaded results: $error', actionLabel: onRetry == null ? null : 'Retry', onAction: onRetry),
        const SizedBox(height: 12),
      ],
      if (report.classification == 'simulation') ...[
        const _TrackingInfoNotice(text: 'Simulation sales; these results do not establish actual store accuracy.'),
        const SizedBox(height: 12),
      ],
      _TrackingAccuracyTableCard(child: Padding(padding: const EdgeInsets.all(20), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Forecast performance', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: _trackingInk)),
        const SizedBox(height: 6),
        const Text('Saved daily forecasts compared with verified recorded customer sales.', style: TextStyle(fontSize: 13, color: _trackingMuted)),
        const SizedBox(height: 16),
        _TrackingAccuracySummary(saved: report.totalItems, monitored: report.totalItems, evaluated: completed, status: completed > 0 ? 'Results available' : report.totalItems == 0 ? 'No saved forecasts' : 'Awaiting evaluation'),
        const SizedBox(height: 8),
        Text('$completed completed 28-day eligible evaluations. Forecasts awaiting observations are identified separately in the historical records.', style: const TextStyle(fontSize: 12, color: _trackingMuted)),
        Text('$interim of ${report.totalItems} saved forecasts have completed 14-day evaluations.', style: const TextStyle(fontSize: 12, color: _trackingMuted)),
        if (report.storeWide) Text('Across ${report.productCount} active products. Product results ${records.isEmpty ? 0 : (report.page - 1) * report.pageSize + 1}–${(report.page - 1) * report.pageSize + records.length} of ${report.totalItems}.', style: const TextStyle(fontSize: 12, color: _trackingMuted)),
      ]))),
      if (report.summaries.isNotEmpty) ...[
        const SizedBox(height: 14),
        const Text('WAPE and Bias Summary', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _trackingInk)),
        const SizedBox(height: 4),
        Text('${report.storeWide ? 'All active products' : 'Selected product'}. Pooled eligible errors and actual sales; separate model, configuration, horizon and record type. Overlapping periods are not independent.', style: const TextStyle(fontSize: 12, color: _trackingMuted)),
        const SizedBox(height: 8),
        _TrackingAccuracyTableCard(child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: DataTable(
          headingRowColor: WidgetStatePropertyAll(_trackingSubtle),
          columns: [_column('Model / requested'), _column('Record type'), _column('Configuration'), _column('Unit'), _column('Period'), _column('Evaluations', numeric: true), _column('Daily WAPE', numeric: true), _column('Cumulative WAPE', numeric: true), _column('Bias', numeric: true)],
          rows: [for (final group in report.summaries) DataRow(cells: [
            _cell('${_model(group.model)} / ${_model(group.requested)}'),
            _cell(group.kind == 'retrospective_backtest' ? 'Historical backtest' : 'Operational forecast'),
            _cell(group.identity.length > 20 ? group.identity.substring(0, 20) : group.identity),
            _cell(group.unit), _cell('${group.horizon} days'), _cell('${group.count}'),
            _cell(_percent(group.dailyWape)), _cell(_percent(group.cumulativeWape)), _cell(_percent(group.bias, signed: true)),
          ])],
        ))),
      ],
      const SizedBox(height: 16),
      ExpansionTile(
        key: const PageStorageKey('historical-forecast-performance'),
        initiallyExpanded: false,
        maintainState: true,
        title: const Text('Historical Forecast Performance', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: _trackingInk)),
        subtitle: const Text('Completed evaluations and forecasts awaiting observations are identified separately below.', style: TextStyle(fontSize: 12, color: _trackingMuted)),
        children: [
          const SizedBox(height: 8),
        _TrackingAccuracyTableCard(child: records.isEmpty ? const Padding(padding: EdgeInsets.all(20), child: Text('No saved forecast evaluations available yet.', style: TextStyle(fontSize: 13, color: _trackingMuted))) : SingleChildScrollView(scrollDirection: Axis.horizontal, child: DataTable(
          headingRowColor: WidgetStatePropertyAll(_trackingSubtle),
          dataRowMinHeight: 86, dataRowMaxHeight: 116, columnSpacing: 22,
          columns: [ _column('Date / Product'), _column('Model'), _column('Period'), _column('Forecast', numeric: true), _column('Actual sales', numeric: true), _column('Daily WAPE', numeric: true), _column('Cumulative WAPE', numeric: true), _column('Bias', numeric: true), _column('Coverage'), _column('Status') ],
          rows: [for (final record in records) for (final window in [record.first14, record.full28]) DataRow(key: ValueKey('${record.id}-${window.horizonDays}'), cells: [
            DataCell(SizedBox(width: 200, child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(record.productName, maxLines: 2, overflow: TextOverflow.ellipsis, style: _trackingTableValueStyle),
              Text(_trackingPeriod(record.start, record.points[window.horizonDays - 1].date), style: const TextStyle(fontSize: 11, color: _trackingMuted)),
              Text(record.evaluationType == 'retrospective_backtest' ? 'Historical backtest' : 'Operational forecast', style: const TextStyle(fontSize: 11, color: _trackingMuted)),
            ]))),
            DataCell(SizedBox(width: 165, child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_model(record.actualModel), style: _trackingTableValueStyle),
              Text('Requested: ${_model(record.requestedModel)}', style: const TextStyle(fontSize: 11, color: _trackingMuted)),
              if (record.requestedModel == 'seasonal_experimental' && record.actualModel == 'lightgbm')
                const Text('LightGBM fallback', style: TextStyle(fontSize: 11, color: _trackingAccentStrong)),
              if (record.coldStart) const Text('Limited history', style: TextStyle(fontSize: 11, color: _trackingAccentStrong)),
            ]))),
            _cell('${window.horizonDays} days'),
            _cell('${_qty(record.points.take(window.horizonDays).fold<double>(0, (sum, day) => sum + day.prediction))} ${record.unit}'),
            _cell(window.actualTotal == null ? '—' : '${_qty(window.actualTotal)} ${record.unit}'),
            _cell(_percent(window.dailyWape)), _cell(_percent(window.cumulativeWape)), _cell(_percent(window.signedBias, signed: true)),
            _cell('${window.verifiedDays}/${window.horizonDays} days'), _cell(_status(window.status)),
          ])],
        ))),
        if (report.storeWide && report.totalItems > report.pageSize) ...[
          const SizedBox(height: 8),
          Row(mainAxisAlignment: MainAxisAlignment.end, children: [
            Text('Page ${report.page} of ${(report.totalItems + report.pageSize - 1) ~/ report.pageSize}'),
            IconButton(tooltip: 'Previous products', onPressed: loading || report.page <= 1 ? null : () => onPageChanged?.call(report.page - 1), icon: const Icon(Icons.chevron_left)),
            IconButton(tooltip: 'Next products', onPressed: loading || report.page * report.pageSize >= report.totalItems ? null : () => onPageChanged?.call(report.page + 1), icon: const Icon(Icons.chevron_right)),
          ]),
        ],
        ],
      ),
      if (records.isNotEmpty) ...[
        const SizedBox(height: 12),
        _TrackingAccuracyTableCard(child: ExpansionTile(
          key: const PageStorageKey('forecast-details-section'),
          initiallyExpanded: false,
          maintainState: true,
          title: const Text('Forecast Details', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _trackingInk)),
          children: [for (final record in records) ExpansionTile(
          key: ValueKey('accuracy-detail-${record.id}'),
          title: Text('${record.productName} · ${_model(record.requestedModel)}${record.requestedModel == 'seasonal_experimental' && record.actualModel == 'lightgbm' ? ' (LightGBM fallback)' : ''} · ${_trackingPeriod(record.start, record.end)}', style: _trackingTableValueStyle),
          subtitle: Text(record.evaluationType == 'retrospective_backtest' ? 'Historical backtest' : 'Operational forecast', style: const TextStyle(fontSize: 12, color: _trackingMuted)),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          children: [Align(alignment: Alignment.centerLeft, child: Text(
            'Generated: ${record.generatedAt.toUtc().toIso8601String()} (UTC)\nPublished: ${record.publishedAt.toUtc().toIso8601String()} (UTC)\nModel version: ${record.modelVersion} · ${record.historyDays} historical days · ${record.sampleDays} model samples\n'
            'Training provenance: ${_readable(record.trainingProvenance)}\n'
            '28-day verified sales: ${record.full28.verifiedDays}; known stockout days: ${record.full28.stockoutDays}; unknown availability: ${record.full28.unknownAvailabilityDays}.\n'
            '${record.fallbackReason == null ? '' : 'Fallback: ${_forecastWarningMessage(record.fallbackReason!)}\n'}'
            '${record.evaluationType == 'retrospective_backtest' || record.salesClassification == 'simulation' ? 'Generated retrospectively at the recorded execution time; not issued on the historical forecast date.' : 'Publication may occur during the first forecast day.'}',
            style: const TextStyle(fontSize: 12, height: 1.4, color: _trackingBody),
          )), const SizedBox(height: 8), SingleChildScrollView(scrollDirection: Axis.horizontal, child: DataTable(columns: [_column('Date'), _column('Predicted', numeric: true), _column('Actual', numeric: true), _column('Availability'), _column('Coverage')], rows: [for (final day in record.points) DataRow(cells: [_cell(day.date), _cell(_qty(day.prediction)), _cell(_qty(day.actual)), _cell(_readable(day.availability)), _cell(day.coverageVerified ? 'Verified' : 'Not verified')])]))],
        )],
        )),
      ],
      const SizedBox(height: 16),
      _TrackingAccuracyTableCard(child: ExpansionTile(title: const Text('Data basis, eligibility, WAPE and Bias', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _trackingInk)), childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16), children: [
        const Align(alignment: Alignment.centerLeft, child: Text('Daily WAPE = sum of daily absolute errors / total actual sales × 100. Cumulative WAPE = absolute difference of totals / total actual sales × 100. Bias = (predicted total − actual total) / actual total × 100. Zero denominators are undefined. Restock quantities are excluded.', style: TextStyle(fontSize: 12, color: _trackingBody, height: 1.4))),
        for (final note in report.limitations) Padding(padding: const EdgeInsets.only(top: 8), child: Align(alignment: Alignment.centerLeft, child: Text(note, style: const TextStyle(fontSize: 12, color: _trackingMuted)))),
      ])),
    ]);
  }
}
