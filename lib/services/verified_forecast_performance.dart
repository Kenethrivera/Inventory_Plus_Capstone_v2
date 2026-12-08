/// Wire contract for the existing forecast-performance endpoint, version 2.
/// Forecast IDs are UUIDs, not recommendation IDs. No forecasts are calculated here.
class VerifiedForecastWindow {
  VerifiedForecastWindow.fromJson(Map<String, dynamic> json)
      : horizonDays = _int(json['horizon_days']),
        status = _text(json['status']),
        verifiedDays = _int(json['verified_days']),
        unknownAvailabilityDays = _int(json['unknown_availability_days']),
        stockoutDays = _int(json['stockout_days']),
        predictedTotal = _number(json['predicted_total']),
        actualTotal = _number(json['actual_total']),
        dailyWape = _number(json['daily_wape']),
        cumulativeWape = _number(json['cumulative_wape']),
        signedBias = _number(json['signed_bias']) {
    if (!const {14, 28}.contains(horizonDays) ||
        verifiedDays < 0 || verifiedDays > horizonDays ||
        unknownAvailabilityDays < 0 || stockoutDays < 0 ||
        unknownAvailabilityDays + stockoutDays > verifiedDays) {
      throw const FormatException('Invalid forecast evaluation coverage');
    }
    if (complete && (verifiedDays != horizonDays || actualTotal == null ||
        predictedTotal == null || actualTotal! < 0 || predictedTotal! < 0)) {
      throw const FormatException('Invalid completed forecast evaluation');
    }
    if ((!complete || actualTotal == 0) &&
        (dailyWape != null || cumulativeWape != null || signedBias != null)) {
      throw const FormatException('Ineligible forecast accuracy metrics');
    }
    if (complete && actualTotal! > 0 &&
        (dailyWape == null || cumulativeWape == null || signedBias == null ||
         dailyWape! < 0 || cumulativeWape! < 0)) {
      throw const FormatException('Missing completed forecast accuracy metrics');
    }
  }
  final int horizonDays, verifiedDays, unknownAvailabilityDays, stockoutDays;
  final String status;
  final double? predictedTotal, actualTotal, dailyWape, cumulativeWape, signedBias;
  bool get complete => const {'completed_evaluable', 'completed_zero_sales'}.contains(status);
}

class VerifiedForecastRecord {
  VerifiedForecastRecord.fromJson(Map<String, dynamic> json)
      : id = _text(json['record_id']), locationId = _text(json['location_id']),
        productId = _text(json['product_id']), productName = _text(json['product_name']),
        unit = _text(json['inventory_unit']), evaluationType = _text(json['evaluation_type']),
        requestedModel = _text(json['requested_model']), actualModel = _text(json['forecast_model']),
        modelVersion = _text(json['forecast_version']),
        fallbackReason = json['fallback_reason']?.toString(),
        trainingProvenance = _text(json['training_provenance']),
        salesClassification = _text(json['actual_sales_classification']),
        historyDays = _int(json['training_history_days']), sampleDays = _int(json['history_sample_days']),
        coldStart = json['cold_start'] == true,
        generatedAt = DateTime.parse(_text(json['generated_at'])),
        publishedAt = DateTime.parse(_text(json['published_at'])),
        start = _text(json['forecast_period_start']), end = _text(json['forecast_period_end']),
        first14 = VerifiedForecastWindow.fromJson(_map(json['first_14_days'])),
        full28 = VerifiedForecastWindow.fromJson(_map(json['full_28_days'])),
        points = List<VerifiedForecastDay>.unmodifiable(_list(json['daily_points']).map((v) => VerifiedForecastDay.fromJson(_map(v)))) {
    if (first14.horizonDays != 14 || full28.horizonDays != 28 || points.length != 28 ||
        !const {'operational_forecast', 'retrospective_backtest'}.contains(evaluationType) ||
        !const {'operational', 'simulation'}.contains(salesClassification) ||
        historyDays < 0 || sampleDays < 0 || publishedAt.isBefore(generatedAt)) {
      throw const FormatException('Invalid saved forecast record');
    }
    final origin = DateTime.parse('${start}T00:00:00Z');
    for (var i = 0; i < points.length; i++) {
      if (points[i].date != origin.add(Duration(days: i)).toIso8601String().substring(0, 10)) {
        throw const FormatException('Non-contiguous saved forecast dates');
      }
    }
    if (points.last.date != end) throw const FormatException('Invalid forecast end date');
  }
  final String id, locationId, productId, productName, unit, evaluationType, requestedModel,
      actualModel, modelVersion, trainingProvenance, salesClassification, start, end;
  final String? fallbackReason;
  final int historyDays, sampleDays;
  final bool coldStart;
  final DateTime generatedAt, publishedAt;
  final VerifiedForecastWindow first14, full28;
  final List<VerifiedForecastDay> points;
}

class VerifiedForecastDay {
  VerifiedForecastDay.fromJson(Map<String, dynamic> json)
      : date = _text(json['date']), prediction = _number(json['prediction'])!,
        actual = _number(json['actual']), availability = _text(json['availability']),
        coverageVerified = json['coverage_verified'] == true {
    if (prediction < 0 || (actual != null && actual! < 0) ||
        coverageVerified != (actual != null) ||
        !const {'unknown', 'in_stock', 'stockout'}.contains(availability)) {
      throw const FormatException('Invalid forecast day');
    }
  }
  final String date, availability;
  final double prediction;
  final double? actual;
  final bool coverageVerified;
}

class VerifiedForecastPerformance {
  VerifiedForecastPerformance.fromJson(Map<String, dynamic> json)
      : classification = _text(json['classification']),
        timezone = _text(json['business_timezone']),
        limitations = List<String>.unmodifiable(_list(json['limitations']).map(_text)),
        records = List<VerifiedForecastRecord>.unmodifiable(_list(json['items']).map((v) => VerifiedForecastRecord.fromJson(_map(v)))),
        summaries = List<VerifiedForecastSummary>.unmodifiable(_list(json['summaries']).map((v) => VerifiedForecastSummary.fromJson(_map(v)))),
        totalItems = json['total_items'] == null ? _list(json['items']).length : _int(json['total_items']),
        page = json['page'] == null ? 1 : _int(json['page']),
        pageSize = json['page_size'] == null ? 20 : _int(json['page_size']),
        productCount = json['product_count'] == null ? 1 : _int(json['product_count']),
        completed14 = json['completed_14'] == null ? 0 : _int(json['completed_14']),
        completed28 = json['completed_28'] == null ? 0 : _int(json['completed_28']),
        storeWide = json['scope'] == 'store_saved_daily_forecasts' {
    if (json['schema_version'] != 'forecast-performance-v2' || json['read_only'] != true ||
        timezone != 'Asia/Manila' || !const {'operational', 'simulation'}.contains(classification) ||
        records.length > (storeWide ? pageSize : 16) ||
        totalItems < records.length || page < 1 || pageSize < 1 || pageSize > 50 || productCount < 0 ||
        completed14 < 0 || completed28 < 0 || completed14 > totalItems || completed28 > totalItems ||
        records.map((r) => r.id).toSet().length != records.length ||
        records.any((r) => r.salesClassification != classification)) {
      throw const FormatException('Invalid forecast performance response');
    }
  }
  final String classification, timezone;
  final List<String> limitations;
  final List<VerifiedForecastRecord> records;
  final List<VerifiedForecastSummary> summaries;
  final int totalItems, page, pageSize, productCount, completed14, completed28;
  final bool storeWide;
  void verifyScope(String location, String? product) {
    if (records.any((r) => r.locationId != location ||
        (product != null && r.productId != product)) || (product == null) != storeWide) {
      throw const FormatException('Forecast performance scope mismatch');
    }
  }
}

class VerifiedForecastSummary {
  VerifiedForecastSummary.fromJson(Map<String, dynamic> json)
      : kind = _text(json['evaluation_type']), requested = _text(json['requested_model']),
        model = _text(json['forecast_model']), version = _text(json['forecast_version']),
        identity = _text(json['configuration_identity']), unit = _text(json['inventory_unit']),
        provenance = _text(json['training_provenance']), horizon = _int(json['horizon_days']),
        count = _int(json['evaluation_count']), dailyWape = _number(json['daily_wape']),
        cumulativeWape = _number(json['cumulative_wape']), bias = _number(json['signed_bias']) {
    if (!const {14, 28}.contains(horizon) || count < 1 ||
        (dailyWape != null && dailyWape! < 0) || (cumulativeWape != null && cumulativeWape! < 0)) {
      throw const FormatException('Invalid accuracy summary');
    }
  }
  final String kind, requested, model, version, identity, unit, provenance;
  final int horizon, count;
  final double? dailyWape, cumulativeWape, bias;
}

Map<String, dynamic> _map(Object? v) {
  if (v is Map<String, dynamic>) return v;
  throw const FormatException('Expected forecast object');
}
List<dynamic> _list(Object? v) {
  if (v is List) return v;
  throw const FormatException('Expected forecast list');
}
String _text(Object? v) {
  if (v is String && v.trim().isNotEmpty) return v;
  throw const FormatException('Expected forecast text');
}
int _int(Object? v) {
  if (v is int) return v;
  throw const FormatException('Expected forecast integer');
}
double? _number(Object? v) {
  if (v == null) return null;
  final n = v is num ? v.toDouble() : v is String ? double.tryParse(v) : null;
  if (n == null || !n.isFinite) throw const FormatException('Invalid forecast number');
  return n;
}
