import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb;
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:crypto/crypto.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../data/ai_insights_service.dart';
import '../data/inventory.dart';
import '../logic/forecast_portfolio.dart';
import '../logic/history_pagination.dart';
import '../logic/inventory_controller.dart';
import '../services/app_logger.dart';
import '../services/forecasting_api_service.dart';
import '../services/forecasting_performance_diagnostics.dart';
import 'forecast_jobs_view.dart';
import 'complete_simulation_page.dart';
import 'widgets/app_toast.dart';
import 'widgets/app_styled_dropdown.dart';
import '../services/verified_forecast_performance.dart';
part 'widgets/verified_accuracy_table.dart';

part 'forecast_overview_modals.dart';
part 'restock_decision_support.dart';
part 'forecast_m5_module.dart';
part 'forecast_decision_matrix.dart';
part 'forecast_restock_board.dart';

const _forecastInk = Color(0xFF1C1917);
const _forecastBody = Color(0xFF44403C);
const _forecastMuted = Color(0xFF78716C);
const _forecastFaint = Color(0xFFA8A29E);
const _forecastLine = Color(0xFFE7E5E4);
const _forecastHairline = Color(0xFFF0EFED);
const _forecastAccent = Color(0xFFEA580C);
const _forecastAccentDark = Color(0xFFC2410C);
const _forecastAccentSoft = Color(0xFFFFF4EC);
const _forecastBackground = Color(0xFFF7F7F6);

const _trackingInk = Color(0xFF1C2230);
const _trackingBody = Color(0xFF3D4555);
const _trackingMuted = Color(0xFF6B7280);
const _trackingFaint = Color(0xFF9AA1AD);
const _trackingLine = Color(0xFFE7E9EE);
const _trackingLineStrong = Color(0xFFD5D9E0);
const _trackingAccent = Color(0xFFEA6A10);
const _trackingAccentStrong = Color(0xFFC2550A);
const _trackingAccentSoft = Color(0xFFFFF3EA);
const _trackingSubtle = Color(0xFFF9FAFB);
const _forecastOverviewTrace = bool.fromEnvironment('FORECAST_OVERVIEW_TRACE');

// FORECAST_ACCURACY_DEMO_START (UI PROTOTYPE ONLY — NOT LIVE DATA)
// TODO(FORECAST_ACCURACY_DEMO): Remove this flag, demo widget, and view branch
// after saved 28-day forecast evaluations are available for verification.
// This intentionally has NO influence on live forecasting or evaluation logic.
const bool _forecastAccuracyDemoEnabled = bool.fromEnvironment(
  'FORECAST_ACCURACY_DEMO',
  defaultValue: false,
);
// FORECAST_ACCURACY_DEMO_END

// FORECAST_OVERVIEW_DEMO_START
// TEMPORARY UI PROTOTYPE FOR CHAPTER 4 SCREENSHOT ONLY.
// Sales History Coverage is HARD-CODED when this flag is enabled.
// Enable ONLY with --dart-define=FORECAST_OVERVIEW_DEMO=true.
// This MUST NOT be treated as live forecasting/recommendation output.
// TODO(FORECAST_OVERVIEW_DEMO): Remove demo flag, cards, and wiring after the
// authoritative store-wide, model-independent APIs become operational.
const bool _forecastOverviewDemoEnabled = bool.fromEnvironment(
  'FORECAST_OVERVIEW_DEMO',
  defaultValue: false,
);
// FORECAST_OVERVIEW_DEMO_END

// Selection policy only: numerical forecasting and job identity stay server-side.
List<ForecastSnapshotItem> reactiveForecastCandidates(
  List<ForecastSnapshotItem> rows, {
  required String model,
  required String? locationId,
}) {
  if (!const {'mean28', 'lightgbm', 'seasonal_experimental'}.contains(model))
    return const [];
  final scoped = rows
      .where((item) => item.locationId == locationId)
      .toList(growable: false);
  return scoped
      .where(
        (item) =>
            (item.status == 'stale' || item.status == 'no_forecast') &&
            !const {
              'queued',
              'running',
              'failed',
              'cancelled',
              'superseded',
            }.contains(item.job['status']),
      )
      .take(model == 'seasonal_experimental' ? 1 : 5)
      .toList(growable: false);
}

enum _ForecastingView { overview, product, tracking, jobs }

enum _ForecastAdvancedSection { charts, product, accuracy, jobs }

enum _ForecastDrawerMode {
  advanced,
  charts,
  accuracy,
  product,
  review,
  productAdvanced,
  productForecast,
  modelComparison,
  guide,
}

enum _TrackingSection { records, accuracy }

typedef _AnalysisRequestKey = ({
  InventoryController controller,
  ForecastingApiService api,
  String userId,
  String sessionDigest,
  String locationId,
  String productId,
  String inventoryUnit,
  double inventoryQuantity,
  String model,
  int horizonDays,
  double? manualDailyDemand,
  String? manualUnit,
  String? manualRationale,
  bool manualConfirmed,
  int dataGeneration,
});

class _CachedForecastAnalysis {
  _CachedForecastAnalysis(this.analysis) : age = Stopwatch()..start();

  final ForecastAnalysis analysis;
  final Stopwatch age;
}

extension on _ForecastingView {
  String get label => switch (this) {
    _ForecastingView.overview => 'What to restock',
    _ForecastingView.product => 'Product details',
    _ForecastingView.tracking => 'Decisions & receipts',
    _ForecastingView.jobs => 'Advanced',
  };

  String get description => switch (this) {
    _ForecastingView.overview =>
      'Product purchase decisions and restock priorities.',
    _ForecastingView.product =>
      'Future demand and owner-facing restocking guidance for one product.',
    _ForecastingView.tracking =>
      'Saved restock decisions, matched receipts, and follow-up.',
    _ForecastingView.jobs => 'Monitor current and historical forecast jobs.',
  };
}

class ForecastingPage extends StatefulWidget {
  const ForecastingPage({
    super.key,
    required this.controller,
    required this.aiService,
    required this.isActive,
    this.forecastApi,
  });

  final InventoryController controller;

  /// Retained for optional narrative explanations. It never calculates
  /// forecasts or replenishment quantities.
  final AIInsightsService aiService;
  final bool isActive;
  final ForecastingApiService? forecastApi;

  @override
  State<ForecastingPage> createState() => _ForecastingPageState();
}

class _ForecastingPageState extends State<ForecastingPage> {
  // Page loading always reads saved forecasts. The synchronous API remains
  // available to explicit compatibility clients, never to widget lifecycle.
  bool get _useSavedForecasts => true;

  static const _models = <String, String>{
    'calibrated_blend': 'Calibrated blend',
    'lightgbm': 'LightGBM',
    'mean28': 'Mean28',
    'seasonal_experimental': 'Seasonal experimental',
  };

  StreamSubscription<List<InventoryItem>>? _inventorySubscription;
  StreamSubscription<HistoryInvalidation>? _forecastHistorySubscription;
  ForecastingApiService? _environmentApi;
  List<InventoryItem> _items = const <InventoryItem>[];
  _ForecastingView _selectedView = _ForecastingView.overview;
  bool _forecastPanelOpen = false;
  bool _showAllProducts = false;
  _ForecastAdvancedSection _advancedSection = _ForecastAdvancedSection.charts;
  _ForecastDrawerMode _drawerMode = _ForecastDrawerMode.advanced;
  String? _advancedChartUnit;
  bool get _localForecastToolsAvailable =>
      kDebugMode && kIsWeb &&
      const {'localhost', '127.0.0.1'}.contains(Uri.base.host);
  final ValueNotifier<int> _drawerRevision = ValueNotifier<int>(0);
  final ScrollController _drawerScrollController = ScrollController();
  bool _historicalEvaluationMode = false;
  int _historicalRefresh = 0;

  void _setHistoricalEvaluationMode(bool enabled) {
    if (enabled == _historicalEvaluationMode) return;
    if (enabled && _api() is! FrozenReceiptEvaluationService) {
      AppToast.error(
        context,
        'Frozen evaluation is unavailable for this API client.',
      );
      return;
    }
    _ForecastDefinition.dismissOpen();
    _invalidatePendingRequests();
    setState(() {
      _historicalEvaluationMode = enabled;
      if (!enabled) _storeRestockNeedsRefresh = true;
    });
    if (!enabled) _loadActiveViewData();
  }

  final GlobalKey<ForecastJobsViewState> _forecastJobsKey =
      GlobalKey<ForecastJobsViewState>();
  _TrackingSection _selectedTrackingSection = _TrackingSection.records;
  String? _selectedProductId;
  Map<String, dynamic>? _productMonitoringCycle;
  Map<String, Map<String, dynamic>> _overviewMonitoringCycles = const {};
  final Map<String, List<Map<String, dynamic>>> _verifiedHistoricalSalesCache =
      {};
  final Map<String, ({ForecastSnapshotPage page, DateTime loadedAt})>
  _overviewModelCache = {};
  final Map<
    String,
    ({Map<String, Map<String, dynamic>> cycles, DateTime loadedAt})
  >
  _overviewMonitoringModelCache = {};
  bool get _overviewModelCacheEnabled =>
      completeSimulationAllowed(widget.controller);
  String? _productMonitoringError;
  String? _overviewMonitoringError;
  bool _productMonitoringLoading = false;
  bool _overviewMonitoringLoading = false;
  int _productMonitoringGeneration = 0;
  int _overviewMonitoringGeneration = 0;
  String? _productMonitoringKey;
  String? _overviewMonitoringKey;
  String _selectedModel = 'calibrated_blend';
  ForecastWindow _selectedWindow = ForecastWindow.next28Days;
  String? _selectedOverviewScopeKey;
  PortfolioForecastSnapshot? _overview;
  Map<String, ForecastAnalysis> _overviewAnalyses = const {};
  List<String> _overviewWarnings = const [];
  String? _overviewError;
  ForecastSnapshotPage? _snapshotOverview;
  StoreRestockPage? _storeRestockPage;
  String? _storeRestockError;
  String? _storeRestockRequestKey;
  bool _storeRestockLoading = false;
  int _storeRestockGeneration = 0;
  bool _storeRestockNeedsRefresh = false;
  bool _overviewModalOpen = false;
  String? _decisionSupportAutoOpenProductId;
  Timer? _restockCoverageTimer;
  int _restockCoveragePolls = 0;
  int _restockCoverageGeneration = 0;
  bool _restockCoverageLoading = false;
  ForecastSnapshotItem? _snapshotProduct;
  String? _snapshotError;
  int _snapshotPageNumber = 1;
  String? _snapshotUnit;
  String _snapshotSearch = '';
  String? _snapshotOverviewRequestKey;
  String? _snapshotProductRequestKey;
  String? _trackingLoadedKey;
  String? _performanceLoadedKey;
  bool _overviewLoading = false;
  bool _overviewStale = false;
  ForecastAnalysis? _analysis;
  String? _error;
  bool _loading = false;
  bool _configuring = false;
  bool _preparingForecast = false;
  Timer? _forecastStatusTimer;
  int _forecastStatusPolls = 0;
  String? _pendingForecastJobId;
  DateTime? _snapshotOverviewLoadedAt;
  DateTime? _snapshotProductLoadedAt;

  bool get _productForecastActive =>
      _selectedView == _ForecastingView.product ||
      (_forecastPanelOpen &&
          _drawerMode == _ForecastDrawerMode.productForecast) ||
      (_selectedView == _ForecastingView.jobs &&
          _advancedSection == _ForecastAdvancedSection.product);

  bool get _overviewForecastActive =>
      _selectedView == _ForecastingView.overview ||
      (_selectedView == _ForecastingView.jobs &&
          _advancedSection == _ForecastAdvancedSection.charts);

  void _scheduleForecastStatus(ForecastSnapshotItem item) {
    _forecastStatusTimer?.cancel();
    final status = item.job['status'];
    final awaitingSubmittedJob =
        _pendingForecastJobId != null &&
        item.job['job_id']?.toString() != _pendingForecastJobId;
    if (_forecastStatusPolls <= 0 ||
        (!awaitingSubmittedJob &&
            (item.status == 'completed' ||
                (status != 'queued' && status != 'running')))) {
      _pendingForecastJobId = null;
      return;
    }
    final product = _selectedProductId;
    final model = _selectedModel;
    _forecastStatusTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted ||
          !widget.isActive ||
          !_productForecastActive ||
          product != _selectedProductId ||
          model != _selectedModel) {
        return;
      }
      _forecastStatusPolls--;
      unawaited(_loadAnalysis(forceRefresh: true, statusPoll: true));
    });
  }

  Timer? _overviewStatusTimer;
  int _overviewStatusPolls = 0;
  bool _preparingVisible = false;
  final Set<String> _reactiveRequests = {};
  String? _reactiveMessage;

  Future<void> _reactivelyPrepare(
    List<ForecastSnapshotItem> rows, {
    required bool overview,
  }) async {
    if (_historicalEvaluationMode) return;
    final model = _selectedModel;
    if (model == 'blend' || model == 'calibrated_blend') return;
    final location = widget.controller.activeLocationId;
    final session = _currentSessionDigest();
    final selection = overview
        ? _snapshotOverviewRequestKey
        : _snapshotProductRequestKey;
    final view = _selectedView;
    bool stillSelected() =>
        mounted &&
        widget.isActive &&
        !_historicalEvaluationMode &&
        view == _selectedView &&
        model == _selectedModel &&
        session == _currentSessionDigest() &&
        location == widget.controller.activeLocationId &&
        selection ==
            (overview
                ? _snapshotOverviewRequestKey
                : _snapshotProductRequestKey);
    final candidates = reactiveForecastCandidates(
      rows,
      model: model,
      locationId: location,
    );
    var prepared = false;
    for (final item in candidates) {
      if (!stillSelected()) break;
      final day = _manilaToday().toIso8601String().substring(0, 10);
      final key =
          '$location|$session|$model|${item.productId}|$day|${item.snapshot?['result_id']}';
      if (!_reactiveRequests.add(key)) continue;
      if (_reactiveRequests.length > 200)
        _reactiveRequests.remove(_reactiveRequests.first);
      try {
        final report = await _api().prepareForecast(
          productId: item.productId,
          sessionToken: widget.controller.currentSessionToken,
          model: model,
        );
        if (!stillSelected()) return;
        final jobs =
            (report['jobs'] as List?)?.whereType<Map>() ?? const <Map>[];
        final terminal = jobs.any(
          (job) => const {
            'failed',
            'cancelled',
            'superseded',
          }.contains(job['status']),
        );
        final queued =
            (report['queued'] as num? ?? 0) > 0 ||
            jobs.any(
              (job) => const {'queued', 'running'}.contains(job['status']),
            );
        final available = jobs.any((job) => job['status'] == 'succeeded');
        prepared = prepared || queued || available;
        if (terminal) {
          setState(
            () => _reactiveMessage =
                'This forecast job ended without a result. Refresh checks status; an authorized operator must review recovery.',
          );
        } else if (!queued && (report['duplicate'] as num? ?? 0) == 0) {
          _reactiveRequests.remove(key);
          setState(
            () => _reactiveMessage =
                'Forecast preparation did not queue this product. Review its inputs and preparation diagnostics.',
          );
        }
      } on ForecastApiException catch (error) {
        _reactiveRequests.remove(key);
        if (stillSelected()) setState(() => _reactiveMessage = error.message);
      } catch (_) {
        _reactiveRequests.remove(key);
        if (stillSelected())
          setState(
            () => _reactiveMessage =
                'Forecast preparation is unavailable. Refresh to check saved results.',
          );
      }
    }
    if (!stillSelected() || !prepared) return;
    if (overview) {
      _overviewStatusPolls = model == 'seasonal_experimental' ? 40 : 20;
      _scheduleOverviewStatus(force: true);
    } else {
      _forecastStatusPolls = model == 'seasonal_experimental' ? 120 : 60;
      _forecastStatusTimer?.cancel();
      _forecastStatusTimer = Timer(const Duration(seconds: 5), () {
        if (stillSelected())
          unawaited(_loadAnalysis(forceRefresh: true, statusPoll: true));
      });
    }
  }

  void _scheduleOverviewStatus({bool force = false}) {
    _overviewStatusTimer?.cancel();
    if (!_overviewForecastActive) return;
    final rows = _snapshotOverview?.items ?? const <ForecastSnapshotItem>[];
    if (!force &&
        !rows.any(
          (row) => const {'queued', 'running'}.contains(row.job['status']),
        ))
      return;
    if (_overviewStatusPolls <= 0) return;
    final key = _snapshotOverviewRequestKey;
    _overviewStatusTimer = Timer(const Duration(seconds: 15), () {
      if (!mounted ||
          !widget.isActive ||
          !_overviewForecastActive ||
          key != _snapshotOverviewRequestKey)
        return;
      _overviewStatusPolls--;
      unawaited(_loadSnapshotOverview(forceRefresh: true, statusPoll: true));
    });
  }

  bool _stale = false;
  List<RecommendationTrackingItem> _recommendations = const [];
  String? _recommendationTrackingError;
  bool _recommendationTrackingLoading = false;
  ForecastPerformanceReport? _forecastPerformance;
  String? _accuracyProductId;
  int _accuracyPage = 1;
  String _accuracyModel = 'lightgbm';
  String? _forecastPerformanceError;
  bool _forecastPerformanceLoading = false;
  int? _mutatingRecommendationId;
  final Map<int, String> _reconciliationRequestIds = <int, String>{};
  int _overviewGeneration = 0;
  int _detailGeneration = 0;
  int _trackingGeneration = 0;
  int _performanceGeneration = 0;
  Stopwatch? _activationTimer;
  final Map<_AnalysisRequestKey, Future<ForecastAnalysis>> _analysisRequests =
      <_AnalysisRequestKey, Future<ForecastAnalysis>>{};
  final Map<_AnalysisRequestKey, _CachedForecastAnalysis> _analysisResults =
      <_AnalysisRequestKey, _CachedForecastAnalysis>{};
  int _analysisDataGeneration = 0;
  String _inventoryInputSignature = '';
  int _overviewCompletedCount = 0;
  int _overviewReadyCount = 0;
  int _overviewUnavailableCount = 0;
  int _overviewTotalCount = 0;

  @override
  void initState() {
    super.initState();
    if (widget.isActive && ForecastingPerformanceDiagnostics.enabled) {
      _activationTimer = Stopwatch()..start();
      ForecastingPerformanceDiagnostics.event(
        'page.activation',
        ForecastingPerformanceDiagnostics.newOperationId('page'),
        'active=true source=initial',
      );
    }
    _bindInventory();
  }

  @override
  void didUpdateWidget(covariant ForecastingPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _historicalEvaluationMode = false;
      _invalidatePendingRequests();
      _invalidateForecastResults(reload: false);
      unawaited(_inventorySubscription?.cancel());
      _bindInventory();
    }
    if (!oldWidget.isActive && widget.isActive) {
      if (ForecastingPerformanceDiagnostics.enabled) {
        _activationTimer = Stopwatch()..start();
        ForecastingPerformanceDiagnostics.event(
          'page.activation',
          ForecastingPerformanceDiagnostics.newOperationId('page'),
          'active=true source=navigation',
        );
      }
      if (_selectedView == _ForecastingView.overview) {
        _storeRestockNeedsRefresh = true;
        _restockCoveragePolls = 20;
      }
      _loadActiveViewData();
    } else if (oldWidget.isActive && !widget.isActive) {
      _ForecastDefinition.dismissOpen();
      if (ForecastingPerformanceDiagnostics.enabled) {
        _activationTimer?.stop();
        _activationTimer = null;
        ForecastingPerformanceDiagnostics.event(
          'page.deactivation',
          ForecastingPerformanceDiagnostics.newOperationId('page'),
          'active=false',
        );
      }
      _invalidatePendingRequests();
    }
  }

  /// Invalidates in-flight work while retaining successfully loaded values.
  /// A later activation or explicit refresh can then own fresh loading state.
  void _invalidatePendingRequests() {
    _productMonitoringGeneration++;
    _overviewMonitoringGeneration++;
    _productMonitoringLoading = false;
    _overviewMonitoringLoading = false;
    _forecastStatusTimer?.cancel();
    _overviewStatusTimer?.cancel();
    _stopRestockCoveragePolling();
    _overviewStatusPolls = 0;
    _reactiveMessage = null;
    _forecastStatusPolls = 0;
    _pendingForecastJobId = null;
    if (_overviewLoading) _snapshotOverviewRequestKey = null;
    if (_loading) _snapshotProductRequestKey = null;
    if (_recommendationTrackingLoading) _trackingLoadedKey = null;
    if (_forecastPerformanceLoading) _performanceLoadedKey = null;
    _overviewGeneration++;
    _storeRestockGeneration++;
    _detailGeneration++;
    _trackingGeneration++;
    _performanceGeneration++;
    _overviewLoading = false;
    _storeRestockLoading = false;
    _loading = false;
    _recommendationTrackingLoading = false;
    _forecastPerformanceLoading = false;
  }

  bool get _m5ModuleEnabled =>
      const bool.fromEnvironment('FORECAST_M5_BENCHMARK') &&
      const String.fromEnvironment('FORECAST_M5_LOCATION_ID') != '' &&
      widget.controller.activeLocationId ==
          const String.fromEnvironment('FORECAST_M5_LOCATION_ID');

  void _loadActiveViewData() {
    if (!mounted ||
        !widget.isActive ||
        _m5ModuleEnabled ||
        _historicalEvaluationMode)
      return;
    switch (_selectedView) {
      case _ForecastingView.overview:
        unawaited(_loadOverview());
        if (_snapshotOverview != null) {
          unawaited(
            _loadOverviewMonitoring(
              _snapshotOverview!.items
                  .map((item) => item.productId)
                  .toList(growable: false),
              refreshActualSales: _overviewMonitoringCycles.values.any(
                (cycle) => cycle['cycle_status'] != 'completed',
              ),
            ),
          );
        }
        if (_snapshotOverview != null &&
            (_storeRestockNeedsRefresh || _storeRestockPage == null)) {
          unawaited(
            _loadStoreRestockPriorities(
              forceRefresh: _storeRestockNeedsRefresh,
            ),
          );
        }
        break;
      case _ForecastingView.product:
        if (_selectedProductId != null) {
          unawaited(_loadAnalysis());
          unawaited(
            _loadProductMonitoring(
              refreshActualSales:
                  _productMonitoringCycle != null &&
                  _productMonitoringCycle?['cycle_status'] != 'completed',
            ),
          );
        }
        break;
      case _ForecastingView.tracking:
        if (_selectedTrackingSection == _TrackingSection.records) {
          unawaited(_loadRecommendationTracking());
        } else {
          unawaited(_loadForecastPerformance());
        }
        break;
      case _ForecastingView.jobs:
        break;
    }
  }

  void _bindInventory() {
    unawaited(_forecastHistorySubscription?.cancel());
    _acceptInventory(widget.controller.allItems, autoLoad: false);
    _inventorySubscription = widget.controller.streamInventory().listen(
      (_) => _acceptInventory(widget.controller.allItems, autoLoad: true),
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.error(
          'Forecasting inventory synchronization failed',
          error: error,
          stackTrace: stackTrace,
        );
      },
    );
    _forecastHistorySubscription = widget.controller.historyInvalidations
        .listen((invalidation) {
          if (invalidation.locationId != widget.controller.activeLocationId) {
            return;
          }
          _invalidateForecastResults(reload: widget.isActive);
        });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.isActive) _loadActiveViewData();
    });
  }

  void _acceptInventory(List<InventoryItem> items, {required bool autoLoad}) {
    if (!mounted) return;
    final sorted = List<InventoryItem>.from(items)
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final previousId = _selectedProductId;
    final stillExists = sorted.any((item) => item.id == previousId);
    final nextId = stillExists ? previousId : null;
    if (_accuracyProductId != null &&
        !sorted.any((item) => item.id == _accuracyProductId)) {
      _accuracyProductId = null;
      _accuracyPage = 1;
    }
    final selectionChanged = nextId != previousId;
    final nextInventorySignature = _forecastInventorySignature(sorted);
    final forecastInputsChanged =
        nextInventorySignature != _inventoryInputSignature;
    if (forecastInputsChanged) {
      _stopRestockCoveragePolling();
      _restockCoveragePolls = 20;
      _analysisDataGeneration++;
      _analysisResults.clear();
      _overviewGeneration++;
      _detailGeneration++;
      _snapshotOverviewRequestKey = null;
      _storeRestockRequestKey = null;
      _storeRestockNeedsRefresh = true;
      _snapshotProductRequestKey = null;
      _trackingLoadedKey = null;
      _performanceLoadedKey = null;
    }
    if (selectionChanged) {
      _detailGeneration++;
      _trackingGeneration++;
      _performanceGeneration++;
      _snapshotProductRequestKey = null;
      _trackingLoadedKey = null;
      _performanceLoadedKey = null;
    }
    setState(() {
      _items = List<InventoryItem>.unmodifiable(sorted);
      _inventoryInputSignature = nextInventorySignature;
      _selectedProductId = nextId;
      if (forecastInputsChanged) {
        _overview = null;
        _snapshotOverview = null;
        _snapshotProduct = null;
        _overviewAnalyses = const {};
        _overviewWarnings = const [];
        _overviewError = null;
        _overviewStale = false;
        _overviewLoading = false;
        _loading = false;
        _analysis = null;
        _error = null;
        _stale = false;
        _overviewCompletedCount = 0;
        _overviewReadyCount = 0;
        _overviewUnavailableCount = 0;
        _overviewTotalCount = 0;
      }
      if (selectionChanged) {
        _loading = false;
        _recommendationTrackingLoading = false;
        _forecastPerformanceLoading = false;
        _analysis = null;
        _error = null;
        _stale = false;
        _recommendations = const [];
        _recommendationTrackingError = null;
        _forecastPerformance = null;
        _forecastPerformanceError = null;
      }
    });
    if (autoLoad &&
        forecastInputsChanged &&
        widget.isActive &&
        sorted.isNotEmpty) {
      _loadActiveViewData();
    }
  }

  ForecastingApiService _api() {
    final injected = widget.forecastApi;
    if (injected != null) return injected;
    return _environmentApi ??= ForecastApiClient.fromEnvironment();
  }

  Future<ForecastAnalysis> _requestAnalysis({
    required InventoryItem product,
    required String locationId,
    required String sessionToken,
    required String model,
    int horizonDays = 28,
    ColdStartManualEstimateInput? manualEstimate,
    bool forceRefresh = false,
    void Function(String disposition)? onDisposition,
  }) {
    final userId = widget.controller.currentUserId ?? '';
    final api = _api();
    final key = (
      controller: widget.controller,
      api: api,
      userId: userId,
      sessionDigest: sha256.convert(utf8.encode(sessionToken)).toString(),
      locationId: locationId,
      productId: product.id,
      inventoryUnit: product.unit,
      inventoryQuantity: product.quantity,
      model: model,
      horizonDays: horizonDays,
      manualDailyDemand: manualEstimate?.dailyQuantity,
      manualUnit: manualEstimate == null ? null : product.unit,
      manualRationale: manualEstimate?.rationale,
      manualConfirmed: manualEstimate?.staffConfirmed ?? false,
      dataGeneration: _analysisDataGeneration,
    );

    final cached = forceRefresh ? null : _analysisResults.remove(key);
    if (forceRefresh) _analysisResults.remove(key);
    if (cached != null && _canReuseAnalysis(cached, product, locationId)) {
      _analysisResults[key] = cached;
      onDisposition?.call('completed_cache');
      return Future<ForecastAnalysis>.value(cached.analysis);
    }
    _analysisResults.remove(key);
    final existing = _analysisRequests[key];
    if (existing != null) {
      onDisposition?.call('in_flight_shared');
      return existing;
    }

    onDisposition?.call('network_request');
    late final Future<ForecastAnalysis> request;
    request = api
        .analyze(
          productId: product.id,
          locationId: locationId,
          sessionToken: sessionToken,
          model: model,
          horizonDays: horizonDays,
          manualDailyDemand: manualEstimate?.dailyQuantity,
          manualUnit: manualEstimate == null ? null : product.unit,
          manualRationale: manualEstimate?.rationale,
          manualConfirmed: manualEstimate?.staffConfirmed ?? false,
        )
        .then((analysis) {
          if (analysis.authorizedLocationId != locationId ||
              analysis.product.locationId != locationId ||
              analysis.product.productId != product.id) {
            throw const ForecastApiException(
              'Forecast response scope did not match the requested product.',
            );
          }
          final currentProduct = _findInventoryItem(product.id);
          if (_isCurrentAnalysisKey(key) &&
              currentProduct != null &&
              _canReuseAnalysis(
                _CachedForecastAnalysis(analysis),
                currentProduct,
                locationId,
              )) {
            _analysisResults[key] = _CachedForecastAnalysis(analysis);
            while (_analysisResults.length > 150) {
              _analysisResults.remove(_analysisResults.keys.first);
            }
          }
          return analysis;
        })
        .whenComplete(() {
          if (identical(_analysisRequests[key], request)) {
            _analysisRequests.remove(key);
          }
        });
    _analysisRequests[key] = request;
    return request;
  }

  InventoryItem? _findInventoryItem(String productId) {
    for (final item in _items) {
      if (item.id == productId) return item;
    }
    return null;
  }

  bool _canReuseAnalysis(
    _CachedForecastAnalysis cached,
    InventoryItem product,
    String locationId,
  ) {
    if (cached.age.elapsed > const Duration(seconds: 30)) return false;
    final analysis = cached.analysis;
    final available = analysis.preliminaryRestockingInsight.availableInventory;
    return analysis.authorizedLocationId == locationId &&
        analysis.product.locationId == locationId &&
        analysis.product.productId == product.id &&
        analysis.product.unit == product.unit &&
        available != null &&
        available == product.quantity;
  }

  bool _isCurrentAnalysisKey(_AnalysisRequestKey key) =>
      mounted &&
      identical(key.controller, widget.controller) &&
      identical(key.api, _api()) &&
      key.userId == (widget.controller.currentUserId ?? '') &&
      key.locationId == widget.controller.activeLocationId &&
      _currentSessionDigest() == key.sessionDigest &&
      key.dataGeneration == _analysisDataGeneration;

  String? _currentSessionDigest() {
    try {
      return sha256
          .convert(utf8.encode(widget.controller.currentSessionToken))
          .toString();
    } on StateError {
      return null;
    }
  }

  void _invalidateForecastResults({required bool reload}) {
    _analysisDataGeneration++;
    _analysisResults.clear();
    _overviewModelCache.clear();
    _overviewMonitoringModelCache.clear();
    _overviewGeneration++;
    _detailGeneration++;
    _snapshotOverviewRequestKey = null;
    _storeRestockRequestKey = null;
    _storeRestockNeedsRefresh = true;
    _storeRestockGeneration++;
    _snapshotProductRequestKey = null;
    _trackingLoadedKey = null;
    _performanceLoadedKey = null;
    if (!mounted) return;
    setState(() {
      _overview = null;
      _snapshotOverview = null;
      _snapshotProduct = null;
      _overviewAnalyses = const {};
      _overviewWarnings = const [];
      _overviewError = null;
      _overviewLoading = false;
      _loading = false;
      _analysis = null;
      _error = null;
      _stale = false;
      _overviewCompletedCount = 0;
      _overviewReadyCount = 0;
      _overviewUnavailableCount = 0;
      _overviewTotalCount = 0;
    });
    if (reload && widget.isActive) _loadActiveViewData();
  }

  Future<void> _loadOverview({bool forceRefresh = false}) async {
    if (_useSavedForecasts) {
      await _loadSnapshotOverview(forceRefresh: forceRefresh);
      return;
    }
    if (!mounted || !widget.isActive || _overviewLoading) return;
    final diagnosticsEnabled = ForecastingPerformanceDiagnostics.enabled;
    final runId = diagnosticsEnabled
        ? ForecastingPerformanceDiagnostics.newOperationId('overview')
        : '';
    final overviewTimer = diagnosticsEnabled ? (Stopwatch()..start()) : null;
    final cachedAnalysisCount = _overviewAnalyses.length;
    var requestsInitiated = 0;
    var requestCalls = 0;
    var duplicateRequests = 0;
    var activeRequests = 0;
    var maxConcurrentRequests = 0;
    final requestedProducts = <String>{};
    if (diagnosticsEnabled) {
      ForecastingPerformanceDiagnostics.event(
        'overview.start',
        runId,
        'products=${_items.length} local_analyses_available=$cachedAnalysisCount '
            'api_client_cache=none',
      );
    }
    final locationId = widget.controller.activeLocationId;
    if (locationId == null || locationId.isEmpty) {
      setState(() => _overviewError = 'An active store location is required.');
      if (diagnosticsEnabled) {
        overviewTimer!.stop();
        ForecastingPerformanceDiagnostics.event(
          'overview.complete',
          runId,
          'duration_ms=${overviewTimer!.elapsedMilliseconds} outcome=no_location '
              'products=${_items.length} requests=0',
        );
      }
      _activationTimer = null;
      return;
    }
    if (_items.isEmpty) {
      setState(() {
        _overview = null;
        _overviewAnalyses = const {};
        _overviewError = 'No inventory products are available for forecasting.';
        _overviewWarnings = const [];
      });
      if (diagnosticsEnabled) {
        overviewTimer!.stop();
        ForecastingPerformanceDiagnostics.event(
          'overview.complete',
          runId,
          'duration_ms=${overviewTimer!.elapsedMilliseconds} outcome=no_products '
              'products=0 requests=0',
        );
      }
      _activationTimer = null;
      return;
    }

    // Every new filter/page request owns a generation; prior responses are stale.
    final generation = ++_overviewGeneration;
    setState(() {
      _overviewLoading = true;
      _overviewError = null;
      _overviewWarnings = const [];
      _overviewCompletedCount = 0;
      _overviewReadyCount = 0;
      _overviewUnavailableCount = 0;
      _overviewTotalCount = _items.length;
    });
    final analyses = <String, ForecastAnalysis>{};
    final warnings = <String>[];
    final requestedModel = _selectedModel;
    var completedRequests = 0;
    try {
      final token = widget.controller.currentSessionToken;
      Future<
        ({InventoryItem product, ForecastAnalysis? analysis, String? error})
      >
      loadProduct(InventoryItem product) async {
        final requestNumber = diagnosticsEnabled ? ++requestCalls : 0;
        final requestId = '$runId-request-$requestNumber';
        final duplicate =
            diagnosticsEnabled && !requestedProducts.add(product.id);
        var wasNetworkRequest = false;
        var disposition = 'unknown';
        final requestTimer = diagnosticsEnabled ? (Stopwatch()..start()) : null;
        if (diagnosticsEnabled) {
          ForecastingPerformanceDiagnostics.event(
            'overview.request.start',
            requestId,
            'concurrent=$activeRequests duplicate_product_in_run=$duplicate',
          );
        }
        var outcome = 'error';
        try {
          final analysis = await _requestAnalysis(
            product: product,
            locationId: locationId,
            sessionToken: token,
            model: requestedModel,
            forceRefresh: forceRefresh,
            onDisposition: (value) {
              disposition = value;
              if (!diagnosticsEnabled || value != 'network_request') return;
              requestsInitiated++;
              wasNetworkRequest = true;
              if (duplicate) duplicateRequests++;
              activeRequests++;
              if (activeRequests > maxConcurrentRequests) {
                maxConcurrentRequests = activeRequests;
              }
            },
          );
          outcome = 'success';
          analyses[product.id] = analysis;
          return (product: product, analysis: analysis, error: null);
        } on ForecastApiException catch (error) {
          outcome = 'api_error';
          warnings.add('${product.name}: ${error.message}');
          return (product: product, analysis: null, error: error.message);
        } finally {
          completedRequests++;
          if (mounted && generation == _overviewGeneration) {
            setState(() {
              _overviewCompletedCount = completedRequests;
              _overviewReadyCount = analyses.length;
              _overviewUnavailableCount = warnings.length;
              _overviewTotalCount = _items.length;
            });
          }
          if (diagnosticsEnabled) {
            requestTimer!.stop();
            if (wasNetworkRequest) activeRequests--;
            ForecastingPerformanceDiagnostics.event(
              'overview.request.complete',
              requestId,
              'duration_ms=${requestTimer!.elapsedMilliseconds} outcome=$outcome '
                  'disposition=$disposition concurrent_after=$activeRequests',
            );
          }
        }
      }

      // Prove one product can retrieve the shared location history and finish
      // forecasting before requesting the rest of the catalog. If the shared
      // data source is unavailable, this prevents 36 additional failing calls.
      final probe = await loadProduct(_items.first);
      if (!mounted || generation != _overviewGeneration) return;
      if (probe.analysis == null) {
        throw ForecastApiException('${probe.product.name}: ${probe.error}');
      }
      const maxConcurrentAnalyses = 2;
      final remaining = _items.skip(1).toList(growable: false);
      for (
        var start = 0;
        start < remaining.length;
        start += maxConcurrentAnalyses
      ) {
        final end = (start + maxConcurrentAnalyses).clamp(0, remaining.length);
        final batch = remaining.sublist(start, end);
        await Future.wait(batch.map(loadProduct));
        if (!mounted || generation != _overviewGeneration) return;
      }
      if (!mounted || generation != _overviewGeneration) return;
      if (analyses.isEmpty) {
        throw const ForecastApiException(
          'The Forecast API did not return any product forecasts.',
        );
      }
      setState(() {
        _overview = const PortfolioForecastAggregator().aggregate(
          products: _items,
          analyses: analyses,
          generatedAt: DateTime.now().toUtc(),
        );
        _overviewAnalyses = Map.unmodifiable(analyses);
        final selectedId = _selectedProductId;
        if (selectedId != null && analyses.containsKey(selectedId)) {
          _analysis = analyses[selectedId];
          _stale = false;
        }
        _overviewWarnings = List.unmodifiable(warnings);
        _overviewStale = false;
      });
      if (diagnosticsEnabled) {
        ForecastingPerformanceDiagnostics.event(
          'overview.aggregate.complete',
          runId,
          'products=${_items.length} analyzed=${analyses.length}',
        );
      }
    } on ForecastApiException catch (error, stackTrace) {
      if (!mounted || generation != _overviewGeneration) return;
      AppLogger.error(
        'Forecast overview request failed',
        error: error,
        stackTrace: stackTrace,
      );
      setState(() => _overviewError = error.message);
    } catch (error, stackTrace) {
      if (!mounted || generation != _overviewGeneration) return;
      AppLogger.error(
        'Forecast overview failed',
        error: error,
        stackTrace: stackTrace,
      );
      setState(
        () => _overviewError = 'Unable to load the store demand outlook.',
      );
    } finally {
      if (diagnosticsEnabled) {
        overviewTimer!.stop();
        final activationMs = _activationTimer?.elapsedMilliseconds;
        ForecastingPerformanceDiagnostics.event(
          'overview.complete',
          runId,
          'duration_ms=${overviewTimer!.elapsedMilliseconds} '
              'products=${_items.length} requests=$requestsInitiated '
              'duplicate_requests=$duplicateRequests '
              'max_concurrent=$maxConcurrentRequests '
              'analyses_returned=${analyses.length} '
              'activation_elapsed_ms=${activationMs ?? 'unavailable'} '
              'generation_current=${generation == _overviewGeneration}',
        );
        if (generation == _overviewGeneration) _activationTimer = null;
      }
      if (mounted && generation == _overviewGeneration) {
        setState(() => _overviewLoading = false);
        if (_forecastPanelOpen && _drawerMode == _ForecastDrawerMode.charts) {
          _drawerRevision.value++;
        }
      }
    }
  }

  Future<void> _loadAnalysis({
    ColdStartManualEstimateInput? manualEstimate,
    bool forceRefresh = false,
    bool statusPoll = false,
  }) async {
    if (!mounted || !widget.isActive || _loading) return;
    final productId = _selectedProductId;
    if (productId == null) {
      setState(
        () => _error = 'No inventory product is available for forecasting.',
      );
      return;
    }
    final locationId = widget.controller.activeLocationId;
    if (locationId == null || locationId.isEmpty) {
      setState(() {
        _error = 'An active store location is required.';
      });
      return;
    }

    final generation = ++_detailGeneration;
    final requestedModel = _selectedModel;
    final token = widget.controller.currentSessionToken;
    if (_useSavedForecasts) {
      final requestKey =
          '$locationId|$productId|$requestedModel|${_currentSessionDigest()}';
      if (!forceRefresh &&
          _snapshotProductRequestKey == requestKey &&
          (_error != null ||
              (_snapshotProductLoadedAt != null &&
                  DateTime.now().difference(_snapshotProductLoadedAt!) <
                      const Duration(seconds: 30)))) {
        return;
      }
      _snapshotProductRequestKey = requestKey;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      if (_useSavedForecasts) {
        final result = await _api().loadProductSnapshot(
          productId: productId,
          locationId: locationId,
          sessionToken: token,
          model: requestedModel,
          refreshActualSales: forceRefresh,
        );
        if (!mounted ||
            generation != _detailGeneration ||
            productId != _selectedProductId)
          return;
        if (result.productId != productId || result.locationId != locationId) {
          throw const ForecastApiException(
            'Snapshot response did not match the selected product and location.',
          );
        }
        setState(() {
          _snapshotProduct = result;
          _snapshotProductLoadedAt = DateTime.now();
          _analysis = result.analysis;
          _error = result.guidanceError;
          _snapshotError = null;
          _stale = result.status == 'stale';
        });
        if (result.status == 'completed') {
          _snapshotOverviewRequestKey = null;
          // A monitoring read may have returned an empty cycle before this job
          // finished. Refresh after observing a saved result, not only on tab entry.
          if (const String.fromEnvironment(
                    'INVENTORY_SIMULATION_BUSINESS_DATE',
                  ) ==
                  '2025-09-11' &&
              completeSimulationAllowed(widget.controller) &&
              _selectedView == _ForecastingView.product &&
              (_productMonitoringCycle == null ||
                  _productMonitoringCycle?['result_id']?.toString() !=
                      result.snapshot?['result_id']?.toString())) {
            unawaited(_loadProductMonitoring(refreshActualSales: true));
          }
        }
        if (_forecastStatusPolls == 0 &&
            !statusPoll &&
            const {'queued', 'running'}.contains(result.job['status']))
          _forecastStatusPolls = 60;
        _scheduleForecastStatus(result);
        if (!forceRefresh)
          unawaited(_reactivelyPrepare([result], overview: false));
        return;
      }
      final result = await _requestAnalysis(
        product: _items.firstWhere((item) => item.id == productId),
        locationId: locationId,
        sessionToken: token,
        model: requestedModel,
        manualEstimate: manualEstimate,
        forceRefresh: forceRefresh,
      );
      if (!mounted || generation != _detailGeneration) return;
      if (result.authorizedLocationId != locationId ||
          result.product.locationId != locationId ||
          result.product.productId != productId) {
        throw const ForecastApiException(
          'Forecast response did not match the selected product and location.',
        );
      }
      setState(() {
        _analysis = result;
        _stale = false;
      });
    } on ForecastApiException catch (error, stackTrace) {
      if (!mounted || generation != _detailGeneration) return;
      AppLogger.error(
        'Forecast API request failed',
        error: error,
        stackTrace: stackTrace,
      );
      setState(() => _error = error.message);
    } catch (error, stackTrace) {
      if (!mounted || generation != _detailGeneration) return;
      AppLogger.error(
        'Forecast analysis failed',
        error: error,
        stackTrace: stackTrace,
      );
      setState(() => _error = 'Unable to load forecasting data. Try again.');
    } finally {
      if (mounted && generation == _detailGeneration) {
        setState(() => _loading = false);
        if (_forecastPanelOpen) _drawerRevision.value++;
      }
    }
  }

  List<ForecastSnapshotItem> _selectedOverviewPageItems(
    ForecastSnapshotPage page,
  ) {
    final scopes = _savedScopes(page, _items);
    final scope = scopes
        .where((value) => value.key == _selectedOverviewScopeKey)
        .firstOrNull;
    return page.items
        .where(
          (item) => scope == null || scope.productIds.contains(item.productId),
        )
        .toList(growable: false);
  }

  String _overviewSnapshotKey(String locationId, String model) =>
      '$locationId|${_currentSessionDigest()}|$model|'
      '$_snapshotPageNumber|$_snapshotUnit|$_snapshotSearch|$_selectedOverviewScopeKey';

  String _overviewCycleKey(
    String locationId,
    String model,
    List<String> productIds,
  ) {
    final ids = productIds.toSet().take(50).toList()..sort();
    return '$locationId|$model|${ids.join(',')}|'
        '${_manilaToday().toIso8601String()}|${_currentSessionDigest()}';
  }

  Future<void> _loadSnapshotOverview({
    bool forceRefresh = false,
    bool statusPoll = false,
  }) async {
    if (!mounted || !widget.isActive) return;
    final locationId = widget.controller.activeLocationId;
    if (locationId == null || locationId.isEmpty) {
      setState(() => _overviewError = 'An active store location is required.');
      return;
    }
    final requestKey = _overviewSnapshotKey(locationId, _selectedModel);
    if (forceRefresh) {
      _overviewModelCache.remove('$requestKey|$_analysisDataGeneration');
    }
    if (_overviewLoading && _snapshotOverviewRequestKey == requestKey) return;
    if (!forceRefresh &&
        _snapshotOverviewRequestKey == requestKey &&
        (_overviewLoading ||
            (_snapshotOverviewLoadedAt != null &&
                DateTime.now().difference(_snapshotOverviewLoadedAt!) <
                    const Duration(seconds: 30)) ||
            _snapshotError != null)) {
      return;
    }
    _snapshotOverviewRequestKey = requestKey;
    // Let the newest filter/page selection supersede any request in flight.
    final generation = ++_overviewGeneration;
    final timer = Stopwatch()..start();
    setState(() {
      _overviewLoading = true;
      _overviewError = null;
      _overviewUnavailableCount = 0;
      _overviewTotalCount = _items.length;
    });
    try {
      final scope = _snapshotOverview == null
          ? null
          : _savedScopes(_snapshotOverview!, _items)
                .where((value) => value.key == _selectedOverviewScopeKey)
                .firstOrNull;
      final page = await _api().loadSnapshotOverview(
        locationId: locationId,
        sessionToken: widget.controller.currentSessionToken,
        model: _selectedModel,
        page: _snapshotPageNumber,
        pageSize: 25,
        unit: _snapshotUnit,
        search: _snapshotSearch,
        scopeCategory: scope?.kind == _OverviewScopeKind.category
            ? scope!.label
            : null,
        scopeProductId: scope?.kind == _OverviewScopeKind.product
            ? scope!.productIds.first
            : null,
      );
      if (!mounted || generation != _overviewGeneration) return;
      if (page.items.any((item) => item.locationId != locationId)) {
        throw const ForecastApiException(
          'Snapshot response included data outside the active location.',
        );
      }
      setState(() {
        _snapshotOverview = page;
        _snapshotOverviewLoadedAt = DateTime.now();
        _snapshotError = null;
        _overviewReadyCount = page.items
            .where((item) => item.snapshot != null)
            .length;
        _overviewUnavailableCount = page.items
            .where((item) => item.snapshot == null)
            .length;
        _overviewTotalCount = page.totalCount;
      });
      final cacheKey = '$requestKey|$_analysisDataGeneration';
      if (_overviewModelCacheEnabled &&
          page.items.isNotEmpty &&
          page.items.every(
            (item) =>
                item.status == 'completed' ||
                const {
                  'failed',
                  'cancelled',
                  'superseded',
                }.contains(item.job['status']),
          )) {
        if (_overviewModelCache.length >= 8) {
          _overviewModelCache.remove(_overviewModelCache.keys.first);
        }
        _overviewModelCache[cacheKey] = (
          page: page,
          loadedAt: _snapshotOverviewLoadedAt!,
        );
      } else {
        _overviewModelCache.remove(cacheKey);
      }
      if (page.items.isEmpty) {
        setState(() {
          _overviewMonitoringCycles = const {};
          _overviewMonitoringKey = null;
        });
      } else {
        unawaited(
          _loadOverviewMonitoring(
            page.items.map((item) => item.productId).toList(growable: false),
            refreshActualSales: forceRefresh,
          ),
        );
      }
      if (!forceRefresh) unawaited(_loadStoreRestockPriorities());
      if (_overviewStatusPolls == 0 &&
          !statusPoll &&
          page.items.any(
            (item) => const {'queued', 'running'}.contains(item.job['status']),
          )) {
        _overviewStatusPolls = 20;
      }
      _scheduleOverviewStatus();
      // Model selection and Overview reads are read-only. The visible Prepare
      // action is the only Overview path that requests missing forecasts.
    } on ForecastApiException catch (error) {
      if (!mounted || generation != _overviewGeneration) return;
      setState(() {
        _snapshotError = error.message;
        _overviewError = error.message;
      });
    } catch (error, stackTrace) {
      AppLogger.error(
        'Forecast snapshot overview failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted && generation == _overviewGeneration) {
        setState(() {
          _snapshotError = 'Unable to load saved forecast snapshots.';
          _overviewError = _snapshotError;
        });
      }
    } finally {
      timer.stop();
      if (ForecastingPerformanceDiagnostics.enabled) {
        ForecastingPerformanceDiagnostics.event(
          'snapshot.overview.complete',
          ForecastingPerformanceDiagnostics.newOperationId('snapshot-overview'),
          'duration_ms=${timer.elapsedMilliseconds} page=$_snapshotPageNumber '
              'page_size=25 result_count=${_snapshotOverview?.items.length ?? 0}',
        );
      }
      if (mounted && generation == _overviewGeneration) {
        setState(() => _overviewLoading = false);
        if (_forecastPanelOpen && _drawerMode == _ForecastDrawerMode.charts) {
          _drawerRevision.value++;
        }
      }
    }
  }

  Future<void> _loadStoreRestockPriorities({bool forceRefresh = false}) async {
    if (!mounted ||
        !widget.isActive ||
        _selectedView != _ForecastingView.overview)
      return;
    final location = widget.controller.activeLocationId;
    final snapshotPage = _snapshotOverview;
    if (location == null || snapshotPage == null) return;
    final scopes = _savedScopes(snapshotPage, _items);
    final scope = scopes
        .where((value) => value.key == _selectedOverviewScopeKey)
        .firstOrNull;
    final key =
        '$location|${_currentSessionDigest()}|${scope?.key}|'
        '$_snapshotSearch';
    if (_storeRestockLoading && _storeRestockRequestKey == key) return;
    final refresh = forceRefresh || _storeRestockNeedsRefresh;
    // A chart model switch never re-evaluates the store. Explicit Refresh and
    // local sales, stock, or configuration invalidation request fresh inputs.
    if (!refresh && _storeRestockRequestKey == key && _storeRestockPage != null)
      return;
    final generation = ++_storeRestockGeneration;
    setState(() {
      if (_storeRestockRequestKey != key) _storeRestockPage = null;
      _storeRestockRequestKey = key;
      _storeRestockLoading = true;
      _storeRestockError = null;
    });
    try {
      final response = await _api().loadRestockPriorities(
        sessionToken: widget.controller.currentSessionToken,
        page: 1,
        unit: scope?.unit,
        scopeCategory: scope?.kind == _OverviewScopeKind.category
            ? scope!.label
            : null,
        scopeProductId: scope?.kind == _OverviewScopeKind.product
            ? scope!.productIds.first
            : null,
        search: _snapshotSearch,
        refresh: refresh,
      );
      if (!mounted ||
          generation != _storeRestockGeneration ||
          location != widget.controller.activeLocationId)
        return;
      final result = StoreRestockPage.fromJson(response);
      setState(() {
        _storeRestockPage = result;
        _storeRestockNeedsRefresh = false;
      });
      _scheduleRestockCoveragePoll();
    } on ForecastApiException catch (error) {
      if (mounted && generation == _storeRestockGeneration) {
        setState(() => _storeRestockError = error.message);
      }
    } catch (error, stackTrace) {
      AppLogger.error(
        'Store restock priorities failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted && generation == _storeRestockGeneration) {
        setState(
          () =>
              _storeRestockError = 'Store restock priorities are unavailable.',
        );
      }
    } finally {
      if (mounted && generation == _storeRestockGeneration) {
        setState(() => _storeRestockLoading = false);
      }
    }
  }

  Future<void> _refreshOverviewReads() async {
    _stopRestockCoveragePolling();
    _restockCoveragePolls = 20;
    await _loadSnapshotOverview(forceRefresh: true);
    await _loadStoreRestockPriorities(forceRefresh: true);
  }

  _OverviewScope? _currentOverviewScope() {
    final page = _snapshotOverview;
    if (page == null) return null;
    return _savedScopes(
      page,
      _items,
    ).where((scope) => scope.key == _selectedOverviewScopeKey).firstOrNull;
  }

  Future<void> _showRestockPrioritiesModal({bool showGuide = false}) async {
    final page = _storeRestockPage;
    if (_overviewModalOpen || page == null || !widget.isActive) return;
    final scope = _currentOverviewScope();
    final previousFocus = FocusManager.instance.primaryFocus;
    _ForecastDefinition.dismissOpen();
    _overviewModalOpen = true;
    String? selectedProductId;
    try {
      selectedProductId = await showDialog<String>(
        context: context,
        barrierColor: Colors.black26,
        builder: (_) => _RestockPrioritiesDialog(
          api: _api(),
          sessionToken: widget.controller.currentSessionToken,
          scopeLabel: scope?.label ?? 'Entire store',
          unit: scope?.unit,
          category: scope?.kind == _OverviewScopeKind.category
              ? scope!.label
              : null,
          productId: scope?.kind == _OverviewScopeKind.product
              ? scope!.productIds.first
              : null,
          scopeSearch: _snapshotSearch,
          initialGuideOpen: showGuide,
          initial: page,
        ),
      );
    } finally {
      _overviewModalOpen = false;
      if (previousFocus?.canRequestFocus ?? false)
        previousFocus!.requestFocus();
    }
    if (mounted && widget.isActive && selectedProductId != null) {
      _openProductDecisionDrawer(selectedProductId);
    }
  }

  Future<void> _showSalesHistoryModal() async {
    final page = _snapshotOverview;
    final coverage = page?.salesHistoryCoverage;
    if (_overviewModalOpen ||
        _overviewLoading ||
        !widget.isActive ||
        coverage == null ||
        coverage['available'] != true)
      return;
    final scope = _currentOverviewScope();
    final previousFocus = FocusManager.instance.primaryFocus;
    _ForecastDefinition.dismissOpen();
    _overviewModalOpen = true;
    try {
      await showDialog<void>(
        context: context,
        barrierColor: Colors.black26,
        builder: (_) => _SalesHistoryCoverageDialog(
          api: _api(),
          sessionToken: widget.controller.currentSessionToken,
          model: _selectedModel,
          scopeLabel: scope?.label ?? 'Entire store',
          unit: scope?.unit,
          category: scope?.kind == _OverviewScopeKind.category
              ? scope!.label
              : null,
          productId: scope?.kind == _OverviewScopeKind.product
              ? scope!.productIds.first
              : null,
          scopeSearch: _snapshotSearch,
          coverage: coverage,
        ),
      );
    } finally {
      _overviewModalOpen = false;
      if (previousFocus?.canRequestFocus ?? false)
        previousFocus!.requestFocus();
    }
  }

  void _stopRestockCoveragePolling() {
    _restockCoverageTimer?.cancel();
    _restockCoverageTimer = null;
    _restockCoverageGeneration++;
    _restockCoverageLoading = false;
  }

  void _scheduleRestockCoveragePoll() {
    _restockCoverageTimer?.cancel();
    final page = _storeRestockPage;
    if (!mounted ||
        !widget.isActive ||
        _selectedView != _ForecastingView.overview ||
        page == null ||
        _restockCoveragePolls <= 0 ||
        (page.activeCount == 0 && page.currentCount == page.totalProducts))
      return;
    final key = _storeRestockRequestKey;
    final generation = _restockCoverageGeneration;
    _restockCoverageTimer = Timer(const Duration(seconds: 45), () {
      if (!mounted ||
          !widget.isActive ||
          _selectedView != _ForecastingView.overview ||
          generation != _restockCoverageGeneration ||
          key != _storeRestockRequestKey)
        return;
      unawaited(_pollRestockCoverage(key!, generation));
    });
  }

  Future<void> _pollRestockCoverage(String key, int generation) async {
    if (_restockCoverageLoading || _restockCoveragePolls <= 0) return;
    final snapshotPage = _snapshotOverview;
    final current = _storeRestockPage;
    if (snapshotPage == null || current == null) return;
    final scope = _savedScopes(
      snapshotPage,
      _items,
    ).where((value) => value.key == _selectedOverviewScopeKey).firstOrNull;
    _restockCoverageLoading = true;
    _restockCoveragePolls--;
    try {
      final coverage = await _api().loadRestockPriorityCoverage(
        sessionToken: widget.controller.currentSessionToken,
        unit: scope?.unit,
        scopeCategory: scope?.kind == _OverviewScopeKind.category
            ? scope!.label
            : null,
        scopeProductId: scope?.kind == _OverviewScopeKind.product
            ? scope!.productIds.first
            : null,
        search: _snapshotSearch,
      );
      if (!mounted ||
          !widget.isActive ||
          _selectedView != _ForecastingView.overview ||
          generation != _restockCoverageGeneration ||
          key != _storeRestockRequestKey)
        return;
      final changed =
          coverage['total_products'] != current.totalProducts ||
          coverage['active_count'] != current.activeCount ||
          coverage['current_count'] != current.currentCount ||
          coverage['stale_count'] != current.staleCount;
      if (changed) {
        await _loadStoreRestockPriorities(forceRefresh: true);
      } else {
        _scheduleRestockCoveragePoll();
      }
    } on ForecastApiException catch (error) {
      if (mounted && generation == _restockCoverageGeneration) {
        setState(() => _storeRestockError = error.message);
        _scheduleRestockCoveragePoll();
      }
    } catch (error, stackTrace) {
      AppLogger.error(
        'Store restock coverage poll failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted && generation == _restockCoverageGeneration) {
        setState(
          () => _storeRestockError =
              'Store restock status is unavailable. Refresh to retry.',
        );
        _scheduleRestockCoveragePoll();
      }
    } finally {
      if (generation == _restockCoverageGeneration)
        _restockCoverageLoading = false;
    }
  }

  Future<void> _loadRecommendationTracking({
    String? productId,
    bool forceRefresh = false,
  }) async {
    final selectedId = productId ?? _selectedProductId;
    final locationId = widget.controller.activeLocationId;
    if (!mounted ||
        !widget.isActive ||
        _recommendationTrackingLoading ||
        selectedId == null ||
        selectedId != _selectedProductId ||
        locationId == null ||
        locationId.isEmpty) {
      return;
    }
    final requestKey = '$locationId|$selectedId|${_currentSessionDigest()}';
    if (!forceRefresh && _trackingLoadedKey == requestKey) return;
    _trackingLoadedKey = requestKey;
    final generation = ++_trackingGeneration;
    setState(() {
      _recommendationTrackingLoading = true;
      _recommendationTrackingError = null;
    });
    try {
      final items = await _api().loadRecommendationTracking(
        locationId: locationId,
        sessionToken: widget.controller.currentSessionToken,
        productId: selectedId,
      );
      if (!mounted ||
          generation != _trackingGeneration ||
          selectedId != _selectedProductId) {
        return;
      }
      setState(() => _recommendations = List.unmodifiable(items));
    } on ForecastApiException catch (error) {
      if (!mounted ||
          generation != _trackingGeneration ||
          selectedId != _selectedProductId)
        return;
      setState(() {
        _recommendationTrackingError = error.statusCode == 503
            ? 'Applied restock records are unavailable. Forecasting remains available.'
            : error.message;
      });
    } catch (error, stackTrace) {
      AppLogger.error(
        'Recommendation tracking load failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted &&
          generation == _trackingGeneration &&
          selectedId == _selectedProductId) {
        setState(() {
          _recommendationTrackingError =
              'Recommendation history could not be loaded. Forecasting remains available.';
        });
      }
    } finally {
      if (mounted &&
          generation == _trackingGeneration &&
          selectedId == _selectedProductId) {
        setState(() => _recommendationTrackingLoading = false);
      }
    }
  }

  Future<void> _loadForecastPerformance({
    String? productId,
    bool forceRefresh = false,
  }) async {
    final selectedId = productId ?? _accuracyProductId;
    final locationId = widget.controller.activeLocationId;
    if (!mounted ||
        !widget.isActive ||
        _forecastPerformanceLoading ||
        (selectedId == null &&
            !const bool.fromEnvironment('FORECAST_VERIFIED_ACCURACY')) ||
        selectedId != _accuracyProductId ||
        locationId == null ||
        locationId.isEmpty) {
      return;
    }
    final requestKey =
        '$locationId|$selectedId|$_accuracyModel|$_accuracyPage|${_currentSessionDigest()}';
    if (!forceRefresh && _performanceLoadedKey == requestKey) return;
    _performanceLoadedKey = requestKey;
    final generation = ++_performanceGeneration;
    setState(() {
      _forecastPerformanceLoading = true;
      _forecastPerformanceError = null;
    });
    if (_forecastPanelOpen && _drawerMode == _ForecastDrawerMode.accuracy) {
      _drawerRevision.value++;
    }
    try {
      final report = await _api().loadForecastPerformance(
        productId: selectedId,
        locationId: locationId,
        sessionToken: widget.controller.currentSessionToken,
        page: _accuracyPage,
        model: _accuracyModel,
      );
      if (!mounted ||
          generation != _performanceGeneration ||
          selectedId != _accuracyProductId)
        return;
      setState(() => _forecastPerformance = report);
    } on ForecastApiException catch (error) {
      if (!mounted ||
          generation != _performanceGeneration ||
          selectedId != _accuracyProductId)
        return;
      setState(() {
        _forecastPerformanceError = error.statusCode == 503
            ? 'Forecast performance monitoring is disabled or unavailable. Live forecasting remains available.'
            : error.message;
      });
    } catch (error, stackTrace) {
      AppLogger.error(
        'Forecast performance load failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted &&
          generation == _performanceGeneration &&
          selectedId == _accuracyProductId) {
        setState(() {
          _forecastPerformanceError =
              'Forecast performance could not be loaded. Live forecasting remains available.';
        });
      }
    } finally {
      if (mounted &&
          generation == _performanceGeneration &&
          selectedId == _accuracyProductId) {
        setState(() => _forecastPerformanceLoading = false);
        if (_forecastPanelOpen && _drawerMode == _ForecastDrawerMode.accuracy) {
          _drawerRevision.value++;
        }
      }
    }
  }

  Future<void> _matchReceipt(RecommendationTrackingItem recommendation) async {
    if (_mutatingRecommendationId != null ||
        recommendation.isReconciled ||
        recommendation.recommendationId == null) {
      return;
    }
    final locationId = widget.controller.activeLocationId;
    if (locationId == null || locationId.isEmpty) return;
    List<Map<String, dynamic>> history;
    try {
      history = await widget.controller.loadProductTransactionHistory(
        recommendation.productId,
        force: true,
      );
    } catch (error, stackTrace) {
      AppLogger.error(
        'Restock receipt history load failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) AppToast.error(context, 'Unable to load restock receipts.');
      return;
    }
    if (!mounted) return;
    final receipts = history
        .where((row) {
          final type = row['transaction_type']?.toString().toLowerCase();
          final quantity = _asDouble(row['quantity_change']);
          final createdAt = DateTime.tryParse(
            row['created_at']?.toString() ?? '',
          );
          return type == 'stock_in' &&
              quantity != null &&
              quantity > 0 &&
              createdAt != null &&
              !createdAt.isBefore(recommendation.recommendationDate);
        })
        .map(RestockReceiptCandidate.fromRow)
        .whereType<RestockReceiptCandidate>()
        .toList(growable: false);
    final selection = await showDialog<ReceiptAllocationSelection>(
      context: context,
      builder: (context) => ReceiptMatchDialog(
        recommendation: recommendation,
        receipts: receipts,
      ),
    );
    if (selection == null || !mounted) return;
    setState(() => _mutatingRecommendationId = recommendation.recommendationId);
    try {
      final result = await _api().matchRecommendationReceipt(
        recommendationId: recommendation.recommendationId!,
        locationId: locationId,
        sessionToken: widget.controller.currentSessionToken,
        transactionHistoryId: selection.receipt.id,
        allocatedInventoryQuantity: selection.quantity,
      );
      if (!mounted) return;
      AppToast.success(
        context,
        result.reused
            ? 'This receipt allocation was already recorded.'
            : 'Restock receipt matched. No inventory movement was created.',
      );
      await _loadRecommendationTracking(
        productId: recommendation.productId,
        forceRefresh: true,
      );
    } on ForecastApiException catch (error) {
      if (mounted) AppToast.error(context, error.message);
    } finally {
      if (mounted) setState(() => _mutatingRecommendationId = null);
    }
  }

  Future<void> _reconcile(RecommendationTrackingItem recommendation) async {
    if (_mutatingRecommendationId != null ||
        recommendation.isReconciled ||
        recommendation.recommendationId == null) {
      return;
    }
    final note = await showDialog<String>(
      context: context,
      builder: (context) =>
          ReconcileRecommendationDialog(recommendation: recommendation),
    );
    if (note == null || !mounted) return;
    final locationId = widget.controller.activeLocationId;
    if (locationId == null || locationId.isEmpty) return;
    final requestId = _reconciliationRequestIds.putIfAbsent(
      recommendation.recommendationId!,
      _newUuid,
    );
    setState(() => _mutatingRecommendationId = recommendation.recommendationId);
    try {
      final result = await _api().reconcileRecommendation(
        recommendationId: recommendation.recommendationId!,
        locationId: locationId,
        sessionToken: widget.controller.currentSessionToken,
        requestId: requestId,
        confirmNoReceipts: (recommendation.allocatedReceiptCount ?? 0) == 0,
        confirmationNote: note.trim().isEmpty ? null : note.trim(),
      );
      if (!mounted) return;
      AppToast.success(
        context,
        result.reused
            ? 'This recommendation was already reconciled.'
            : 'Recommendation comparison finalized.',
      );
      await _loadRecommendationTracking(
        productId: recommendation.productId,
        forceRefresh: true,
      );
    } on ForecastApiException catch (error) {
      if (mounted) {
        await _loadRecommendationTracking(
          productId: recommendation.productId,
          forceRefresh: true,
        );
        if (!mounted) return;
        final current = _recommendations
            .where(
              (item) =>
                  item.recommendationId == recommendation.recommendationId,
            )
            .firstOrNull;
        if (current?.isReconciled == true) {
          AppToast.success(context, 'Recommendation comparison is finalized.');
        } else {
          AppToast.error(context, error.message);
        }
      }
    } finally {
      if (mounted) setState(() => _mutatingRecommendationId = null);
    }
  }

  InventoryItem? get _selectedItem {
    for (final item in _items) {
      if (item.id == _selectedProductId) return item;
    }
    return null;
  }

  Future<void> _prepareForecast() async {
    final productId = _selectedProductId;
    if (productId == null || _preparingForecast) return;
    // Snapshot status is the latest historical job, not necessarily today's
    // logical identity. The authorized bootstrap decides whether to queue or
    // return that identity's existing job without retrying a terminal failure.
    setState(() => _preparingForecast = true);
    if (_forecastPanelOpen) _drawerRevision.value++;
    try {
      final requestedModel = _selectedModel;
      final report = await _api().prepareForecast(
        productId: productId,
        sessionToken: widget.controller.currentSessionToken,
        model: requestedModel,
      );
      if (!mounted ||
          productId != _selectedProductId ||
          requestedModel != _selectedModel)
        return;
      final jobs =
          (report['jobs'] as List?)?.whereType<Map>().toList() ?? const <Map>[];
      String? jobId;
      for (final job in jobs) {
        final value = job['job_id']?.toString();
        if (value != null && value.isNotEmpty) {
          jobId = value;
          break;
        }
      }
      final queued =
          (report['queued'] as num? ?? 0) > 0 ||
          jobs.any((job) => job['outcome'] == 'queued');
      final available =
          report['result_id'] != null ||
          jobs.any(
            (job) =>
                job['outcome'] == 'available' || job['status'] == 'succeeded',
          );
      final duplicate =
          (report['duplicate'] as num? ?? 0) > 0 ||
          jobs.any((job) => job['outcome'] == 'duplicate');
      if (queued) {
        _pendingForecastJobId = jobId;
        _forecastStatusPolls = 12;
        await _loadAnalysis(forceRefresh: true);
        if (mounted &&
            productId == _selectedProductId &&
            requestedModel == _selectedModel) {
          final shown = _snapshotProduct;
          if (_pendingForecastJobId != null &&
              shown != null &&
              _forecastStatusTimer?.isActive != true)
            _scheduleForecastStatus(shown);
          final sameJob =
              jobId != null && shown?.job['job_id']?.toString() == jobId;
          if (sameJob &&
              const {
                'failed',
                'cancelled',
                'superseded',
              }.contains(shown?.job['status'])) {
            _pendingForecastJobId = null;
            _forecastStatusPolls = 0;
            AppToast.error(
              context,
              'The new forecast job ended without a result. Review its worker diagnostics.',
            );
          } else if (sameJob && shown?.status == 'completed') {
            AppToast.success(context, 'A saved forecast is available.');
          } else {
            AppToast.success(
              context,
              _forecastStatusTimer?.isActive == true
                  ? 'A new forecast request was queued. Status will refresh while the worker processes it.'
                  : 'A new forecast request was queued. Refresh status to check its progress.',
            );
          }
        }
      } else if (available) {
        _pendingForecastJobId = null;
        _forecastStatusPolls = 0;
        await _loadAnalysis(forceRefresh: true);
        if (mounted &&
            productId == _selectedProductId &&
            requestedModel == _selectedModel) {
          AppToast.success(context, 'A saved forecast is available.');
        }
      } else if (duplicate) {
        // Bootstrap deduplicates the full current identity. Match its job ID
        // to the refreshed snapshot before treating a historical failure as current.
        await _loadAnalysis(forceRefresh: true);
        if (!mounted ||
            productId != _selectedProductId ||
            requestedModel != _selectedModel)
          return;
        final shown = _snapshotProduct;
        final sameJob =
            jobId != null && shown?.job['job_id']?.toString() == jobId;
        final status = sameJob ? shown?.job['status'] : null;
        if (const {'failed', 'cancelled', 'superseded'}.contains(status)) {
          _pendingForecastJobId = null;
          _forecastStatusPolls = 0;
          AppToast.error(
            context,
            'This current terminal job requires authorized operator review. No retry was queued.',
          );
        } else if (sameJob && shown?.status == 'completed') {
          _pendingForecastJobId = null;
          _forecastStatusPolls = 0;
          AppToast.success(context, 'A saved forecast is available.');
        } else if (jobId == null) {
          AppToast.error(
            context,
            'The existing request has no usable job reference. Refresh status before taking further action.',
          );
        } else {
          _pendingForecastJobId = jobId;
          _forecastStatusPolls = 12;
          if (shown != null) _scheduleForecastStatus(shown);
          AppToast.success(
            context,
            _forecastStatusTimer?.isActive == true
                ? 'An existing forecast request was found. No duplicate job was created; status will refresh.'
                : 'An existing forecast request was found. No duplicate job was created; refresh status to check it.',
          );
        }
      } else {
        AppToast.error(
          context,
          'Forecast preparation did not queue a job. Check the preparation diagnostics.',
        );
      }
    } on ForecastApiException catch (error) {
      if (mounted) AppToast.error(context, error.message);
    } catch (_) {
      if (mounted) AppToast.error(context, 'Unable to prepare the forecast.');
    } finally {
      if (mounted) {
        setState(() => _preparingForecast = false);
        if (_forecastPanelOpen) _drawerRevision.value++;
      }
    }
  }

  Future<void> _enterManualEstimate() async {
    final value = await showDialog<ColdStartManualEstimateInput>(
      context: context,
      builder: (context) =>
          ColdStartManualEstimateDialog(unit: _selectedItem?.unit ?? 'units'),
    );
    if (value == null || !mounted) return;
    if (!_useSavedForecasts) {
      await _loadAnalysis(manualEstimate: value);
      return;
    }
    final product = _selectedItem;
    final locationId = widget.controller.activeLocationId;
    if (product == null || locationId == null || _loading) return;
    final model = _selectedModel;
    final generation = ++_detailGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final analysis = await _api().previewSavedForecastGuidance(
        productId: product.id,
        locationId: locationId,
        sessionToken: widget.controller.currentSessionToken,
        model: model,
        manualDailyDemand: value.dailyQuantity,
        manualUnit: product.unit,
        manualRationale: value.rationale,
        manualConfirmed: value.staffConfirmed,
      );
      if (!mounted ||
          generation != _detailGeneration ||
          product.id != _selectedProductId ||
          model != _selectedModel) {
        return;
      }
      if (analysis.product.productId != product.id ||
          analysis.authorizedLocationId != locationId) {
        throw const ForecastApiException(
          'Saved guidance scope did not match the selected product.',
        );
      }
      setState(() => _analysis = analysis);
    } on ForecastApiException catch (error) {
      if (mounted && generation == _detailGeneration) {
        setState(() => _error = error.message);
      }
    } catch (error, stackTrace) {
      AppLogger.error(
        'Saved manual guidance preview failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted && generation == _detailGeneration) {
        setState(
          () => _error = 'Unable to preview the manual demand estimate.',
        );
      }
    } finally {
      if (mounted && generation == _detailGeneration) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _configureReplenishment() async {
    if (!mounted || _configuring) return;
    final productId = _selectedProductId;
    final locationId = widget.controller.activeLocationId;
    if (productId == null || locationId == null || locationId.isEmpty) return;
    setState(() {
      _configuring = true;
      _error = null;
    });
    var saved = false;
    try {
      final current = await _api().getReplenishmentConfiguration(
        productId: productId,
        locationId: locationId,
        sessionToken: widget.controller.currentSessionToken,
      );
      if (!mounted) return;
      if (current.productId != productId || current.locationId != locationId) {
        throw const ForecastApiException(
          'Restocking configuration did not match the selected product and location.',
        );
      }
      final input = await showDialog<ReplenishmentConfigurationInput>(
        context: context,
        barrierDismissible: false,
        builder: (context) => ReplenishmentConfigurationDialog(
          configuration: current,
          productName: _selectedItem?.name ?? 'Selected product',
        ),
      );
      if (input == null || !mounted) return;
      final result = await _api().saveReplenishmentConfiguration(
        productId: productId,
        locationId: locationId,
        sessionToken: widget.controller.currentSessionToken,
        configuration: input,
      );
      if (result.productId != productId || result.locationId != locationId) {
        throw const ForecastApiException(
          'Saved restocking configuration did not match the selected scope.',
        );
      }
      saved = true;
      _storeRestockNeedsRefresh = true;
      _storeRestockRequestKey = null;
      _analysisDataGeneration++;
      _analysisResults.clear();
      _overviewGeneration++;
      _detailGeneration++;
      setState(() {
        _analysis = null;
        _snapshotProduct = null;
        _overview = null;
        _overviewAnalyses = const {};
        _overviewLoading = false;
        _loading = false;
        _stale = false;
        _snapshotProductRequestKey = null;
      });
    } on ForecastApiException catch (error, stackTrace) {
      if (!mounted) return;
      AppLogger.error(
        'Restocking configuration failed',
        error: error,
        stackTrace: stackTrace,
      );
      setState(() => _error = error.message);
    } catch (error, stackTrace) {
      if (!mounted) return;
      AppLogger.error(
        'Restocking configuration failed',
        error: error,
        stackTrace: stackTrace,
      );
      setState(() => _error = 'Unable to save restocking inputs. Try again.');
    } finally {
      if (mounted) setState(() => _configuring = false);
    }
    if (saved && mounted) await _loadAnalysis(forceRefresh: true);
  }

  @override
  void dispose() {
    _overviewStatusTimer?.cancel();
    _stopRestockCoveragePolling();
    _forecastStatusTimer?.cancel();
    _overviewGeneration++;
    _detailGeneration++;
    _trackingGeneration++;
    _performanceGeneration++;
    unawaited(_inventorySubscription?.cancel());
    unawaited(_forecastHistorySubscription?.cancel());
    _drawerRevision.dispose();
    _drawerScrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_m5ModuleEnabled) {
      final api = _api();
      if (api is! M5BenchmarkService) {
        return const Center(child: Text('M5 benchmark API is unavailable.'));
      }
      final token = widget.controller.currentSessionToken;
      return _M5ModulePage(
        key: ValueKey(
          'm5-${widget.controller.activeLocationId}-${sha256.convert(utf8.encode(token))}',
        ),
        api: api as M5BenchmarkService,
        sessionToken: token,
        active: widget.isActive,
      );
    }
    return Scaffold(
      backgroundColor: _forecastBackground,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 760;
          return NotificationListener<ScrollNotification>(
            onNotification: (_) {
              _ForecastDefinition.dismissOpen();
              return false;
            },
            child: SingleChildScrollView(
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 16 : 40,
                vertical: compact ? 24 : 32,
              ),
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1280),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildForecastPageHeader(compact),
                      const SizedBox(height: 20),
                      _ForecastViewNavigation(
                        selected: _selectedView,
                        showAllProducts: _showAllProducts,
                        onSelected: (value) {
                          setState(() => _showAllProducts = false);
                          if (value == _ForecastingView.tracking) {
                            setState(
                              () => _selectedTrackingSection =
                                  _TrackingSection.records,
                            );
                          }
                          _selectForecastView(value);
                        },
                        onAllProducts: () {
                          setState(() => _showAllProducts = true);
                          _selectForecastView(_ForecastingView.overview);
                        },
                      ),
                      const SizedBox(height: 24),
                      if (_historicalEvaluationMode)
                        _buildHistoricalEvaluationView()
                      else
                        _buildSelectedView(),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildSelectedView() => switch (_selectedView) {
    _ForecastingView.overview => _buildOverviewView(),
    _ForecastingView.product => _buildProductForecastView(),
    _ForecastingView.tracking => _buildTrackingView(),
    _ForecastingView.jobs => _buildAdvancedView(),
  };

  void _selectForecastView(_ForecastingView value) {
    if (value == _selectedView) return;
    _ForecastDefinition.dismissOpen();
    if (_historicalEvaluationMode) {
      setState(() => _selectedView = value);
      return;
    }
    if (value != _ForecastingView.overview) {
      _stopRestockCoveragePolling();
    } else {
      _storeRestockNeedsRefresh = true;
      _restockCoveragePolls = 20;
    }
    if (value != _ForecastingView.product) {
      _forecastStatusTimer?.cancel();
      _forecastStatusPolls = 0;
      _pendingForecastJobId = null;
    }
    setState(() => _selectedView = value);
    _loadActiveViewData();
  }

  Widget _buildForecastPageHeader(bool compact) {
    final title = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'INVENTORY DECISIONS',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w800,
            letterSpacing: 1.3,
            color: _forecastAccentDark,
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          'Forecasting & restocking',
          style: TextStyle(
            fontSize: 28,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.5,
            color: _forecastInk,
          ),
        ),
        const SizedBox(height: 5),
        const Text(
          'What to buy, when to buy it, and why it matters.',
          style: TextStyle(fontSize: 13, color: _forecastMuted),
        ),
      ],
    );
    final headerControlStyle = OutlinedButton.styleFrom(
      foregroundColor: _forecastInk,
      backgroundColor: Colors.white,
      minimumSize: const Size(0, 40),
      padding: const EdgeInsets.symmetric(horizontal: 15),
      side: const BorderSide(color: _forecastLine),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
      textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
    );
    final actions = Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        Container(
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 15),
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: _forecastLine),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _forecastMonthYear(_snapshotOverview),
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: _forecastInk,
                ),
              ),
              const SizedBox(width: 13),
              const Icon(LucideIcons.chevronDown, size: 13,
                color: _forecastInk),
            ],
          ),
        ),
        _buildHeaderRefreshControl(),
        OutlinedButton.icon(
          onPressed: () {
            _openForecastPanel(_ForecastDrawerMode.advanced);
          },
          icon: const Icon(LucideIcons.settings2, size: 16),
          label: const Text('Advanced'),
          style: headerControlStyle,
        ),
      ],
    );
    if (compact)
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [title, const SizedBox(height: 18), actions],
      );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: title),
        const SizedBox(width: 16),
        actions,
      ],
    );
  }

  void _openForecastPanel(_ForecastDrawerMode mode) {
    if (_forecastPanelOpen) return;
    setState(() => _drawerMode = mode);
    _forecastPanelOpen = true;
    showGeneralDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: true,
      barrierLabel: 'Close forecasting panel',
      barrierColor: const Color(0x990B1715),
      transitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (dialogContext, _, _) => LayoutBuilder(
        builder: (context, constraints) => Stack(
          children: [
            Positioned(
              top: 0,
              bottom: 0,
              right: 0,
              child: Material(
                color: Colors.white,
                child: SizedBox(
                  key: const Key('forecast-side-panel'),
                  width: min(constraints.maxWidth * .92, 480),
                  child: ValueListenableBuilder<int>(
                    valueListenable: _drawerRevision,
                    builder: (context, _, _) => _buildForecastDrawer(),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      transitionBuilder: (context, animation, _, child) => SlideTransition(
        position: Tween<Offset>(begin: const Offset(1, 0), end: Offset.zero)
            .animate(
              CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
            ),
        child: child,
      ),
    ).whenComplete(() => _forecastPanelOpen = false);
  }

  void _switchForecastPanel(_ForecastDrawerMode mode) {
    if (!_forecastPanelOpen || !mounted) return;
    if (_drawerScrollController.hasClients) _drawerScrollController.jumpTo(0);
    _drawerMode = mode;
    _drawerRevision.value++;
  }

  void _closeForecastPanel() {
    if (_forecastPanelOpen) {
      Navigator.of(context, rootNavigator: true).pop();
      _forecastPanelOpen = false;
    }
  }

  Widget _buildForecastDrawer() {
    final product = _selectedItem;
    final productFlow = const {
      _ForecastDrawerMode.product,
      _ForecastDrawerMode.review,
      _ForecastDrawerMode.productAdvanced,
      _ForecastDrawerMode.productForecast,
      _ForecastDrawerMode.modelComparison,
    }.contains(_drawerMode);
    return SafeArea(
      child: SingleChildScrollView(
        controller: _drawerScrollController,
        padding: const EdgeInsets.fromLTRB(28, 28, 28, 36),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if ((productFlow && _drawerMode != _ForecastDrawerMode.product) ||
                    _drawerMode == _ForecastDrawerMode.charts ||
                    _drawerMode == _ForecastDrawerMode.accuracy)
                  TextButton.icon(
                    onPressed: () => _switchForecastPanel(switch (_drawerMode) {
                      _ForecastDrawerMode.review => _ForecastDrawerMode.product,
                      _ForecastDrawerMode.productAdvanced =>
                        _ForecastDrawerMode.review,
                      _ForecastDrawerMode.charts ||
                      _ForecastDrawerMode.accuracy => _ForecastDrawerMode.advanced,
                      _ => _ForecastDrawerMode.productAdvanced,
                    }),
                    icon: const Icon(LucideIcons.arrowLeft, size: 16),
                    label: Text(switch (_drawerMode) {
                      _ForecastDrawerMode.review => 'Product decision',
                      _ForecastDrawerMode.productAdvanced => 'Decision review',
                      _ForecastDrawerMode.charts ||
                      _ForecastDrawerMode.accuracy => 'Advanced forecasting',
                      _ => 'Advanced analysis',
                    }),
                  ),
                const Spacer(),
                IconButton(
                  tooltip: 'Close panel',
                  onPressed: _closeForecastPanel,
                  icon: const Icon(LucideIcons.x, size: 19),
                ),
              ],
            ),
            const SizedBox(height: 6),
            if (_drawerMode == _ForecastDrawerMode.charts) ...[
              _buildChartsDrawer(),
            ] else if (_drawerMode == _ForecastDrawerMode.accuracy) ...[
              _buildAccuracyDrawer(),
            ] else if (_drawerMode == _ForecastDrawerMode.product) ...[
              Text(
                '${_forecastMonthYear(_snapshotOverview).toUpperCase()} · PRODUCT DECISION',
                style: const TextStyle(
                  fontSize: 11,
                  letterSpacing: 1.3,
                  fontWeight: FontWeight.w800,
                  color: _forecastAccentDark,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                product?.name ?? 'Product decision',
                style: const TextStyle(
                  fontSize: 23,
                  fontWeight: FontWeight.w700,
                  color: _forecastInk,
                ),
              ),
              const SizedBox(height: 7),
              Text(
                product == null ? '' : '${product.sku} · ${product.category}',
                style: const TextStyle(fontSize: 12, color: _forecastMuted),
              ),
              const SizedBox(height: 23),
              _buildProductDecisionDrawerDetails(),
            ] else if (_drawerMode == _ForecastDrawerMode.review) ...[
              _buildProductReviewDrawer(),
            ] else if (_drawerMode == _ForecastDrawerMode.productAdvanced) ...[
              _buildProductAdvancedDrawer(),
            ] else if (_drawerMode == _ForecastDrawerMode.productForecast) ...[
              _buildProductForecastDrawer(),
            ] else if (_drawerMode == _ForecastDrawerMode.modelComparison) ...[
              _buildProductComparisonDrawer(),
            ] else if (_drawerMode == _ForecastDrawerMode.guide) ...[
              const Text(
                'RESTOCKING GUIDE',
                style: TextStyle(
                  fontSize: 11,
                  letterSpacing: 1.3,
                  fontWeight: FontWeight.w800,
                  color: _forecastAccentDark,
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                'Before purchasing',
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w700,
                  color: _forecastInk,
                ),
              ),
              const SizedBox(height: 9),
              const Text(
                'Use the forecast as a starting point for a purchase decision.',
                style: TextStyle(fontSize: 13, color: _forecastMuted),
              ),
              const SizedBox(height: 24),
              _guideStep(
                '1',
                'Confirm physical stock',
                'Check the shelf count and any stock already committed.',
              ),
              _guideStep(
                '2',
                'Check supplier lead time',
                'Confirm availability, delivery dates, and price.',
              ),
              _guideStep(
                '3',
                'Review the suggestion',
                'Compare the suggested quantity with the stock you counted.',
              ),
              _guideStep(
                '4',
                'Record the decision',
                'Use Decisions & receipts to follow what was purchased and received.',
              ),
            ] else ...[
              const Text(
                'FORECASTING',
                style: TextStyle(
                  fontSize: 11,
                  letterSpacing: 1.3,
                  fontWeight: FontWeight.w800,
                  color: _forecastAccentDark,
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                'Advanced forecasting',
                style: TextStyle(
                  fontSize: 23,
                  fontWeight: FontWeight.w700,
                  color: _forecastInk,
                ),
              ),
              const SizedBox(height: 7),
              const Text(
                'Explore technical evidence and management tools when you need them.',
                style: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  color: _forecastMuted,
                ),
              ),
              const SizedBox(height: 22),
              _advancedDrawerItem(
                LucideIcons.packageSearch,
                'Product forecast',
                'Inspect the selected product in this panel.',
              () {
                if (_selectedItem == null && _items.isNotEmpty) {
                  _selectProduct(_items.first.id, loadForecast: true);
                }
                if (_selectedItem == null) {
                  AppToast.error(context, 'No inventory product is available.');
                  return;
                }
                _switchForecastPanel(_ForecastDrawerMode.productAdvanced);
              },
              ),
              _advancedDrawerItem(
                LucideIcons.chartNoAxesCombined,
                'Charts and model details',
                'Demand trends, selected model, and sales history coverage.',
                () => _switchForecastPanel(_ForecastDrawerMode.charts),
              ),
              _advancedDrawerItem(
                LucideIcons.chartColumnIncreasing,
                'Forecast accuracy',
                'Compare saved predictions with recorded sales.',
                () => _openAccuracyDrawer(),
              ),
              if (_localForecastToolsAvailable)
                _advancedDrawerItem(
                  LucideIcons.listChecks,
                  'Forecast jobs',
                  'View pending, running, and completed forecast work.',
                  () => _openAdvancedSection(_ForecastAdvancedSection.jobs),
                ),
              if (_localForecastToolsAvailable &&
                  completeSimulationAllowed(widget.controller))
                _advancedDrawerItem(
                  LucideIcons.play,
                  'Complete simulation',
                  'Open the simulation review tools.',
                  () {
                    _closeForecastPanel();
                    Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => CompleteSimulationPage(
                          controller: widget.controller,
                        ),
                      ),
                    );
                  },
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildProductDecisionDrawerDetails() {
    final item = _selectedItem;
    if (item == null) return const SizedBox.shrink();
    final row = _drawerDecisionRow!;
    final statusColor = row.decisionLabel == 'Restock suggested'
        ? _forecastAccentDark
        : _forecastMuted;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: _forecastBackground,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              row.decisionLabel,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: statusColor,
              ),
            ),
          ),
        ),
        const SizedBox(height: 17),
        Container(
          padding: const EdgeInsets.all(17),
          decoration: BoxDecoration(color: _forecastAccentSoft,
            borderRadius: BorderRadius.circular(11)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('SUGGESTED PURCHASE', style: TextStyle(fontSize: 10,
                letterSpacing: 1, fontWeight: FontWeight.w700,
                color: _forecastMuted)),
              const SizedBox(height: 7),
              Text(row.suggestedLabel, style: const TextStyle(fontSize: 31,
                fontWeight: FontWeight.w700, color: _forecastAccentDark)),
              const SizedBox(height: 3),
              const Text('Use this as a starting point for review.',
                style: TextStyle(fontSize: 12, color: _forecastBody)),
            ]),
        ),
        const SizedBox(height: 13),
        _drawerFact('Current stock', row.stockLabel),
        const Divider(height: 1, color: _forecastLine),
        _drawerFact('Expected demand', row.demandLabel),
        const Divider(height: 1, color: _forecastLine),
        _drawerFact('When to act', row.whenLabel),
        const Divider(height: 1, color: _forecastLine),
        const SizedBox(height: 28),
        const Text(
          'Why this is suggested',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: _forecastInk,
          ),
        ),
        const SizedBox(height: 12),
        Text(
          row.reason,
          style: const TextStyle(
            fontSize: 13,
            height: 1.5,
            color: _forecastMuted,
          ),
        ),
        const SizedBox(height: 20),
        _drawerNote('Forecast guidance for ${_forecastMonthYear(_snapshotOverview)} is a starting point. Confirm physical stock and supplier terms before purchasing.'),
        const SizedBox(height: 20),
        _drawerPrimary('Review restock decision', _ForecastDrawerMode.review),
        const SizedBox(height: 8),
        _drawerSecondary('Advanced product analysis',
          _ForecastDrawerMode.productAdvanced),
      ],
    );
  }

  _ForecastDecisionRow? get _drawerDecisionRow {
    final item = _selectedItem;
    if (item == null) return null;
    final snapshot =
        _snapshotOverview?.items
            .where((value) => value.productId == item.id)
            .firstOrNull ??
        (_snapshotProduct?.productId == item.id ? _snapshotProduct : null);
    return _ForecastDecisionRow(
      productId: item.id,
      productName: item.name,
      sku: item.sku,
      category: item.category,
      unit: item.unit,
      snapshot: snapshot,
      priority: _storeRestockPage?.items
          .where((value) => value.productId == item.id)
          .firstOrNull,
      unavailable: _storeRestockPage?.unavailableItems
          .where((value) => value.productId == item.id)
          .firstOrNull,
    );
  }

  Widget _drawerHeading(String kicker, String title, String subtitle) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        kicker,
        style: const TextStyle(
          fontSize: 11,
          letterSpacing: 1.3,
          fontWeight: FontWeight.w800,
          color: _forecastAccentDark,
        ),
      ),
      const SizedBox(height: 10),
      Text(
        title,
        style: const TextStyle(
          fontSize: 23,
          fontWeight: FontWeight.w700,
          color: _forecastInk,
        ),
      ),
      const SizedBox(height: 7),
      Text(
        subtitle,
        style: const TextStyle(
          fontSize: 12,
          height: 1.5,
          color: _forecastMuted,
        ),
      ),
    ],
  );

  Widget _drawerFact(String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 14),
    child: Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: const TextStyle(fontSize: 12, color: _forecastMuted),
          ),
        ),
        const SizedBox(width: 12),
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: _forecastInk,
            ),
          ),
        ),
      ],
    ),
  );

  Widget _drawerNote(String message) => Container(
    padding: const EdgeInsets.all(13),
    decoration: BoxDecoration(
      color: const Color(0xFFFFF6E9),
      border: Border.all(color: const Color(0xFFF0D5A8)),
      borderRadius: BorderRadius.circular(9),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Icon(LucideIcons.info, size: 16, color: Color(0xFF86622C)),
        const SizedBox(width: 9),
        Expanded(
          child: Text(
            message,
            style: const TextStyle(
              fontSize: 12,
              height: 1.5,
              color: Color(0xFF86622C),
            ),
          ),
        ),
      ],
    ),
  );

  Widget _drawerPrimary(String label, _ForecastDrawerMode mode) => SizedBox(
    width: double.infinity,
    child: FilledButton(
      onPressed: () => _switchForecastPanel(mode),
      style: FilledButton.styleFrom(
        backgroundColor: _forecastAccentDark,
        minimumSize: const Size(0, 43),
      ),
      child: Text(label),
    ),
  );

  Widget _drawerSecondary(String label, _ForecastDrawerMode mode) => SizedBox(
    width: double.infinity,
    child: OutlinedButton(
      onPressed: () => _switchForecastPanel(mode),
      child: Text(label),
    ),
  );

  Widget _buildProductReviewDrawer() {
    final item = _selectedItem;
    final row = _drawerDecisionRow;
    if (item == null || row == null) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _drawerHeading(
          '${_forecastMonthYear(_snapshotOverview).toUpperCase()} · DECISION REVIEW',
          'Review before purchasing',
          '${item.name} · ${item.sku}',
        ),
        const SizedBox(height: 22),
        Container(
          padding: const EdgeInsets.all(17),
          decoration: BoxDecoration(
            color: _forecastAccentSoft,
            borderRadius: BorderRadius.circular(11),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'SUGGESTED QUANTITY',
                style: TextStyle(
                  fontSize: 10,
                  letterSpacing: 1,
                  fontWeight: FontWeight.w700,
                  color: _forecastMuted,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                row.suggestedLabel,
                style: const TextStyle(
                  fontSize: 27,
                  fontWeight: FontWeight.w700,
                  color: _forecastAccentDark,
                ),
              ),
              const SizedBox(height: 4),
              const Text(
                'Preliminary guidance',
                style: TextStyle(fontSize: 12, color: _forecastMuted),
              ),
            ],
          ),
        ),
        const SizedBox(height: 22),
        const Text(
          'What the recommendation uses',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: _forecastInk,
          ),
        ),
        _drawerFact('Available stock', row.stockLabel),
        const Divider(height: 1, color: _forecastLine),
        _drawerFact('Expected demand · 28 days', row.demandLabel),
        const Divider(height: 1, color: _forecastLine),
        _drawerFact('Suggested quantity to review', row.suggestedLabel),
        const SizedBox(height: 20),
        const Text(
          'Check before placing an order',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: _forecastInk,
          ),
        ),
        const SizedBox(height: 12),
        _guideStep(
          '1',
          'Count physical stock',
          'Confirm what is actually saleable today.',
        ),
        _guideStep(
          '2',
          'Check supplier terms',
          'Confirm availability, delivery date, and price.',
        ),
        _guideStep(
          '3',
          'Review restocking inputs',
          'Check lead time and any confirmed incoming stock.',
        ),
        const SizedBox(height: 10),
        _drawerNote(
          'This screen reviews the suggestion. It does not create an order.',
        ),
        const SizedBox(height: 20),
        _drawerPrimary(
          'Advanced product analysis',
          _ForecastDrawerMode.productAdvanced,
        ),
        const SizedBox(height: 8),
        _drawerSecondary(
          'Back to decision summary',
          _ForecastDrawerMode.product,
        ),
      ],
    );
  }

  Widget _buildProductAdvancedDrawer() {
    final item = _selectedItem;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _drawerHeading(
          'ADVANCED PRODUCT ANALYSIS',
          'Explore the evidence',
          '${item?.name ?? 'Selected product'} · Technical details for this product',
        ),
        const SizedBox(height: 21),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: _forecastAccentSoft,
            borderRadius: BorderRadius.circular(9),
          ),
          child: const Text(
            'The product decision stays available when you return. Choose the evidence you want to inspect.',
            style: TextStyle(fontSize: 12, height: 1.5, color: _forecastBody),
          ),
        ),
        const SizedBox(height: 17),
        _advancedDrawerItem(
          LucideIcons.chartNoAxesCombined,
          'Product forecast',
          'Saved demand, timing, and sales evidence',
          () => _switchForecastPanel(_ForecastDrawerMode.productForecast),
        ),
        _advancedDrawerItem(
          LucideIcons.arrowLeftRight,
          'Compare models',
          'See why estimates can disagree',
          () => _switchForecastPanel(_ForecastDrawerMode.modelComparison),
        ),
        const SizedBox(height: 9),
        _drawerNote(
          'Technical evidence is separate from the suggested purchase decision.',
        ),
        const SizedBox(height: 20),
        _drawerSecondary('Back to decision review', _ForecastDrawerMode.review),
      ],
    );
  }

  Widget _buildProductForecastDrawer() {
    final item = _selectedItem;
    final analysis = _snapshotProduct?.status == 'completed' ? _analysis : null;
    final forecast = analysis?.forecast;
    final row = _drawerDecisionRow;
    final daily = forecast?.daily ?? const <ForecastDailyPoint>[];
    final weekly = List<double>.generate(
      4,
      (week) => daily
          .skip(week * 7)
          .take(7)
          .fold<double>(0, (sum, point) => sum + point.quantity),
    );
    final peak = weekly.fold<double>(0, max);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _drawerHeading(
          'ADVANCED · PRODUCT FORECAST',
          'Saved demand forecast',
          '${item?.name ?? 'Selected product'} · ${forecast == null ? _models[_selectedModel] : _snapshotModelLabel(forecast.model)} · 28 days',
        ),
        const SizedBox(height: 20),
        if (_loading) ...[
          const LinearProgressIndicator(color: _forecastAccent),
          const SizedBox(height: 12),
          const Text('Loading saved product forecast…'),
        ] else if (forecast == null ||
            forecast.zeroIsUnknownDemand ||
            daily.length != 28) ...[
          _drawerNote(
            _error ??
                'A usable saved 28-day forecast is unavailable for this product and model.',
          ),
          if (item != null &&
              !const {'queued', 'running'}.contains(_snapshotProduct?.status)) ...[
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _preparingForecast ? null : () =>
                unawaited(_prepareForecast()),
              icon: const Icon(LucideIcons.refreshCw, size: 16),
              label: Text(_preparingForecast
                ? 'Preparing forecast…' : 'Prepare forecast'),
            ),
          ],
        ] else ...[
          Row(
            children: [
              Expanded(
                child: _drawerMetric(
                  'EXPECTED DEMAND',
                  '${_quantity(forecast.totalQuantity)} ${forecast.unit}',
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: _drawerMetric(
                  'CURRENT STOCK',
                  row?.stockLabel ?? 'Unavailable',
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Container(
            padding: const EdgeInsets.all(15),
            decoration: BoxDecoration(
              border: Border.all(color: _forecastLine),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Demand over the next four weeks',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: _forecastInk,
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  height: 150,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      for (var index = 0; index < 4; index++)
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 9),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                Text(
                                  _quantity(weekly[index]),
                                  style: const TextStyle(
                                    fontSize: 10,
                                    color: _forecastMuted,
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Container(
                                  height: peak == 0
                                      ? 3
                                      : max(3, 112 * weekly[index] / peak),
                                  decoration: const BoxDecoration(
                                    color: _forecastAccent,
                                    borderRadius: BorderRadius.vertical(
                                      top: Radius.circular(5),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const Divider(height: 1, color: _forecastLine),
                const SizedBox(height: 7),
                Row(
                  children: [
                    for (var index = 1; index <= 4; index++)
                      Expanded(
                        child: Text(
                          'Week $index',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 10,
                            color: _forecastMuted,
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 22),
          const Text(
            'How to read this',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: _forecastInk,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            'The saved forecast estimates future demand from sales history. It does not confirm the amount that should be purchased.',
            style: TextStyle(fontSize: 12, height: 1.5, color: _forecastBody),
          ),
          const SizedBox(height: 17),
          _drawerNote(
            'Model estimates can differ. Check the comparison before using this forecast to plan a purchase.',
          ),
        ],
        const SizedBox(height: 20),
        _drawerPrimary('Compare models', _ForecastDrawerMode.modelComparison),
        const SizedBox(height: 8),
        _drawerSecondary('Back to decision review', _ForecastDrawerMode.review),
      ],
    );
  }

  Widget _drawerMetric(String label, String value) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: _forecastBackground,
      borderRadius: BorderRadius.circular(9),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            color: _forecastMuted,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          value,
          style: const TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: _forecastInk,
          ),
        ),
      ],
    ),
  );

  Widget _buildProductComparisonDrawer() {
    final item = _selectedItem;
    final locationId = widget.controller.activeLocationId;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _drawerHeading(
          'ADVANCED · MODEL COMPARISON',
          'Why estimates differ',
          '${item?.name ?? 'Selected product'} · Same product, different models',
        ),
        const SizedBox(height: 18),
        if (item == null || locationId == null)
          _drawerNote(
            'Select a product and store location to compare saved models.',
          )
        else
          _RestockDecisionDialog(
            api: _api(),
            sessionToken: widget.controller.currentSessionToken,
            locationId: locationId,
            productId: item.id,
            productName: item.name,
            inventoryUnit: item.unit,
            selectedModel: _selectedModel,
            initialSnapshot: _snapshotProduct,
            embedded: true,
          ),
        const SizedBox(height: 16),
        _drawerSecondary(
          'View product forecast',
          _ForecastDrawerMode.productForecast,
        ),
        const SizedBox(height: 8),
        _drawerSecondary('Back to decision review', _ForecastDrawerMode.review),
      ],
    );
  }

  ({DateTime start, List<double> daily})? _drawerSavedSeries(
      ForecastSnapshotItem item) {
    if (item.status != 'completed' ||
        item.analysis?.forecast.zeroIsUnknownDemand == true) return null;
    final values = <double>[];
    final dates = <DateTime>[];
    final analysis = item.analysis;
    if (analysis != null && analysis.forecast.daily.length == 28) {
      for (final point in analysis.forecast.daily) {
        values.add(point.quantity);
        dates.add(point.date);
      }
    } else {
      final raw = item.forecastSummary?['daily'];
      if (raw is! List || raw.length != 28) return null;
      for (final point in raw) {
        if (point is! Map) return null;
        final date = DateTime.tryParse(point['date']?.toString() ?? '');
        final quantity = double.tryParse(point['quantity']?.toString() ?? '');
        if (date == null || quantity == null) return null;
        dates.add(date);
        values.add(quantity);
      }
    }
    if (dates.length != 28 ||
        values.any((value) => !value.isFinite || value < 0)) return null;
    final first = DateTime.utc(dates.first.year, dates.first.month, dates.first.day);
    for (var day = 0; day < 28; day++) {
      final date = dates[day];
      if (DateTime.utc(date.year, date.month, date.day) !=
          first.add(Duration(days: day))) return null;
    }
    return (start: first, daily: values);
  }

  Widget _drawerWeeklyChart(List<double> weekly, String unit) {
    final peak = weekly.fold<double>(0, max);
    return Container(
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(10)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Demand across the saved four-week period · $unit',
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700,
            color: _forecastInk)),
        const SizedBox(height: 10),
        SizedBox(height: 150,
          child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            for (var index = 0; index < 4; index++)
              Expanded(child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 9),
                child: Column(mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Text(_quantity(weekly[index]), style: const TextStyle(
                      fontSize: 10, color: _forecastMuted)),
                    const SizedBox(height: 5),
                    Container(height: peak == 0 ? 3 : max(3,
                      112 * weekly[index] / peak),
                      decoration: const BoxDecoration(color: _forecastAccent,
                        borderRadius: BorderRadius.vertical(
                          top: Radius.circular(5)))),
                  ]))),
          ])),
        const Divider(height: 1, color: _forecastLine),
        const SizedBox(height: 7),
        Row(children: [for (var week = 1; week <= 4; week++)
          Expanded(child: Text('Week $week', textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 10, color: _forecastMuted)))]),
      ]),
    );
  }

  Widget _buildChartsDrawer() {
    final page = _snapshotOverview;
    final saved = <String, List<({DateTime start, List<double> daily})>>{};
    for (final item in page?.items ?? const <ForecastSnapshotItem>[]) {
      final series = _drawerSavedSeries(item);
      if (series != null) saved.putIfAbsent(item.unit, () => []).add(series);
    }
    final units = <String>{
      ..._items.map((item) => item.unit),
      ...saved.keys,
    }.where((value) => value.trim().isNotEmpty).toList()..sort();
    final unit = units.contains(_advancedChartUnit)
        ? _advancedChartUnit! : saved.keys.firstOrNull ?? units.firstOrNull;
    final sameUnit = unit == null
        ? const <({DateTime start, List<double> daily})>[]
        : saved[unit] ?? const <({DateTime start, List<double> daily})>[];
    final start = sameUnit.firstOrNull?.start;
    final aligned = sameUnit.where((series) => series.start == start).toList();
    final weekly = List<double>.filled(4, 0);
    for (final series in aligned) {
      for (var day = 0; day < 28; day++) {
        weekly[day ~/ 7] += series.daily[day];
      }
    }
    final total = weekly.fold<double>(0, (sum, value) => sum + value);
    return Column(key: const Key('forecast-charts-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _drawerHeading('ADVANCED · STORE OUTLOOK', 'Charts and model details',
          'Saved demand trends for products on the current page.'),
        const SizedBox(height: 20),
        if (_overviewLoading) const LinearProgressIndicator(
          color: _forecastAccent),
        if (_snapshotError != null) ...[
          _drawerNote(_snapshotError!), const SizedBox(height: 12),
        ],
        if (units.length > 1) ...[
          const Text('Inventory unit', style: TextStyle(fontSize: 12,
            fontWeight: FontWeight.w700, color: _forecastBody)),
          const SizedBox(height: 7),
          AppStyledDropdown<String>(key: const Key('forecast-chart-unit-selector'),
            value: unit,
            items: [for (final value in units)
              DropdownMenuItem(value: value, child: Text(value))],
            onChanged: (value) {
              if (value == null) return;
              _advancedChartUnit = value;
              _drawerRevision.value++;
              _snapshotUnit = value;
              _snapshotSearch = '';
              _snapshotPageNumber = 1;
              unawaited(_loadSnapshotOverview());
            }),
          const SizedBox(height: 18),
        ],
        if (aligned.isEmpty) ...[
          _drawerNote('No usable saved 28-day demand series is available on this page.'),
        ] else ...[
          Row(children: [
            Expanded(child: _drawerMetric('EXPECTED DEMAND',
              '${_quantity(total)} $unit')),
            const SizedBox(width: 9),
            Expanded(child: _drawerMetric('PRODUCTS INCLUDED',
              '${aligned.length}')),
          ]),
          const SizedBox(height: 8),
          Text('Forecast starts ${start!.month}/${start.day}/${start.year} · ${_snapshotModelLabel(_selectedModel)}',
            style: const TextStyle(fontSize: 11, color: _forecastMuted)),
          const SizedBox(height: 17),
          _drawerWeeklyChart(weekly, unit!),
          const SizedBox(height: 20),
          const Text('How to read this', style: TextStyle(fontSize: 16,
            fontWeight: FontWeight.w700, color: _forecastInk)),
          const SizedBox(height: 8),
          const Text('The bars add saved product demand for matching dates and units. They show expected sales, not a purchase quantity.',
            style: TextStyle(fontSize: 12, height: 1.5,
              color: _forecastBody)),
          if (aligned.length < sameUnit.length) ...[
            const SizedBox(height: 12),
            _drawerNote('Some saved forecasts use a different period and are excluded from this chart.'),
          ],
        ],
        const SizedBox(height: 20),
        _drawerSecondary('Back to advanced forecasting',
          _ForecastDrawerMode.advanced),
      ]);
  }

  void _openAccuracyDrawer() {
    if (_accuracyProductId == null && _items.isNotEmpty) {
      _accuracyProductId = _selectedProductId ?? _items.first.id;
      _accuracyPage = 1;
    }
    if (_forecastPanelOpen) {
      _switchForecastPanel(_ForecastDrawerMode.accuracy);
    } else {
      _openForecastPanel(_ForecastDrawerMode.accuracy);
    }
    if (_accuracyProductId != null) unawaited(_loadForecastPerformance());
  }

  void _selectDrawerAccuracyProduct(String productId) {
    if (productId == _accuracyProductId) return;
    _performanceGeneration++;
    _performanceLoadedKey = null;
    _accuracyProductId = productId;
    _accuracyPage = 1;
    _forecastPerformance = null;
    _forecastPerformanceError = null;
    _forecastPerformanceLoading = false;
    _drawerRevision.value++;
    unawaited(_loadForecastPerformance());
  }

  Widget _buildAccuracyDrawer() {
    final report = _forecastPerformance;
    final verified = report?.verifiedPerformance;
    final completed = verified?.completed28 ??
        report?.items.where((item) => item.evaluable).length ?? 0;
    final total = verified?.totalItems ?? report?.items.length ?? 0;
    final records = verified?.records
        .where((item) => item.full28.complete)
        .toList() ?? <VerifiedForecastRecord>[];
    records.sort((a, b) => b.start.compareTo(a.start));
    final latestVerified = records.firstOrNull;
    final legacy = report?.items.where((item) => item.evaluable).toList();
    legacy?.sort((a, b) => b.forecastPeriodStart.compareTo(a.forecastPeriodStart));
    final latestLegacy = legacy?.firstOrNull;
    final predicted = latestVerified?.full28.predictedTotal ??
        latestLegacy?.predictedDemand;
    final actual = latestVerified?.full28.actualTotal ??
        latestLegacy?.actualCompletedSales;
    final unit = latestVerified?.unit ?? latestLegacy?.inventoryUnit ?? '';
    final errorRate = latestVerified?.full28.cumulativeWape ??
        latestLegacy?.percentageError;
    return Column(key: const Key('forecast-accuracy-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _drawerHeading('ADVANCED · FORECAST ACCURACY', 'Forecast accuracy',
          'Compare saved predictions with recorded sales for one product.'),
        const SizedBox(height: 20),
        const Text('Product', style: TextStyle(fontSize: 12,
          fontWeight: FontWeight.w700, color: _forecastBody)),
        const SizedBox(height: 7),
        AppStyledDropdown<String>(
          value: _accuracyProductId,
          hint: const Text('No product available'),
          items: [for (final item in _items)
            DropdownMenuItem(value: item.id, child: Text(item.name))],
          onChanged: (value) {
            if (value != null) _selectDrawerAccuracyProduct(value);
          }),
        const SizedBox(height: 12),
        const Text('Forecast model', style: TextStyle(fontSize: 12,
          fontWeight: FontWeight.w700, color: _forecastBody)),
        const SizedBox(height: 7),
        if (!const bool.fromEnvironment('FORECAST_VERIFIED_ACCURACY'))
          _drawerMetric('OPERATIONAL MODEL', 'LightGBM')
        else AppStyledDropdown<String>(value: _accuracyModel,
          items: const [
            DropdownMenuItem(value: 'lightgbm', child: Text('LightGBM')),
            DropdownMenuItem(value: 'mean28', child: Text('Mean28')),
            DropdownMenuItem(value: 'blend', child: Text('Calibrated Blend')),
            DropdownMenuItem(value: 'seasonal_experimental',
              child: Text('Seasonal Experimental')),
          ],
          onChanged: (value) {
            if (value == null || value == _accuracyModel) return;
            _performanceGeneration++;
            _performanceLoadedKey = null;
            _accuracyModel = value;
            _accuracyPage = 1;
            _forecastPerformance = null;
            _forecastPerformanceError = null;
            _forecastPerformanceLoading = false;
            _drawerRevision.value++;
            unawaited(_loadForecastPerformance());
          }),
        const SizedBox(height: 20),
        if (_forecastPerformanceLoading) const LinearProgressIndicator(
          color: _forecastAccent),
        if (_forecastPerformanceError != null) ...[
          _drawerNote('Forecast accuracy unavailable. ${_forecastPerformanceError!}'),
          const SizedBox(height: 10),
          OutlinedButton(onPressed: () =>
            unawaited(_loadForecastPerformance(forceRefresh: true)),
            child: const Text('Retry')),
        ] else if (report == null && !_forecastPerformanceLoading) ...[
          _drawerNote(_accuracyProductId == null
            ? 'Select a product to review forecast accuracy.'
            : 'No saved accuracy result is available yet.'),
        ] else if (report != null) ...[
          Row(children: [
            Expanded(child: _drawerMetric('SAVED FORECASTS', '$total')),
            const SizedBox(width: 9),
            Expanded(child: _drawerMetric('EVALUATED', '$completed')),
          ]),
          const SizedBox(height: 18),
          if (predicted != null && actual != null) ...[
            const Text('Latest completed period on this page', style: TextStyle(
              fontSize: 16, fontWeight: FontWeight.w700,
              color: _forecastInk)),
            const SizedBox(height: 8),
            _drawerFact('Predicted demand', '${_quantity(predicted)} $unit'),
            const Divider(height: 1, color: _forecastLine),
            _drawerFact('Recorded sales', '${_quantity(actual)} $unit'),
            if (errorRate != null) ...[
              const Divider(height: 1, color: _forecastLine),
              _drawerFact('Forecast error', '${_quantity(errorRate)}%'),
            ],
          ] else ...[
            _drawerNote('No completed forecast period has comparable recorded sales yet.'),
          ],
          const SizedBox(height: 18),
          const Text('How to read this', style: TextStyle(fontSize: 16,
            fontWeight: FontWeight.w700, color: _forecastInk)),
          const SizedBox(height: 8),
          const Text('Accuracy compares a saved forecast with completed sales for the same period. A lower error means the prediction was closer. Missing or incomplete sales cannot establish accuracy.',
            style: TextStyle(fontSize: 12, height: 1.5,
              color: _forecastBody)),
          if (report.limitations.isNotEmpty) ...[
            const SizedBox(height: 14),
            _drawerNote(report.limitations.first),
          ],
        ],
        const SizedBox(height: 20),
        _drawerSecondary('Back to advanced forecasting',
          _ForecastDrawerMode.advanced),
      ]);
  }

  Widget _advancedDrawerItem(
    IconData icon,
    String title,
    String description,
    VoidCallback onTap,
  ) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Material(
      color: _forecastBackground,
      borderRadius: BorderRadius.circular(11),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(11),
        child: Padding(
          padding: const EdgeInsets.all(15),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, color: _forecastAccentDark, size: 20),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: _forecastInk,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      description,
                      style: const TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: _forecastMuted,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(
                LucideIcons.chevronRight,
                size: 16,
                color: _forecastMuted,
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _guideStep(String number, String title, String description) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _forecastBackground,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            number,
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w800,
              color: _forecastAccentDark,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: _forecastInk,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  description,
                  style: const TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: _forecastMuted,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  void _openProductDecisionDrawer(String productId) {
    if (!_items.any((item) => item.id == productId)) return;
    _decisionSupportAutoOpenProductId = null;
    _selectProduct(productId, loadForecast: true);
    _openForecastPanel(_ForecastDrawerMode.product);
  }

  void _openAdvancedSection(_ForecastAdvancedSection section) {
    if (section == _ForecastAdvancedSection.charts) {
      if (_forecastPanelOpen) {
        _switchForecastPanel(_ForecastDrawerMode.charts);
      } else {
        _openForecastPanel(_ForecastDrawerMode.charts);
      }
      return;
    }
    if (section == _ForecastAdvancedSection.accuracy) {
      _openAccuracyDrawer();
      return;
    }
    if (section == _ForecastAdvancedSection.jobs &&
        !_localForecastToolsAvailable) return;
    _closeForecastPanel();
    setState(() {
      _advancedSection = section;
      _selectedView = _ForecastingView.jobs;
      if (section == _ForecastAdvancedSection.accuracy) {
        _selectedTrackingSection = _TrackingSection.accuracy;
      }
    });
    if (section == _ForecastAdvancedSection.accuracy) {
      unawaited(_loadForecastPerformance());
    } else if (section == _ForecastAdvancedSection.product &&
        _selectedProductId != null) {
      unawaited(_loadAnalysis());
    }
  }

  Widget _buildAdvancedView() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      TextButton.icon(
        onPressed: () => _selectForecastView(_ForecastingView.overview),
        icon: const Icon(LucideIcons.arrowLeft, size: 16),
        label: const Text('Back to purchasing decisions'),
      ),
      const SizedBox(height: 12),
      Text(
        switch (_advancedSection) {
          _ForecastAdvancedSection.charts => 'Charts and model details',
          _ForecastAdvancedSection.product => 'Advanced product forecast',
          _ForecastAdvancedSection.accuracy => 'Forecast accuracy',
          _ForecastAdvancedSection.jobs => 'Forecast jobs',
        },
        style: const TextStyle(
          fontSize: 21,
          fontWeight: FontWeight.w700,
          color: _forecastInk,
        ),
      ),
      const SizedBox(height: 16),
      switch (_advancedSection) {
        _ForecastAdvancedSection.charts => _buildOverviewView(
          advancedOnly: true,
        ),
        _ForecastAdvancedSection.product => _buildProductForecastView(
          advancedOnly: true,
        ),
        _ForecastAdvancedSection.accuracy => _buildTrackingView(
          inAdvanced: true,
        ),
        _ForecastAdvancedSection.jobs => ForecastJobsView(
          key: _forecastJobsKey,
          api: _api(),
          sessionToken: widget.controller.currentSessionToken,
          active: widget.isActive,
        ),
      },
    ],
  );

  Widget _buildHeaderRefreshControl() {
    if (_historicalEvaluationMode) {
      return IconButton(
        tooltip: 'Refresh frozen historical evaluation',
        onPressed: () => setState(() => _historicalRefresh++),
        icon: const Icon(
          LucideIcons.refreshCw,
          size: 18,
          color: _forecastAccent,
        ),
      );
    }
    final VoidCallback? refresh = switch (_selectedView) {
      _ForecastingView.overview =>
        _overviewLoading ? null : () => unawaited(_refreshOverviewReads()),
      _ForecastingView.product =>
        _loading || _selectedProductId == null
            ? null
            : () {
                unawaited(_loadAnalysis(forceRefresh: true));
                unawaited(_loadProductMonitoring(refreshActualSales: true));
              },
      _ForecastingView.tracking =>
        (_selectedTrackingSection == _TrackingSection.records &&
                    _selectedProductId == null) ||
                _recommendationTrackingLoading ||
                _forecastPerformanceLoading
            ? null
            : () {
                if (_selectedTrackingSection == _TrackingSection.records) {
                  unawaited(_loadRecommendationTracking(forceRefresh: true));
                } else {
                  unawaited(_loadForecastPerformance(forceRefresh: true));
                }
              },
      _ForecastingView.jobs => () {
        _forecastJobsKey.currentState?.refresh();
      },
    };
    return OutlinedButton.icon(
      onPressed: refresh,
      icon: const Icon(LucideIcons.refreshCw, size: 15),
      label: Text(
        _selectedView == _ForecastingView.jobs
            ? 'Refresh jobs'
            : 'Refresh forecast',
      ),
      style: OutlinedButton.styleFrom(
        foregroundColor: _forecastInk,
        backgroundColor: Colors.white,
        minimumSize: const Size(0, 40),
        padding: const EdgeInsets.symmetric(horizontal: 15),
        side: const BorderSide(color: _forecastLine),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
        textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
      ),
    );
  }

  String _overviewCoverageInformation() {
    final page = _snapshotOverview;
    if (page == null) {
      return 'Forecast coverage information appears when saved results load. Totals cover only the selected products on this page, not the entire store. Charts retain original saved forecast dates.';
    }
    return '${page.items.any((item) => item.status == 'stale')
        ? 'Some saved forecasts are stale.'
        : page.items.every((item) => item.status == 'completed') && page.items.isNotEmpty
        ? 'All displayed forecasts are current.'
        : 'Some forecasts are missing, unavailable, or pending.'} Totals cover only the selected products on this page, not the entire store. Charts retain original saved forecast dates.';
  }

  Widget _buildHistoricalEvaluationView() {
    final api = _api();
    final digest = _currentSessionDigest();
    final location = widget.controller.activeLocationId;
    if (api is! FrozenReceiptEvaluationService ||
        digest == null ||
        location == null ||
        !widget.isActive) {
      return const Text(
        'Historical evaluation requires an active Admin session.',
      );
    }
    return _FrozenReceiptEvaluationPanel(
      key: ValueKey('frozen-$location-$digest-$_historicalRefresh'),
      api: api as FrozenReceiptEvaluationService,
      jobsApi: api as ForecastingApiService,
      locationId: location,
      products: _items
          .where(
            (item) => item.locationId == null || item.locationId == location,
          )
          .toList(growable: false),
      sessionToken: widget.controller.currentSessionToken,
      view: _selectedView,
      onViewAccuracy: () =>
          setState(() => _selectedView = _ForecastingView.tracking),
      onViewProduct: () =>
          setState(() => _selectedView = _ForecastingView.product),
    );
  }

  Future<void> _showHistoricalSimulation() async {
    final api = _api();
    if (api is! HistoricalForecastService) {
      AppToast.error(
        context,
        'Historical Simulation is unavailable for this API client.',
      );
      return;
    }
    final historicalApi = api as HistoricalForecastService;
    final products = _items
        .where(
          (item) =>
              item.locationId == null ||
              item.locationId == widget.controller.activeLocationId,
        )
        .toList();
    if (products.isEmpty) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _HistoricalSimulationDialog(
        products: products,
        api: historicalApi,
        sessionToken: widget.controller.currentSessionToken,
      ),
    );
  }

  Future<void> _prepareVisibleForecasts() async {
    final page = _snapshotOverview;
    if (page == null || _preparingVisible) return;
    setState(() => _preparingVisible = true);
    try {
      await _reactivelyPrepare(
        _selectedOverviewPageItems(page),
        overview: true,
      );
    } finally {
      if (mounted) setState(() => _preparingVisible = false);
    }
  }

  Widget _buildOverviewView({bool advancedOnly = false}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (_useSavedForecasts) ...[
        if (!advancedOnly && !_showAllProducts)
          ForecastRestockBoard(
            snapshotPage: _snapshotOverview,
            priorityPage: _storeRestockPage,
            loading:
                _storeRestockPage == null &&
                (_overviewLoading || _storeRestockLoading),
            error: _storeRestockError ?? _snapshotError,
            onOpenProduct: _openProductDecisionDrawer,
            onSeeAllProducts: () => setState(() => _showAllProducts = true),
            onShowGuide: () => _openForecastPanel(_ForecastDrawerMode.guide),
          ),
        if (!advancedOnly && _showAllProducts)
          ForecastDecisionMatrix(
            snapshotPage: _snapshotOverview,
            priorityPage: _storeRestockPage,
            loading: _overviewLoading,
            priorityLoading: _storeRestockLoading,
            error: _snapshotError,
            priorityError: _storeRestockError,
            onOpenProduct: _openProductDecisionDrawer,
            onRefresh: _refreshOverviewReads,
            onShowAllPriorities: _showRestockPrioritiesModal,
            showAllProducts: _showAllProducts,
          ),
        if (advancedOnly) ...[
          if (_snapshotOverview != null &&
              reactiveForecastCandidates(
                _selectedOverviewPageItems(_snapshotOverview!),
                model: _selectedModel,
                locationId: widget.controller.activeLocationId,
              ).isNotEmpty)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: _preparingVisible || _overviewLoading
                    ? null
                    : _prepareVisibleForecasts,
                child: Text(
                  _preparingVisible
                      ? 'Preparing…'
                      : 'Prepare missing forecasts (bounded batch)',
                ),
              ),
            ),
          if (_reactiveMessage != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                _reactiveMessage!,
                style: const TextStyle(fontSize: 12, color: _forecastMuted),
              ),
            ),
          ForecastOverviewDashboard(
            snapshot: _snapshotOverview == null
                ? null
                : _savedPortfolio(_snapshotOverview!),
            restockPage: _storeRestockPage,
            restockLoading: _storeRestockLoading,
            restockError: _storeRestockError,
            onShowRestockPriorities: () => _showRestockPrioritiesModal(),
            onShowRestockGuide: () =>
                _showRestockPrioritiesModal(showGuide: true),
            onSelectRestockProduct: _openRestockProductForecast,
            onShowSalesHistory: _showSalesHistoryModal,
            savedPage: _snapshotOverview,
            monitoringCycles: _overviewMonitoringCycles,
            monitoringLoading: _overviewMonitoringLoading,
            monitoringError: _overviewMonitoringError,
            analyses: {
              for (final item
                  in _snapshotOverview?.items ?? const <ForecastSnapshotItem>[])
                if (item.analysis != null) item.productId: item.analysis!,
            },
            selectedModel: _selectedModel,
            products: _items
                .where(
                  (item) =>
                      item.locationId == null ||
                      item.locationId == widget.controller.activeLocationId,
                )
                .toList(growable: false),
            selectedScopeKey: _selectedOverviewScopeKey,
            onScopeChanged: (value) {
              _ForecastDefinition.dismissOpen();
              _OverviewScope? chosen;
              if (_snapshotOverview case final page?) {
                for (final scope in _savedScopes(
                  page,
                  _items
                      .where(
                        (item) =>
                            item.locationId == null ||
                            item.locationId ==
                                widget.controller.activeLocationId,
                      )
                      .toList(growable: false),
                )) {
                  if (scope.key == value) {
                    chosen = scope;
                    break;
                  }
                }
              }
              setState(() {
                _selectedOverviewScopeKey = value;
                _storeRestockGeneration++;
                _storeRestockPage = null;
                _storeRestockRequestKey = null;
              });
              if (chosen != null) {
                var search = '';
                if (chosen.kind == _OverviewScopeKind.product) {
                  for (final item in _items) {
                    if (item.id == chosen.productIds.first) {
                      search = item.sku.trim().isEmpty ? item.name : item.sku;
                      break;
                    }
                  }
                }
                if (chosen.key == value) {
                  _snapshotUnit = chosen.unit;
                  _snapshotSearch = search;
                  _snapshotPageNumber = 1;
                  unawaited(_loadSnapshotOverview());
                }
              }
            },
            controls: _buildOverviewControls(),
            selectedWindow: _selectedWindow,
            onWindowChanged: (value) => setState(() => _selectedWindow = value),
            loading: _overviewLoading,
            error: _snapshotError,
            onRetry: _refreshOverviewReads,
            onSelectProduct: _openProductForecast,
            onViewForecastAccuracy: _showForecastAccuracy,
          ),
        ],
        if (!advancedOnly)
          if (_snapshotOverview case final page?)
            Row(
              children: [
                IconButton(
                  tooltip: 'Previous page',
                  onPressed: _overviewLoading || page.page <= 1
                      ? null
                      : () {
                          _snapshotPageNumber--;
                          unawaited(_loadSnapshotOverview());
                        },
                  icon: const Icon(LucideIcons.chevronLeft),
                ),
                Flexible(
                  child: Text(
                    page.items.isEmpty
                        ? 'Showing 0 of ${page.totalCount} products matching the current filter · Page ${page.page} of ${max(1, page.pageCount)}'
                        : 'Showing ${(page.page - 1) * page.pageSize + 1}–${min(page.totalCount, (page.page - 1) * page.pageSize + page.items.length)} of ${page.totalCount} products matching the current filter · Page ${page.page} of ${max(1, page.pageCount)}',
                    style: const TextStyle(fontSize: 12, color: _forecastMuted),
                  ),
                ),
                IconButton(
                  tooltip: 'Next page',
                  onPressed: _overviewLoading || page.page >= page.pageCount
                      ? null
                      : () {
                          _snapshotPageNumber++;
                          unawaited(_loadSnapshotOverview());
                        },
                  icon: const Icon(LucideIcons.chevronRight),
                ),
              ],
            ),
      ] else ...[
        if (_overviewLoading) ...[
          _OverviewLoadingProgress(
            completed: _overviewCompletedCount,
            total: _overviewTotalCount,
            ready: _overviewReadyCount,
            unavailable: _overviewUnavailableCount,
            hasPreviousSnapshot: _overview != null,
          ),
          const SizedBox(height: 16),
        ],
        ForecastOverviewDashboard(
          snapshot: _overview,
          analyses: _overviewAnalyses,
          products: _items,
          selectedScopeKey: _selectedOverviewScopeKey,
          onScopeChanged: (value) =>
              setState(() => _selectedOverviewScopeKey = value),
          controls: _buildOverviewControls(),
          selectedWindow: _selectedWindow,
          loading: _overviewLoading,
          stale: _overviewStale,
          error: _overviewError,
          requestWarnings: _overviewWarnings,
          onRetry: _overviewLoading
              ? null
              : () => _loadOverview(forceRefresh: true),
          onWindowChanged: (value) => setState(() => _selectedWindow = value),
          onSelectProduct: _openProductForecast,
          onViewForecastAccuracy: _showForecastAccuracy,
        ),
      ],
    ],
  );

  Future<void> _loadProductMonitoring({bool refreshActualSales = false}) async {
    final productId = _selectedProductId;
    final locationId = widget.controller.activeLocationId;
    if (!mounted || !widget.isActive || productId == null || locationId == null)
      return;
    final key =
        '$locationId|$productId|$_selectedModel|${_manilaToday().toIso8601String()}|${_currentSessionDigest()}';
    if ((_productMonitoringLoading && _productMonitoringKey == key) ||
        (!refreshActualSales &&
            _productMonitoringKey == key &&
            _productMonitoringCycle != null))
      return;
    final generation = ++_productMonitoringGeneration;
    final model = _selectedModel;
    setState(() {
      _productMonitoringLoading = true;
      if (_productMonitoringKey != key) _productMonitoringCycle = null;
      _productMonitoringKey = key;
      _productMonitoringError = null;
    });
    try {
      final response = await _api().loadMonitoringCycles(
        productIds: [productId],
        locationId: locationId,
        sessionToken: widget.controller.currentSessionToken,
        model: model,
        refreshActualSales: refreshActualSales,
      );
      if (!mounted ||
          generation != _productMonitoringGeneration ||
          productId != _selectedProductId ||
          model != _selectedModel)
        return;
      final items = (response['items'] as List? ?? const [])
          .whereType<Map>()
          .toList();
      setState(() {
        _productMonitoringCycle = items.isEmpty
            ? null
            : (_retainVerifiedHistoricalSales(
                Map<String, dynamic>.from(items.first),
                locationId,
              )..['as_of_business_date'] = response['as_of_business_date']);
        _productMonitoringKey = key;
      });
    } on ForecastApiException catch (error) {
      if (mounted && generation == _productMonitoringGeneration) {
        setState(() => _productMonitoringError = error.message);
      }
    } catch (_) {
      if (mounted && generation == _productMonitoringGeneration) {
        setState(
          () => _productMonitoringError = 'Monitoring forecast is unavailable.',
        );
      }
    } finally {
      if (mounted && generation == _productMonitoringGeneration) {
        setState(() => _productMonitoringLoading = false);
      }
    }
  }

  Future<void> _loadOverviewMonitoring(
    List<String> productIds, {
    bool refreshActualSales = false,
  }) async {
    final locationId = widget.controller.activeLocationId;
    if (!mounted ||
        !widget.isActive ||
        _selectedView != _ForecastingView.overview ||
        locationId == null ||
        productIds.isEmpty)
      return;
    final ids = productIds.toSet().take(50).toList()..sort();
    final model = _selectedModel;
    final key = _overviewCycleKey(locationId, model, ids);
    if (refreshActualSales) _overviewMonitoringModelCache.remove(key);
    if (_overviewMonitoringLoading && _overviewMonitoringKey == key) return;
    if (!refreshActualSales &&
        _overviewMonitoringKey == key &&
        _overviewMonitoringCycles.isNotEmpty)
      return;
    final generation = ++_overviewMonitoringGeneration;
    setState(() {
      _overviewMonitoringLoading = true;
      if (_overviewMonitoringKey != key) _overviewMonitoringCycles = const {};
      _overviewMonitoringKey = key;
      _overviewMonitoringError = null;
    });
    try {
      final response = await _api().loadMonitoringCycles(
        productIds: ids,
        locationId: locationId,
        sessionToken: widget.controller.currentSessionToken,
        model: model,
        refreshActualSales: refreshActualSales,
      );
      if (!mounted ||
          generation != _overviewMonitoringGeneration ||
          model != _selectedModel ||
          locationId != widget.controller.activeLocationId)
        return;
      final items = (response['items'] as List? ?? const []).whereType<Map>();
      setState(() {
        _overviewMonitoringCycles = {
          for (final item in items)
            if (item['product_id'] != null)
              item['product_id'].toString(): (_retainVerifiedHistoricalSales(
                Map<String, dynamic>.from(item),
                locationId,
              )..['as_of_business_date'] = response['as_of_business_date']),
        };
        _overviewMonitoringKey = key;
      });
      if (_overviewModelCacheEnabled &&
          _overviewMonitoringCycles.length == ids.length &&
          _overviewMonitoringCycles.values.every(
            (cycle) =>
                cycle['cycle_status'] == 'completed' &&
                cycle['actual_sales_error'] == null &&
                cycle['actual_sales_cache_note'] == null &&
                cycle['actual_sales_classification'] == 'simulation' &&
                _monitoringDailyPoints(cycle, 'actual_sales').length == 28,
          )) {
        if (_overviewMonitoringModelCache.length >= 8) {
          _overviewMonitoringModelCache.remove(
            _overviewMonitoringModelCache.keys.first,
          );
        }
        _overviewMonitoringModelCache[key] = (
          cycles: Map<String, Map<String, dynamic>>.unmodifiable(
            _overviewMonitoringCycles,
          ),
          loadedAt: DateTime.now(),
        );
      } else {
        _overviewMonitoringModelCache.remove(key);
      }
    } on ForecastApiException catch (error) {
      if (mounted && generation == _overviewMonitoringGeneration) {
        setState(() {
          _overviewMonitoringError = error.message;
          _overviewMonitoringKey = null;
        });
      }
    } catch (_) {
      if (mounted && generation == _overviewMonitoringGeneration) {
        setState(() {
          _overviewMonitoringError = 'Monitoring forecasts are unavailable.';
          _overviewMonitoringKey = null;
        });
      }
    } finally {
      if (mounted && generation == _overviewMonitoringGeneration) {
        setState(() => _overviewMonitoringLoading = false);
      }
    }
  }

  Map<String, dynamic> _retainVerifiedHistoricalSales(
    Map<String, dynamic> cycle,
    String locationId,
  ) {
    if (locationId != '5720f8c6-63e4-4422-924c-f12e096dcebb' ||
        _manilaToday() != DateTime.utc(2025, 9, 11) ||
        cycle['forecast_start_date'] != '2025-08-14' ||
        cycle['forecast_end_date'] != '2025-09-10' ||
        cycle['product_id'] == null ||
        cycle['inventory_unit'] == null) {
      return cycle;
    }
    final key =
        '$locationId|${cycle['product_id']}|${cycle['inventory_unit']}|'
        '${cycle['forecast_start_date']}|${cycle['forecast_end_date']}|'
        '${_currentSessionDigest()}';
    final raw = cycle['actual_sales'];
    final valid =
        cycle['actual_sales_classification'] == 'simulation' &&
        cycle['actual_sales_error'] == null &&
        raw is List &&
        raw.length == 28 &&
        List.generate(
          28,
          (index) => DateTime.utc(2025, 8, 14 + index),
        ).asMap().entries.every((entry) {
          final row = raw[entry.key];
          final quantity = row is Map
              ? double.tryParse(row['quantity']?.toString() ?? '')
              : null;
          return row is Map &&
              row['date'] ==
                  _businessDate(
                    entry.value,
                  ).toIso8601String().substring(0, 10) &&
              quantity != null &&
              quantity.isFinite &&
              quantity >= 0 &&
              row['partial'] != true;
        });
    if (valid) {
      if (_verifiedHistoricalSalesCache.length >= 150) {
        _verifiedHistoricalSalesCache.clear();
      }
      _verifiedHistoricalSalesCache[key] = [
        for (final row in raw) Map<String, dynamic>.from(row as Map),
      ];
    } else if (cycle['actual_sales_error'] != null &&
        _verifiedHistoricalSalesCache.containsKey(key)) {
      cycle['actual_sales'] = _verifiedHistoricalSalesCache[key];
      cycle['actual_sales_classification'] = 'simulation';
      cycle.remove('actual_sales_error');
      cycle['actual_sales_cache_note'] =
          'Showing previously verified historical sales while a fresh read is unavailable.';
    } else if (cycle['actual_sales_error'] == null) {
      // An explicit incomplete response may mean evidence was revoked.
      _verifiedHistoricalSalesCache.remove(key);
    }
    return cycle;
  }

  Widget _buildProductMonitoringChart() {
    final run = _productMonitoringCycle;
    if (run == null) {
      if (_productMonitoringLoading) {
        return const SizedBox(
          height: 260,
          child: Center(child: CircularProgressIndicator()),
        );
      }
      return _MessageCard(
        icon: LucideIcons.chartNoAxesCombined,
        title: 'Monitoring forecast unavailable',
        message:
            _productMonitoringError ??
            'No eligible saved 28-day monitoring forecast exists for this product and model.',
      );
    }
    final forecast = _monitoringDailyPoints(run, 'points');
    final actual = _monitoringDailyPoints(run, 'actual_sales');
    final status = run['cycle_status'] == 'completed'
        ? 'Completed · Awaiting New Forecast'
        : 'In Progress';
    final item = _selectedItem;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${DateTime.tryParse(run['forecast_end_date']?.toString() ?? '')?.isBefore(_manilaToday()) == true ? 'Historical forecast monitoring' : 'Forecast monitoring'} · ${item?.name ?? 'Product'}',
            style: const TextStyle(
              fontWeight: FontWeight.w600,
              color: _forecastInk,
            ),
          ),
          const SizedBox(height: 5),
          Text(
            '${_snapshotModelLabel(run['model_key']?.toString() ?? '')} v${run['model_version']} · '
            '${run['forecast_start_date']}–${run['forecast_end_date']} · '
            'Day ${run['day_of_cycle']} of 28 · ${run['days_remaining']} days remaining · $status',
            style: const TextStyle(fontSize: 12, color: _forecastMuted),
          ),
          if ((run['data_quality_warnings'] as List?)?.isNotEmpty == true)
            Text(
              'Saved result limitations: ${(run['data_quality_warnings'] as List).map((warning) => _forecastWarningMessage(warning.toString())).join(' ')}',
              style: const TextStyle(fontSize: 12, color: Colors.orange),
            ),
          const SizedBox(height: 12),
          _OverviewForecastChart(
            forecastPoints: forecast,
            actualPoints: actual,
            unit: run['inventory_unit']?.toString(),
            showMonitoringMetrics: true,
            monitoringMetrics: _calculateMonitoringMetrics([
              run,
            ], DateTime.tryParse(run['as_of_business_date']?.toString() ?? '')),
            includesSimulation:
                run['actual_sales_classification'] == 'simulation' ||
                (item?.sku?.startsWith('SIM-') ?? false),
            emptyMessage: 'The monitoring result has no usable daily points.',
            onViewForecastAccuracy: _showForecastAccuracy,
            today: DateTime.tryParse(
              run['as_of_business_date']?.toString() ?? '',
            ),
          ),
          if (run['actual_sales_error'] != null)
            Text(
              run['actual_sales_error'].toString(),
              style: const TextStyle(fontSize: 12, color: Colors.red),
            ),
          if (run['actual_sales_cache_note'] != null)
            Text(
              run['actual_sales_cache_note'].toString(),
              style: const TextStyle(fontSize: 11, color: _forecastMuted),
            ),
        ],
      ),
    );
  }

  Widget _buildProductForecastView({bool advancedOnly = false}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (!advancedOnly)
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => _selectForecastView(_ForecastingView.overview),
            icon: const Icon(LucideIcons.arrowLeft, size: 16),
            label: const Text('Back to product decisions'),
          ),
        ),
      _buildProductControls(),
      if (!advancedOnly) ...[
        const SizedBox(height: 18),
        _buildProductDecisionSummary(),
        const SizedBox(height: 16),
        OutlinedButton.icon(
          onPressed: () {
            _openForecastPanel(_ForecastDrawerMode.advanced);
          },
          icon: const Icon(LucideIcons.settings2, size: 16),
          label: const Text('Advanced product analysis'),
        ),
      ],
      if (advancedOnly) ...[
        if (_useSavedForecasts) ...[
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _buildCompactModelSelector(),
              Text(
                _snapshotProduct == null
                    ? 'Select a product'
                    : _snapshotStatusLabel(_snapshotProduct!.status),
              ),
              OutlinedButton.icon(
                onPressed:
                    _loading || _preparingForecast || _selectedProductId == null
                    ? null
                    : _prepareForecast,
                icon: const Icon(LucideIcons.refreshCw, size: 16),
                label: Text(
                  _preparingForecast
                      ? 'Preparing request?'
                      : 'Prepare forecast',
                ),
              ),
            ],
          ),
        ],
        const SizedBox(height: 24),
        ForecastAnalysisPanel(
          analysis: _analysis,
          monitoringChart:
              _selectedProductId == null || _productMonitoringCycle == null
              ? null
              : _buildProductMonitoringChart(),
          emptyTitle: _selectedProductId == null
              ? 'Select a product'
              : _snapshotStatusLabel(_snapshotProduct?.status ?? 'missing'),
          emptyMessage: _selectedProductId == null
              ? 'Choose a product and model to view its saved forecast.'
              : 'No usable saved forecast is available for the selected model. Generate a forecast or refresh its status. Queued work requires a configured background worker; it is not proof that a worker is online.',
          forecastControls: _buildCompactModelSelector(),
          selectedWindow: _selectedWindow,
          onWindowChanged: (value) => setState(() => _selectedWindow = value),
          loading: _loading,
          error: _error,
          stale: _stale,
          onRetry: _loading ? null : () => _loadAnalysis(forceRefresh: true),
          onManualEstimate: _analysis?.forecast.isColdStart == true && !_loading
              ? _enterManualEstimate
              : null,
          onViewForecastAccuracy: _showForecastAccuracy,
          restockDecisionSupport:
              _analysis != null &&
                  _selectedProductId != null &&
                  widget.controller.activeLocationId != null
              ? _RestockDecisionSupport(
                  key: ValueKey('restock-decision-${_selectedProductId!}'),
                  api: _api(),
                  sessionToken: widget.controller.currentSessionToken,
                  locationId: widget.controller.activeLocationId!,
                  productId: _selectedProductId!,
                  productName: _analysis!.product.name,
                  inventoryUnit: _analysis!.product.unit,
                  selectedModel: _selectedModel,
                  initialSnapshot: _snapshotProduct,
                  autoOpen:
                      _decisionSupportAutoOpenProductId == _selectedProductId,
                  onOpened: () => _decisionSupportAutoOpenProductId = null,
                )
              : null,
        ),
        if (!_loading &&
            _analysis == null &&
            _selectedProductId != null &&
            widget.controller.activeLocationId != null &&
            _items.any((item) => item.id == _selectedProductId)) ...[
          const SizedBox(height: 12),
          _RestockDecisionSupport(
            key: ValueKey('restock-decision-${_selectedProductId!}'),
            api: _api(),
            sessionToken: widget.controller.currentSessionToken,
            locationId: widget.controller.activeLocationId!,
            productId: _selectedProductId!,
            productName: _items
                .firstWhere((item) => item.id == _selectedProductId)
                .name,
            inventoryUnit: _items
                .firstWhere((item) => item.id == _selectedProductId)
                .unit,
            selectedModel: _selectedModel,
            initialSnapshot: _snapshotProduct,
            autoOpen: _decisionSupportAutoOpenProductId == _selectedProductId,
            onOpened: () => _decisionSupportAutoOpenProductId = null,
          ),
        ],
      ],
    ],
  );

  Widget _buildProductDecisionSummary() {
    final insight = _analysis?.preliminaryRestockingInsight;
    final usable =
        _snapshotProduct?.status == 'completed' &&
        insight?.reliability == PreliminaryReliability.normal &&
        insight?.forecastModel == 'lightgbm';
    final quantity = usable ? insight?.suggestedRestockQuantity : null;
    final demand = usable ? insight?.predictedDemand : null;
    final stock = usable ? insight?.availableInventory : null;
    final unit = insight?.inventoryUnit ?? _selectedItem?.unit ?? '';
    return Container(
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'What should I do?',
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w600,
              color: _forecastInk,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            _selectedProductId == null
                ? 'Select a product to see its restock guidance.'
                : quantity == null
                ? 'Review this product before ordering. A current, reliable quantity is unavailable.'
                : quantity > 0
                ? 'Consider restocking ${_quantity(quantity)} $unit.'
                : 'Current stock covers the preliminary forecast need.',
            style: const TextStyle(fontSize: 15, color: _forecastBody),
          ),
          if (usable) ...[
            const SizedBox(height: 8),
            Text(
              'Expected demand: ${_quantity(demand)} $unit · Available stock: ${_quantity(stock)} $unit',
              style: const TextStyle(fontSize: 12, color: _forecastMuted),
            ),
          ],
          const SizedBox(height: 8),
          Text(
            'Preliminary guidance for ${_forecastMonthYear(_snapshotOverview)}. Confirm current stock and supplier terms before purchasing.',
            style: const TextStyle(fontSize: 12, color: _forecastMuted),
          ),
        ],
      ),
    );
  }

  Widget _buildTrackingView({bool inAdvanced = false}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (!inAdvanced) ...[
        const Text(
          'Decisions & receipts',
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w700,
            color: _forecastInk,
          ),
        ),
        const SizedBox(height: 5),
        const Text(
          'Review saved restock decisions and stock receipts for a product.',
          style: TextStyle(fontSize: 13, color: _forecastMuted),
        ),
        const SizedBox(height: 16),
      ],
      if (!inAdvanced)
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _TrackingRestockRecords(
              key: ValueKey('tracking-records-$_selectedProductId'),
              hasProductSelection: _selectedProductId != null,
              productScope: _buildTrackingProductScope(),
              items: _recommendations,
              loading: _recommendationTrackingLoading,
              error: _recommendationTrackingError,
              onRetry: _recommendationTrackingLoading
                  ? null
                  : () => _loadRecommendationTracking(forceRefresh: true),
              onReconcile: _reconcile,
              mutatingRecommendationId: _mutatingRecommendationId,
            ),
            const SizedBox(height: 12),
            const _TrackingRestockTransparency(),
          ],
        )
      else
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildTrackingAccuracyControls(),
            const SizedBox(height: 16),
            // FORECAST_ACCURACY_DEMO_START: Replace only Accuracy content
            // with unmistakably illustrative UI when explicitly enabled.
            if (_forecastAccuracyDemoEnabled)
              _ForecastAccuracyDemo(
                productName:
                    _items
                        .where((item) => item.id == _selectedProductId)
                        .map((item) => item.name)
                        .firstOrNull ??
                    'Selected product',
                unit:
                    _items
                        .where((item) => item.id == _selectedProductId)
                        .map((item) => item.unit)
                        .firstOrNull ??
                    'pcs',
              )
            // FORECAST_ACCURACY_DEMO_END: normal live behavior below.
            else if (_accuracyProductId == null &&
                !const bool.fromEnvironment('FORECAST_VERIFIED_ACCURACY'))
              const _MessageCard(
                icon: LucideIcons.history,
                title: 'Select a product to review forecast accuracy',
                message:
                    'Saved forecast performance is shown for the selected product.',
              )
            else
              _TrackingForecastAccuracy(
                report: _forecastPerformance,
                loading: _forecastPerformanceLoading,
                error: _forecastPerformanceError,
                onRetry: _forecastPerformanceLoading
                    ? null
                    : () => _loadForecastPerformance(forceRefresh: true),
                onPageChanged: (page) {
                  setState(() => _accuracyPage = page);
                  unawaited(_loadForecastPerformance());
                },
              ),
          ],
        ),
    ],
  );

  Widget _buildOverviewControls() {
    return _ForecastMethodMenu(
      selectedModel: _selectedModel,
      enabled: !_overviewLoading && !_loading,
      onSelected: (value) {
        if (value == _selectedModel) return;
        _changeModel(value);
      },
    );
  }

  Widget _buildCompactModelSelector() => _ForecastMethodMenu(
    selectedModel: _selectedModel,
    enabled: !_overviewLoading && !_loading,
    triggerKey: const Key('forecast-product-method-selector'),
    maxMenuWidth: 320,
    triggerFontSize: 14,
    alignMenuEnd: true,
    footerText:
        'The selected model drives the exploratory estimate. Store Restock Priorities continue to use LightGBM.',
    onSelected: (value) {
      if (value == _selectedModel) return;
      _changeModel(value);
    },
  );

  Widget _buildProductControls() {
    final product = _selectedItem;
    final selectedIndex = _items.indexWhere(
      (item) => item.id == _selectedProductId,
    );
    final saleable = _analysis?.product.productId == product?.id
        ? _analysis?.selectedModelPreliminaryInsight?.availableInventory
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _ProductPickerMenu(
                items: _items,
                selectedProductId: _selectedProductId,
                enabled: !_loading && _items.isNotEmpty,
                onSelected: (productId) {
                  if (productId == _selectedProductId) return;
                  _selectProduct(productId, loadForecast: true);
                },
              ),
            ),
            if (_items.isNotEmpty) ...[
              const SizedBox(width: 12),
              if (MediaQuery.sizeOf(context).width >= 640) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(
                    selectedIndex < 0
                        ? '${_items.length} products'
                        : '${selectedIndex + 1} of ${_items.length}',
                    style: const TextStyle(fontSize: 12, color: _forecastMuted),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              _ProductStepButton(
                tooltip: 'Previous product',
                icon: LucideIcons.chevronLeft,
                onPressed: () => _selectAdjacentProduct(-1),
              ),
              const SizedBox(width: 6),
              _ProductStepButton(
                tooltip: 'Next product',
                icon: LucideIcons.chevronRight,
                onPressed: () => _selectAdjacentProduct(1),
              ),
              const SizedBox(width: 6),
              PopupMenuButton<String>(
                key: const Key('forecast-product-actions'),
                tooltip: 'Product forecast actions',
                enabled: !_loading && _selectedProductId != null,
                icon: const Icon(
                  LucideIcons.ellipsis,
                  size: 18,
                  color: _forecastMuted,
                ),
                onSelected: (value) {
                  if (value == 'inputs') {
                    unawaited(_configureReplenishment());
                  }
                },
                itemBuilder: (context) => const [
                  PopupMenuItem(
                    value: 'inputs',
                    child: Text('Restocking inputs'),
                  ),
                ],
              ),
            ],
          ],
        ),
        if (product != null) ...[
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              Text(
                product.category,
                style: const TextStyle(fontSize: 14, color: _forecastMuted),
              ),
              const Text('·', style: TextStyle(color: _forecastFaint)),
              Text(
                product.sku,
                style: const TextStyle(fontSize: 14, color: _forecastMuted),
              ),
              const Text('·', style: TextStyle(color: _forecastFaint)),
              Text(
                'Sold in ${product.unit}',
                style: const TextStyle(fontSize: 14, color: _forecastMuted),
              ),
              if (saleable != null) ...[
                const Text('·', style: TextStyle(color: _forecastFaint)),
                Text(
                  '${_quantity(saleable)} ${product.unit} saleable',
                  style: const TextStyle(
                    fontSize: 14,
                    color: _forecastInk,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildTrackingProductScope({bool accuracy = false}) =>
      _TrackingProductScopeMenu(
        items: _items,
        selectedProductId: accuracy ? _accuracyProductId : _selectedProductId,
        onAllSelected:
            accuracy && const bool.fromEnvironment('FORECAST_VERIFIED_ACCURACY')
            ? () => _selectAccuracyProduct(null)
            : null,
        enabled:
            _items.isNotEmpty &&
            !_recommendationTrackingLoading &&
            !_forecastPerformanceLoading,
        onSelected: (productId) {
          if (accuracy) {
            _selectAccuracyProduct(productId);
            return;
          }
          if (productId == _selectedProductId) return;
          _selectProduct(productId, loadForecast: false);
        },
      );

  void _selectAccuracyProduct(String? productId) {
    if (_accuracyProductId == productId) return;
    _performanceGeneration++;
    _performanceLoadedKey = null;
    setState(() {
      _accuracyProductId = productId;
      _accuracyPage = 1;
      _forecastPerformance = null;
      _forecastPerformanceError = null;
      _forecastPerformanceLoading = false;
    });
    if (productId != null) {
      final alreadySelected = productId == _selectedProductId;
      _selectProduct(productId, loadForecast: false);
      if (alreadySelected) _loadActiveViewData();
    } else {
      _loadActiveViewData();
    }
  }

  Widget _buildTrackingAccuracyControls() => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _trackingLine),
      borderRadius: BorderRadius.circular(12),
    ),
    child: LayoutBuilder(
      builder: (context, constraints) {
        final selector = _buildTrackingProductScope(accuracy: true);
        final modelSelector = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Model',
              style: TextStyle(fontSize: 12, color: _trackingMuted),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 195,
              child: AppStyledDropdown<String>(
                value: _accuracyModel,
                isDense: true,
                onChanged: _forecastPerformanceLoading
                    ? null
                    : (value) {
                        if (value == null || value == _accuracyModel) return;
                        _performanceGeneration++;
                        _performanceLoadedKey = null;
                        setState(() {
                          _accuracyModel = value;
                          _accuracyPage = 1;
                          _forecastPerformance = null;
                          _forecastPerformanceError = null;
                          _forecastPerformanceLoading = false;
                        });
                        unawaited(_loadForecastPerformance());
                      },
                items: const [
                  DropdownMenuItem(value: 'lightgbm', child: Text('LightGBM')),
                  DropdownMenuItem(value: 'mean28', child: Text('Mean28')),
                  DropdownMenuItem(
                    value: 'blend',
                    child: Text('Calibrated Blend'),
                  ),
                  DropdownMenuItem(
                    value: 'seasonal_experimental',
                    child: Text('Seasonal Experimental'),
                  ),
                ],
              ),
            ),
          ],
        );
        if (constraints.maxWidth < 620) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(height: 36, child: selector),
              const SizedBox(height: 10),
              modelSelector,
            ],
          );
        }
        return Row(
          children: [
            SizedBox(width: 280, height: 36, child: selector),
            const SizedBox(width: 20),
            modelSelector,
          ],
        );
      },
    ),
  );

  void _changeModel(String value) {
    final locationId = widget.controller.activeLocationId;
    final pageKey = !_overviewModelCacheEnabled || locationId == null
        ? null
        : _overviewSnapshotKey(locationId, value);
    final cachedPage = pageKey == null
        ? null
        : _overviewModelCache['$pageKey|$_analysisDataGeneration'];
    final restoredPage =
        cachedPage != null &&
            DateTime.now().difference(cachedPage.loadedAt) <
                const Duration(minutes: 2)
        ? cachedPage
        : null;
    final cycleKey = restoredPage == null || locationId == null
        ? null
        : _overviewCycleKey(
            locationId,
            value,
            restoredPage.page.items.map((item) => item.productId).toList(),
          );
    final cachedCycles = cycleKey == null
        ? null
        : _overviewMonitoringModelCache[cycleKey];
    final restoredCycles =
        cachedCycles != null &&
            DateTime.now().difference(cachedCycles.loadedAt) <
                const Duration(minutes: 5)
        ? cachedCycles
        : null;
    _productMonitoringGeneration++;
    _overviewMonitoringGeneration++;
    _productMonitoringLoading = false;
    _overviewMonitoringLoading = false;
    _forecastStatusTimer?.cancel();
    _overviewStatusTimer?.cancel();
    _overviewStatusPolls = 0;
    _reactiveMessage = null;
    _forecastStatusPolls = 0;
    _pendingForecastJobId = null;
    _overviewGeneration++;
    _detailGeneration++;
    setState(() {
      _selectedModel = value;
      _overviewLoading = false;
      _loading = false;
      _overview = null;
      _overviewAnalyses = const {};
      _analysis = null;
      _snapshotProduct = null;
      _snapshotOverview = restoredPage?.page;
      _snapshotOverviewLoadedAt = restoredPage?.loadedAt;
      _productMonitoringCycle = null;
      _overviewMonitoringCycles = restoredCycles?.cycles ?? const {};
      _productMonitoringKey = null;
      _overviewMonitoringKey = restoredCycles == null ? null : cycleKey;
      _snapshotProductRequestKey = null;
      _snapshotOverviewRequestKey = restoredPage == null ? null : pageKey;
      _snapshotError = null;
      _overviewReadyCount =
          restoredPage?.page.items
              .where((item) => item.snapshot != null)
              .length ??
          0;
      _overviewUnavailableCount =
          restoredPage?.page.items
              .where((item) => item.snapshot == null)
              .length ??
          0;
      _overviewTotalCount = restoredPage?.page.totalCount ?? _items.length;
      _overviewError = null;
      _error = null;
    });
    _loadActiveViewData();
  }

  void _selectProduct(String productId, {required bool loadForecast}) {
    _forecastStatusTimer?.cancel();
    _overviewStatusTimer?.cancel();
    _overviewStatusPolls = 0;
    _reactiveMessage = null;
    _forecastStatusPolls = 0;
    _pendingForecastJobId = null;
    if (productId == _selectedProductId) {
      if (loadForecast &&
          (_useSavedForecasts ? _snapshotProduct == null : _analysis == null)) {
        unawaited(_loadAnalysis());
      }
      if (loadForecast) unawaited(_loadProductMonitoring());
      return;
    }
    final localResultAvailable = _analysisResults.keys.any(
      (key) =>
          key.productId == productId &&
          key.locationId == widget.controller.activeLocationId &&
          key.model == _selectedModel &&
          key.dataGeneration == _analysisDataGeneration,
    );
    if (ForecastingPerformanceDiagnostics.enabled) {
      ForecastingPerformanceDiagnostics.event(
        'product_analysis.local_cache',
        ForecastingPerformanceDiagnostics.newOperationId('product-cache'),
        'candidate=$localResultAvailable source=scoped_analysis_cache',
      );
    }
    _detailGeneration++;
    _productMonitoringGeneration++;
    _productMonitoringLoading = false;
    _trackingGeneration++;
    _performanceGeneration++;
    _snapshotProductRequestKey = null;
    _trackingLoadedKey = null;
    _performanceLoadedKey = null;
    setState(() {
      _selectedProductId = productId;
      _productMonitoringCycle = null;
      _productMonitoringKey = null;
      _productMonitoringError = null;
      _loading = false;
      _recommendationTrackingLoading = false;
      _forecastPerformanceLoading = false;
      _analysis = null;
      _snapshotProduct = null;
      _error = null;
      _stale = false;
      _recommendations = const [];
      _recommendationTrackingError = null;
      _forecastPerformance = null;
      _forecastPerformanceError = null;
    });
    if (_selectedView == _ForecastingView.tracking) {
      _loadActiveViewData();
    }
    if (loadForecast) unawaited(_loadAnalysis());
    if (loadForecast) unawaited(_loadProductMonitoring());
  }

  void _showForecastAccuracy() {
    _forecastStatusTimer?.cancel();
    _forecastStatusPolls = 0;
    _pendingForecastJobId = null;
    _openAccuracyDrawer();
  }

  void _openProductForecast(String productId) {
    if (!_items.any((item) => item.id == productId)) return;
    _decisionSupportAutoOpenProductId = null;
    _selectProduct(productId, loadForecast: true);
    setState(() => _selectedView = _ForecastingView.product);
  }

  void _openRestockProductForecast(String productId) {
    if (!_items.any((item) => item.id == productId)) return;
    if (_selectedModel != 'lightgbm') _changeModel('lightgbm');
    _selectProduct(productId, loadForecast: false);
    _decisionSupportAutoOpenProductId = productId;
    setState(() => _selectedView = _ForecastingView.product);
    unawaited(_loadAnalysis(forceRefresh: true));
  }

  Future<void> _showProductPicker() async {
    final productId = await showDialog<String>(
      context: context,
      builder: (context) => _ProductPickerDialog(
        items: _items,
        selectedProductId: _selectedProductId,
      ),
    );
    if (!mounted || productId == null || productId == _selectedProductId) {
      return;
    }
    _selectProduct(productId, loadForecast: true);
  }

  void _selectAdjacentProduct(int offset) {
    if (_items.isEmpty) return;
    final current = _items.indexWhere((item) => item.id == _selectedProductId);
    final next = current < 0
        ? 0
        : (current + offset + _items.length) % _items.length;
    _selectProduct(_items[next].id, loadForecast: true);
  }
}

class _ProductStepButton extends StatelessWidget {
  const _ProductStepButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: InkWell(
      onTap: onPressed,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          color: Colors.white,
          border: Border.all(color: _forecastLine),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Icon(icon, size: 17, color: _forecastMuted),
      ),
    ),
  );
}

class _ProductPickerMenu extends StatefulWidget {
  const _ProductPickerMenu({
    required this.items,
    required this.selectedProductId,
    required this.enabled,
    required this.onSelected,
  });

  final List<InventoryItem> items;
  final String? selectedProductId;
  final bool enabled;
  final ValueChanged<String> onSelected;

  @override
  State<_ProductPickerMenu> createState() => _ProductPickerMenuState();
}

class _ProductPickerMenuState extends State<_ProductPickerMenu> {
  final MenuController _menuController = MenuController();
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = _query.trim().toLowerCase();
    final matches = widget.items
        .where(
          (item) =>
              query.isEmpty ||
              item.name.toLowerCase().contains(query) ||
              item.sku.toLowerCase().contains(query) ||
              item.category.toLowerCase().contains(query),
        )
        .toList(growable: false);
    InventoryItem? selected = null;
    for (final item in widget.items) {
      if (item.id == widget.selectedProductId) selected = item;
    }
    final viewport = MediaQuery.sizeOf(context);
    final menuWidth = min(352.0, viewport.width - 32);
    final menuHeight = min(340.0, max(220.0, viewport.height - 120));

    return MenuAnchor(
      controller: _menuController,
      alignmentOffset: const Offset(0, 6),
      style: const MenuStyle(
        alignment: AlignmentDirectional.bottomStart,
        backgroundColor: WidgetStatePropertyAll(Colors.white),
        surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
        elevation: WidgetStatePropertyAll(8),
        shadowColor: WidgetStatePropertyAll(Color(0x0D1C1917)),
        padding: WidgetStatePropertyAll(EdgeInsets.zero),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(12)),
            side: BorderSide(color: _forecastLine),
          ),
        ),
      ),
      menuChildren: [
        SizedBox(
          width: menuWidth,
          height: menuHeight,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                child: TextField(
                  key: const Key('forecast-product-search'),
                  controller: _search,
                  autofocus: true,
                  onChanged: (value) => setState(() => _query = value),
                  style: const TextStyle(fontSize: 14, color: _forecastInk),
                  decoration: const InputDecoration(
                    hintText: 'Search product, SKU or category',
                    hintStyle: TextStyle(color: _forecastFaint),
                    prefixIcon: Icon(
                      LucideIcons.search,
                      size: 16,
                      color: _forecastFaint,
                    ),
                    prefixIconConstraints: BoxConstraints(minWidth: 32),
                    isDense: true,
                    border: InputBorder.none,
                    contentPadding: EdgeInsets.symmetric(vertical: 8),
                  ),
                ),
              ),
              const Divider(height: 1, color: _forecastHairline),
              Expanded(
                child: matches.isEmpty
                    ? const Center(
                        child: Text(
                          'No matching products',
                          style: TextStyle(fontSize: 14, color: _forecastMuted),
                        ),
                      )
                    : ListView.builder(
                        primary: false,
                        padding: const EdgeInsets.all(6),
                        itemCount: matches.length,
                        itemBuilder: (context, index) {
                          final item = matches[index];
                          final active = item.id == widget.selectedProductId;
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: InkWell(
                              onTap: () {
                                _menuController.close();
                                widget.onSelected(item.id);
                              },
                              borderRadius: BorderRadius.circular(8),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: active
                                      ? _forecastAccentSoft
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            item.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 14,
                                              fontWeight: active
                                                  ? FontWeight.w600
                                                  : FontWeight.w400,
                                              color: active
                                                  ? _forecastAccentDark
                                                  : _forecastInk,
                                            ),
                                          ),
                                          const SizedBox(height: 1),
                                          Text(
                                            '${item.category} · ${item.sku}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 12,
                                              color: _forecastMuted,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      item.unit,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        color: _forecastFaint,
                                      ),
                                    ),
                                    if (active) ...[
                                      const SizedBox(width: 8),
                                      const Icon(
                                        LucideIcons.check,
                                        color: _forecastAccentDark,
                                        size: 16,
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ],
      builder: (context, controller, child) => InkWell(
        key: const Key('forecast-product-picker-open'),
        onTap: widget.enabled
            ? () {
                if (controller.isOpen) {
                  controller.close();
                } else {
                  _search.clear();
                  setState(() => _query = '');
                  controller.open();
                }
              }
            : null,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  selected?.name ?? 'Select a product',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: _forecastInk,
                    fontSize: viewport.width >= 640 ? 24 : 20,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -.3,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                controller.isOpen
                    ? LucideIcons.chevronUp
                    : LucideIcons.chevronDown,
                size: 20,
                color: _forecastMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ProductPickerDialog extends StatefulWidget {
  const _ProductPickerDialog({
    required this.items,
    required this.selectedProductId,
  });

  final List<InventoryItem> items;
  final String? selectedProductId;

  @override
  State<_ProductPickerDialog> createState() => _ProductPickerDialogState();
}

class _ProductPickerDialogState extends State<_ProductPickerDialog> {
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = _query.trim().toLowerCase();
    final matches = widget.items
        .where(
          (item) =>
              query.isEmpty ||
              item.name.toLowerCase().contains(query) ||
              item.sku.toLowerCase().contains(query) ||
              item.category.toLowerCase().contains(query),
        )
        .toList(growable: false);
    return Dialog(
      insetPadding: const EdgeInsets.all(20),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 560),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 18, 18, 12),
              child: TextField(
                key: const Key('forecast-product-search'),
                controller: _search,
                autofocus: true,
                onChanged: (value) => setState(() => _query = value),
                decoration: InputDecoration(
                  hintText: 'Search product, SKU or category',
                  prefixIcon: const Icon(LucideIcons.search, size: 18),
                  isDense: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
              ),
            ),
            const Divider(height: 1, color: _forecastHairline),
            Flexible(
              child: matches.isEmpty
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(32),
                        child: Text(
                          'No matching products',
                          style: TextStyle(color: _forecastMuted),
                        ),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      padding: const EdgeInsets.all(8),
                      itemCount: matches.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 2),
                      itemBuilder: (context, index) {
                        final item = matches[index];
                        final selected = item.id == widget.selectedProductId;
                        return ListTile(
                          dense: true,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                          tileColor: selected ? _forecastBackground : null,
                          leading: SizedBox(
                            width: 20,
                            child: selected
                                ? const Icon(
                                    LucideIcons.check,
                                    color: _forecastAccent,
                                    size: 18,
                                  )
                                : null,
                          ),
                          title: Text(item.name),
                          subtitle: Text('${item.category} · ${item.sku}'),
                          trailing: Text(
                            item.unit,
                            style: const TextStyle(
                              fontSize: 12,
                              color: _forecastFaint,
                            ),
                          ),
                          onTap: () => Navigator.pop(context, item.id),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ForecastViewNavigation extends StatelessWidget {
  const _ForecastViewNavigation({
    required this.selected,
    required this.onSelected,
    this.showAllProducts = false,
    this.onAllProducts,
    this.legacyAllViews = false,
  });

  final _ForecastingView selected;
  final ValueChanged<_ForecastingView> onSelected;
  final bool showAllProducts;
  final VoidCallback? onAllProducts;
  final bool legacyAllViews;

  Widget _tab(String label, bool active, VoidCallback onTap, Key key) =>
      Padding(
        padding: const EdgeInsets.only(right: 26),
        child: InkWell(
          key: key,
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.only(bottom: 13),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: active ? _forecastAccent : Colors.transparent,
                  width: 2,
                ),
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                color: active ? _forecastAccentDark : _forecastMuted,
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    decoration: const BoxDecoration(
      border: Border(bottom: BorderSide(color: _forecastLine)),
    ),
    child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: legacyAllViews
            ? [
                for (final view in _ForecastingView.values)
                  _tab(
                    view.label,
                    selected == view,
                    () => onSelected(view),
                    Key('forecast-view-${view.name}'),
                  ),
              ]
            : [
                _tab(
                  'What to restock',
                  selected == _ForecastingView.overview && !showAllProducts,
                  () => onSelected(_ForecastingView.overview),
                  const Key('forecast-view-overview'),
                ),
                _tab(
                  'All products',
                  selected == _ForecastingView.overview && showAllProducts,
                  onAllProducts ?? () => onSelected(_ForecastingView.overview),
                  const Key('forecast-view-all-products'),
                ),
                _tab(
                  'Decisions & receipts',
                  selected == _ForecastingView.tracking,
                  () => onSelected(_ForecastingView.tracking),
                  const Key('forecast-view-tracking'),
                ),
              ],
      ),
    ),
  );
}

class _TrackingSectionSelector extends StatelessWidget {
  const _TrackingSectionSelector({
    required this.value,
    required this.onChanged,
  });

  final _TrackingSection value;
  final ValueChanged<_TrackingSection> onChanged;

  @override
  Widget build(BuildContext context) {
    final description = value == _TrackingSection.records
        ? 'What was forecast, what was suggested, and what was actually added to stock.'
        : 'Forecasted customer demand compared with recorded customer sales.';
    final selector = Container(
      height: 36,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: _trackingLine.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _TrackingSectionButton(
            label: 'Restock Records',
            selected: value == _TrackingSection.records,
            onPressed: () => onChanged(_TrackingSection.records),
          ),
          _TrackingSectionButton(
            label: 'Advanced accuracy',
            selected: value == _TrackingSection.accuracy,
            onPressed: () => onChanged(_TrackingSection.accuracy),
          ),
        ],
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 720) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: selector,
              ),
              const SizedBox(height: 10),
              Text(
                description,
                style: const TextStyle(fontSize: 12, color: _trackingMuted),
              ),
            ],
          );
        }
        return Row(
          children: [
            selector,
            const SizedBox(width: 20),
            Expanded(
              child: Text(
                description,
                textAlign: TextAlign.right,
                style: const TextStyle(fontSize: 12, color: _trackingMuted),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _TrackingSectionButton extends StatelessWidget {
  const _TrackingSectionButton({
    required this.label,
    required this.selected,
    required this.onPressed,
  });

  final String label;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Material(
    color: selected ? Colors.white : Colors.transparent,
    borderRadius: BorderRadius.circular(6),
    elevation: selected ? 1 : 0,
    shadowColor: Colors.black.withValues(alpha: 0.12),
    child: InkWell(
      onTap: onPressed,
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w500,
            color: selected ? _trackingInk : _trackingMuted,
          ),
        ),
      ),
    ),
  );
}

class _TrackingProductScopeMenu extends StatefulWidget {
  const _TrackingProductScopeMenu({
    required this.items,
    required this.selectedProductId,
    required this.enabled,
    required this.onSelected,
    this.onAllSelected,
  });

  final List<InventoryItem> items;
  final String? selectedProductId;
  final bool enabled;
  final ValueChanged<String> onSelected;
  final VoidCallback? onAllSelected;

  @override
  State<_TrackingProductScopeMenu> createState() =>
      _TrackingProductScopeMenuState();
}

class _TrackingProductScopeMenuState extends State<_TrackingProductScopeMenu> {
  final MenuController _menuController = MenuController();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    InventoryItem? selected;
    for (final item in widget.items) {
      if (item.id == widget.selectedProductId) {
        selected = item;
        break;
      }
    }
    final query = _query.trim().toLowerCase();
    final matches = widget.items
        .where(
          (item) =>
              query.isEmpty ||
              item.name.toLowerCase().contains(query) ||
              item.sku.toLowerCase().contains(query),
        )
        .toList(growable: false);
    final menuWidth = min(340.0, MediaQuery.sizeOf(context).width - 32);
    final menuHeight = min(
      340.0,
      max(190.0, MediaQuery.sizeOf(context).height - 140),
    );

    return MenuAnchor(
      controller: _menuController,
      style: const MenuStyle(
        padding: WidgetStatePropertyAll(EdgeInsets.zero),
        backgroundColor: WidgetStatePropertyAll(Colors.white),
        elevation: WidgetStatePropertyAll(6),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(10)),
            side: BorderSide(color: _trackingLine),
          ),
        ),
      ),
      onOpen: () {
        _searchController.clear();
        setState(() => _query = '');
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _searchFocus.requestFocus();
        });
      },
      onClose: _searchFocus.unfocus,
      menuChildren: [
        SizedBox(
          width: menuWidth,
          height: menuHeight,
          child: Material(
            color: Colors.white,
            borderRadius: BorderRadius.circular(10),
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                  child: TextField(
                    controller: _searchController,
                    focusNode: _searchFocus,
                    onChanged: (value) => setState(() => _query = value),
                    style: const TextStyle(fontSize: 13, color: _trackingInk),
                    decoration: const InputDecoration(
                      prefixIcon: Icon(
                        LucideIcons.search,
                        size: 16,
                        color: _trackingFaint,
                      ),
                      prefixIconConstraints: BoxConstraints(minWidth: 34),
                      hintText: 'Search products or SKU',
                      hintStyle: TextStyle(color: _trackingFaint),
                      contentPadding: EdgeInsets.symmetric(vertical: 9),
                      enabledBorder: UnderlineInputBorder(
                        borderSide: BorderSide(color: _trackingLine),
                      ),
                      focusedBorder: UnderlineInputBorder(
                        borderSide: BorderSide(color: _trackingAccent),
                      ),
                    ),
                  ),
                ),
                if (widget.onAllSelected != null)
                  ListTile(
                    dense: true,
                    selected: widget.selectedProductId == null,
                    selectedColor: _forecastAccentDark,
                    selectedTileColor: _forecastAccentSoft,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    title: const Text('All Products'),
                    trailing: widget.selectedProductId == null
                        ? const Icon(
                            LucideIcons.check,
                            size: 16,
                            color: _forecastAccentDark,
                          )
                        : null,
                    onTap: () {
                      _menuController.close();
                      widget.onAllSelected!();
                    },
                  ),
                Expanded(
                  child: matches.isEmpty
                      ? const Center(
                          child: Text(
                            'No matching products',
                            style: TextStyle(
                              fontSize: 13,
                              color: _trackingMuted,
                            ),
                          ),
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.only(bottom: 8),
                          itemCount: matches.length,
                          itemBuilder: (context, index) {
                            final item = matches[index];
                            final selectedItem =
                                item.id == widget.selectedProductId;
                            return InkWell(
                              onTap: () {
                                _menuController.close();
                                widget.onSelected(item.id);
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 9,
                                ),
                                decoration: BoxDecoration(
                                  color: selectedItem
                                      ? _forecastAccentSoft
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            item.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: selectedItem
                                                  ? FontWeight.w600
                                                  : FontWeight.w500,
                                              color: selectedItem
                                                  ? _forecastAccentDark
                                                  : _trackingInk,
                                            ),
                                          ),
                                          Text(
                                            item.sku,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 11,
                                              color: _trackingMuted,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (selectedItem) ...[
                                      const SizedBox(width: 8),
                                      const Icon(
                                        LucideIcons.check,
                                        size: 16,
                                        color: _forecastAccentDark,
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
      ],
      builder: (context, controller, child) => Semantics(
        button: true,
        label: 'Product Scope',
        enabled: widget.enabled,
        child: InkWell(
          onTap: widget.enabled
              ? () => controller.isOpen ? controller.close() : controller.open()
              : null,
          borderRadius: BorderRadius.circular(8),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: widget.enabled ? Colors.white : _trackingSubtle,
              border: Border.all(
                color: controller.isOpen
                    ? _trackingAccent
                    : _trackingLineStrong,
              ),
              borderRadius: BorderRadius.circular(8),
              boxShadow: controller.isOpen
                  ? [
                      BoxShadow(
                        color: _trackingAccent.withValues(alpha: 0.10),
                        blurRadius: 0,
                        spreadRadius: 3,
                      ),
                    ]
                  : null,
            ),
            child: Row(
              children: [
                const Icon(
                  LucideIcons.package,
                  size: 15,
                  color: _trackingAccent,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Product Scope',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 9.5,
                          height: 1,
                          color: _trackingMuted,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        selected?.name ??
                            (widget.onAllSelected != null
                                ? 'All Products'
                                : 'Select a product'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          height: 1,
                          fontWeight: FontWeight.w600,
                          color: _trackingInk,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 7),
                Icon(
                  controller.isOpen
                      ? LucideIcons.chevronUp
                      : LucideIcons.chevronDown,
                  size: 15,
                  color: _trackingMuted,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

String _forecastInventorySignature(List<InventoryItem> items) => sha256
    .convert(
      utf8.encode(
        jsonEncode(
          items
              .map(
                (item) => <Object?>[
                  item.id,
                  item.name,
                  item.sku,
                  item.unit,
                  item.quantity.toString(),
                  item.price.toString(),
                  item.category,
                  item.locationId,
                ],
              )
              .toList(growable: false),
        ),
      ),
    )
    .toString();

class _OverviewLoadingProgress extends StatelessWidget {
  const _OverviewLoadingProgress({
    required this.completed,
    required this.total,
    required this.ready,
    required this.unavailable,
    required this.hasPreviousSnapshot,
  });

  final int completed;
  final int total;
  final int ready;
  final int unavailable;
  final bool hasPreviousSnapshot;

  @override
  Widget build(BuildContext context) {
    final progress = total > 0
        ? (completed / total).clamp(0.0, 1.0).toDouble()
        : 0.0;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Preparing store forecasts - $completed of $total products processed',
                  style: const TextStyle(
                    color: _forecastInk,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          LinearProgressIndicator(
            value: total == 0 ? null : progress,
            minHeight: 4,
            color: _forecastAccent,
            backgroundColor: _forecastHairline,
          ),
          const SizedBox(height: 8),
          Text(
            '$ready forecasts ready${unavailable > 0 ? ' - $unavailable unavailable' : ''}. ${hasPreviousSnapshot ? 'The previous complete portfolio remains visible while results refresh.' : 'Portfolio totals appear after processing completes.'}',
            style: const TextStyle(color: _forecastMuted, fontSize: 12),
          ),
        ],
      ),
    );
  }
}

class _SnapshotOverviewView extends StatelessWidget {
  const _SnapshotOverviewView({
    required this.page,
    required this.inventory,
    required this.selectedWindow,
    required this.onWindowChanged,
    required this.forecastControls,
    required this.onViewForecastAccuracy,
    required this.loading,
    required this.error,
    required this.selectedUnit,
    required this.search,
    required this.onUnitChanged,
    required this.onSearch,
    required this.onPageChanged,
    required this.onRetry,
    required this.onSelectProduct,
  });

  final ForecastSnapshotPage? page;
  final List<InventoryItem> inventory;
  final ForecastWindow selectedWindow;
  final ValueChanged<ForecastWindow> onWindowChanged;
  final Widget forecastControls;
  final VoidCallback onViewForecastAccuracy;
  final bool loading;
  final String? error;
  final String? selectedUnit;
  final String search;
  final ValueChanged<String?> onUnitChanged;
  final ValueChanged<String> onSearch;
  final ValueChanged<int> onPageChanged;
  final VoidCallback? onRetry;
  final ValueChanged<String> onSelectProduct;

  @override
  Widget build(BuildContext context) {
    final units =
        inventory
            .map((item) => item.unit.trim())
            .where((unit) => unit.isNotEmpty)
            .toSet()
            .toList()
          ..sort();
    final rows = page?.items ?? const <ForecastSnapshotItem>[];
    final controls = LayoutBuilder(
      builder: (context, constraints) {
        final searchField = TextFormField(
          key: const Key('snapshot-overview-search'),
          initialValue: search,
          decoration: InputDecoration(
            hintText: 'Search product or SKU',
            prefixIcon: const Icon(LucideIcons.search, size: 17),
            isDense: true,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(9)),
            filled: true,
            fillColor: Colors.white,
          ),
          onFieldSubmitted: onSearch,
        );
        final unitField = AppStyledDropdown<String>(
          value: selectedUnit != null && units.contains(selectedUnit)
              ? selectedUnit
              : '',
          decoration: InputDecoration(
            isDense: true,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(9)),
            filled: true,
            fillColor: Colors.white,
          ),
          items: [
            const DropdownMenuItem(value: '', child: Text('All units')),
            ...units.map(
              (unit) => DropdownMenuItem(value: unit, child: Text(unit)),
            ),
          ],
          onChanged: (value) => onUnitChanged(value == '' ? null : value),
        );
        if (constraints.maxWidth < 620) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [searchField, const SizedBox(height: 10), unitField],
          );
        }
        return Row(
          children: [
            Expanded(flex: 3, child: searchField),
            const SizedBox(width: 12),
            Expanded(child: unitField),
          ],
        );
      },
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        controls,
        const SizedBox(height: 16),
        if (error != null)
          _MessageCard(
            icon: LucideIcons.cloudOff,
            title: 'Saved forecast snapshots unavailable',
            message: error!,
            actionLabel: onRetry == null ? null : 'Try again',
            onAction: onRetry,
          )
        else if (loading && page == null)
          const SizedBox(
            height: 180,
            child: Center(child: CircularProgressIndicator()),
          )
        else if (page != null && page!.totalCount == 0)
          const _MessageCard(
            icon: LucideIcons.chartNoAxesCombined,
            title: 'No products match this filter',
            message: 'Clear the search or select another inventory unit.',
          )
        else ...[
          if (page != null) ...[
            _SnapshotOverviewDashboard(
              page: page!,
              selectedUnit: selectedUnit,
              selectedWindow: selectedWindow,
              onWindowChanged: onWindowChanged,
              forecastControls: forecastControls,
              onViewForecastAccuracy: onViewForecastAccuracy,
              onSelectProduct: onSelectProduct,
            ),
            const SizedBox(height: 24),
          ],
          Container(
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border.all(color: _forecastLine),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    runSpacing: 8,
                    children: [
                      const Text(
                        'Browse product forecasts',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        page == null
                            ? 'Loading'
                            : '${page!.totalCount} products · ${page!.items.where((row) => row.snapshot != null).length} snapshots on this page',
                        style: const TextStyle(
                          fontSize: 12,
                          color: _forecastMuted,
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                if (MediaQuery.sizeOf(context).width >= 760)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16, vertical: 9),
                    child: Row(
                      children: [
                        Expanded(
                          flex: 4,
                          child: Text(
                            'Product',
                            style: TextStyle(
                              fontSize: 11,
                              color: _forecastMuted,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Text(
                            'On hand',
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 11,
                              color: _forecastMuted,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Text(
                            '28-day demand',
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 11,
                              color: _forecastMuted,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Text(
                            'Last saved suggestion',
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 11,
                              color: _forecastMuted,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Text(
                            'Status',
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 11,
                              color: _forecastMuted,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        SizedBox(width: 28),
                      ],
                    ),
                  ),
                if (rows.isEmpty && !loading)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'No forecast snapshots have been prepared yet.',
                      style: TextStyle(color: _forecastMuted),
                    ),
                  )
                else
                  for (final row in rows)
                    _SnapshotOverviewRow(
                      item: row,
                      compact: MediaQuery.sizeOf(context).width < 760,
                      onTap: () => onSelectProduct(row.productId),
                    ),
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          page == null
                              ? 'Forecast coverage is loading.'
                              : 'Persisted forecast values only; missing or stale products are not included in totals.',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12,
                            color: _forecastMuted,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Previous page',
                        onPressed: loading || page == null || page!.page <= 1
                            ? null
                            : () => onPageChanged(page!.page - 1),
                        icon: const Icon(LucideIcons.chevronLeft, size: 18),
                      ),
                      Text(
                        page == null
                            ? '—'
                            : '${page!.page} / ${max(1, page!.pageCount)}',
                        style: const TextStyle(fontSize: 12),
                      ),
                      IconButton(
                        tooltip: 'Next page',
                        onPressed:
                            loading ||
                                page == null ||
                                page!.page >= page!.pageCount
                            ? null
                            : () => onPageChanged(page!.page + 1),
                        icon: const Icon(LucideIcons.chevronRight, size: 18),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

List<_OverviewScope> _savedScopes(
  ForecastSnapshotPage page,
  List<InventoryItem> products,
) {
  // Inventory supplies stable choices; the bounded response supplies only the
  // product IDs that may contribute to this page's chart.
  final catalog = <String, ({String name, String category, String unit})>{};
  for (final item in products) {
    final unit = item.unit.trim().toLowerCase();
    if (unit.isEmpty) continue;
    catalog[item.id] = (name: item.name, category: item.category, unit: unit);
  }
  for (final item in page.items) {
    catalog.putIfAbsent(
      item.productId,
      () => (
        name: item.productName,
        category: item.product['category']?.toString() ?? 'Uncategorized',
        unit: item.unit.trim().toLowerCase(),
      ),
    );
  }
  final units = <String, List<String>>{};
  final categories =
      <String, ({String label, String unit, List<String> ids})>{};
  for (final entry in catalog.entries) {
    final product = entry.value;
    units.putIfAbsent(product.unit, () => <String>[]).add(entry.key);
    final category = product.category.trim().isEmpty
        ? 'Uncategorized'
        : product.category.trim();
    categories
        .putIfAbsent(
          '$category|${product.unit}',
          () => (label: category, unit: product.unit, ids: <String>[]),
        )
        .ids
        .add(entry.key);
  }
  final pageIds = page.items.map((item) => item.productId).toSet();
  final scopes = <_OverviewScope>[
    for (final entry in units.entries)
      _OverviewScope(
        key: 'unit:${entry.key}',
        kind: _OverviewScopeKind.unit,
        label: 'All ${entry.key}',
        meta: '${entry.value.length} products',
        unit: entry.key,
        productIds: entry.value.where(pageIds.contains).toList(growable: false),
      ),
    for (final entry in categories.entries)
      _OverviewScope(
        key: 'category:${entry.key}',
        kind: _OverviewScopeKind.category,
        label: entry.value.label,
        meta: entry.value.unit,
        unit: entry.value.unit,
        productIds: entry.value.ids,
      ),
    for (final entry in catalog.entries)
      _OverviewScope(
        key: 'product:${entry.key}',
        kind: _OverviewScopeKind.product,
        label: entry.value.name,
        meta: entry.value.unit,
        unit: entry.value.unit,
        productIds: [entry.key],
      ),
  ];
  scopes.sort((left, right) {
    final kind = left.kind.index.compareTo(right.kind.index);
    return kind != 0
        ? kind
        : left.label.toLowerCase().compareTo(right.label.toLowerCase());
  });
  return scopes;
}

class StoreRestockPage {
  const StoreRestockPage({
    required this.view,
    required this.page,
    required this.pageCount,
    required this.totalProducts,
    required this.totalCount,
    required this.currentCount,
    required this.activeCount,
    required this.missingCount,
    required this.staleCount,
    required this.unavailableCount,
    required this.items,
    required this.unavailableItems,
  });

  final String view;
  final int page;
  final int pageCount;
  final int totalProducts;
  final int totalCount;
  final int currentCount;
  final int activeCount;
  final int missingCount;
  final int staleCount;
  final int unavailableCount;
  final List<ReplenishmentPriority> items;
  final List<UnavailableRestockItem> unavailableItems;

  factory StoreRestockPage.fromJson(Map<String, dynamic> json) {
    if (json['source_model'] != 'lightgbm' ||
        json['scope'] != 'authorized_store' ||
        !const {'actionable', 'unavailable'}.contains(json['view']) ||
        json['items'] is! List) {
      throw const FormatException(
        'Invalid authoritative restock priority response.',
      );
    }
    int count(String key) {
      final value = json[key];
      if (value is! int || value < 0)
        throw const FormatException('Invalid priority count.');
      return value;
    }

    final items = <ReplenishmentPriority>[];
    for (final value in json['items'] as List) {
      if (value is! Map) throw const FormatException('Invalid priority row.');
      final row = Map<String, dynamic>.from(value);
      final status = row['status']?.toString();
      if (status != 'recommend_order' && status != 'needs_review') {
        throw const FormatException('Invalid actionable priority status.');
      }
      final quantity = row['suggested_quantity'];
      items.add(
        ReplenishmentPriority(
          productId: row['product_id']?.toString() ?? '',
          productName: row['product_name']?.toString() ?? '',
          sku: row['sku']?.toString() ?? '',
          category: row['category']?.toString() ?? 'Uncategorized',
          status: status!,
          inventoryUnit: row['inventory_unit']?.toString() ?? '',
          suggestedQuantity: quantity == null
              ? null
              : double.tryParse('$quantity'),
        ),
      );
    }
    final unavailableRows = json['unavailable_items'];
    if (unavailableRows is! List) {
      throw const FormatException('Invalid unavailable priority details.');
    }
    final unavailableItems = <UnavailableRestockItem>[];
    for (final value in unavailableRows) {
      if (value is! Map)
        throw const FormatException('Invalid unavailable priority row.');
      final row = Map<String, dynamic>.from(value);
      final productId = row['product_id']?.toString() ?? '';
      final productName = row['product_name']?.toString() ?? '';
      final reason = row['reason']?.toString() ?? '';
      final reasonCode = row['reason_code']?.toString() ?? '';
      if (productId.isEmpty ||
          productName.isEmpty ||
          reason.isEmpty ||
          reasonCode.isEmpty) {
        throw const FormatException('Incomplete unavailable priority detail.');
      }
      unavailableItems.add(
        UnavailableRestockItem(
          productId: productId,
          productName: productName,
          sku: row['sku']?.toString() ?? '',
          reasonCode: reasonCode,
          reason: reason,
        ),
      );
    }
    if ((json['view'] == 'actionable' && unavailableItems.isNotEmpty) ||
        (json['view'] == 'unavailable' && items.isNotEmpty)) {
      throw const FormatException('Restock priority views are mixed.');
    }
    return StoreRestockPage(
      view: json['view'] as String,
      page: count('page'),
      pageCount: count('page_count'),
      totalProducts: count('total_products'),
      totalCount: count('total_count'),
      currentCount: count('current_count'),
      activeCount: count('active_count'),
      missingCount: count('missing_count'),
      staleCount: count('stale_count'),
      unavailableCount: count('unavailable_count'),
      items: items,
      unavailableItems: unavailableItems,
    );
  }
}

class UnavailableRestockItem {
  const UnavailableRestockItem({
    required this.productId,
    required this.productName,
    required this.sku,
    required this.reasonCode,
    required this.reason,
  });

  final String productId;
  final String productName;
  final String sku;
  final String reasonCode;
  final String reason;
}

PortfolioForecastSnapshot _savedPortfolio(ForecastSnapshotPage page) {
  final current = page.items
      .where(
        (item) =>
            item.snapshot != null &&
            (item.status == 'completed' || item.status == 'stale'),
      )
      .toList();
  final categories = current
      .map((item) => item.product['category']?.toString() ?? 'Uncategorized')
      .toSet();
  Map<String, UnitDemandForecast> byUnit(List<ForecastSnapshotItem> items) {
    final result = <String, UnitDemandForecast>{};
    for (final unit in items.map((item) => item.unit).toSet()) {
      final matching = items.where((item) => item.unit == unit).toList();
      final usable = _overviewUsableSavedItems(matching);
      final daily = _snapshotDailyPageSeries(usable, 28);
      if (daily.isNotEmpty) {
        result[unit] = UnitDemandForecast(
          unit: unit,
          daily: daily,
          productCount: usable.length,
        );
      }
    }
    return result;
  }

  final dates =
      current
          .map(
            (item) => DateTime.tryParse(
              item.snapshot?['created_at']?.toString() ?? '',
            ),
          )
          .whereType<DateTime>()
          .toList()
        ..sort();
  return PortfolioForecastSnapshot(
    byUnit: byUnit(current),
    categories: [
      for (final category in categories)
        CategoryDemandForecast(
          category: category,
          byUnit: byUnit(
            current
                .where(
                  (item) =>
                      (item.product['category']?.toString() ??
                          'Uncategorized') ==
                      category,
                )
                .toList(),
          ),
          productCount: current
              .where(
                (item) =>
                    (item.product['category']?.toString() ?? 'Uncategorized') ==
                    category,
              )
              .length,
          coldStartProducts: 0,
        ),
    ],
    priorities: const <ReplenishmentPriority>[],
    totalProducts: page.totalCount,
    forecastedProducts: current.length,
    coldStartProducts: 0,
    models: const {},
    provenance: const {},
    reliabilityWarnings: const [],
    generatedAt: dates.isEmpty ? DateTime.now() : dates.last,
  );
}

List<ForecastSnapshotItem> _overviewUsableSavedItems(
  List<ForecastSnapshotItem> items,
) {
  final completed = items
      .where((item) => item.status == 'completed' && item.snapshot != null)
      .toList(growable: false);
  if (completed.isNotEmpty) return completed;
  return items
      .where((item) => item.status == 'stale' && item.snapshot != null)
      .toList(growable: false);
}

class _SnapshotOverviewDashboard extends StatelessWidget {
  const _SnapshotOverviewDashboard({
    required this.page,
    required this.selectedUnit,
    required this.selectedWindow,
    required this.onWindowChanged,
    required this.forecastControls,
    required this.onViewForecastAccuracy,
    required this.onSelectProduct,
  });

  final ForecastSnapshotPage page;
  final String? selectedUnit;
  final ForecastWindow selectedWindow;
  final ValueChanged<ForecastWindow> onWindowChanged;
  final Widget forecastControls;
  final VoidCallback onViewForecastAccuracy;
  final ValueChanged<String> onSelectProduct;

  @override
  Widget build(BuildContext context) {
    final current = page.items
        .where(
          (item) => item.status == 'completed' && item.forecastSummary != null,
        )
        .toList(growable: false);
    final units = current.map((item) => item.unit).toSet();
    final unit = selectedUnit ?? (units.length == 1 ? units.first : null);
    final compatible = unit == null
        ? const <ForecastSnapshotItem>[]
        : current.where((item) => item.unit == unit).toList(growable: false);
    final summaryKey = switch (selectedWindow) {
      ForecastWindow.today => 'first_day_demand',
      ForecastWindow.next7Days => 'next_7_day_demand',
      ForecastWindow.next28Days => 'next_28_day_demand',
    };
    final hasCompleteSummary =
        compatible.isNotEmpty &&
        compatible.every((item) => item.forecastSummary?[summaryKey] is num);
    final total = hasCompleteSummary
        ? compatible.fold<double>(
            0,
            (sum, item) =>
                sum + (item.forecastSummary![summaryKey] as num).toDouble(),
          )
        : null;
    final daily = _snapshotDailyPageSeries(compatible, selectedWindow.days);
    final actualTotals = <DateTime, double>{};
    final actualCoverage = <DateTime, int>{};
    for (final item in compatible) {
      for (final point
          in page.actualSalesByProduct[item.productId] ??
              const <ForecastDailyPoint>[]) {
        actualTotals.update(
          point.date,
          (value) => value + point.quantity,
          ifAbsent: () => point.quantity,
        );
      }
    }
    final actualDates = actualTotals.keys.toList()..sort();
    final actualDaily = [
      for (final date in actualDates)
        ForecastDailyPoint(date: date, quantity: actualTotals[date]!),
    ];
    final categories = <String, double>{};
    for (final item in compatible) {
      final demand = item.forecastSummary?['next_28_day_demand'];
      if (demand is! num) continue;
      final category = item.product['category']?.toString() ?? 'Uncategorized';
      categories[category] = (categories[category] ?? 0) + demand.toDouble();
    }
    final categoryRows = categories.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final coverage =
        '${current.length} current on this page · '
        '${page.totalCount} matching products · page ${page.page} of ${max(1, page.pageCount)}';
    final outlook = Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final heading = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Store demand outlook',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: _forecastInk,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    coverage,
                    style: const TextStyle(fontSize: 12, color: _forecastMuted),
                  ),
                ],
              );
              final selector = Wrap(
                spacing: 12,
                runSpacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _PeriodSelector(
                    selected: selectedWindow,
                    onChanged: onWindowChanged,
                  ),
                  forecastControls,
                ],
              );
              if (constraints.maxWidth < 730) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [heading, const SizedBox(height: 12), selector],
                );
              }
              return Row(
                children: [
                  Expanded(child: heading),
                  const SizedBox(width: 12),
                  selector,
                ],
              );
            },
          ),
          const SizedBox(height: 20),
          Text(
            'Expected demand · ${selectedWindow.label}',
            style: const TextStyle(fontSize: 13, color: _forecastMuted),
          ),
          const SizedBox(height: 4),
          Text(
            total == null ? 'Unavailable' : '${_quantity(total)} $unit',
            style: const TextStyle(
              fontSize: 34,
              fontWeight: FontWeight.w600,
              color: _forecastInk,
            ),
          ),
          const SizedBox(height: 5),
          Text(
            unit == null
                ? 'Choose one inventory unit to view compatible demand.'
                : 'Partial coverage: only current saved forecasts on this page are included.',
            style: const TextStyle(fontSize: 12, color: _forecastMuted),
          ),
          const SizedBox(height: 20),
          _OverviewForecastChart(
            forecastPoints: daily,
            actualPoints: actualDaily,
            unit: unit,
            includesSimulation: false,
            emptyMessage: compatible.isEmpty
                ? 'No current forecast is available for this inventory unit.'
                : 'Daily chart values are unavailable in the compact saved summaries.',
            onViewForecastAccuracy: onViewForecastAccuracy,
          ),
        ],
      ),
    );
    final priorities = Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Planning priorities',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: _forecastInk,
            ),
          ),
          const SizedBox(height: 7),
          const Text(
            'Open a product for current-stock restock guidance. Products without a saved forecast are not ranked.',
            style: TextStyle(fontSize: 12, color: _forecastMuted, height: 1.4),
          ),
          const SizedBox(height: 12),
          for (final item in page.items.take(5))
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(
                item.productName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                item.status == 'failed'
                    ? 'Previous attempt failed${item.job['safe_error_code'] == null ? '' : ' · ${item.job['safe_error_code']}'} · open product to check current identity'
                    : _snapshotStatusLabel(item.status),
              ),
              trailing: const Icon(LucideIcons.chevronRight, size: 16),
              onTap: () => onSelectProduct(item.productId),
            ),
        ],
      ),
    );
    final supporting = Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: _forecastLine),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Category outlook',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: _forecastInk,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                'Current forecasts on this page only',
                style: TextStyle(fontSize: 12, color: _forecastMuted),
              ),
              const SizedBox(height: 12),
              if (categoryRows.isEmpty)
                const Text(
                  'No compatible category forecasts are available.',
                  style: TextStyle(fontSize: 13, color: _forecastMuted),
                )
              else
                for (final row in categoryRows.take(5))
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            row.key,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Text('${_quantity(row.value)} $unit'),
                      ],
                    ),
                  ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: _forecastLine),
            borderRadius: BorderRadius.circular(12),
          ),
          child: const Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Sales evidence',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: _forecastInk,
                ),
              ),
              SizedBox(height: 8),
              Text(
                'Open Product Forecast for saved model and data-quality details. Summary pages do not contain historical sales records.',
                style: TextStyle(
                  fontSize: 12,
                  color: _forecastMuted,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
      ],
    );
    return Column(
      children: [
        outlook,
        const SizedBox(height: 24),
        LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth < 900) {
              return Column(
                children: [priorities, const SizedBox(height: 16), supporting],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 3, child: priorities),
                const SizedBox(width: 24),
                Expanded(flex: 2, child: supporting),
              ],
            );
          },
        ),
      ],
    );
  }
}

List<ForecastDailyPoint> _snapshotDailyPageSeries(
  List<ForecastSnapshotItem> items,
  int days,
) {
  if (items.isEmpty) return const <ForecastDailyPoint>[];
  final totals = <DateTime, double>{};
  for (final item in items) {
    final values = item.forecastSummary?['daily'];
    if (values is! List || values.length < days) {
      return const <ForecastDailyPoint>[];
    }
    for (final raw in values.take(days)) {
      if (raw is! Map || raw['quantity'] is! num) {
        return const <ForecastDailyPoint>[];
      }
      final date = DateTime.tryParse(raw['date']?.toString() ?? '');
      if (date == null) return const <ForecastDailyPoint>[];
      final day = DateTime.utc(date.year, date.month, date.day);
      totals[day] = (totals[day] ?? 0) + (raw['quantity'] as num).toDouble();
    }
  }
  final dates = totals.keys.toList()..sort();
  if (dates.length != days) return const <ForecastDailyPoint>[];
  return dates
      .map((date) => ForecastDailyPoint(date: date, quantity: totals[date]!))
      .toList(growable: false);
}

class _SnapshotOverviewRow extends StatelessWidget {
  const _SnapshotOverviewRow({
    required this.item,
    required this.onTap,
    required this.compact,
  });
  final ForecastSnapshotItem item;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final points = item.forecastPoints('requested');
    final total = points.fold<double>(
      0,
      (sum, point) => sum + ((point['quantity'] as num?)?.toDouble() ?? 0),
    );
    final demand28 =
        (item.forecastSummary?['next_28_day_demand'] as num?)?.toDouble() ??
        (points.isEmpty ? null : total);
    final jobStatus = item.job['status']?.toString();
    final status =
        item.status == 'stale' &&
            (jobStatus == 'queued' || jobStatus == 'running')
        ? 'Stale · update $jobStatus'
        : _snapshotStatusLabel(item.status);
    final saved = item.lastSavedRecommendation;
    final savedValue = saved == null
        ? 'Unavailable'
        : '${_quantity((saved['suggested_restock'] as num?)?.toDouble() ?? 0)} ${saved['unit'] ?? item.unit}';
    final product = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          item.productName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        Text(
          '${item.sku ?? 'No SKU'} · ${item.product['category'] ?? 'Uncategorized'}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12, color: _forecastMuted),
        ),
      ],
    );
    final statusValue = Text(
      status,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 12,
        color: item.status == 'completed'
            ? const Color(0xFF166534)
            : _forecastMuted,
      ),
    );
    return InkWell(
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 66),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: _forecastHairline)),
        ),
        child: compact
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(child: product),
                      const SizedBox(width: 8),
                      statusValue,
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'On hand: ${item.onHand == null ? 'Unavailable' : '${_quantity(item.onHand!)} ${item.unit}'}',
                          style: const TextStyle(
                            fontSize: 12,
                            color: _forecastBody,
                          ),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          '28-day demand: ${demand28 == null ? 'Unavailable' : '${_quantity(demand28)} ${item.unit}'}',
                          textAlign: TextAlign.right,
                          style: const TextStyle(
                            fontSize: 12,
                            color: _forecastBody,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (saved != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 5),
                      child: Text(
                        'Last saved suggestion: $savedValue · ${saved['saved_at']}',
                        style: const TextStyle(
                          fontSize: 11,
                          color: _forecastMuted,
                        ),
                      ),
                    ),
                ],
              )
            : Row(
                children: [
                  Expanded(flex: 4, child: product),
                  Expanded(
                    flex: 2,
                    child: Text(
                      item.onHand == null
                          ? '—'
                          : '${_quantity(item.onHand!)} ${item.unit}',
                      textAlign: TextAlign.right,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                  Expanded(
                    flex: 2,
                    child: Text(
                      demand28 == null
                          ? '—'
                          : '${_quantity(demand28)} ${item.unit}',
                      textAlign: TextAlign.right,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Expanded(
                    flex: 2,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          savedValue,
                          textAlign: TextAlign.right,
                          style: const TextStyle(fontSize: 12),
                        ),
                        if (saved != null)
                          Text(
                            'saved ${saved['saved_at']}',
                            textAlign: TextAlign.right,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 10,
                              color: _forecastMuted,
                            ),
                          ),
                      ],
                    ),
                  ),
                  Expanded(
                    flex: 2,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: statusValue,
                    ),
                  ),
                  const SizedBox(width: 12),
                  const Icon(
                    LucideIcons.chevronRight,
                    size: 16,
                    color: _forecastMuted,
                  ),
                ],
              ),
      ),
    );
  }
}

String _snapshotStatusLabel(String status) => switch (status) {
  'completed' => 'Current',
  'stale' => 'Stale snapshot',
  'queued' => 'Queued',
  'running' => 'Running',
  'failed' => 'Failed',
  'superseded' => 'Superseded',
  'cancelled' => 'Cancelled',
  _ => 'Not prepared',
};

class _SnapshotProductPanel extends StatelessWidget {
  const _SnapshotProductPanel({
    required this.item,
    required this.loading,
    required this.error,
    required this.selectedModel,
    required this.forecastControls,
    required this.selectedWindow,
    required this.onWindowChanged,
    required this.onRetry,
  });
  final ForecastSnapshotItem? item;
  final bool loading;
  final String? error;
  final String selectedModel;
  final Widget forecastControls;
  final ForecastWindow selectedWindow;
  final ValueChanged<ForecastWindow> onWindowChanged;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final value = item;
    if (loading && value == null)
      return const SizedBox(
        height: 300,
        child: Center(child: CircularProgressIndicator()),
      );
    if (error != null && value == null)
      return _MessageCard(
        icon: LucideIcons.cloudOff,
        title: 'Forecast snapshot unavailable',
        message: error!,
        actionLabel: onRetry == null ? null : 'Retry',
        onAction: onRetry,
      );
    if (value == null)
      return const _MessageCard(
        icon: LucideIcons.chartNoAxesCombined,
        title: 'Select a product',
        message: 'Choose a product to retrieve its saved forecast snapshot.',
      );
    final requested = value.forecastPoints('requested');
    final recommendation = value.forecastPoints('recommendation');
    final preliminary = value.forecastPoints('preliminary');
    if (value.snapshot == null || requested.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: Colors.white,
          border: Border.all(color: _forecastLine),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LayoutBuilder(
              builder: (context, constraints) {
                final title = Text(
                  value.productName,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                );
                if (constraints.maxWidth < 620) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      title,
                      const SizedBox(height: 12),
                      forecastControls,
                    ],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: title),
                    const SizedBox(width: 12),
                    forecastControls,
                  ],
                );
              },
            ),
            const SizedBox(height: 8),
            Text(
              'Forecast status: ${_snapshotStatusLabel(value.status)}',
              style: const TextStyle(color: _forecastMuted),
            ),
            const SizedBox(height: 10),
            Text(switch (value.status) {
              'queued' => 'This forecast is queued for background preparation.',
              'running' => 'A background worker is preparing this forecast.',
              'failed' =>
                'A previous forecast preparation failed${value.job['safe_error_code'] == null ? '' : ' (${value.job['safe_error_code']})'}. No forecast values are shown. Prepare forecast asks the server to check the current business date and model identity. The same terminal identity requires authorized operator recovery.',
              'stale' =>
                'A saved forecast exists, but its source inputs are no longer current.',
              _ =>
                'No saved forecast is available for ${_snapshotModelLabel(selectedModel)}. Opening this screen does not start model fitting.',
            }, style: const TextStyle(height: 1.45)),
            if (onRetry != null) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: onRetry,
                icon: const Icon(LucideIcons.refreshCw, size: 15),
                label: const Text('Refresh status'),
              ),
            ],
          ],
        ),
      );
    }
    final points = requested
        .map(
          (point) => ForecastDailyPoint(
            date: DateTime.parse(point['date'].toString()),
            quantity: (point['quantity'] as num).toDouble(),
          ),
        )
        .toList(growable: false);
    final snapshot = value.snapshot!;
    final requestedForecast = snapshot['requested_forecast'] is Map
        ? Map<String, dynamic>.from(snapshot['requested_forecast'] as Map)
        : const <String, dynamic>{};
    final producer = requestedForecast['producer'] is Map
        ? Map<String, dynamic>.from(requestedForecast['producer'] as Map)
        : const <String, dynamic>{};
    final requestedIdentity = snapshot['requested_model'] is Map
        ? Map<String, dynamic>.from(snapshot['requested_model'] as Map)
        : const <String, dynamic>{};
    final savedRecommendation = value.lastSavedRecommendation;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (value.status == 'stale')
          const _Notice(
            color: Colors.orange,
            icon: LucideIcons.refreshCw,
            text:
                'This saved forecast is stale. Its values remain visible with their stale status; do not treat them as current.',
          ),
        if (value.status == 'stale' &&
            (value.job['status'] == 'queued' ||
                value.job['status'] == 'running'))
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'A refreshed forecast is ${value.job['status']}.',
              style: const TextStyle(fontSize: 12, color: _forecastMuted),
            ),
          ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, constraints) {
            final productTitle = Text(
              '${value.productName} · ${value.unit}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            );
            if (constraints.maxWidth < 700) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  productTitle,
                  Align(
                    alignment: Alignment.centerRight,
                    child: forecastControls,
                  ),
                ],
              );
            }
            return Row(
              children: [
                Expanded(child: productTitle),
                forecastControls,
              ],
            );
          },
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            for (final entry in <(String, int)>[
              ('Today', 1),
              ('7-day', 7),
              ('28-day', 28),
            ])
              Expanded(
                child: _SnapshotMetric(
                  label: entry.$1,
                  value: _sumSnapshotPoints(points, entry.$2),
                  unit: value.unit,
                ),
              ),
          ],
        ),
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: _forecastLine),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Demand forecast',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                  Flexible(
                    child: Text(
                      '${_snapshotModelLabel(selectedModel)} · ${producer['model_name'] ?? 'producer unavailable'}',
                      textAlign: TextAlign.right,
                      style: const TextStyle(
                        fontSize: 11,
                        color: _forecastMuted,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth < 620) {
                      return SizedBox(
                        width: 190,
                        child: AppStyledDropdown<ForecastWindow>(
                          value: selectedWindow,
                          items: ForecastWindow.values
                              .map(
                                (window) => DropdownMenuItem(
                                  value: window,
                                  child: Text(window.label),
                                ),
                              )
                              .toList(growable: false),
                          onChanged: (window) {
                            if (window != null) onWindowChanged(window);
                          },
                        ),
                      );
                    }
                    return _PeriodSelector(
                      selected: selectedWindow,
                      onChanged: onWindowChanged,
                    );
                  },
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                height: 250,
                child: CustomPaint(
                  painter: _OverviewDemandChartPainter(
                    actualPoints: const [],
                    forecastPoints: points
                        .take(selectedWindow.days)
                        .toList(growable: false),
                  ),
                  child: const SizedBox.expand(),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'Forecast dates ${snapshot['forecast_start_date']} – ${snapshot['forecast_end_date']}; saved ${snapshot['created_at']}.',
                style: const TextStyle(fontSize: 12, color: _forecastMuted),
              ),
              const SizedBox(height: 4),
              Text(
                'Requested ${requestedIdentity['key'] ?? _snapshotModelLabel(selectedModel)} v${requestedIdentity['version'] ?? 'unavailable'} · ${snapshot['history_window_days'] ?? 'unavailable'}-day history · source ${snapshot['source_data_as_of'] ?? 'unavailable'}',
                style: const TextStyle(fontSize: 11, color: _forecastMuted),
              ),
              if (requestedForecast['fallback_reason'] != null &&
                  requestedForecast['fallback_reason']
                      .toString()
                      .isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  'Stored fallback: ${requestedForecast['fallback_reason']}',
                  style: const TextStyle(fontSize: 11, color: _forecastMuted),
                ),
              ],
            ],
          ),
        ),
        if (savedRecommendation != null) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border.all(color: _forecastLine),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              'Last saved restock suggestion: ${_quantity((savedRecommendation['suggested_restock'] as num?)?.toDouble() ?? 0)} ${savedRecommendation['unit'] ?? value.unit} · saved ${savedRecommendation['saved_at']}. This is historical recommendation data, not a recalculation against current stock.',
              style: const TextStyle(
                fontSize: 12,
                color: _forecastBody,
                height: 1.4,
              ),
            ),
          ),
        ],
        const SizedBox(height: 16),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _SnapshotRoleCard(
                title: 'Recommendation forecast',
                points: recommendation,
                unit: value.unit,
                producer: snapshot['recommendation_forecast'],
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _SnapshotRoleCard(
                title: 'Preliminary forecast',
                points: preliminary,
                unit: value.unit,
                producer: snapshot['preliminary_forecast'],
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: _forecastAccentSoft,
            borderRadius: BorderRadius.circular(10),
          ),
          child: const Text(
            'This immutable result stores demand forecasts. A current-stock restock recommendation must be evaluated against live inventory and policy inputs; the snapshot view does not recompute or substitute one.',
            style: TextStyle(fontSize: 13, height: 1.45, color: _forecastBody),
          ),
        ),
      ],
    );
  }
}

double _sumSnapshotPoints(List<ForecastDailyPoint> points, int days) =>
    points.take(days).fold<double>(0, (sum, point) => sum + point.quantity);
String _snapshotModelLabel(String model) =>
    model == 'calibrated_blend' ? 'Calibrated blend' : model;

class _SnapshotMetric extends StatelessWidget {
  const _SnapshotMetric({
    required this.label,
    required this.value,
    required this.unit,
  });
  final String label;
  final double value;
  final String unit;
  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(right: 8),
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _forecastLine),
      borderRadius: BorderRadius.circular(9),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 12, color: _forecastMuted),
        ),
        const SizedBox(height: 4),
        Text(
          '${_quantity(value)} $unit',
          style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
        ),
      ],
    ),
  );
}

class _SnapshotRoleCard extends StatelessWidget {
  const _SnapshotRoleCard({
    required this.title,
    required this.points,
    required this.unit,
    required this.producer,
  });
  final String title;
  final List<Map<String, dynamic>> points;
  final String unit;
  final Object? producer;
  @override
  Widget build(BuildContext context) {
    final total = points.fold<double>(
      0,
      (sum, point) => sum + ((point['quantity'] as num?)?.toDouble() ?? 0),
    );
    final metadata = producer is Map
        ? Map<String, dynamic>.from(producer as Map)
        : const <String, dynamic>{};
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          Text(
            points.isEmpty
                ? 'Unavailable in this result'
                : '${points.length} saved days · ${_quantity(total)} $unit',
            style: const TextStyle(color: _forecastBody),
          ),
          const SizedBox(height: 6),
          Text(
            'Produced by ${metadata['model_name'] ?? metadata['key'] ?? 'an unavailable model'}',
            style: const TextStyle(fontSize: 11, color: _forecastMuted),
          ),
        ],
      ),
    );
  }
}

// Read-only presentation adapter. All demand values come from the frozen API.
// No operational analysis, stock reads, or restock submissions originate here.
class _FrozenReceiptEvaluationPanel extends StatefulWidget {
  const _FrozenReceiptEvaluationPanel({
    super.key,
    required this.api,
    required this.jobsApi,
    required this.locationId,
    required this.products,
    required this.sessionToken,
    required this.view,
    required this.onViewAccuracy,
    required this.onViewProduct,
  });
  final FrozenReceiptEvaluationService api;
  final ForecastingApiService jobsApi;
  final String locationId;
  final List<InventoryItem> products;
  final String sessionToken;
  final _ForecastingView view;
  final VoidCallback onViewAccuracy;
  final VoidCallback onViewProduct;
  @override
  State<_FrozenReceiptEvaluationPanel> createState() =>
      _FrozenReceiptEvaluationPanelState();
}

class _FrozenReceiptEvaluationPanelState
    extends State<_FrozenReceiptEvaluationPanel> {
  static const _models = {
    'mean28',
    'lightgbm',
    'blend',
    'seasonal_experimental',
  };
  String _model = 'blend';
  String? _scope;
  String? _product;
  ForecastWindow _window = ForecastWindow.next28Days;
  _TrackingSection _trackingSection = _TrackingSection.accuracy;
  bool _accuracyAllProducts = true;
  Map<String, dynamic>? _data;
  String? _error;
  bool _busy = false;
  late final ForecastingApiService _cutoffJobs = _HistoricalCutoffJobsApi(
    widget.jobsApi,
  );
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _data = null;
    });
    try {
      final value = await widget.api.loadFrozenReceiptEvaluation(
        sessionToken: widget.sessionToken,
      );
      final records = (value['records'] as List)
          .map((r) => Map<String, dynamic>.from(r as Map))
          .toList();
      if (value['run_key'] != 'receipt-backtest-2026-10-27' ||
          value['prediction_sha256'] !=
              'e0d6373f0e424a310db11c97df5621557dced2bc53e4bd6dbccb4c57d9e050f0' ||
          records.length != 416)
        throw const FormatException('Frozen run mismatch');
      final ids = <String>{};
      final pairs = <String>{};
      for (final row in records) {
        final id = row['product_id'].toString();
        final model = row['model'].toString();
        final points = _monitoringDailyPoints(row, 'points');
        ids.add(id);
        if (!_models.contains(model) ||
            !pairs.add('$id|$model') ||
            points.length != 28 ||
            (row['unit']?.toString().trim().isEmpty ?? true) ||
            DateTime.tryParse(row['generated_at']?.toString() ?? '') == null) {
          throw const FormatException('Invalid frozen record');
        }
        for (var i = 0; i < 28; i++) {
          if (points[i].date !=
              DateTime.utc(2026, 10, 27).add(Duration(days: i))) {
            throw const FormatException('Invalid frozen date');
          }
        }
      }
      if (ids.length != 104)
        throw const FormatException('Frozen product scope mismatch');
      _validateActualEvidence(value, records);
      if (mounted) setState(() => _data = value);
    } catch (e) {
      if (mounted)
        setState(
          () => _error = e is ForecastApiException
              ? e.message
              : 'Frozen evaluation unavailable or invalid.',
        );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  List<Map<String, dynamic>> get _records =>
      ((_data?['records'] as List?) ?? [])
          .whereType<Map>()
          .map((r) => Map<String, dynamic>.from(r))
          .toList();
  Widget _method() => _ForecastMethodMenu(
    selectedModel: _model == 'blend' ? 'calibrated_blend' : _model,
    enabled: !_busy,
    footerText:
        'Frozen historical predictions only; operational restocking is disabled.',
    onSelected: (value) =>
        setState(() => _model = value == 'calibrated_blend' ? 'blend' : value),
  );
  void _chooseProduct(String id) => setState(() => _product = id);
  void _windowChanged(ForecastWindow value) => setState(() => _window = value);
  void _accuracy() {
    setState(() => _trackingSection = _TrackingSection.accuracy);
    widget.onViewAccuracy();
  }

  String _category(String id) =>
      widget.products
          .where((p) => p.id == id)
          .map((p) => p.category)
          .firstOrNull ??
      'Uncategorized';
  ForecastSnapshotItem _snapshot(Map<String, dynamic> row) {
    final id = row['product_id'].toString();
    final points = _monitoringDailyPoints(row, 'points');
    return ForecastSnapshotItem(
      status: 'completed',
      product: {
        'product_id': id,
        'location_id': widget.locationId,
        'name': row['name'],
        'sku': row['sku'],
        'unit': row['unit'],
        'category': _category(id),
      },
      job: {'status': row['job_status']},
      snapshot: {
        'created_at': row['generated_at'],
        'result_id': row['result_id'],
        'summary': {
          'daily': [
            for (final point in points)
              {
                'date': point.date.toIso8601String().substring(0, 10),
                'quantity': point.quantity,
              },
          ],
          'first_day_demand': points.first.quantity,
          'next_7_day_demand': points
              .take(7)
              .fold<double>(0, (a, p) => a + p.quantity),
          'next_28_day_demand': points.fold<double>(
            0,
            (a, p) => a + p.quantity,
          ),
        },
      },
    );
  }

  ForecastAnalysis _analysis(
    Map<String, dynamic> row,
    Map<String, dynamic> baseline,
  ) {
    final points = _monitoringDailyPoints(row, 'points');
    final unit = row['unit'].toString();
    final reason = row['fallback_reason']?.toString();
    final actual = row['actual_model'].toString();
    const stockWarning =
        'Full historical replenishment policy is not evaluated: supplier, reservation and restock-cycle evidence is unavailable.';
    PreliminaryRestockingInsight historicalInsight(
      Map<String, dynamic> source,
    ) {
      final evidence = _historicalStock(source);
      final stock = double.tryParse('${evidence?['stock_at_cutoff']}');
      final suggested = double.tryParse('${evidence?['suggested_restock']}');
      final predicted = double.tryParse('${evidence?['predicted_demand']}');
      final valid =
          evidence?['eligible'] == true &&
          stock != null &&
          stock.isFinite &&
          stock >= 0 &&
          suggested != null &&
          suggested.isFinite &&
          suggested >= 0 &&
          predicted != null &&
          predicted.isFinite &&
          predicted >= 0;
      return PreliminaryRestockingInsight(
        status: valid ? 'available' : 'unavailable',
        planningHorizonDays: 28,
        inventoryUnit: unit,
        formula: 'max(0, ceiling(predicted demand - reconstructed inventory))',
        forecastModel: source['actual_model'].toString(),
        forecastVersion: '1',
        usesExperimentalSeasonalForecast: false,
        assumptions: const [
          'Opening stock less recorded receipt sales; assumes no unrecorded movements.',
        ],
        limitations: valid
            ? const [
                'Reconstructed stock, not a verified physical count. Cold-start guidance only; no supplier-policy or restock-cycle calculation.',
              ]
            : const [
                'Historical stock could not be reconciled. No quantity is calculated.',
              ],
        requiresOwnerReview: true,
        incomingAndBackordersTreatedAsZero: false,
        reliabilityCode: valid ? 'provisional' : 'unavailable',
        availableInventory: valid ? stock : null,
        suggestedRestockQuantity: valid ? suggested : null,
        predictedDemand:
            predicted ??
            _monitoringDailyPoints(
              source,
              'points',
            ).fold<double>(0, (a, p) => a + p.quantity),
      );
    }

    return ForecastAnalysis(
      schemaVersion: 'frozen-receipt-evaluation-v1',
      dataAdapter: 'frozen_receipt_evaluation',
      synthetic: false,
      authorizedLocationId: widget.locationId,
      product: ForecastProductSummary(
        productId: row['product_id'].toString(),
        locationId: widget.locationId,
        name: row['name'].toString(),
        unit: unit,
        sku: row['sku']?.toString(),
      ),
      forecast: ForecastSummary(
        requestedModel: _model,
        model: actual,
        version: '1',
        provenance: 'reconstructed_receipts',
        generatedAt: DateTime.parse(row['generated_at'].toString()),
        sourceDataAsOf: DateTime.parse('2026-10-27T00:00:00+08:00'),
        periodStart: '2026-10-27',
        periodEnd: '2026-11-23',
        horizonDays: 28,
        unit: unit,
        totalQuantity: points.fold<double>(0, (a, p) => a + p.quantity),
        daily: points,
        isColdStart: true,
        zeroIsUnknownDemand: false,
        coldStartReason: 'insufficient_history',
        warnings: [
          'Only October 13–26 recorded receipts; stock availability is unknown.',
          if (reason != null)
            'Actual forecast producer: $actual; fallback: $reason.',
        ],
        isExperimental: false,
        experimentalFallbackReason: reason,
      ),
      preliminaryRestockingInsight: historicalInsight(baseline),
      selectedModelPreliminaryInsight: historicalInsight(row),
      recommendation: const RecommendationSummary(
        status: 'unavailable',
        policyType: 'not_evaluated',
        policyVersion: 'not_evaluated',
        policyMessage: stockWarning,
        humanApprovalRequired: true,
        approvedPurchaseDecision: false,
        purchaseOrderCreated: false,
        warnings: [stockWarning],
        explanations: [],
      ),
      actualSales: _actualFor(row),
      actualSalesError: _verifiedDays == 0
          ? 'Actual sales pending verified coverage.'
          : null,
    );
  }

  static int _days(Map<String, dynamic> value) {
    final evidence = value['historical_actuals_v1'];
    if (evidence == null) return 0; // Older server: no certified data.
    if (evidence is! Map ||
        evidence['run_key'] != value['run_key'] ||
        evidence['prediction_sha256'] != value['prediction_sha256'] ||
        !const [0, 14, 28].contains(evidence['verified_days'])) {
      throw const FormatException('Invalid historical coverage identity');
    }
    return (evidence['verified_days'] as num).toInt();
  }

  int get _verifiedDays => _data == null ? 0 : _days(_data!);
  static void _validateActualEvidence(
    Map<String, dynamic> value,
    List<Map<String, dynamic>> records,
  ) {
    final n = _days(value);
    if (n == 0) return;
    final e = value['historical_actuals_v1'] as Map;
    final coverage = e['coverage'];
    final actual = e['actual_by_product'];
    if (coverage is! List ||
        coverage.length != n ||
        actual is! Map ||
        actual.length != 104 ||
        DateTime.tryParse('${e['certified_at']}') == null) {
      throw const FormatException('Invalid certified actuals');
    }
    for (var i = 0; i < n; i++) {
      final day = DateTime.utc(2026, 10, 27).add(Duration(days: i));
      final c = coverage[i];
      if (c is! Map ||
          c['date'] != day.toIso8601String().substring(0, 10) ||
          c['receipt_count'] is! int ||
          (c['receipt_count'] as int) < 0 ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch('${c['receipt_sha256']}')) {
        throw const FormatException('Invalid certified date');
      }
    }
    for (final row in records.where((r) => r['model'] == 'mean28')) {
      final a = actual[row['product_id']];
      if (a is! Map ||
          a['unit'] != row['unit'] ||
          a['points'] is! List ||
          (a['points'] as List).length != n) {
        throw const FormatException('Invalid actual product scope');
      }
      final pts = _monitoringDailyPoints(
        Map<String, dynamic>.from(a),
        'points',
      );
      if (pts.length != n)
        throw const FormatException('Invalid actual quantities');
      for (var i = 0; i < n; i++) {
        if (pts[i].date != DateTime.utc(2026, 10, 27).add(Duration(days: i))) {
          throw const FormatException('Actual dates do not align');
        }
      }
    }
  }

  List<ForecastDailyPoint> _actualFor(Map<String, dynamic> row) {
    if (_verifiedDays == 0) return const [];
    final e = _data!['historical_actuals_v1'] as Map;
    final a = (e['actual_by_product'] as Map)[row['product_id']];
    if (a is! Map || a['unit'] != row['unit']) return const [];
    return _monitoringDailyPoints(Map<String, dynamic>.from(a), 'points');
  }

  // Pool errors only within the same unit. Aggregate in time before taking
  // absolute errors for weekly/period totals; never pool unlike units.
  List<ForecastPerformanceSummary> _accuracySummaries(
    List<Map<String, dynamic>> rows,
    int bucketDays,
  ) {
    final n = _verifiedDays;
    if (n == 0 || bucketDays > n || n % bucketDays != 0) return const [];
    final grouped = <String, List<Map<String, dynamic>>>{};
    for (final row in rows) {
      grouped
          .putIfAbsent(row['unit'].toString().trim().toLowerCase(), () => [])
          .add(row);
    }
    final result = <ForecastPerformanceSummary>[];
    for (final entry in grouped.entries) {
      var predicted = 0.0, actual = 0.0, absolute = 0.0, signed = 0.0;
      var count = 0, zeroCount = 0;
      for (final row in entry.value) {
        final f = _monitoringDailyPoints(row, 'points');
        final a = _actualFor(row);
        if (f.length != 28 || a.length != n)
          throw const FormatException('Incomplete comparison scope');
        for (var i = 0; i < n; i += bucketDays) {
          final fp = f
              .skip(i)
              .take(bucketDays)
              .fold<double>(0, (sum, p) => sum + p.quantity);
          final ap = a
              .skip(i)
              .take(bucketDays)
              .fold<double>(0, (sum, p) => sum + p.quantity);
          predicted += fp;
          actual += ap;
          absolute += (fp - ap).abs();
          signed += fp - ap;
          count++;
          if (ap == 0) zeroCount++;
        }
      }
      result.add(
        ForecastPerformanceSummary(
          inventoryUnit: entry.key,
          evaluationCount: count,
          zeroActualCount: zeroCount,
          predictedTotal: predicted,
          actualTotal: actual,
          absoluteErrorTotal: absolute,
          signedErrorTotal: signed,
          wape: actual > 0 ? 100 * absolute / actual : null,
          forecastBias: actual > 0 ? 100 * signed / actual : null,
        ),
      );
    }
    result.sort((a, b) => a.inventoryUnit.compareTo(b.inventoryUnit));
    return result;
  }

  Widget _accuracyResults(List<Map<String, dynamic>> rows, String id) {
    final n = _verifiedDays;
    if (n == 0)
      return const _TrackingForecastAccuracy(
        report: null,
        loading: false,
        error:
            'Pending verified actual sales coverage. WAPE and Bias are unavailable; missing receipts are not zero sales.',
      );
    final selected = _accuracyAllProducts
        ? rows
        : rows.where((r) => r['product_id'] == id).toList();
    Widget summary(String label, int bucket) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: _trackingInk,
          ),
        ),
        const SizedBox(height: 8),
        _TrackingAccuracyTableCard(
          child: _TrackingAccuracySummaryTable(
            summaries: _accuracySummaries(selected, bucket),
          ),
        ),
        const SizedBox(height: 16),
      ],
    );
    final through = DateTime.utc(
      2026,
      10,
      27,
    ).add(Duration(days: n - 1)).toIso8601String().substring(0, 10);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _TrackingInfoNotice(
          text:
              '${n == 28 ? "Final" : "Interim"} recorded-sales backtest · $n/28 certified days through $through. '
              'Forecasts use cold-start behavior. Stock availability is unknown; recorded sales may understate demand.',
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _method(),
            ChoiceChip(
              label: const Text('All frozen products'),
              selected: _accuracyAllProducts,
              onSelected: (_) => setState(() => _accuracyAllProducts = true),
            ),
            ChoiceChip(
              label: const Text('Selected product'),
              selected: !_accuracyAllProducts,
              onSelected: (_) => setState(() => _accuracyAllProducts = false),
            ),
          ],
        ),
        const SizedBox(height: 16),
        summary('Daily WAPE and Bias (product-day errors)', 1),
        summary(
          'Weekly WAPE and Bias (non-overlapping 7-day product totals)',
          7,
        ),
        summary(
          n == 28
              ? 'Final 28-day WAPE and Bias (product totals)'
              : 'Interim 14-day WAPE and Bias (product totals)',
          n,
        ),
        const Text(
          'WAPE = sum of absolute errors / sum of actual sales × 100. Bias = sum(forecast − actual) / sum(actual) × 100. '
          'Zero actual totals are unavailable, not 0% error. Eligible evaluations count product-period pairs. Different inventory units are reported separately. '
          'The overview chart scores the aggregate daily series, which can differ from pooled product-level WAPE.',
          style: TextStyle(fontSize: 12, color: _trackingMuted),
        ),
      ],
    );
  }

  Widget _picker(
    List<Map<String, dynamic>> rows,
    String id, {
    bool tracking = false,
  }) {
    final ids = rows.map((r) => r['product_id'].toString()).toSet();
    final catalog = widget.products
        .where((item) => ids.contains(item.id))
        .toList();
    if (catalog.length == ids.length) {
      return tracking
          ? _TrackingProductScopeMenu(
              items: catalog,
              selectedProductId: id,
              enabled: true,
              onSelected: _chooseProduct,
            )
          : _ProductPickerMenu(
              items: catalog,
              selectedProductId: id,
              enabled: true,
              onSelected: _chooseProduct,
            );
    }
    // A later catalog edit must not remove a frozen product from selection.
    return AppStyledDropdown<String>(
      value: id,
      items: [
        for (final row in rows)
          DropdownMenuItem(
            value: row['product_id'].toString(),
            child: Text(
              row['name'].toString(),
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: (v) {
        if (v != null) _chooseProduct(v);
      },
    );
  }

  Map<String, dynamic>? _historicalStock(Map<String, dynamic> row) {
    final evidence = _data?['historical_preliminary_v1'];
    if (evidence is! Map ||
        evidence['prediction_sha256'] != _data?['prediction_sha256'] ||
        evidence['cutoff'] != '2026-10-27' ||
        evidence['records'] is! Map)
      return null;
    final value = (evidence['records'] as Map)[row['result_id']?.toString()];
    if (value is! Map ||
        value['product_id'] != row['product_id'] ||
        value['unit'] != row['unit'] ||
        value['model'] != row['model'])
      return null;
    return Map<String, dynamic>.from(value);
  }

  StoreRestockPage? _historicalReviewPage() {
    final baseline = _records.where((r) => r['model'] == 'lightgbm').toList();
    if (baseline.length != 104 ||
        baseline.any((r) => _historicalStock(r) == null))
      return null;
    final items = <ReplenishmentPriority>[];
    var unavailable = 0;
    for (final row in baseline) {
      final e = _historicalStock(row)!;
      final qty = double.tryParse('${e['suggested_restock']}');
      if (e['eligible'] != true || qty == null || !qty.isFinite || qty < 0) {
        unavailable++;
        continue;
      }
      if (qty > 0)
        items.add(
          ReplenishmentPriority(
            productId: row['product_id'].toString(),
            productName: row['name'].toString(),
            sku: row['sku']?.toString() ?? '',
            category: _category(row['product_id'].toString()),
            status: 'needs_review',
            inventoryUnit: row['unit'].toString(),
            suggestedQuantity: qty,
          ),
        );
    }
    // Do not rank unlike inventory units by raw numeric quantities.
    items.sort(
      (a, b) =>
          a.productName.toLowerCase().compareTo(b.productName.toLowerCase()),
    );
    return StoreRestockPage(
      view: 'actionable',
      page: 1,
      pageCount: 1,
      totalProducts: baseline.length,
      totalCount: items.length,
      currentCount: baseline.length - unavailable,
      activeCount: baseline.length,
      missingCount: 0,
      staleCount: 0,
      unavailableCount: unavailable,
      items: items,
      unavailableItems: const [],
    );
  }

  Widget _overview(List<Map<String, dynamic>> rows) {
    final items = rows.map(_snapshot).toList(growable: false);
    final page = ForecastSnapshotPage(
      page: 1,
      pageSize: items.length,
      totalCount: items.length,
      pageCount: 1,
      items: items,
      actualSalesByProduct: {
        for (final row in rows) row['product_id'].toString(): _actualFor(row),
      },
      salesHistoryCoverage: {
        'available': true,
        'total': rows.length,
        'no_sales': 0,
        'limited': rows.length,
        'sufficient': 0,
        'not_evaluated': 0,
      },
    );
    final reviewPage = _historicalReviewPage();
    return ForecastOverviewDashboard(
      snapshot: _savedPortfolio(page),
      savedPage: page,
      historicalReadOnly: true,
      selectedModel: _model,
      restockPage: reviewPage,
      onShowSalesHistory: () => showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Historical training coverage'),
          content: Text(
            '${rows.length} frozen products had recorded sales in the October 13–26 training window. '
            'All have limited history for this backtest; this is not verified in-stock coverage. '
            '16 sold products are outside the frozen common scope. Evaluation days certified: $_verifiedDays/28.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Close'),
            ),
          ],
        ),
      ),
      restockError: reviewPage == null
          ? 'Reconstructed historical inventory has not been loaded.'
          : null,
      onShowRestockPriorities: reviewPage == null
          ? null
          : () => showDialog<void>(
              context: context,
              builder: (dialogContext) => AlertDialog(
                title: const Text('Historical preliminary shortfalls'),
                content: SizedBox(
                  width: 650,
                  height: 440,
                  child: ListView(
                    children: [
                      const Text(
                        'LightGBM selection (Mean28 fallback). Reconstructed inventory; review only, not operational orders.',
                      ),
                      for (final item in reviewPage.items)
                        ListTile(
                          title: Text(item.productName),
                          subtitle: Text(
                            'Preliminary shortfall: ${_quantity(item.suggestedQuantity ?? 0)} ${item.inventoryUnit}',
                          ),
                          onTap: () {
                            Navigator.of(dialogContext).pop();
                            _chooseProduct(item.productId);
                            widget.onViewProduct();
                          },
                        ),
                    ],
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(dialogContext).pop(),
                    child: const Text('Close'),
                  ),
                ],
              ),
            ),
      selectedScopeKey: _scope,
      onScopeChanged: (v) => setState(() => _scope = v),
      controls: _method(),
      selectedWindow: _window,
      onWindowChanged: _windowChanged,
      onViewForecastAccuracy: _accuracy,
      onSelectProduct: (id) {
        _chooseProduct(id);
        widget.onViewProduct();
      },
    );
  }

  Widget _productView(
    List<Map<String, dynamic>> rows,
    Map<String, dynamic> row,
  ) {
    final id = row['product_id'].toString();
    final baseline = _records.firstWhere(
      (r) => r['product_id'] == id && r['model'] == 'lightgbm',
    );
    final analysis = _analysis(row, baseline);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: _picker(rows, id)),
            const SizedBox(width: 12),
            if (MediaQuery.sizeOf(context).width >= 640) ...[
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  '${rows.indexOf(row) + 1} of ${rows.length}',
                  style: const TextStyle(fontSize: 12, color: _forecastMuted),
                ),
              ),
              const SizedBox(width: 8),
            ],
            _ProductStepButton(
              tooltip: 'Previous product',
              icon: LucideIcons.chevronLeft,
              onPressed: () {
                final i = rows.indexOf(row);
                if (i > 0) _chooseProduct(rows[i - 1]['product_id'].toString());
              },
            ),
            const SizedBox(width: 6),
            _ProductStepButton(
              tooltip: 'Next product',
              icon: LucideIcons.chevronRight,
              onPressed: () {
                final i = rows.indexOf(row);
                if (i + 1 < rows.length)
                  _chooseProduct(rows[i + 1]['product_id'].toString());
              },
            ),
            const SizedBox(width: 6),
            PopupMenuButton<String>(
              tooltip: 'Restocking inputs unavailable in historical mode',
              enabled: false,
              icon: const Icon(
                LucideIcons.ellipsis,
                size: 18,
                color: _forecastMuted,
              ),
              itemBuilder: (_) => const [
                PopupMenuItem(
                  value: 'inputs',
                  child: Text('Restocking inputs'),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            Text(
              _category(id),
              style: const TextStyle(fontSize: 14, color: _forecastMuted),
            ),
            const Text('·', style: TextStyle(color: _forecastFaint)),
            Text(
              row['sku']?.toString() ?? '',
              style: const TextStyle(fontSize: 14, color: _forecastMuted),
            ),
            const Text('·', style: TextStyle(color: _forecastFaint)),
            Text(
              'Sold in ${row['unit']}',
              style: const TextStyle(fontSize: 14, color: _forecastMuted),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _method(),
            const Text('Frozen forecast'),
            OutlinedButton.icon(
              onPressed: null,
              icon: const Icon(LucideIcons.refreshCw, size: 16),
              label: const Text('Prepare forecast'),
            ),
          ],
        ),
        const SizedBox(height: 24),
        ForecastAnalysisPanel(
          analysis: analysis,
          selectedWindow: _window,
          onWindowChanged: _windowChanged,
          onViewForecastAccuracy: _accuracy,
        ),
      ],
    );
  }

  Widget _tracking(List<Map<String, dynamic>> rows, String id) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _TrackingSectionSelector(
          value: _trackingSection,
          onChanged: (v) => setState(() => _trackingSection = v),
        ),
        const SizedBox(height: 16),
        if (_trackingSection == _TrackingSection.records) ...[
          _TrackingRestockRecords(
            hasProductSelection: true,
            productScope: _picker(rows, id, tracking: true),
            items: const [],
            loading: false,
            error:
                'Historical restock records are not evaluated in this demand-only backtest.',
            onReconcile: (_) {},
            mutatingRecommendationId: null,
          ),
          const SizedBox(height: 12),
          const _TrackingRestockTransparency(),
        ] else ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border.all(color: _trackingLine),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Align(
              alignment: Alignment.centerLeft,
              child: SizedBox(
                width: 280,
                child: _picker(rows, id, tracking: true),
              ),
            ),
          ),
          const SizedBox(height: 16),
          _accuracyResults(rows, id),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_busy)
      return const SizedBox(
        height: 360,
        child: Center(child: CircularProgressIndicator()),
      );
    if (_error != null)
      return _MessageCard(
        icon: LucideIcons.cloudOff,
        title: 'Historical evaluation unavailable',
        message: _error!,
        actionLabel: 'Try again',
        onAction: _load,
      );
    if (_data == null) return const SizedBox.shrink();
    final rows = _records.where((r) => r['model'] == _model).toList();
    if (rows.isEmpty) return const Text('No frozen model records.');
    final row = rows.firstWhere(
      (r) => r['product_id'] == _product,
      orElse: () => rows.first,
    );
    final fallback = rows.where((r) => r['fallback_reason'] != null).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Historical Backtest · Oct 27–Nov 23, 2026 · 104 products · 416 frozen results · Read-only',
          style: const TextStyle(fontSize: 12, color: _forecastMuted),
        ),
        Text(
          'Verified evaluation receipt coverage: $_verifiedDays/28 days. Generated November 29 using recorded October 13–26 receipts. '
          '${fallback > 0 ? "$fallback of 104 selected-model results used Mean28 fallback. " : "Mean28 baseline. "}'
          'Category labels use the current catalog; stock is reconstructed from opening balances and recorded sales, not verified physical stock.',
          style: const TextStyle(fontSize: 12, color: _forecastMuted),
        ),
        const SizedBox(height: 4),
        Align(
          alignment: Alignment.centerLeft,
          child: _ForecastDefinition(
            label: 'Frozen evaluation evidence',
            definition:
                'Training SHA-256: ${_data!['training_sha256']}\nPrediction SHA-256: ${_data!['prediction_sha256']}\nFrozen at: ${_data!['frozen_at']} · 16 products excluded.',
          ),
        ),
        const SizedBox(height: 12),
        switch (widget.view) {
          _ForecastingView.overview => _overview(rows),
          _ForecastingView.product => _productView(rows, row),
          _ForecastingView.tracking => _tracking(
            rows,
            row['product_id'].toString(),
          ),
          _ForecastingView.jobs => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'All jobs for the October 27 cutoff (including excluded or superseded attempts). Request and completion dates are actual execution dates.',
                style: TextStyle(fontSize: 12, color: _forecastMuted),
              ),
              const SizedBox(height: 12),
              ForecastJobsView(
                key: const ValueKey('historical-cutoff-jobs'),
                api: _cutoffJobs,
                sessionToken: widget.sessionToken,
                active: true,
              ),
            ],
          ),
        },
      ],
    );
  }
}

// Only the read-only job-list method is exposed. The server enforces Admin/location scope.
class _HistoricalCutoffJobsApi implements ForecastingApiService {
  const _HistoricalCutoffJobsApi(this.delegate);
  final ForecastingApiService delegate;
  @override
  Future<ForecastJobsPage> loadForecastJobs({
    required String sessionToken,
    required int page,
    required int pageSize,
    required bool latestOnly,
    String? search,
    String? model,
    String? status,
    String? fromDate,
    String? toDate,
  }) => delegate.loadForecastJobs(
    sessionToken: sessionToken,
    page: page,
    pageSize: pageSize,
    latestOnly: latestOnly,
    search: search,
    model: model,
    status: status,
    fromDate: '2026-10-27',
    toDate: '2026-10-27',
  );
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Historical mode is read-only');
}

class _HistoricalSimulationDialog extends StatefulWidget {
  const _HistoricalSimulationDialog({
    required this.products,
    required this.api,
    required this.sessionToken,
  });
  final List<InventoryItem> products;
  final HistoricalForecastService api;
  final String sessionToken;
  @override
  State<_HistoricalSimulationDialog> createState() =>
      _HistoricalSimulationDialogState();
}

class _HistoricalSimulationDialogState
    extends State<_HistoricalSimulationDialog> {
  late String _productId = widget.products.first.id;
  String _model = 'lightgbm';
  final _cutoff = TextEditingController(text: '2026-11-01');
  final _through = TextEditingController(text: '2026-11-20');
  bool _busy = false;
  String? _error;
  Map<String, dynamic>? _result;
  Future<void> _run() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _result = null;
    });
    try {
      final result = await widget.api.loadHistoricalSimulation(
        productId: _productId,
        sessionToken: widget.sessionToken,
        model: _model,
        cutoff: _cutoff.text.trim(),
        actualThrough: _through.text.trim(),
      );
      if (mounted) setState(() => _result = result);
    } catch (error) {
      if (mounted)
        setState(
          () => _error = error is ForecastApiException
              ? error.message
              : 'Historical simulation unavailable.',
        );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _cutoff.dispose();
    _through.dispose();
    super.dispose();
  }

  List<ForecastDailyPoint> _points(String key) =>
      ((_result?[key] as List?) ?? [])
          .whereType<Map>()
          .map(
            (row) =>
                ForecastDailyPoint.fromJson(Map<String, dynamic>.from(row)),
          )
          .toList();
  @override
  Widget build(BuildContext context) => Dialog(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 850),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'Historical Simulation',
                    style: TextStyle(fontSize: 20),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            const Text(
              'Read-only replay using Mean28 or LightGBM. Training ends the day before the cutoff. Results are not operational forecasts.',
            ),
            AppStyledDropdown<String>(
              value: _productId,
              items: widget.products
                  .map(
                    (p) => DropdownMenuItem(
                      value: p.id,
                      child: Text(p.name, overflow: TextOverflow.ellipsis),
                    ),
                  )
                  .toList(),
              onChanged: _busy
                  ? null
                  : (value) => setState(() {
                      _productId = value!;
                      _result = null;
                    }),
            ),
            AppStyledDropdown<String>(
              value: _model,
              items: const [
                DropdownMenuItem(value: 'lightgbm', child: Text('LightGBM')),
                DropdownMenuItem(value: 'mean28', child: Text('Mean28')),
              ],
              onChanged: _busy
                  ? null
                  : (value) => setState(() {
                      _model = value!;
                      _result = null;
                    }),
            ),
            TextField(
              controller: _cutoff,
              enabled: !_busy,
              onChanged: (_) => setState(() => _result = null),
              decoration: const InputDecoration(
                labelText: 'Forecast cutoff (YYYY-MM-DD)',
              ),
            ),
            TextField(
              controller: _through,
              enabled: !_busy,
              onChanged: (_) => setState(() => _result = null),
              decoration: const InputDecoration(
                labelText: 'Compare actual sales through (YYYY-MM-DD)',
              ),
            ),
            TextButton(
              onPressed: _busy ? null : _run,
              child: Text(_busy ? 'Calculating…' : 'Run Historical Simulation'),
            ),
            if (_error != null)
              Text(_error!, style: const TextStyle(color: Colors.red)),
            if (_result != null) ...[
              Text(
                'Training ends ${_result!['training_end']} · actual model ${_result!['model']}',
              ),
              _OverviewForecastChart(
                actualPoints: _points('actual_sales'),
                forecastPoints: _points('forecast'),
                unit: _result!['unit']?.toString(),
                includesSimulation: true,
                emptyMessage: 'No usable historical comparison is available.',
              ),
              Text(_result!['limitation']?.toString() ?? ''),
            ],
          ],
        ),
      ),
    ),
  );
}

class ForecastOverviewDashboard extends StatelessWidget {
  const ForecastOverviewDashboard({
    super.key,
    required this.snapshot,
    required this.selectedWindow,
    required this.onWindowChanged,
    this.historicalReadOnly = false,
    this.restockPage,
    this.restockLoading = false,
    this.restockError,
    this.onShowRestockPriorities,
    this.onShowRestockGuide,
    this.onSelectRestockProduct,
    this.onShowSalesHistory,
    this.controls,
    this.savedPage,
    this.monitoringCycles = const {},
    this.monitoringLoading = false,
    this.monitoringError,
    this.selectedModel,
    this.analyses = const <String, ForecastAnalysis>{},
    this.products = const <InventoryItem>[],
    this.selectedScopeKey,
    this.onScopeChanged,
    this.loading = false,
    this.stale = false,
    this.error,
    this.requestWarnings = const [],
    this.onRetry,
    this.onSelectProduct,
    this.onViewForecastAccuracy,
  });

  final PortfolioForecastSnapshot? snapshot;
  final bool historicalReadOnly;
  final StoreRestockPage? restockPage;
  final bool restockLoading;
  final String? restockError;
  final VoidCallback? onShowRestockPriorities;
  final VoidCallback? onShowRestockGuide;
  final ValueChanged<String>? onSelectRestockProduct;
  final VoidCallback? onShowSalesHistory;
  final Map<String, ForecastAnalysis> analyses;
  final List<InventoryItem> products;
  final String? selectedScopeKey;
  final ValueChanged<String>? onScopeChanged;
  final Widget? controls;
  final ForecastSnapshotPage? savedPage;
  final Map<String, Map<String, dynamic>> monitoringCycles;
  final bool monitoringLoading;
  final String? monitoringError;
  final String? selectedModel;
  final ForecastWindow selectedWindow;
  final ValueChanged<ForecastWindow> onWindowChanged;
  final bool loading;
  final bool stale;
  final String? error;
  final List<String> requestWarnings;
  final VoidCallback? onRetry;
  final ValueChanged<String>? onSelectProduct;
  final VoidCallback? onViewForecastAccuracy;

  @override
  Widget build(BuildContext context) {
    if (loading && snapshot == null) {
      return const SizedBox(
        key: Key('forecast-overview-loading'),
        height: 360,
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (error != null && snapshot == null) {
      return _MessageCard(
        icon: LucideIcons.cloudOff,
        title: 'Store demand outlook unavailable',
        message: error!,
        actionLabel: onRetry == null ? null : 'Try again',
        onAction: onRetry,
      );
    }
    final value = snapshot;
    if (value == null) {
      return const _MessageCard(
        icon: LucideIcons.chartNoAxesCombined,
        title: 'Store demand outlook unavailable',
        message: 'No product forecasts are available yet.',
      );
    }

    return Column(
      key: const Key('forecast-overview-dashboard'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (stale)
          const Align(
            alignment: Alignment.centerLeft,
            child: _ForecastDefinition(
              label: 'Outdated forecast information',
              definition:
                  'Some saved forecasts may be outdated. Charts retain their original forecast dates and should not be interpreted as current store-wide demand estimates.',
              iconOnly: true,
            ),
          ),
        if (error != null)
          _Notice(
            color: Colors.red,
            icon: LucideIcons.triangleAlert,
            text: error!,
          ),
        if (requestWarnings.isNotEmpty)
          _Notice(
            color: Colors.orange,
            icon: LucideIcons.circleAlert,
            text:
                '${requestWarnings.length} product forecast(s) were unavailable. Totals include successful responses only.',
          ),
        _StoreOutlookCard(
          historicalReadOnly: historicalReadOnly,
          analyses: analyses,
          savedPage: savedPage,
          monitoringCycles: monitoringCycles,
          monitoringLoading: monitoringLoading,
          monitoringError: monitoringError,
          selectedModel: selectedModel,
          products: products,
          selectedScopeKey: selectedScopeKey,
          onScopeChanged: onScopeChanged,
          selectedWindow: selectedWindow,
          onWindowChanged: onWindowChanged,
          controls: controls,
          onViewForecastAccuracy: onViewForecastAccuracy,
        ),
        const SizedBox(height: 24),
        LayoutBuilder(
          builder: (context, constraints) {
            final availableScopes = savedPage == null
                ? _buildOverviewScopes(products, analyses)
                : _savedScopes(savedPage!, products);
            final selectedScope =
                availableScopes
                    .where((scope) => scope.key == selectedScopeKey)
                    .firstOrNull ??
                availableScopes.firstOrNull;
            final priorities = _PlanningPriorityCard(
              historicalReadOnly: historicalReadOnly,
              restockPage: savedPage == null ? null : restockPage,
              loading: savedPage != null && restockLoading,
              error: savedPage == null ? null : restockError,
              onShowAll: onShowRestockPriorities,
              onShowGuide: onShowRestockGuide,
              scopeLabel: selectedScopeKey == null
                  ? 'Entire store'
                  : selectedScope?.label ?? 'Selected scope',
              unavailable: savedPage != null && restockPage == null,
              priorities: savedPage == null
                  ? value.priorities
                        .where(
                          (item) =>
                              selectedScope == null ||
                              selectedScope.productIds.contains(item.productId),
                        )
                        .toList(growable: false)
                  : restockPage?.items ?? const <ReplenishmentPriority>[],
              onSelectProduct: onSelectRestockProduct ?? onSelectProduct,
            );
            final supporting = Column(
              children: [
                _CategoryOutlookCard(snapshot: value, window: selectedWindow),
                const SizedBox(height: 16),
                // FORECAST_OVERVIEW_DEMO: demo-only placeholder; live card is kept.
                if (_forecastOverviewDemoEnabled && !historicalReadOnly)
                  const _DemoSalesHistoryCoverageCard()
                else
                  _CompactSalesEvidenceCard(
                    savedCoverage: savedPage?.salesHistoryCoverage,
                    onViewBreakdown: onShowSalesHistory,
                  ),
              ],
            );
            if (constraints.maxWidth < 900) {
              return Column(
                children: [priorities, const SizedBox(height: 16), supporting],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 3, child: priorities),
                const SizedBox(width: 24),
                Expanded(flex: 2, child: supporting),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _StoreOutlookCard extends StatelessWidget {
  const _StoreOutlookCard({
    this.historicalReadOnly = false,
    required this.analyses,
    required this.products,
    required this.selectedWindow,
    required this.onWindowChanged,
    this.selectedScopeKey,
    this.onScopeChanged,
    this.controls,
    this.savedPage,
    this.monitoringCycles = const {},
    this.monitoringLoading = false,
    this.monitoringError,
    this.selectedModel,
    this.onViewForecastAccuracy,
  });

  final bool historicalReadOnly;
  final Map<String, ForecastAnalysis> analyses;
  final List<InventoryItem> products;
  final ForecastWindow selectedWindow;
  final ValueChanged<ForecastWindow> onWindowChanged;
  final String? selectedScopeKey;
  final ValueChanged<String>? onScopeChanged;
  final Widget? controls;
  final ForecastSnapshotPage? savedPage;
  final Map<String, Map<String, dynamic>> monitoringCycles;
  final bool monitoringLoading;
  final String? monitoringError;
  final String? selectedModel;
  final VoidCallback? onViewForecastAccuracy;

  @override
  Widget build(BuildContext context) {
    final scopes = savedPage == null
        ? _buildOverviewScopes(products, analyses)
        : _savedScopes(savedPage!, products);
    final selected = scopes.cast<_OverviewScope?>().firstWhere(
      (scope) => scope?.key == selectedScopeKey,
      orElse: () {
        if (savedPage != null) {
          for (final scope in scopes) {
            if (scope.kind == _OverviewScopeKind.unit &&
                savedPage!.items.any(
                  (item) =>
                      scope.productIds.contains(item.productId) &&
                      item.status == 'completed',
                )) {
              return scope;
            }
          }
        }
        return scopes.isEmpty ? null : scopes.first;
      },
    );
    final scopeRows = savedPage == null || selected == null
        ? const <ForecastSnapshotItem>[]
        : savedPage!.items
              .where((item) => selected.productIds.contains(item.productId))
              .toList(growable: false);
    final usableRows = _overviewUsableSavedItems(scopeRows);
    final compatibleRows = savedPage == null || selected?.unit == null
        ? usableRows
        : usableRows
              .where(
                (row) =>
                    row.product['unit']?.toString().trim().toLowerCase() ==
                    selected!.unit.trim().toLowerCase(),
              )
              .toList(growable: false);
    String? firstSavedDate(ForecastSnapshotItem row) {
      final daily = row.forecastSummary?['daily'];
      return daily is List && daily.isNotEmpty && daily.first is Map
          ? (daily.first as Map)['date']?.toString()
          : null;
    }

    final cohortDates =
        compatibleRows.map(firstSavedDate).whereType<String>().toList()..sort();
    final cohortStart = cohortDates.isEmpty ? null : cohortDates.last;
    final cohortRows = cohortStart == null
        ? const <ForecastSnapshotItem>[]
        : compatibleRows
              .where((row) => firstSavedDate(row) == cohortStart)
              .toList(growable: false);
    final points = selected == null
        ? const <ForecastDailyPoint>[]
        : savedPage == null
        ? _overviewSeries(selected, analyses, selectedWindow.days)
        : _snapshotDailyPageSeries(cohortRows, selectedWindow.days);
    final total = points.fold<double>(0, (sum, point) => sum + point.quantity);
    final historicalActual = <ForecastDailyPoint>[];
    if (historicalReadOnly && savedPage != null && cohortRows.isNotEmpty) {
      for (final point in points) {
        var sum = 0.0;
        var complete = true;
        for (final row in cohortRows) {
          final observed = savedPage!.actualSalesByProduct[row.productId]
              ?.where((a) => _businessDate(a.date) == _businessDate(point.date))
              .firstOrNull;
          if (observed == null) {
            complete = false;
            break;
          }
          sum += observed.quantity;
        }
        if (complete)
          historicalActual.add(
            ForecastDailyPoint(date: point.date, quantity: sum),
          );
      }
    }
    if (_forecastOverviewTrace &&
        ForecastingPerformanceDiagnostics.enabled &&
        savedPage != null) {
      final itemDetails = scopeRows
          .map((item) {
            final summary = item.forecastSummary;
            final daily = summary?['daily'];
            final firstDate =
                daily is List && daily.isNotEmpty && daily.first is Map
                ? (daily.first as Map)['date']
                : null;
            final lastDate =
                daily is List && daily.isNotEmpty && daily.last is Map
                ? (daily.last as Map)['date']
                : null;
            return '${item.productId}:${item.status}:summary=${summary != null}:'
                'daily=${daily is List ? daily.length : 0}:'
                'first=$firstDate:last=$lastDate:'
                'seven=${summary?['next_7_day_demand']}:'
                'twenty_eight=${summary?['next_28_day_demand']}';
          })
          .join(',');
      ForecastingPerformanceDiagnostics.event(
        'snapshot.overview.aggregate',
        ForecastingPerformanceDiagnostics.newOperationId('overview-aggregate'),
        'model=$selectedModel page=${savedPage!.page} unit=${selected?.unit} '
            'requested_scope=$selectedScopeKey selected_scope=${selected?.key} '
            'scope_type=${selected?.kind.name} window=${selectedWindow.days} '
            'page_ids=${savedPage!.items.map((item) => item.productId).join(',')} '
            'scope_ids=${selected?.productIds.join(',')} '
            'retained_ids=${usableRows.map((item) => item.productId).join(',')} '
            'matching=[$itemDetails] points=${points.length} total=$total',
      );
    }
    final selectedAnalyses = selected == null
        ? const <ForecastAnalysis>[]
        : selected.productIds
              .map((id) => analyses[id])
              .whereType<ForecastAnalysis>()
              .toList(growable: false);
    final monitoringGroups = <String, List<Map<String, dynamic>>>{};
    if (selected != null) {
      for (final productId in selected.productIds.toSet()) {
        final cycle = monitoringCycles[productId];
        if (cycle == null ||
            cycle['inventory_unit']?.toString().trim().toLowerCase() !=
                selected.unit.trim().toLowerCase())
          continue;
        final key =
            '${cycle['forecast_start_date']}|${cycle['forecast_end_date']}|${cycle['model_version']}';
        monitoringGroups.putIfAbsent(key, () => []).add(cycle);
      }
    }
    final monitoringCohorts = monitoringGroups.entries.toList()
      ..sort((a, b) {
        final count = b.value.length.compareTo(a.value.length);
        return count != 0 ? count : a.key.compareTo(b.key);
      });
    final monitored = monitoringCohorts.isEmpty
        ? const <Map<String, dynamic>>[]
        : monitoringCohorts.first.value;
    final monitoredForecastTotals = <DateTime, double>{};
    final monitoredActualTotals = <DateTime, double>{};
    final monitoredActualCounts = <DateTime, int>{};
    for (final cycle in monitored) {
      for (final point in _monitoringDailyPoints(cycle, 'points')) {
        monitoredForecastTotals.update(
          point.date,
          (sum) => sum + point.quantity,
          ifAbsent: () => point.quantity,
        );
      }
      if (cycle['actual_sales_error'] != null) continue;
      for (final point in _monitoringDailyPoints(cycle, 'actual_sales')) {
        monitoredActualTotals.update(
          point.date,
          (sum) => sum + point.quantity,
          ifAbsent: () => point.quantity,
        );
        monitoredActualCounts.update(
          point.date,
          (count) => count + 1,
          ifAbsent: () => 1,
        );
      }
    }
    final monitoredForecastDates = monitoredForecastTotals.keys.toList()
      ..sort();
    final monitoredActualDates =
        monitoredActualTotals.keys
            .where((date) => monitoredActualCounts[date] == monitored.length)
            .toList()
          ..sort();
    final monitoredForecastPoints = [
      for (final date in monitoredForecastDates)
        ForecastDailyPoint(
          date: date,
          quantity: monitoredForecastTotals[date]!,
        ),
    ];
    final monitoredActualPoints = [
      for (final date in monitoredActualDates)
        ForecastDailyPoint(date: date, quantity: monitoredActualTotals[date]!),
    ];
    final includesSimulation =
        monitored.any(
          (cycle) => cycle['actual_sales_classification'] == 'simulation',
        ) ||
        (savedPage != null
            ? scopeRows.any(
                (row) =>
                    row.product['sku']?.toString().startsWith('SIM-') ?? false,
              )
            : selectedAnalyses.any(
                (analysis) =>
                    analysis.synthetic ||
                    (analysis.product.sku?.startsWith('SIM-') ?? false),
              ));
    final monitoringModelLabel = monitored.isEmpty
        ? ''
        : _snapshotModelLabel(monitored.first['model_key']?.toString() ?? '');
    final seasonalFallbackCount = monitored
        .where(
          (cycle) =>
              cycle['model_key'] == 'seasonal_experimental' &&
              cycle['effective_model_key'] == 'lightgbm',
        )
        .length;
    final visibleModelLabel = seasonalFallbackCount == 0
        ? monitoringModelLabel
        : seasonalFallbackCount == monitored.length
        ? '$monitoringModelLabel (LightGBM fallback)'
        : '$monitoringModelLabel ($seasonalFallbackCount LightGBM fallback, '
              '${monitored.length - seasonalFallbackCount} native)';
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final horizon = _PeriodSelector(
                selected: selectedWindow,
                onChanged: onWindowChanged,
                includeToday: false,
              );
              final scope = _OverviewScopeSelector(
                scopes: scopes,
                selected: selected,
                onSelected: onScopeChanged,
              );
              final compactScope = SizedBox(
                width: min(220.0, constraints.maxWidth),
                child: scope,
              );
              if (constraints.maxWidth < 760) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    compactScope,
                    const SizedBox(height: 12),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: horizon,
                    ),
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [compactScope, const SizedBox(width: 16), horizon],
              );
            },
          ),
          const SizedBox(height: 20),
          LayoutBuilder(
            builder: (context, constraints) {
              final headline = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${historicalReadOnly ? 'Historical expected demand' : 'Operational expected demand${savedPage == null ? '' : ' on this page'}'} · ${selectedWindow == ForecastWindow.next7Days ? 'Short-term (7 days)' : 'Planning (28 days)'}',
                    style: const TextStyle(fontSize: 13, color: _forecastMuted),
                  ),
                  const SizedBox(height: 4),
                  Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: selected == null || points.isEmpty
                              ? '—'
                              : _overviewQuantity(total, selected.unit),
                          style: const TextStyle(
                            fontSize: 36,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -1,
                            color: _forecastInk,
                          ),
                        ),
                        if (selected != null)
                          TextSpan(
                            text: ' ${selected.unit}',
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w500,
                              color: _forecastMuted,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              );
              if (constraints.maxWidth < 660 || controls == null) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    headline,
                    if (controls != null) ...[
                      const SizedBox(height: 12),
                      controls!,
                    ],
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(child: headline),
                  const SizedBox(width: 16),
                  controls!,
                ],
              );
            },
          ),
          const SizedBox(height: 20),
          if (monitored.isNotEmpty) ...[
            Text(
              '${monitored.first['cycle_status'] == 'completed' ? 'Historical monitoring period' : 'Fixed monitoring period'} ${monitored.first['forecast_start_date']}–${monitored.first['forecast_end_date']} · '
              '$visibleModelLabel '
              'v${monitored.first['model_version']} · Day ${monitored.first['day_of_cycle']} of 28 · '
              '${monitored.first['days_remaining']} days remaining · '
              '${monitored.first['cycle_status'] == 'completed' ? 'Completed · Historical evaluation' : 'In Progress'} · '
              '${monitored.length} of ${selected?.productIds.toSet().length ?? 0} '
              'scoped products. Only matching dates, model version, and ${selected?.unit ?? 'compatible'} units are combined.',
              style: const TextStyle(fontSize: 11, color: _forecastMuted),
            ),
            const SizedBox(height: 8),
          ],
          if (monitoringError != null)
            Text(
              monitoringError!,
              style: const TextStyle(fontSize: 12, color: Colors.red),
            ),
          if (monitored.any((cycle) => cycle['actual_sales_error'] != null))
            const Text(
              'Actual sales are unavailable for part of this cohort; no incomplete aggregate is plotted.',
              style: TextStyle(fontSize: 12, color: Colors.orange),
            ),
          if (monitoringLoading && monitored.isEmpty)
            const Center(child: CircularProgressIndicator()),
          _OverviewForecastChart(
            key: const Key('forecast-primary-demand-chart'),
            forecastPoints: historicalReadOnly
                ? points
                : monitoredForecastPoints,
            actualPoints: historicalReadOnly
                ? historicalActual
                : monitoredActualPoints,
            actualLabel: historicalReadOnly ? 'Recorded sales' : 'Actual sales',
            showMonitoringMetrics: true,
            monitoringMetrics: _calculateMonitoringMetrics(
              monitored,
              monitored.isEmpty
                  ? null
                  : DateTime.tryParse(
                      monitored.first['as_of_business_date']?.toString() ?? '',
                    ),
            ),
            unit: selected?.unit,
            includesSimulation: includesSimulation,
            onViewForecastAccuracy: onViewForecastAccuracy,
            today: monitored.isEmpty
                ? null
                : DateTime.tryParse(
                    monitored.first['as_of_business_date']?.toString() ?? '',
                  ),
            emptyMessage: historicalReadOnly
                ? 'No frozen forecast for this scope.'
                : selected == null
                ? 'No compatible monitoring scope is available.'
                : 'No matching saved 28-day monitoring cycle is available for this scope.',
          ),
          if (monitored.any(
            (cycle) => cycle['actual_sales_cache_note'] != null,
          ))
            const Text(
              'Showing previously verified historical sales while a fresh read is unavailable.',
              style: TextStyle(fontSize: 11, color: _forecastMuted),
            ),
        ],
      ),
    );
  }
}

class _SalesEvidenceCard extends StatefulWidget {
  const _SalesEvidenceCard({
    required this.analyses,
    required this.products,
    this.evidenceAvailable = true,
    this.savedCoverage,
  });

  final Map<String, dynamic>? savedCoverage;

  final bool evidenceAvailable;

  final List<ForecastAnalysis> analyses;
  final List<InventoryItem> products;

  @override
  State<_SalesEvidenceCard> createState() => _SalesEvidenceCardState();
}

class _SalesEvidenceCardState extends State<_SalesEvidenceCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final coverage = widget.savedCoverage;
    if (coverage != null &&
        coverage['available'] == true &&
        const [
          'total',
          'no_sales',
          'limited',
          'sufficient',
          'not_evaluated',
        ].every((key) => coverage[key] is num)) {
      final unevaluated = (coverage['not_evaluated'] as num).toInt();
      final noSales = (coverage['no_sales'] as num).toInt();
      return Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: Colors.white,
          border: Border.all(color: _forecastLine),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Sales History Coverage',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              '$noSales no recorded sales · ${coverage['limited']} limited history · '
              '${coverage['sufficient']} sufficient history · $unevaluated not evaluated',
              style: const TextStyle(fontSize: 12, color: _forecastMuted),
            ),
            if (noSales == 0 &&
                unevaluated == 0 &&
                (coverage['total'] as num) > 0)
              const Text('All products have recorded sales.'),
            const SizedBox(height: 6),
            const Text(
              'Across the selected scope and frozen historical window, excluding today. Completed-sales evidence establishes no-sales counts; current saved metadata establishes model eligibility. Incomplete evidence remains not evaluated.',
              style: TextStyle(fontSize: 11, color: _forecastMuted),
            ),
          ],
        ),
      );
    }
    final productsById = {
      for (final product in widget.products) product.id: product,
    };
    final scopedAnalyses = widget.analyses
        .where(
          (analysis) => productsById.containsKey(analysis.product.productId),
        )
        .toList(growable: false);
    final noRecordedSales =
        scopedAnalyses
            .where(
              (analysis) =>
                  analysis.forecast.isColdStart &&
                  analysis.forecast.coldStartReason == 'no_history',
            )
            .toList(growable: false)
          ..sort(
            (left, right) => left.product.name.compareTo(right.product.name),
          );
    final limitedHistory =
        scopedAnalyses
            .where(
              (analysis) =>
                  analysis.forecast.isColdStart &&
                  analysis.forecast.coldStartReason != 'no_history',
            )
            .toList(growable: false)
          ..sort(
            (left, right) => left.product.name.compareTo(right.product.name),
          );
    final sufficientHistory = scopedAnalyses
        .where((analysis) => !analysis.forecast.isColdStart)
        .length;
    final evaluatedIds = scopedAnalyses
        .map((analysis) => analysis.product.productId)
        .toSet();
    final unavailable = widget.products
        .where((product) => !evaluatedIds.contains(product.id))
        .length;
    final completeScope =
        widget.evidenceAvailable &&
        unavailable == 0 &&
        widget.products.isNotEmpty &&
        scopedAnalyses.every(
          (analysis) =>
              !analysis.synthetic && analysis.forecast.provenance == 'real',
        );
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            key: const Key('forecast-sales-gaps-toggle'),
            onTap: !completeScope || noRecordedSales.isEmpty
                ? null
                : () => setState(() => _expanded = !_expanded),
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Text(
                    completeScope ? '${noRecordedSales.length}' : '—',
                    style: const TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.w600,
                      color: _forecastInk,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Sales History Coverage',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: _forecastInk,
                          ),
                        ),
                        SizedBox(height: 2),
                        Text(
                          !completeScope
                              ? 'Sales history coverage is currently unavailable.'
                              : noRecordedSales.isEmpty
                              ? 'All products have recorded sales.'
                              : '${noRecordedSales.length} with no recorded sales in the selected scope.',
                          style: TextStyle(fontSize: 11, color: _forecastMuted),
                        ),
                      ],
                    ),
                  ),
                  if (completeScope && noRecordedSales.isNotEmpty)
                    Icon(
                      _expanded
                          ? LucideIcons.chevronUp
                          : LucideIcons.chevronDown,
                      size: 17,
                      color: _forecastMuted,
                    ),
                ],
              ),
            ),
          ),
          if (_expanded && completeScope)
            Container(
              decoration: const BoxDecoration(
                border: Border(top: BorderSide(color: _forecastHairline)),
              ),
              child: Column(
                children: [
                  for (final analysis in noRecordedSales)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 10,
                      ),
                      decoration: const BoxDecoration(
                        border: Border(
                          bottom: BorderSide(color: _forecastHairline),
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              analysis.product.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                color: _forecastInk,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Text(
                            _withUnit(
                              analysis
                                      .preliminaryRestockingInsight
                                      .availableInventory ??
                                  productsById[analysis.product.productId]
                                      ?.quantity,
                              analysis.product.unit,
                            ),
                            style: const TextStyle(
                              fontSize: 12,
                              color: _forecastBody,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          if (completeScope || (widget.evidenceAvailable && unavailable > 0))
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 10, 24, 13),
              child: Text(
                [
                  if (completeScope) ...[
                    '${limitedHistory.length} with limited sales history',
                    '$sufficientHistory with sufficient sales history',
                  ],
                  if (unavailable > 0) '$unavailable not evaluated',
                ].join(' · '),
                style: const TextStyle(fontSize: 10, color: _forecastFaint),
              ),
            ),
        ],
      ),
    );
  }
}

class _PeriodSelector extends StatelessWidget {
  const _PeriodSelector({
    required this.selected,
    required this.onChanged,
    this.includeToday = true,
  });

  final ForecastWindow selected;
  final ValueChanged<ForecastWindow> onChanged;
  final bool includeToday;

  @override
  Widget build(BuildContext context) => Container(
    key: const Key('forecast-period-selector'),
    padding: const EdgeInsets.all(2),
    decoration: BoxDecoration(
      color: _forecastBackground,
      border: Border.all(color: _forecastLine),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: ForecastWindow.values
          .where((window) => includeToday || window != ForecastWindow.today)
          .map(
            (window) => InkWell(
              key: Key('forecast-period-${window.name}'),
              onTap: () => onChanged(window),
              borderRadius: BorderRadius.circular(6),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: window == selected ? Colors.white : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                  boxShadow: window == selected
                      ? const [
                          BoxShadow(
                            color: Color(0x0D1C1917),
                            blurRadius: 3,
                            offset: Offset(0, 1),
                          ),
                        ]
                      : null,
                ),
                child: Text(
                  window == ForecastWindow.next7Days
                      ? 'Short-term (7 days)'
                      : window == ForecastWindow.next28Days
                      ? 'Planning (28 days)'
                      : 'Today',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: window == selected ? _forecastInk : _forecastMuted,
                  ),
                ),
              ),
            ),
          )
          .toList(growable: false),
    ),
  );
}

enum _OverviewScopeKind { unit, category, product }

class _OverviewScope {
  const _OverviewScope({
    required this.key,
    required this.kind,
    required this.label,
    required this.meta,
    required this.unit,
    required this.productIds,
  });

  final String key;
  final _OverviewScopeKind kind;
  final String label;
  final String meta;
  final String unit;
  final List<String> productIds;
}

List<_OverviewScope> _buildOverviewScopes(
  List<InventoryItem> products,
  Map<String, ForecastAnalysis> analyses,
) {
  final productsById = {for (final product in products) product.id: product};
  final units = <String, List<String>>{};
  final categories =
      <String, ({String label, String unit, List<String> ids})>{};
  final productScopes = <_OverviewScope>[];
  for (final entry in analyses.entries) {
    final analysis = entry.value;
    final unit = analysis.forecast.unit.trim().toLowerCase();
    if (unit.isEmpty) continue;
    units.putIfAbsent(unit, () => <String>[]).add(entry.key);
    final inventoryProduct = productsById[entry.key];
    if (inventoryProduct != null) {
      final category = inventoryProduct.category.trim().isEmpty
          ? 'Uncategorized'
          : inventoryProduct.category.trim();
      final key = '${category.toLowerCase()}::$unit';
      final group = categories.putIfAbsent(
        key,
        () => (label: category, unit: unit, ids: <String>[]),
      );
      group.ids.add(entry.key);
    }
    productScopes.add(
      _OverviewScope(
        key: 'product:${entry.key}',
        kind: _OverviewScopeKind.product,
        label: analysis.product.name,
        meta: unit,
        unit: unit,
        productIds: <String>[entry.key],
      ),
    );
  }
  final unitScopes =
      units.entries
          .map(
            (entry) => _OverviewScope(
              key: 'unit:${entry.key}',
              kind: _OverviewScopeKind.unit,
              label: 'All ${entry.key}',
              meta: '${entry.value.length} product(s)',
              unit: entry.key,
              productIds: List<String>.unmodifiable(entry.value),
            ),
          )
          .toList(growable: false)
        ..sort((left, right) => left.label.compareTo(right.label));
  final categoryScopes =
      categories.entries
          .map(
            (entry) => _OverviewScope(
              key: 'category:${entry.key}',
              kind: _OverviewScopeKind.category,
              label: entry.value.label,
              meta: entry.value.unit,
              unit: entry.value.unit,
              productIds: List<String>.unmodifiable(entry.value.ids),
            ),
          )
          .toList(growable: false)
        ..sort((left, right) => left.label.compareTo(right.label));
  productScopes.sort((left, right) => left.label.compareTo(right.label));
  return <_OverviewScope>[...unitScopes, ...categoryScopes, ...productScopes];
}

List<ForecastDailyPoint> _overviewSeries(
  _OverviewScope scope,
  Map<String, ForecastAnalysis> analyses,
  int days,
) {
  final values = <DateTime, double>{};
  for (final productId in scope.productIds) {
    final analysis = analyses[productId];
    if (analysis == null || analysis.forecast.isColdStart) continue;
    if (analysis.forecast.unit.trim().toLowerCase() != scope.unit) continue;
    for (final point in analysis.forecast.daily.take(days)) {
      final date = DateTime.utc(
        point.date.year,
        point.date.month,
        point.date.day,
      );
      values[date] = (values[date] ?? 0) + point.quantity;
    }
  }
  final dates = values.keys.toList()..sort();
  return dates
      .map((date) => ForecastDailyPoint(date: date, quantity: values[date]!))
      .toList(growable: false);
}

class _OverviewScopeSelector extends StatefulWidget {
  const _OverviewScopeSelector({
    required this.scopes,
    required this.selected,
    required this.onSelected,
  });

  final List<_OverviewScope> scopes;
  final _OverviewScope? selected;
  final ValueChanged<String>? onSelected;

  @override
  State<_OverviewScopeSelector> createState() => _OverviewScopeSelectorState();
}

class _OverviewScopeSelectorState extends State<_OverviewScopeSelector> {
  final MenuController _menuController = MenuController();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final menuWidth = min(360.0, MediaQuery.sizeOf(context).width - 32);
    final menuHeight = min(
      360.0,
      max(180.0, MediaQuery.sizeOf(context).height - 120),
    );
    final query = _query.trim().toLowerCase();
    final matches = widget.scopes
        .where(
          (scope) =>
              query.isEmpty ||
              scope.label.toLowerCase().contains(query) ||
              scope.meta.toLowerCase().contains(query),
        )
        .toList(growable: false);
    final grouped = <Widget>[];
    for (final kind in _OverviewScopeKind.values) {
      final values = matches.where((scope) => scope.kind == kind).toList();
      if (values.isEmpty) continue;
      grouped.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
          child: Text(
            switch (kind) {
              _OverviewScopeKind.unit => 'Inventory unit',
              _OverviewScopeKind.category => 'Product category',
              _OverviewScopeKind.product => 'Individual product',
            },
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: _forecastMuted,
            ),
          ),
        ),
      );
      for (final scope in values) {
        final selected = scope.key == widget.selected?.key;
        grouped.add(
          InkWell(
            onTap: () {
              _menuController.close();
              widget.onSelected?.call(scope.key);
            },
            child: Container(
              decoration: BoxDecoration(
                color: selected ? _forecastAccentSoft : Colors.transparent,
                borderRadius: BorderRadius.circular(8),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      scope.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: selected ? _forecastAccentDark : _forecastInk,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    scope.meta,
                    style: const TextStyle(fontSize: 11, color: _forecastFaint),
                  ),
                  if (selected) ...[
                    const SizedBox(width: 8),
                    const Icon(
                      LucideIcons.check,
                      size: 16,
                      color: _forecastAccentDark,
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      }
    }

    return MenuAnchor(
      controller: _menuController,
      alignmentOffset: const Offset(0, 6),
      style: const MenuStyle(
        backgroundColor: WidgetStatePropertyAll(Colors.white),
        surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
        elevation: WidgetStatePropertyAll(8),
        shadowColor: WidgetStatePropertyAll(Color(0x1A1C1917)),
        padding: WidgetStatePropertyAll(EdgeInsets.zero),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(10)),
            side: BorderSide(color: _forecastLine),
          ),
        ),
      ),
      onOpen: () {
        _searchController.clear();
        setState(() => _query = '');
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _searchFocus.requestFocus();
        });
      },
      onClose: _searchFocus.unfocus,
      menuChildren: [
        SizedBox(
          width: menuWidth,
          height: menuHeight,
          child: Material(
            color: Colors.white,
            borderRadius: BorderRadius.circular(10),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
                  child: TextField(
                    key: const Key('forecast-scope-search'),
                    controller: _searchController,
                    focusNode: _searchFocus,
                    onChanged: (value) => setState(() => _query = value),
                    decoration: const InputDecoration(
                      prefixIcon: Icon(LucideIcons.search, size: 17),
                      hintText: 'Search units, categories, products',
                      border: UnderlineInputBorder(
                        borderSide: BorderSide(color: _forecastHairline),
                      ),
                      enabledBorder: UnderlineInputBorder(
                        borderSide: BorderSide(color: _forecastHairline),
                      ),
                      isDense: true,
                    ),
                  ),
                ),
                Expanded(
                  child: grouped.isEmpty
                      ? const Center(
                          child: Text(
                            'No matches',
                            style: TextStyle(color: _forecastMuted),
                          ),
                        )
                      : ListView(primary: false, children: grouped),
                ),
              ],
            ),
          ),
        ),
      ],
      builder: (context, controller, child) => OutlinedButton(
        key: const Key('forecast-overview-scope-selector'),
        onPressed: widget.scopes.isEmpty || widget.onSelected == null
            ? null
            : () => controller.isOpen ? controller.close() : controller.open(),
        style: OutlinedButton.styleFrom(
          foregroundColor: _forecastInk,
          side: const BorderSide(color: _forecastLine),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 290),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(switch (widget.selected?.kind) {
                _OverviewScopeKind.category => 'Category',
                _OverviewScopeKind.product => 'Product',
                _ => 'Unit',
              }, style: const TextStyle(fontSize: 13, color: _forecastMuted)),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  widget.selected?.label ?? 'No compatible scope',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                controller.isOpen
                    ? LucideIcons.chevronUp
                    : LucideIcons.chevronDown,
                size: 15,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ForecastMethodOption {
  const _ForecastMethodOption({
    required this.id,
    required this.name,
    required this.description,
    this.tag,
  });

  final String id;
  final String name;
  final String description;
  final String? tag;
}

const _forecastMethodOptions = <_ForecastMethodOption>[
  _ForecastMethodOption(
    id: 'calibrated_blend',
    name: 'Calibrated Blend',
    tag: 'Default',
    description:
        'Combines several methods and adjusts for past over- or under-estimates.',
  ),
  _ForecastMethodOption(
    id: 'lightgbm',
    name: 'LightGBM',
    description:
        'Machine-learning model that learns from past sales patterns. Currently used for provisional Store Restock Priorities.',
  ),
  _ForecastMethodOption(
    id: 'mean28',
    name: 'Mean28',
    description:
        'Simple recent-demand comparison: average daily sales over the last 28 days.',
  ),
  _ForecastMethodOption(
    id: 'seasonal_experimental',
    name: 'Seasonal Experimental',
    tag: 'Experimental',
    description:
        'Experimental seasonal model. Shows LightGBM as the effective model when seasonal evidence is unavailable.',
  ),
];

class _ForecastMethodMenu extends StatelessWidget {
  const _ForecastMethodMenu({
    required this.selectedModel,
    required this.enabled,
    required this.onSelected,
    this.triggerKey = const Key('forecast-overview-method-selector'),
    this.maxMenuWidth = 380,
    this.triggerFontSize = 12,
    this.alignMenuEnd = false,
    this.footerText =
        'Chart selection does not change current LightGBM Store Restock Priorities.',
  });

  final String selectedModel;
  final bool enabled;
  final ValueChanged<String> onSelected;
  final Key triggerKey;
  final double maxMenuWidth;
  final double triggerFontSize;
  final bool alignMenuEnd;
  final String footerText;

  @override
  Widget build(BuildContext context) {
    final selected = _forecastMethodOptions.firstWhere(
      (option) => option.id == selectedModel,
      orElse: () => _forecastMethodOptions.first,
    );
    final menuWidth = min(maxMenuWidth, MediaQuery.sizeOf(context).width - 32);
    final menuHeight = min(
      430.0,
      max(220.0, MediaQuery.sizeOf(context).height - 120),
    );
    final menuController = MenuController();
    return MenuAnchor(
      controller: menuController,
      alignmentOffset: const Offset(0, 6),
      style: MenuStyle(
        alignment: alignMenuEnd
            ? AlignmentDirectional.bottomEnd
            : AlignmentDirectional.bottomStart,
        backgroundColor: const WidgetStatePropertyAll(Colors.white),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        elevation: const WidgetStatePropertyAll(8),
        shadowColor: const WidgetStatePropertyAll(Color(0x1A1C1917)),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        shape: const WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(10)),
            side: BorderSide(color: _forecastLine),
          ),
        ),
      ),
      menuChildren: [
        SizedBox(
          width: menuWidth,
          child: Material(
            color: Colors.white,
            borderRadius: BorderRadius.circular(10),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: menuHeight),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final option in _forecastMethodOptions)
                      Builder(
                        builder: (context) {
                          final active = option.id == selectedModel;
                          return InkWell(
                            onTap: () {
                              menuController.close();
                              onSelected(option.id);
                            },
                            child: Container(
                              width: double.infinity,
                              decoration: BoxDecoration(
                                color: active
                                    ? _forecastAccentSoft
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 10,
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Wrap(
                                          spacing: 7,
                                          runSpacing: 4,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: [
                                            Text(
                                              option.name,
                                              style: TextStyle(
                                                fontSize: 13,
                                                fontWeight: FontWeight.w600,
                                                color: active
                                                    ? _forecastAccentDark
                                                    : _forecastInk,
                                              ),
                                            ),
                                            if (option.tag != null)
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 6,
                                                      vertical: 2,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color:
                                                      option.tag ==
                                                          'Experimental'
                                                      ? _forecastAccentSoft
                                                      : _forecastBackground,
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                ),
                                                child: Text(
                                                  option.tag!,
                                                  style: TextStyle(
                                                    fontSize: 10,
                                                    fontWeight: FontWeight.w600,
                                                    color:
                                                        option.tag ==
                                                            'Experimental'
                                                        ? _forecastAccentDark
                                                        : _forecastMuted,
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                        const SizedBox(height: 3),
                                        Text(
                                          option.description,
                                          style: const TextStyle(
                                            fontSize: 11,
                                            height: 1.35,
                                            color: _forecastMuted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (active) ...[
                                    const SizedBox(width: 8),
                                    const Icon(
                                      LucideIcons.check,
                                      size: 16,
                                      color: _forecastAccentDark,
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    const Divider(height: 1, color: _forecastHairline),
                    Padding(
                      padding: EdgeInsets.fromLTRB(14, 10, 14, 12),
                      child: Text(
                        footerText,
                        style: const TextStyle(
                          fontSize: 11,
                          height: 1.35,
                          color: _forecastMuted,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
      builder: (context, controller, child) => OutlinedButton(
        key: triggerKey,
        onPressed: enabled
            ? () => controller.isOpen ? controller.close() : controller.open()
            : null,
        style: OutlinedButton.styleFrom(
          foregroundColor: _forecastBody,
          backgroundColor: Colors.white,
          side: const BorderSide(color: _forecastLine),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          minimumSize: const Size(0, 40),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Forecast method: ',
              style: TextStyle(
                fontSize: triggerFontSize,
                color: _forecastMuted,
              ),
            ),
            Flexible(
              child: Text(
                selected.name,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: triggerFontSize,
                  fontWeight: FontWeight.w600,
                  color: _forecastBody,
                ),
              ),
            ),
            const SizedBox(width: 4),
            Icon(
              controller.isOpen
                  ? LucideIcons.chevronUp
                  : LucideIcons.chevronDown,
              size: 14,
              color: _forecastMuted,
            ),
          ],
        ),
      ),
    );
  }
}

class _MonitoringMetrics {
  const _MonitoringMetrics({
    required this.observedDays,
    required this.complete,
    this.dailyWape,
    this.wape28,
    this.bias,
  });

  final int observedDays;
  final bool complete;
  final double? dailyWape;
  final double? wape28;
  final double? bias;
}

_MonitoringMetrics _calculateMonitoringMetrics(
  List<Map<String, dynamic>> cycles,
  DateTime? asOf,
) {
  if (cycles.isEmpty || asOf == null) {
    return const _MonitoringMetrics(observedDays: 0, complete: false);
  }
  final forecasts = <Map<DateTime, double>>[];
  final actuals = <Map<DateTime, double>>[];
  for (final cycle in cycles) {
    if (cycle['actual_sales_error'] != null) {
      return const _MonitoringMetrics(observedDays: 0, complete: false);
    }
    final forecast = _monitoringDailyPoints(cycle, 'points');
    if (forecast.length != 28) {
      return const _MonitoringMetrics(observedDays: 0, complete: false);
    }
    forecasts.add({
      for (final point in forecast) _businessDate(point.date): point.quantity,
    });
    final observed = _monitoringDailyPoints(cycle, 'actual_sales');
    final byDate = {
      for (final point in observed) _businessDate(point.date): point.quantity,
    };
    if (observed.length != byDate.length) {
      return const _MonitoringMetrics(observedDays: 0, complete: false);
    }
    actuals.add(byDate);
  }
  final dates = forecasts.first.keys.toList()..sort();
  if (dates.length != 28 ||
      forecasts.any(
        (values) =>
            values.length != 28 || dates.any((day) => !values.containsKey(day)),
      )) {
    return const _MonitoringMetrics(observedDays: 0, complete: false);
  }
  final today = _businessDate(asOf);
  final observed = dates
      .where(
        (day) =>
            day.isBefore(today) &&
            actuals.every((values) => values.containsKey(day)),
      )
      .toList();
  var sales = 0.0;
  var dailyAbsoluteError = 0.0;
  var signedError = 0.0;
  var productTotalAbsoluteError = 0.0;
  for (var index = 0; index < cycles.length; index++) {
    var productForecast = 0.0;
    var productActual = 0.0;
    for (final day in observed) {
      final predicted = forecasts[index][day]!;
      final actual = actuals[index][day]!;
      sales += actual;
      dailyAbsoluteError += (predicted - actual).abs();
      signedError += predicted - actual;
      productForecast += predicted;
      productActual += actual;
    }
    productTotalAbsoluteError += (productForecast - productActual).abs();
  }
  final complete = observed.length == 28;
  return _MonitoringMetrics(
    observedDays: observed.length,
    complete: complete,
    dailyWape: sales > 0 ? dailyAbsoluteError / sales * 100 : null,
    wape28: complete && sales > 0
        ? productTotalAbsoluteError / sales * 100
        : null,
    bias: sales > 0 ? signedError / sales * 100 : null,
  );
}

class _OverviewForecastChart extends StatefulWidget {
  const _OverviewForecastChart({
    super.key,
    required this.forecastPoints,
    required this.actualPoints,
    required this.unit,
    required this.includesSimulation,
    required this.emptyMessage,
    this.onViewForecastAccuracy,
    this.today,
    this.showMonitoringMetrics = false,
    this.monitoringMetrics,
    this.completedBenchmark = false,
    this.actualLabel = 'Actual sales',
  });

  final List<ForecastDailyPoint> forecastPoints;
  final List<ForecastDailyPoint> actualPoints;
  final String? unit;
  final bool includesSimulation;
  final String emptyMessage;
  final VoidCallback? onViewForecastAccuracy;
  final DateTime? today;
  final bool showMonitoringMetrics;
  final _MonitoringMetrics? monitoringMetrics;
  final bool completedBenchmark;
  final String actualLabel;

  @override
  State<_OverviewForecastChart> createState() => _OverviewForecastChartState();
}

DateTime _businessDate(DateTime value) =>
    DateTime.utc(value.year, value.month, value.day);
List<ForecastDailyPoint> _monitoringDailyPoints(
  Map<String, dynamic> item,
  String field,
) {
  final raw = item[field];
  if (raw is! List) return const [];
  final points = <ForecastDailyPoint>[];
  for (final row in raw) {
    if (row is! Map) continue;
    final date = DateTime.tryParse(row['date']?.toString() ?? '');
    final quantity = double.tryParse(row['quantity']?.toString() ?? '');
    if (date == null || quantity == null || !quantity.isFinite || quantity < 0)
      continue;
    points.add(
      ForecastDailyPoint(date: _businessDate(date), quantity: quantity),
    );
  }
  return points;
}

DateTime _manilaToday() {
  const origin = String.fromEnvironment('INVENTORY_SIMULATION_BUSINESS_DATE');
  if (kDebugMode &&
      kIsWeb &&
      (origin == '2025-08-13' || origin == '2025-09-11') &&
      const {
        'http://127.0.0.1:8780',
        'http://localhost:8780',
        'http://127.0.0.1:8781',
        'http://localhost:8781',
      }.contains(Uri.base.origin) &&
      dotenv.env['SUPABASE_URL']?.trim().replaceFirst(RegExp(r'/+$'), '') ==
          'https://skhguhocqjdhtsplncri.supabase.co') {
    return origin == '2025-08-13'
        ? DateTime.utc(2025, 8, 14)
        : DateTime.utc(2025, 9, 11);
  }
  final manila = DateTime.now().toUtc().add(const Duration(hours: 8));
  return DateTime.utc(manila.year, manila.month, manila.day);
}

class _OverviewForecastChartState extends State<_OverviewForecastChart> {
  DateTime? _inspectedDate;

  void _inspect(double dx, double width, DateTime first, DateTime last) {
    final span = last.difference(first).inDays;
    if (span < 0 || width <= 54) return;
    final fraction = ((dx - 42) / (width - 54)).clamp(0.0, 1.0);
    final date = first.add(Duration(days: (fraction * span).round()));
    if (date != _inspectedDate) setState(() => _inspectedDate = date);
  }

  @override
  Widget build(BuildContext context) {
    final actualPoints = widget.actualPoints;
    final forecastPoints = widget.forecastPoints;
    final unit = widget.unit;
    final includesSimulation = widget.includesSimulation;
    final onViewForecastAccuracy = widget.onViewForecastAccuracy;
    final emptyMessage = widget.emptyMessage;
    if (forecastPoints.isEmpty && actualPoints.isEmpty) {
      return Container(
        height: 230,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          border: Border.all(color: _forecastLine),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          emptyMessage,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 13, color: _forecastMuted),
        ),
      );
    }
    final actualByDate = {
      for (final point in actualPoints)
        _businessDate(point.date): point.quantity,
    };
    final forecastByDate = {
      for (final point in forecastPoints)
        _businessDate(point.date): point.quantity,
    };
    final today = _businessDate(widget.today ?? _manilaToday());
    final metrics =
        widget.monitoringMetrics ??
        const _MonitoringMetrics(observedDays: 0, complete: false);
    String percentage(double? value, {bool signed = false}) => value == null
        ? 'Unavailable'
        : '${signed && value >= 0 ? '+' : ''}${value.toStringAsFixed(3)}%';
    final dates = {...actualByDate.keys, ...forecastByDate.keys}.toList()
      ..sort();
    final inspected = _inspectedDate;
    final actual = inspected == null ? null : actualByDate[inspected];
    final predicted = inspected == null ? null : forecastByDate[inspected];
    final difference = actual == null || predicted == null
        ? null
        : actual - predicted;
    final percent = difference == null || actual == null || actual == 0
        ? null
        : difference.abs() / actual * 100;
    final actualEnd = actualByDate.isEmpty
        ? null
        : actualByDate.keys.reduce((a, b) => a.isAfter(b) ? a : b);
    final forecastStart = forecastByDate.isEmpty
        ? null
        : forecastByDate.keys.reduce((a, b) => a.isBefore(b) ? a : b);
    final boundary =
        actualEnd != null &&
        forecastStart != null &&
        forecastStart.isAfter(actualEnd);
    final hasTransition =
        actualEnd != null &&
        forecastStart != null &&
        forecastStart.difference(actualEnd).inDays == 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 252,
          child: LayoutBuilder(
            builder: (context, box) => MouseRegion(
              onHover: (event) => _inspect(
                event.localPosition.dx,
                box.maxWidth,
                dates.first,
                dates.last,
              ),
              onExit: (_) => setState(() => _inspectedDate = null),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (event) => _inspect(
                  event.localPosition.dx,
                  box.maxWidth,
                  dates.first,
                  dates.last,
                ),
                onHorizontalDragUpdate: (event) => _inspect(
                  event.localPosition.dx,
                  box.maxWidth,
                  dates.first,
                  dates.last,
                ),
                child: CustomPaint(
                  painter: _OverviewDemandChartPainter(
                    actualPoints: actualPoints,
                    forecastPoints: forecastPoints,
                    inspectedDate: inspected,
                    unit: unit,
                    today: widget.today ?? _manilaToday(),
                    actualLabel: widget.actualLabel,
                  ),
                  size: const Size(double.infinity, 252),
                ),
              ),
            ),
          ),
        ),
        if (inspected != null)
          Semantics(
            liveRegion: true,
            label:
                '${_shortForecastDate(inspected)}. Observation ${actual == null
                    ? 'unavailable'
                    : inspected == today
                    ? 'partial day'
                    : 'completed day'}. ${widget.actualLabel} ${actual == null ? 'unavailable' : '$actual ${unit ?? ''}'}. Forecasted ${predicted == null ? 'unavailable' : '$predicted ${unit ?? ''}'}. Actual minus predicted ${difference == null ? 'unavailable' : '$difference ${unit ?? ''}'}. Daily percent error ${percent == null ? 'unavailable' : '$percent percent'}.',
            child: const SizedBox.shrink(),
          ),
        if (boundary)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'Recorded sales end before the saved future outlook begins. '
              '${hasTransition ? 'The thin gray connector marks the transition only; it adds no sales or forecast values. ' : ''}'
              'No date-aligned accuracy comparison is available yet.',
              style: const TextStyle(fontSize: 11, color: _forecastMuted),
            ),
          ),
        if (!boundary && actualPoints.isNotEmpty && forecastPoints.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              widget.completedBenchmark || metrics.complete
                  ? 'Completed historical forecast compared with verified ${widget.actualLabel.toLowerCase()}.'
                  : 'Recorded daily sales are observations; the evaluation is still provisional.',
              style: TextStyle(fontSize: 11, color: _forecastMuted),
            ),
          ),
        if (widget.showMonitoringMetrics) ...[
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              _MonitoringMetric(
                label: 'Observed days',
                value: '${metrics.observedDays}/28',
              ),
              _MonitoringMetric(
                label: 'Daily WAPE',
                value: percentage(metrics.dailyWape),
              ),
              _MonitoringMetric(
                label: '28-day WAPE',
                value: percentage(metrics.wape28),
              ),
              _MonitoringMetric(
                label: 'Bias',
                value: percentage(metrics.bias, signed: true),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            metrics.complete
                ? 'Completed 28-day evaluation. Daily WAPE pools daily errors; 28-day WAPE pools absolute product totals. Bias is Forecasted minus Actual. Percentages require positive verified sales.'
                : 'Provisional: completed observed days contribute to Daily WAPE and Bias. 28-day WAPE awaits all 28 verified days; percentages require positive sales.',
            style: const TextStyle(fontSize: 11, color: _forecastMuted),
          ),
        ],
        const SizedBox(height: 10),
        Wrap(
          spacing: 18,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _ChartLegendItem(
              color: Colors.black,
              label: actualPoints.isEmpty
                  ? '${widget.actualLabel} unavailable'
                  : widget.actualLabel,
              muted: actualPoints.isEmpty,
            ),
            _ChartLegendItem(
              color: _forecastAccent,
              label: 'Predicted demand${unit == null ? '' : ' ($unit)'}',
              dashed: true,
            ),
          ],
        ),
        const SizedBox(height: 9),
        Row(
          children: [
            if (includesSimulation)
              const Text(
                'Simulation data',
                style: TextStyle(fontSize: 11, color: _forecastFaint),
              ),
            const Spacer(),
            TextButton(
              key: const Key('forecast-view-accuracy'),
              onPressed: onViewForecastAccuracy,
              style: TextButton.styleFrom(
                foregroundColor: _forecastMuted,
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                minimumSize: const Size(0, 28),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'View forecast accuracy',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
                  ),
                  SizedBox(width: 4),
                  Icon(LucideIcons.arrowRight, size: 13),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _MonitoringMetric extends StatelessWidget {
  const _MonitoringMetric({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _forecastLine),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 11, color: _forecastMuted),
        ),
        const SizedBox(height: 3),
        Text(
          value,
          style: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: _forecastInk,
          ),
        ),
      ],
    ),
  );
}

class _ChartLegendItem extends StatelessWidget {
  const _ChartLegendItem({
    required this.color,
    required this.label,
    this.dashed = false,
    this.muted = false,
  });

  final Color color;
  final String label;
  final bool dashed;
  final bool muted;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      SizedBox(
        width: 22,
        height: 4,
        child: CustomPaint(
          painter: _LegendLinePainter(color: color, dashed: dashed),
        ),
      ),
      const SizedBox(width: 7),
      Text(
        label,
        style: TextStyle(
          fontSize: 11,
          color: muted ? _forecastFaint : _forecastMuted,
        ),
      ),
    ],
  );
}

class _LegendLinePainter extends CustomPainter {
  const _LegendLinePainter({required this.color, required this.dashed});

  final Color color;
  final bool dashed;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    if (!dashed) {
      canvas.drawLine(
        Offset(0, size.height / 2),
        Offset(size.width, size.height / 2),
        paint,
      );
      return;
    }
    for (var x = 0.0; x < size.width; x += 7) {
      canvas.drawLine(
        Offset(x, size.height / 2),
        Offset(min(x + 4, size.width), size.height / 2),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _LegendLinePainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.dashed != dashed;
}

class _OverviewDemandChartPainter extends CustomPainter {
  const _OverviewDemandChartPainter({
    required this.actualPoints,
    required this.forecastPoints,
    this.inspectedDate,
    this.unit,
    this.today,
    this.actualLabel = 'Actual sales',
  });

  final List<ForecastDailyPoint> actualPoints;
  final List<ForecastDailyPoint> forecastPoints;
  final DateTime? inspectedDate;
  final String? unit;
  final DateTime? today;
  final String actualLabel;

  @override
  void paint(Canvas canvas, Size size) {
    const left = 42.0;
    const right = 12.0;
    const top = 12.0;
    const bottom = 30.0;
    final chartHeight = size.height - top - bottom;
    final chartRight = size.width - right;
    final allDates = <DateTime>[
      ...actualPoints.map((point) => _businessDate(point.date)),
      ...forecastPoints.map((point) => _businessDate(point.date)),
    ]..sort();
    if (allDates.isEmpty) return;
    final firstDate = allDates.first;
    final lastDate = allDates.last;
    final span = max(1, lastDate.difference(firstDate).inDays);
    double x(DateTime date) =>
        left +
        (chartRight - left) *
            _businessDate(date).difference(firstDate).inDays /
            span;
    final quantities = <double>[
      ...actualPoints.map((point) => point.quantity),
      ...forecastPoints.map((point) => point.quantity),
    ];
    final maximum = quantities.fold<double>(0, max);
    final scale = maximum <= 0 ? 1.0 : maximum;
    double y(double value) => top + chartHeight - (value / scale) * chartHeight;

    final grid = Paint()
      ..color = _forecastHairline
      ..strokeWidth = 1;
    for (var row = 0; row < 5; row++) {
      final value = scale * row / 4;
      final lineY = y(value);
      canvas.drawLine(Offset(left, lineY), Offset(chartRight, lineY), grid);
      final label = TextPainter(
        text: TextSpan(
          text: _quantity(value),
          style: const TextStyle(fontSize: 10, color: _forecastMuted),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      label.paint(
        canvas,
        Offset(left - label.width - 7, lineY - label.height / 2),
      );
    }

    final actualEnd = actualPoints.isEmpty
        ? null
        : actualPoints
              .map((point) => _businessDate(point.date))
              .reduce((a, b) => a.isAfter(b) ? a : b);
    final forecastStart = forecastPoints.isEmpty
        ? null
        : forecastPoints
              .map((point) => _businessDate(point.date))
              .reduce((a, b) => a.isBefore(b) ? a : b);
    if (actualEnd != null &&
        forecastStart != null &&
        forecastStart.isAfter(actualEnd)) {
      final divider = Paint()
        ..color = _forecastFaint
        ..strokeWidth = 1;
      final boundaryX = x(forecastStart);
      canvas.drawRect(
        Rect.fromLTRB(boundaryX, top, chartRight, top + chartHeight),
        Paint()..color = _forecastAccent.withValues(alpha: .045),
      );
      for (var offset = top; offset < top + chartHeight; offset += 6) {
        canvas.drawLine(
          Offset(boundaryX, offset),
          Offset(boundaryX, min(offset + 3, top + chartHeight)),
          divider,
        );
      }
    }
    if (today != null &&
        !today!.isBefore(firstDate) &&
        !today!.isAfter(lastDate)) {
      final todayX = x(today!);
      canvas.drawLine(
        Offset(todayX, top),
        Offset(todayX, top + chartHeight),
        Paint()
          ..color = _forecastMuted.withValues(alpha: .4)
          ..strokeWidth = 1,
      );
      final label = TextPainter(
        text: const TextSpan(
          text: 'Today',
          style: TextStyle(fontSize: 10, color: _forecastMuted),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      label.paint(
        canvas,
        Offset(
          (todayX + 3)
              .clamp(0.0, max(0.0, size.width - label.width))
              .toDouble(),
          top,
        ),
      );
    }
    if (inspectedDate != null &&
        !inspectedDate!.isBefore(firstDate) &&
        !inspectedDate!.isAfter(lastDate)) {
      final markerX = x(inspectedDate!);
      canvas.drawLine(
        Offset(markerX, top),
        Offset(markerX, top + chartHeight),
        Paint()
          ..color = _forecastMuted.withValues(alpha: .55)
          ..strokeWidth = 1,
      );
    }

    Path linePath(List<ForecastDailyPoint> points) {
      final path = Path();
      final ordered = [...points]..sort((a, b) => a.date.compareTo(b.date));
      for (var index = 0; index < ordered.length; index++) {
        final pointX = x(ordered[index].date);
        final pointY = y(ordered[index].quantity);
        if (index == 0) {
          path.moveTo(pointX, pointY);
        } else if (_businessDate(
              ordered[index].date,
            ).difference(_businessDate(ordered[index - 1].date)).inDays >
            1) {
          path.moveTo(pointX, pointY);
        } else {
          path.lineTo(pointX, pointY);
        }
      }
      return path;
    }

    // Connect only consecutive business dates. This decoration never enters
    // either series or the tooltip lookup, and never bridges missing days.
    if (actualEnd != null &&
        forecastStart != null &&
        forecastStart.difference(actualEnd).inDays == 1) {
      final lastActual = actualPoints.firstWhere(
        (point) => _businessDate(point.date) == actualEnd,
      );
      final firstForecast = forecastPoints.firstWhere(
        (point) => _businessDate(point.date) == forecastStart,
      );
      canvas.drawLine(
        Offset(x(actualEnd), y(lastActual.quantity)),
        Offset(x(forecastStart), y(firstForecast.quantity)),
        Paint()
          ..color = _forecastFaint
          ..strokeWidth = 1
          ..strokeCap = StrokeCap.round,
      );
    }

    if (actualPoints.isNotEmpty) {
      canvas.drawPath(
        linePath(actualPoints),
        Paint()
          ..color = Colors.black
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.8
          ..strokeJoin = StrokeJoin.round
          ..strokeCap = StrokeCap.round,
      );
      for (final point in actualPoints) {
        canvas.drawCircle(
          Offset(x(point.date), y(point.quantity)),
          3,
          Paint()..color = Colors.black,
        );
      }
    }

    if (forecastPoints.isNotEmpty) {
      final forecastPath = linePath(forecastPoints);
      final paint = Paint()
        ..color = _forecastAccent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round;
      for (final metric in forecastPath.computeMetrics()) {
        for (var distance = 0.0; distance < metric.length; distance += 10) {
          canvas.drawPath(
            metric.extractPath(distance, min(distance + 6, metric.length)),
            paint,
          );
        }
      }
    }

    void drawDate(String text, double x, TextAlign align) {
      final painter = TextPainter(
        text: TextSpan(
          text: text,
          style: const TextStyle(fontSize: 10, color: _forecastMuted),
        ),
        textDirection: TextDirection.ltr,
        textAlign: align,
      )..layout();
      final dx = switch (align) {
        TextAlign.left => x,
        TextAlign.right => x - painter.width,
        _ => x - painter.width / 2,
      };
      painter.paint(
        canvas,
        Offset(
          dx.clamp(0.0, max(0.0, size.width - painter.width)).toDouble(),
          size.height - painter.height,
        ),
      );
    }

    drawDate(_shortForecastDate(firstDate), left, TextAlign.left);
    if (forecastStart != null &&
        actualEnd != null &&
        forecastStart.isAfter(actualEnd)) {
      drawDate(
        'Forecast starts ${_shortForecastDate(forecastStart)}',
        x(forecastStart),
        TextAlign.center,
      );
    }
    drawDate(_shortForecastDate(lastDate), chartRight, TextAlign.right);
    if (inspectedDate != null &&
        !inspectedDate!.isBefore(firstDate) &&
        !inspectedDate!.isAfter(lastDate)) {
      final actual = actualPoints
          .where((p) => _businessDate(p.date) == inspectedDate)
          .firstOrNull;
      final predicted = forecastPoints
          .where((p) => _businessDate(p.date) == inspectedDate)
          .firstOrNull;
      for (final entry in [
        (actual, Colors.black),
        (predicted, _forecastAccent),
      ]) {
        if (entry.$1 != null) {
          canvas.drawCircle(
            Offset(x(inspectedDate!), y(entry.$1!.quantity)),
            4,
            Paint()..color = entry.$2,
          );
        }
      }
      final delta = actual == null || predicted == null
          ? null
          : actual.quantity - predicted.quantity;
      final percent = delta == null || actual == null || actual.quantity == 0
          ? null
          : delta.abs() / actual.quantity * 100;
      String value(ForecastDailyPoint? p) => p == null
          ? 'Unavailable'
          : '${_quantity(p.quantity)} ${unit ?? ''}'.trim();
      final status = actual == null
          ? 'Unavailable'
          : _businessDate(inspectedDate!) ==
                _businessDate(today ?? _manilaToday())
          ? 'Partial Day'
          : 'Completed Day';
      final width = min(292.0, max(1.0, size.width - 20));
      const padding = 12.0;
      final contentWidth = max(1.0, width - padding * 2);
      final title = TextPainter(
        text: TextSpan(
          text: '${_shortForecastDate(inspectedDate!)} ${inspectedDate!.year}',
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            color: _forecastInk,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: contentWidth);
      final statusText = TextPainter(
        text: TextSpan(
          text: status,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: status == 'Partial Day' ? _forecastAccent : _forecastMuted,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: contentWidth);
      final rows = <(String, String, bool)>[
        (actualLabel, value(actual), false),
        ('Forecasted', value(predicted), false),
        (
          'Difference',
          delta == null
              ? 'Unavailable'
              : '${delta > 0 ? '+' : ''}${_quantity(delta)} ${unit ?? ''}'
                    .trim(),
          true,
        ),
        (
          'Percent error',
          percent == null ? 'Unavailable' : '${_quantity(percent)}%',
          false,
        ),
      ];
      final labelWidth = max(1.0, contentWidth * .47);
      final valueWidth = max(1.0, contentWidth - labelWidth);
      final rowPainters = <(TextPainter, TextPainter)>[];
      var rowsHeight = 0.0;
      for (final row in rows) {
        final name = TextPainter(
          text: TextSpan(
            text: row.$1,
            style: TextStyle(
              fontSize: 11.5,
              color: row.$3 ? _forecastInk : _forecastMuted,
              fontWeight: row.$3 ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: labelWidth);
        final amount = TextPainter(
          text: TextSpan(
            text: row.$2,
            style: TextStyle(
              fontSize: row.$3 ? 13 : 12,
              color: _forecastInk,
              fontWeight: row.$3 ? FontWeight.w700 : FontWeight.w600,
            ),
          ),
          textDirection: TextDirection.ltr,
          textAlign: TextAlign.right,
        )..layout(maxWidth: valueWidth);
        rowPainters.add((name, amount));
        rowsHeight += max(name.height, amount.height) + 7;
      }
      final height =
          padding * 2 + title.height + 3 + statusText.height + 12 + rowsHeight;
      final markerX = x(inspectedDate!);
      final dx =
          (markerX + 12 + width <= size.width
                  ? markerX + 12
                  : markerX - width - 12)
              .clamp(0.0, max(0.0, size.width - width))
              .toDouble();
      final dy = (y(predicted?.quantity ?? actual?.quantity ?? 0) - height - 8)
          .clamp(0.0, max(0.0, size.height - height))
          .toDouble();
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(dx, dy, width, height),
        const Radius.circular(8),
      );
      canvas.drawShadow(
        Path()..addRRect(rect),
        Colors.black.withValues(alpha: .15),
        6,
        false,
      );
      canvas.drawRRect(rect, Paint()..color = Colors.white);
      canvas.drawRRect(
        rect,
        Paint()
          ..color = _forecastLine
          ..style = PaintingStyle.stroke,
      );
      var rowY = dy + padding;
      title.paint(canvas, Offset(dx + padding, rowY));
      rowY += title.height + 3;
      statusText.paint(canvas, Offset(dx + padding, rowY));
      rowY += statusText.height + 7;
      canvas.drawLine(
        Offset(dx + padding, rowY),
        Offset(dx + width - padding, rowY),
        Paint()
          ..color = _forecastLine
          ..strokeWidth = 1,
      );
      rowY += 5;
      for (final pair in rowPainters) {
        pair.$1.paint(canvas, Offset(dx + padding, rowY));
        pair.$2.paint(
          canvas,
          Offset(dx + width - padding - pair.$2.width, rowY),
        );
        rowY += max(pair.$1.height, pair.$2.height) + 7;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _OverviewDemandChartPainter oldDelegate) =>
      oldDelegate.actualPoints != actualPoints ||
      oldDelegate.forecastPoints != forecastPoints ||
      oldDelegate.inspectedDate != inspectedDate ||
      oldDelegate.today != today ||
      oldDelegate.actualLabel != actualLabel;
}

String _shortForecastDate(DateTime date) {
  const months = <String>[
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  return '${months[date.month - 1]} ${date.day}';
}

class _PrimaryForecastChart extends StatelessWidget {
  const _PrimaryForecastChart({
    super.key,
    required this.points,
    required this.unit,
    required this.historicalAvailable,
    required this.emptyMessage,
  });

  final List<ForecastDailyPoint> points;
  final String? unit;
  final bool historicalAvailable;
  final String emptyMessage;

  @override
  Widget build(BuildContext context) {
    if (points.isEmpty) {
      return Container(
        constraints: const BoxConstraints(minHeight: 230),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          border: Border.all(color: _forecastLine, style: BorderStyle.solid),
          borderRadius: BorderRadius.circular(9),
        ),
        child: Text(
          emptyMessage,
          textAlign: TextAlign.center,
          style: const TextStyle(color: _forecastMuted),
        ),
      );
    }
    return Column(
      children: [
        SizedBox(
          height: 260,
          child: CustomPaint(
            painter: _DemandSparklinePainter(points),
            size: const Size(double.infinity, 260),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Container(width: 22, height: 2, color: _forecastAccent),
            const SizedBox(width: 8),
            Text(
              'Predicted demand${unit == null ? '' : ' ($unit)'}',
              style: const TextStyle(fontSize: 12, color: _forecastMuted),
            ),
            const SizedBox(width: 18),
            Container(width: 22, height: 2, color: _forecastFaint),
            const SizedBox(width: 8),
            Text(
              historicalAvailable ? 'Actual sales' : 'Actual sales unavailable',
              style: const TextStyle(fontSize: 12, color: _forecastFaint),
            ),
            const Spacer(),
            Text(
              points.length == 1 ? 'Today' : '${points.length}-day forecast',
              style: const TextStyle(fontSize: 11, color: _forecastFaint),
            ),
          ],
        ),
      ],
    );
  }
}

class _ProductForecastChart extends StatefulWidget {
  const _ProductForecastChart({
    super.key,
    required this.points,
    required this.actualPoints,
    this.actualSalesError,
    required this.unit,
    required this.synthetic,
    required this.emptyMessage,
    this.onViewForecastAccuracy,
  });

  final List<ForecastDailyPoint> points;
  final List<ForecastDailyPoint> actualPoints;
  final String? actualSalesError;
  final String unit;
  final bool synthetic;
  final String emptyMessage;
  final VoidCallback? onViewForecastAccuracy;

  @override
  State<_ProductForecastChart> createState() => _ProductForecastChartState();
}

class _ProductForecastChartState extends State<_ProductForecastChart> {
  static const _height = 260.0;
  static const _left = 44.0;
  static const _right = 12.0;
  int? _hoverIndex;

  void _updateHover(double dx, double width) {
    if (widget.points.isEmpty) return;
    final plotWidth = max(1.0, width - _left - _right);
    final relative = ((dx - _left) / plotWidth).clamp(0.0, 1.0);
    final index = widget.points.length == 1
        ? 0
        : (relative * (widget.points.length - 1)).round();
    if (index != _hoverIndex) setState(() => _hoverIndex = index);
  }

  @override
  Widget build(BuildContext context) {
    final actualByDate = {
      for (final point in widget.actualPoints)
        _businessDate(point.date): point.quantity,
    };
    if (widget.points.isEmpty) {
      return Container(
        constraints: const BoxConstraints(minHeight: 230),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          border: Border.all(color: _forecastLine),
          borderRadius: BorderRadius.circular(9),
        ),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            widget.emptyMessage,
            textAlign: TextAlign.center,
            style: const TextStyle(color: _forecastMuted),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: _height,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final width = constraints.maxWidth;
              final hover = _hoverIndex;
              final plotWidth = max(1.0, width - _left - _right);
              final pointX = hover == null
                  ? 0.0
                  : widget.points.length == 1
                  ? _left + plotWidth / 2
                  : _left + hover / (widget.points.length - 1) * plotWidth;
              final tooltipWidth = min(220.0, width);
              final preferredLeft = pointX > width * .6
                  ? pointX - tooltipWidth - 12
                  : pointX + 12;
              final tooltipLeft = preferredLeft
                  .clamp(0.0, max(0.0, width - tooltipWidth))
                  .toDouble();
              return MouseRegion(
                onHover: (event) {
                  final box = context.findRenderObject();
                  if (box is! RenderBox) return;
                  _updateHover(box.globalToLocal(event.position).dx, width);
                },
                onExit: (_) {
                  if (_hoverIndex != null) setState(() => _hoverIndex = null);
                },
                child: Stack(
                  clipBehavior: Clip.hardEdge,
                  children: [
                    Positioned.fill(
                      child: CustomPaint(
                        painter: _ProductForecastChartPainter(
                          points: widget.points,
                          actualPoints: widget.actualPoints,
                          hoverIndex: hover,
                        ),
                      ),
                    ),
                    if (hover != null)
                      Positioned(
                        left: tooltipLeft,
                        top: 8,
                        width: tooltipWidth,
                        child: IgnorePointer(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              border: Border.all(color: _forecastLine),
                              borderRadius: BorderRadius.circular(8),
                              boxShadow: const [
                                BoxShadow(
                                  color: Color(0x0D1C1917),
                                  blurRadius: 12,
                                  offset: Offset(0, 4),
                                ),
                              ],
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '${_forecastTooltipDate(widget.points[hover].date)} · Forecast',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: _forecastMuted,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text.rich(
                                  TextSpan(
                                    children: [
                                      TextSpan(
                                        text: _quantity(
                                          widget.points[hover].quantity,
                                        ),
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                          color: _forecastInk,
                                        ),
                                      ),
                                      TextSpan(
                                        text: ' ${widget.unit}',
                                        style: const TextStyle(
                                          color: _forecastBody,
                                        ),
                                      ),
                                    ],
                                  ),
                                  style: const TextStyle(fontSize: 12),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  actualByDate[_businessDate(
                                            widget.points[hover].date,
                                          )] ==
                                          null
                                      ? 'Actual sales: unavailable'
                                      : 'Actual sales${_businessDate(widget.points[hover].date) == _manilaToday() ? ' (today, partial)' : ' (completed day)'}: ${_quantity(actualByDate[_businessDate(widget.points[hover].date)])} ${widget.unit}',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Colors.black,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 24,
          runSpacing: 10,
          children: [
            Wrap(
              spacing: 20,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const _ForecastLegendItem(
                  color: _forecastAccent,
                  label: 'Predicted demand',
                  dashed: true,
                ),
                _ForecastLegendItem(
                  color: Colors.black,
                  label: widget.actualPoints.isEmpty
                      ? (widget.actualSalesError == null
                            ? 'No actual observations yet'
                            : 'Actual sales unavailable')
                      : 'Recorded actual sales',
                ),
              ],
            ),
            Wrap(
              spacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (widget.synthetic)
                  const Text(
                    'Simulation data',
                    style: TextStyle(fontSize: 12, color: _forecastFaint),
                  ),
                if (widget.onViewForecastAccuracy != null)
                  TextButton(
                    onPressed: widget.onViewForecastAccuracy,
                    style: TextButton.styleFrom(
                      foregroundColor: _forecastMuted,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 4,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      textStyle: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('View forecast accuracy'),
                        SizedBox(width: 4),
                        Icon(LucideIcons.arrowRight, size: 14),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          widget.actualSalesError ??
              'Actual markers show recorded sales only. Today is partial; missing dates are unavailable, not zero. Daily observations do not establish 28-day forecast accuracy.',
          style: const TextStyle(
            fontSize: 11,
            color: _forecastFaint,
            height: 1.35,
          ),
        ),
      ],
    );
  }
}

class _ForecastLegendItem extends StatelessWidget {
  const _ForecastLegendItem({
    required this.color,
    required this.label,
    this.dashed = false,
  });

  final Color color;
  final String label;
  final bool dashed;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      SizedBox(
        width: 20,
        height: 4,
        child: CustomPaint(
          painter: _ForecastLegendPainter(color: color, dashed: dashed),
        ),
      ),
      const SizedBox(width: 8),
      Text(label, style: const TextStyle(fontSize: 12, color: _forecastMuted)),
    ],
  );
}

class _ForecastLegendPainter extends CustomPainter {
  const _ForecastLegendPainter({required this.color, required this.dashed});

  final Color color;
  final bool dashed;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    if (!dashed) {
      canvas.drawLine(
        Offset(0, size.height / 2),
        Offset(size.width, size.height / 2),
        paint,
      );
      return;
    }
    var x = 0.0;
    while (x < size.width) {
      canvas.drawLine(
        Offset(x, size.height / 2),
        Offset(min(x + 5, size.width), size.height / 2),
        paint,
      );
      x += 9;
    }
  }

  @override
  bool shouldRepaint(covariant _ForecastLegendPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.dashed != dashed;
}

class _ProductForecastChartPainter extends CustomPainter {
  const _ProductForecastChartPainter({
    required this.points,
    required this.actualPoints,
    required this.hoverIndex,
  });

  final List<ForecastDailyPoint> points;
  final List<ForecastDailyPoint> actualPoints;
  final int? hoverIndex;

  static const _top = 16.0;
  static const _right = 12.0;
  static const _bottom = 28.0;
  static const _left = 44.0;

  @override
  void paint(Canvas canvas, Size size) {
    if (points.isEmpty) return;
    final maximum = points.fold<double>(
      1,
      (value, point) => max(value, point.quantity),
    );
    final actualMaximum = actualPoints.fold<double>(
      maximum,
      (value, point) => max(value, point.quantity),
    );
    final step = _forecastNiceStep(actualMaximum / 4);
    final yMaximum = max(step, (actualMaximum / step).ceil() * step);
    final innerWidth = max(1.0, size.width - _left - _right);
    final innerHeight = max(1.0, size.height - _top - _bottom);
    double xFor(int index) => points.length == 1
        ? _left + innerWidth / 2
        : _left + index / (points.length - 1) * innerWidth;
    double yFor(double value) =>
        _top + innerHeight - value / yMaximum * innerHeight;

    final gridPaint = Paint()
      ..color = _forecastHairline
      ..strokeWidth = 1;
    final tickCount = (yMaximum / step).round();
    for (var index = 0; index <= tickCount; index++) {
      final value = index * step;
      final y = yFor(value);
      canvas.drawLine(
        Offset(_left, y),
        Offset(size.width - _right, y),
        gridPaint,
      );
      _paintForecastText(
        canvas,
        _quantity(value),
        Offset(_left - 8, y),
        const TextStyle(fontSize: 11, color: _forecastMuted),
        textAlign: TextAlign.right,
        anchorRight: true,
      );
    }

    final labelTarget = size.width < 520 ? 4 : 7;
    final labelEvery = max(1, (points.length / labelTarget).ceil());
    for (var index = 0; index < points.length; index += labelEvery) {
      _paintForecastText(
        canvas,
        _forecastDateLabel(points[index].date),
        Offset(xFor(index), size.height - 8),
        const TextStyle(fontSize: 11, color: _forecastMuted),
        textAlign: TextAlign.center,
      );
    }
    if ((points.length - 1) % labelEvery != 0) {
      _paintForecastText(
        canvas,
        _forecastDateLabel(points.last.date),
        Offset(xFor(points.length - 1), size.height - 8),
        const TextStyle(fontSize: 11, color: _forecastMuted),
        textAlign: TextAlign.center,
      );
    }

    final today = _manilaToday();
    final todayIndex = points.indexWhere(
      (point) =>
          point.date.year == today.year &&
          point.date.month == today.month &&
          point.date.day == today.day,
    );
    if (todayIndex >= 0) {
      final markerPaint = Paint()
        ..color = _forecastFaint
        ..strokeWidth = 1;
      _drawDashedLine(
        canvas,
        Offset(xFor(todayIndex), _top),
        Offset(xFor(todayIndex), _top + innerHeight),
        markerPaint,
        dash: 2,
        gap: 3,
      );
      _paintForecastText(
        canvas,
        'Today',
        Offset(xFor(todayIndex), size.height - 8),
        const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: _forecastInk,
        ),
        textAlign: TextAlign.center,
      );
    }

    final path = Path();
    for (var index = 0; index < points.length; index++) {
      final offset = Offset(xFor(index), yFor(points[index].quantity));
      if (index == 0) {
        path.moveTo(offset.dx, offset.dy);
      } else {
        path.lineTo(offset.dx, offset.dy);
      }
    }
    final forecastPaint = Paint()
      ..color = _forecastAccent
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final end = min(distance + 5, metric.length);
        canvas.drawPath(metric.extractPath(distance, end), forecastPaint);
        distance += 9;
      }
    }
    if (points.length == 1) {
      canvas.drawCircle(
        Offset(xFor(0), yFor(points.first.quantity)),
        3.5,
        forecastPaint,
      );
    }

    final actualByDate = {
      for (final point in actualPoints)
        _businessDate(point.date): point.quantity,
    };
    final actualPaint = Paint()
      ..color = Colors.black
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    for (var index = 0; index < points.length; index++) {
      final actual = actualByDate[_businessDate(points[index].date)];
      if (actual == null) continue;
      final center = Offset(xFor(index), yFor(actual));
      if (index > 0) {
        final previous = actualByDate[_businessDate(points[index - 1].date)];
        if (previous != null) {
          canvas.drawLine(
            Offset(xFor(index - 1), yFor(previous)),
            center,
            actualPaint,
          );
        }
      }
      canvas.drawCircle(center, 3.5, Paint()..color = Colors.white);
      canvas.drawCircle(center, 3.5, Paint()..color = Colors.black);
    }

    final hover = hoverIndex;
    if (hover != null && hover >= 0 && hover < points.length) {
      final hoverPaint = Paint()
        ..color = _forecastLine
        ..strokeWidth = 1;
      canvas.drawLine(
        Offset(xFor(hover), _top),
        Offset(xFor(hover), _top + innerHeight),
        hoverPaint,
      );
      canvas.drawCircle(
        Offset(xFor(hover), yFor(points[hover].quantity)),
        3.5,
        Paint()..color = Colors.white,
      );
      canvas.drawCircle(
        Offset(xFor(hover), yFor(points[hover].quantity)),
        3.5,
        Paint()
          ..color = _forecastAccent
          ..strokeWidth = 2
          ..style = PaintingStyle.stroke,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _ProductForecastChartPainter oldDelegate) =>
      oldDelegate.points != points ||
      oldDelegate.actualPoints != actualPoints ||
      oldDelegate.hoverIndex != hoverIndex;
}

void _drawDashedLine(
  Canvas canvas,
  Offset start,
  Offset end,
  Paint paint, {
  required double dash,
  required double gap,
}) {
  final distance = (end - start).distance;
  final direction = (end - start) / distance;
  var offset = 0.0;
  while (offset < distance) {
    final dashEnd = min(offset + dash, distance);
    canvas.drawLine(
      start + direction * offset,
      start + direction * dashEnd,
      paint,
    );
    offset += dash + gap;
  }
}

double _forecastNiceStep(double raw) {
  final magnitude = pow(10, (log(max(raw, 1)) / ln10).floor()).toDouble();
  final normalized = raw / magnitude;
  final multiplier = normalized <= 1
      ? 1
      : normalized <= 2
      ? 2
      : normalized <= 5
      ? 5
      : 10;
  return multiplier * magnitude;
}

void _paintForecastText(
  Canvas canvas,
  String text,
  Offset anchor,
  TextStyle style, {
  required TextAlign textAlign,
  bool anchorRight = false,
}) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: TextDirection.ltr,
    textAlign: textAlign,
  )..layout();
  final dx = anchorRight
      ? anchor.dx - painter.width
      : textAlign == TextAlign.center
      ? anchor.dx - painter.width / 2
      : anchor.dx;
  canvas.save();
  painter.paint(canvas, Offset(dx, anchor.dy - painter.height / 2));
  canvas.restore();
}

String _forecastDateLabel(DateTime date) {
  const months = <String>[
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  return '${months[date.month - 1]} ${date.day}';
}

String _forecastTooltipDate(DateTime date) {
  const weekdays = <String>['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  return '${weekdays[date.weekday - 1]}, ${_forecastDateLabel(date)}';
}

class _DemandSparklinePainter extends CustomPainter {
  const _DemandSparklinePainter(this.points);

  final List<ForecastDailyPoint> points;

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()
      ..color = _forecastHairline
      ..strokeWidth = 1;
    for (var row = 0; row < 4; row++) {
      final y = (size.height - 8) * row / 3 + 4;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    if (points.isEmpty) return;
    final maximum = points
        .map((point) => point.quantity)
        .fold<double>(0, (current, value) => value > current ? value : current);
    final scale = maximum <= 0 ? 1.0 : maximum;
    final path = Path();
    for (var index = 0; index < points.length; index++) {
      final x = points.length == 1
          ? size.width / 2
          : size.width * index / (points.length - 1);
      final y =
          size.height -
          6 -
          (points[index].quantity / scale) * (size.height - 12);
      if (index == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    final line = Paint()
      ..color = _forecastAccent
      ..strokeWidth = 2.25
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    if (points.length == 1) {
      final y =
          size.height -
          6 -
          (points.single.quantity / scale) * (size.height - 12);
      canvas.drawCircle(Offset(size.width / 2, y), 3.5, line);
      return;
    }
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final end = min(distance + 7, metric.length);
        canvas.drawPath(metric.extractPath(distance, end), line);
        distance += 11;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DemandSparklinePainter oldDelegate) =>
      oldDelegate.points != points;
}

class _CategoryOutlookCard extends StatefulWidget {
  const _CategoryOutlookCard({required this.snapshot, required this.window});

  final PortfolioForecastSnapshot snapshot;
  final ForecastWindow window;

  @override
  State<_CategoryOutlookCard> createState() => _CategoryOutlookCardState();
}

class _CategoryOutlookCardState extends State<_CategoryOutlookCard> {
  bool _showAll = false;

  @override
  Widget build(BuildContext context) {
    final rows = <({String category, UnitDemandForecast unit})>[];
    for (final category in widget.snapshot.categories) {
      for (final unit in category.byUnit.values) {
        rows.add((category: category.category, unit: unit));
      }
    }
    final visible = _showAll ? rows : rows.take(5).toList();
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(24, 18, 24, 13),
            child: Text(
              'Category demand',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: _forecastInk,
              ),
            ),
          ),
          if (rows.isEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(24, 4, 24, 24),
              child: Text('No reliable category totals are available.'),
            ),
          if (rows.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
              decoration: const BoxDecoration(
                color: _forecastBackground,
                border: Border.symmetric(
                  horizontal: BorderSide(color: _forecastHairline),
                ),
              ),
              child: const Row(
                children: [
                  Expanded(
                    child: Text(
                      'Category',
                      style: TextStyle(fontSize: 11, color: _forecastMuted),
                    ),
                  ),
                  SizedBox(
                    width: 55,
                    child: Text(
                      'Unit',
                      style: TextStyle(fontSize: 11, color: _forecastMuted),
                    ),
                  ),
                  SizedBox(
                    width: 72,
                    child: Text(
                      'Forecast',
                      textAlign: TextAlign.right,
                      style: TextStyle(fontSize: 11, color: _forecastMuted),
                    ),
                  ),
                  SizedBox(
                    width: 68,
                    child: Text(
                      'Trend',
                      textAlign: TextAlign.right,
                      style: TextStyle(fontSize: 11, color: _forecastMuted),
                    ),
                  ),
                ],
              ),
            ),
          for (final row in visible)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: _CategoryDemandRow(
                category: row.category,
                unit: row.unit,
                window: widget.window,
              ),
            ),
          if (rows.length > 5)
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 5, 18, 10),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  key: const Key('forecast-category-show-all'),
                  onPressed: () => setState(() => _showAll = !_showAll),
                  style: TextButton.styleFrom(
                    foregroundColor: _forecastAccentDark,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 5,
                    ),
                  ),
                  child: Text(
                    _showAll ? 'Show fewer' : 'Show all ${rows.length}',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _CategoryDemandRow extends StatelessWidget {
  const _CategoryDemandRow({
    required this.category,
    required this.unit,
    required this.window,
  });

  final String category;
  final UnitDemandForecast unit;
  final ForecastWindow window;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(vertical: 10),
    decoration: const BoxDecoration(
      border: Border(bottom: BorderSide(color: _forecastHairline)),
    ),
    child: Row(
      children: [
        Expanded(
          child: Text(
            category,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13, color: _forecastInk),
          ),
        ),
        SizedBox(
          width: 55,
          child: Align(
            alignment: Alignment.centerLeft,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                border: Border.all(color: _forecastLine),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                unit.unit,
                style: const TextStyle(fontSize: 11, color: _forecastBody),
              ),
            ),
          ),
        ),
        SizedBox(
          width: 72,
          child: Text(
            _overviewQuantity(unit.quantityFor(window), unit.unit),
            textAlign: TextAlign.right,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
        ),
        SizedBox(
          width: 68,
          child: Text(
            unit.direction.label,
            textAlign: TextAlign.right,
            style: const TextStyle(fontSize: 11, color: _forecastMuted),
          ),
        ),
      ],
    ),
  );
}

// ---------------------------------------------------------------------------
// FORECAST_OVERVIEW_DEMO_START - HARDCODED UI / SCREENSHOT PROTOTYPE ONLY
// Source of values below: illustrative design fixtures, NOT Supabase, stored
// snapshots, actual demand, or restocking recommendations. Remove this entire
// section together with _forecastOverviewDemoEnabled and its two call sites.
// IMPORTANT: Keep the "DEMO DATA" indicators visible in Chapter 4 screenshots.
// ---------------------------------------------------------------------------
class _DemoRestockPriority {
  const _DemoRestockPriority(this.name, this.category, this.status, this.note);

  final String name;
  final String category;
  final String status;
  final String note;
}

class _DemoRestockPrioritiesCard extends StatelessWidget {
  const _DemoRestockPrioritiesCard();

  // HARDCODED FIXTURES — NOT LIVE RESTOCK RECOMMENDATIONS.
  static const _items = <_DemoRestockPriority>[
    _DemoRestockPriority(
      'Adjustable Wrench',
      'Hand Tools',
      'Restock Suggested',
      'Check replenishment quantity against current stock.',
    ),
    _DemoRestockPriority(
      'Padlock 40 mm',
      'Security Hardware',
      'Review Replenishment',
      'Confirm supplier lead time and safety stock.',
    ),
    _DemoRestockPriority(
      'Tile Adhesive',
      'Tile Installation',
      'Approaching Suggested Stock Level',
      'Inventory is nearing a planning threshold.',
    ),
    _DemoRestockPriority(
      'Hand Drill',
      'Hand Tools',
      'Monitor Stock Level',
      'Continue monitoring; no urgent action established.',
    ),
    _DemoRestockPriority(
      'Cement 40 kg',
      'Masonry Materials',
      'Recommendation Unavailable',
      'Review product history and replenishment limitations.',
    ),
  ];

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _forecastLine),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              const Text(
                'Restock priorities',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: _forecastInk,
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: _forecastAccentSoft,
                  borderRadius: BorderRadius.circular(5),
                ),
                child: const Text(
                  'DEMO DATA',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: _forecastAccentDark,
                  ),
                ),
              ),
            ],
          ),
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Text(
            'Intended store-wide, model-independent planning view. '
            'The entries below are illustrative, not live recommendations.',
            style: TextStyle(fontSize: 11, color: _forecastMuted, height: 1.4),
          ),
        ),
        LayoutBuilder(
          builder: (context, constraints) {
            final compact = constraints.maxWidth < 490;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!compact)
                  const ColoredBox(
                    color: _forecastBackground,
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: Text(
                              'PRODUCT',
                              style: TextStyle(
                                fontSize: 10,
                                color: _forecastMuted,
                              ),
                            ),
                          ),
                          SizedBox(width: 8),
                          Expanded(
                            flex: 4,
                            child: Text(
                              'STATUS / DESCRIPTION',
                              style: TextStyle(
                                fontSize: 10,
                                color: _forecastMuted,
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 90,
                            child: Text(
                              'ACTION',
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                fontSize: 10,
                                color: _forecastMuted,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                for (final item in _items)
                  _DemoPriorityRow(item: item, compact: compact),
              ],
            );
          },
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(20, 12, 20, 16),
          child: Text(
            'UI prototype only. No stock action is calculated or submitted here.',
            style: TextStyle(fontSize: 11, color: _forecastMuted),
          ),
        ),
      ],
    ),
  );
}

class _DemoPriorityRow extends StatelessWidget {
  const _DemoPriorityRow({required this.item, required this.compact});
  final _DemoRestockPriority item;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final name = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          item.name,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: _forecastInk,
          ),
        ),
        Text(
          item.category,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 10, color: _forecastMuted),
        ),
      ],
    );
    final status = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _ForecastDefinition(
          label: item.status,
          definition: _restockStatusDefinitions[item.status] ?? item.note,
        ),
        Text(
          item.note,
          maxLines: compact ? 3 : 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 10, color: _forecastMuted),
        ),
      ],
    );
    final action = TextButton(
      onPressed: () => ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Demo data only. No live restock recommendation is attached to this row.',
          ),
        ),
      ),
      style: TextButton.styleFrom(
        foregroundColor: _forecastAccentDark,
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        minimumSize: const Size(0, 32),
      ),
      child: const Text(
        'View details',
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
      ),
    );

    return Container(
      constraints: const BoxConstraints(minHeight: 64),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: _forecastHairline)),
      ),
      child: compact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                name,
                const SizedBox(height: 8),
                status,
                Align(alignment: Alignment.centerRight, child: action),
              ],
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(flex: 3, child: name),
                const SizedBox(width: 8),
                Expanded(flex: 4, child: status),
                SizedBox(width: 90, child: action),
              ],
            ),
    );
  }
}

class _DemoSalesHistoryCoverageCard extends StatelessWidget {
  const _DemoSalesHistoryCoverageCard();

  // HARDCODED ILLUSTRATIVE COUNTS — 7 + 14 + 18 + 3 = 42.
  // They do not reflect actual recorded sales or model readiness.
  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.fromLTRB(18, 12, 18, 16),
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _forecastLine),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                'Sales History Coverage',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: _forecastInk,
                ),
              ),
            ),
            const _ForecastDefinition(
              label: 'Coverage definitions',
              iconOnly: true,
              definition:
                  'This card is a prototype. The final implementation '
                  'will evaluate all store products independent of selected '
                  'forecast model or product scope, using verified completed-sales '
                  'history and explicit not-evaluated states.',
            ),
            IconButton(
              onPressed: null,
              tooltip: 'Demo card: refresh unavailable',
              icon: const Icon(
                LucideIcons.refreshCw,
                size: 16,
                color: _forecastFaint,
              ),
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
              padding: EdgeInsets.zero,
            ),
          ],
        ),
        const SizedBox(height: 3),
        const Text(
          'Store-wide · independent of selected model',
          style: TextStyle(fontSize: 11, color: _forecastMuted),
        ),
        const SizedBox(height: 10),
        const Text(
          '42 products assessed (illustrative)',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: _forecastInk,
          ),
        ),
        const SizedBox(height: 10),
        const _DemoCoverageBullet(
          count: '7',
          label: 'No recorded sales',
          color: Color(0xFFB45309),
        ),
        const _DemoCoverageBullet(
          count: '14',
          label: 'Limited sales history',
          color: Color(0xFFB45309),
        ),
        const _DemoCoverageBullet(
          count: '18',
          label: 'Sufficient sales history',
          color: Color(0xFF15803D),
        ),
        const _DemoCoverageBullet(
          count: '3',
          label: 'Not evaluated',
          color: _forecastMuted,
        ),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            color: _forecastAccentSoft,
            borderRadius: BorderRadius.circular(5),
          ),
          child: const Text(
            'DEMO DATA · not connected to sales history',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: _forecastAccentDark,
            ),
          ),
        ),
      ],
    ),
  );
}

class _DemoCoverageBullet extends StatelessWidget {
  const _DemoCoverageBullet({
    required this.count,
    required this.label,
    required this.color,
  });
  final String count;
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      children: [
        Icon(LucideIcons.circle, size: 7, color: color),
        const SizedBox(width: 9),
        Expanded(
          child: Text(
            label,
            style: const TextStyle(fontSize: 12, color: _forecastBody),
          ),
        ),
        Text(
          count,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: color,
          ),
        ),
      ],
    ),
  );
}
// FORECAST_OVERVIEW_DEMO_END
// ---------------------------------------------------------------------------

class _PlanningPriorityCard extends StatelessWidget {
  const _PlanningPriorityCard({
    this.historicalReadOnly = false,
    this.unavailable = false,
    this.priorities = const <ReplenishmentPriority>[],
    this.onSelectProduct,
    this.restockPage,
    this.loading = false,
    this.error,
    this.onShowAll,
    this.onShowGuide,
    this.scopeLabel = 'Entire store',
  });

  final bool historicalReadOnly;
  final bool unavailable;
  final StoreRestockPage? restockPage;
  final bool loading;
  final String? error;
  final VoidCallback? onShowAll;
  final VoidCallback? onShowGuide;
  final String scopeLabel;
  final List<ReplenishmentPriority> priorities;
  final ValueChanged<String>? onSelectProduct;

  @override
  Widget build(BuildContext context) {
    // The API returns one globally ranked page from the authorized store.
    final actionable = priorities
        .where(
          (priority) =>
              priority.status == 'recommend_order' ||
              priority.status == 'needs_review',
        )
        .toList(growable: false);
    final visible = actionable.take(5).toList(growable: false);
    final actionCount = restockPage?.totalCount ?? actionable.length;
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 440;
        return Container(
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: _forecastLine),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(24, 18, 18, 13),
                child: Text(
                  'Store Restock Priorities',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: _forecastInk,
                  ),
                ),
              ),
              if (loading && restockPage == null)
                const Padding(
                  padding: EdgeInsets.fromLTRB(24, 0, 24, 12),
                  child: Text(
                    'Loading store-wide recommendations…',
                    style: TextStyle(fontSize: 11, color: _forecastMuted),
                  ),
                ),
              if (restockPage case final page?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                  child: Text(
                    '${historicalReadOnly ? 'Historical preliminary shortfalls (LightGBM selection, Mean28 fallback) · Entire frozen scope' : 'Current LightGBM Restock Guidance · $scopeLabel'} · ${page.totalProducts} products evaluated · ${page.totalCount} ${historicalReadOnly ? 'need review' : 'need action'}'
                    '${page.missingCount > 0 ? ' · ${page.missingCount} missing' : ''}'
                    '${page.staleCount > 0 ? ' · ${page.staleCount} stale' : ''}'
                    '${page.unavailableCount > 0 ? ' · ${page.unavailableCount} unavailable' : ''}',
                    style: const TextStyle(fontSize: 11, color: _forecastMuted),
                  ),
                ),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                  child: Text(
                    error!,
                    style: const TextStyle(fontSize: 11, color: Colors.red),
                  ),
                ),
              if (actionable.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
                  child: Text(
                    unavailable
                        ? (historicalReadOnly
                              ? 'Historical recommendations unavailable.'
                              : 'Store-wide recommendations are unavailable. Refresh to check again.')
                        : (historicalReadOnly
                              ? 'No preliminary shortfalls among eligible historical products.'
                              : 'No actionable recommendations among current available forecasts.'),
                    style: const TextStyle(color: _forecastMuted),
                  ),
                )
              else ...[
                if (!compact)
                  const ColoredBox(
                    color: _forecastBackground,
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 9,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: Text(
                              'PRODUCT',
                              style: TextStyle(
                                fontSize: 11,
                                color: _forecastMuted,
                              ),
                            ),
                          ),
                          Expanded(
                            flex: 4,
                            child: Text(
                              'STATUS',
                              style: TextStyle(
                                fontSize: 11,
                                color: _forecastMuted,
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 94,
                            child: Text(
                              'ACTION',
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                fontSize: 11,
                                color: _forecastMuted,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                for (final priority in visible)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: _RestockPriorityRow(
                      priority: priority,
                      onOpen: onSelectProduct == null
                          ? null
                          : () => onSelectProduct!(priority.productId),
                    ),
                  ),
              ],
              if (restockPage != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 5, 18, 10),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 2,
                      children: [
                        TextButton(
                          key: const Key('forecast-restock-show-all'),
                          onPressed: loading ? null : onShowAll,
                          style: TextButton.styleFrom(
                            foregroundColor: _forecastAccentDark,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 5,
                            ),
                          ),
                          child: Text(
                            'Show all ($actionCount)',
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (!historicalReadOnly)
                          TextButton(
                            onPressed: loading ? null : onShowGuide,
                            style: TextButton.styleFrom(
                              foregroundColor: _forecastAccentDark,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 5,
                              ),
                            ),
                            child: const Text(
                              'Restocking Guide',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _UnavailableRestockRow extends StatelessWidget {
  const _UnavailableRestockRow({required this.item, this.onOpen});

  final UnavailableRestockItem item;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          item.sku.isEmpty
              ? item.productName
              : '${item.productName} - ${item.sku}',
          style: const TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: _forecastInk,
          ),
        ),
        const SizedBox(height: 3),
        Text(
          item.reason,
          style: const TextStyle(fontSize: 11, color: _forecastMuted),
        ),
        if (onOpen != null)
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: onOpen,
              child: const Text('View details'),
            ),
          ),
      ],
    ),
  );
}

class _RestockPriorityRow extends StatelessWidget {
  const _RestockPriorityRow({
    required this.priority,
    required this.onOpen,
    this.showSku = false,
  });

  final ReplenishmentPriority priority;
  final VoidCallback? onOpen;
  final bool showSku;

  @override
  Widget build(BuildContext context) {
    final statusLabel = priority.status == 'recommend_order'
        ? 'Restock Suggested'
        : 'Review Replenishment';
    final definition = _restockStatusDefinitions[statusLabel]!;
    final product = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          priority.productName,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: _forecastInk,
          ),
        ),
        if (showSku && priority.sku.isNotEmpty)
          Text(
            priority.sku,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 11, color: _forecastMuted),
          ),
      ],
    );
    final status = _ForecastDefinition(
      label: statusLabel,
      definition: definition,
    );
    final action = TextButton(
      onPressed: onOpen,
      style: TextButton.styleFrom(
        foregroundColor: _forecastAccentDark,
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        minimumSize: const Size(0, 34),
      ),
      child: const Text(
        'View details',
        maxLines: 2,
        textAlign: TextAlign.right,
        style: TextStyle(fontSize: 11),
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 410;
        return Container(
          constraints: const BoxConstraints(minHeight: 58),
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: const BoxDecoration(
            border: Border(bottom: BorderSide(color: _forecastHairline)),
          ),
          child: compact
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    product,
                    const SizedBox(height: 5),
                    status,
                    Align(alignment: Alignment.centerRight, child: action),
                  ],
                )
              : Row(
                  children: [
                    Expanded(flex: 3, child: product),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 4,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: status,
                      ),
                    ),
                    const SizedBox(width: 4),
                    SizedBox(
                      width: 94,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: action,
                      ),
                    ),
                  ],
                ),
        );
      },
    );
  }
}

const _restockStatusDefinitions = <String, String>{
  'Restock Suggested':
      'The existing restocking logic indicates that additional inventory may be needed based on available stock, forecast demand, and replenishment settings.',
  'Review Replenishment':
      'This product requires administrative review of its replenishment condition. Additional stock is not necessarily required.',
  'Approaching Suggested Stock Level':
      'Current inventory is nearing an established replenishment threshold. Review the product\'s stock and forecast details.',
  'Monitor Stock Level':
      'Continue monitoring this product\'s inventory. An immediate restocking recommendation has not been established.',
  'Review Recommendation':
      'Review the preliminary restock recommendation and its supporting forecast before taking action.',
  'Recommendation Unavailable':
      'A reliable recommendation is currently unavailable. Open Product Forecast to review the available information and limitations.',
};

class _ForecastDefinition extends StatefulWidget {
  const _ForecastDefinition({
    required this.label,
    required this.definition,
    this.iconOnly = false,
    this.headerControl = false,
  });

  final String label;
  final String definition;
  final bool iconOnly;
  final bool headerControl;

  static void dismissOpen() => _ForecastDefinitionState.dismissOpen();

  @override
  State<_ForecastDefinition> createState() => _ForecastDefinitionState();
}

class _ForecastDefinitionState extends State<_ForecastDefinition> {
  static _ForecastDefinitionState? _active;
  final MenuController _controller = MenuController();

  static void dismissOpen() => _active?._dismiss();

  void _show() {
    if (!mounted) return;
    if (_active != this) _active?._dismiss();
    _active = this;
    if (!_controller.isOpen) _controller.open();
  }

  void _dismiss() {
    if (_active == this) _active = null;
    if (_controller.isOpen) _controller.close();
  }

  @override
  void didUpdateWidget(covariant _ForecastDefinition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_controller.isOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _dismiss();
      });
    }
  }

  @override
  void dispose() {
    _dismiss();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MenuAnchor(
    controller: _controller,
    alignmentOffset: const Offset(0, 6),
    style: const MenuStyle(
      backgroundColor: WidgetStatePropertyAll(Colors.white),
      surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
      elevation: WidgetStatePropertyAll(8),
      padding: WidgetStatePropertyAll(EdgeInsets.zero),
      shape: WidgetStatePropertyAll(
        RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(8)),
          side: BorderSide(color: _forecastLine),
        ),
      ),
    ),
    menuChildren: [
      ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: max(160, min(290, MediaQuery.sizeOf(context).width - 24)),
        ),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Text(
            widget.definition,
            softWrap: true,
            style: const TextStyle(
              fontSize: 12,
              height: 1.4,
              color: _forecastBody,
            ),
          ),
        ),
      ),
    ],
    builder: (context, controller, child) => Semantics(
      button: true,
      label: widget.iconOnly
          ? widget.label
          : '${widget.label}. Show definition',
      hint: widget.definition,
      child: MouseRegion(
        onEnter: (_) => _show(),
        onExit: (_) => _dismiss(),
        child: InkWell(
          onTap: () => _controller.isOpen ? _dismiss() : _show(),
          onFocusChange: (hasFocus) {
            if (!hasFocus) _dismiss();
          },
          borderRadius: BorderRadius.circular(4),
          child: widget.iconOnly
              ? widget.headerControl
                    ? const SizedBox(
                        width: 48,
                        height: 48,
                        child: Center(
                          child: Icon(
                            LucideIcons.info,
                            size: 18,
                            color: _forecastAccent,
                          ),
                        ),
                      )
                    : const Padding(
                        padding: EdgeInsets.all(3),
                        child: Icon(
                          LucideIcons.info,
                          size: 17,
                          color: _forecastAccent,
                        ),
                      )
              : Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Text(
                    widget.label,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      color: _forecastBody,
                      decoration: TextDecoration.underline,
                      decorationStyle: TextDecorationStyle.dotted,
                    ),
                  ),
                ),
        ),
      ),
    ),
  );
}

class IndustryOutlookPanel extends StatelessWidget {
  const IndustryOutlookPanel({super.key});

  @override
  Widget build(BuildContext context) => const _Card(
    title: 'Hardware and construction industry outlook',
    icon: LucideIcons.landmark,
    children: [
      _Notice(
        color: Colors.blueGrey,
        icon: LucideIcons.databaseZap,
        text:
            'Industry outlook unavailable: no verified external industry feed is configured. No market trend or growth figure is inferred from store SKU forecasts.',
      ),
      SizedBox(height: 12),
      Text(
        'Credible sources identified for a future integration:',
        style: TextStyle(fontWeight: FontWeight.w800),
      ),
      SizedBox(height: 8),
      Text(
        '• Philippine Statistics Authority Construction Materials Retail Price Index — NCR price indicator, not a demand forecast.\n'
        '• Philippine Statistics Authority approved building-permit statistics — national and regional construction activity, not store-level product demand.',
        style: TextStyle(height: 1.5),
      ),
      SizedBox(height: 8),
      Text(
        'Source attribution, geographic coverage, update date and indicator definitions will be required before any external values are displayed.',
        style: TextStyle(fontSize: 12, color: Color(0xFF475569)),
      ),
    ],
  );
}

class ForecastAnalysisPanel extends StatelessWidget {
  const ForecastAnalysisPanel({
    super.key,
    required this.analysis,
    this.monitoringChart,
    this.loading = false,
    this.error,
    this.stale = false,
    this.emptyTitle = 'Select a product',
    this.emptyMessage =
        'Choose a product and model to view its saved forecast.',
    this.onRetry,
    this.onManualEstimate,
    this.forecastControls,
    this.selectedWindow = ForecastWindow.next28Days,
    this.onWindowChanged,
    this.onViewForecastAccuracy,
    this.restockDecisionSupport,
  });

  final ForecastAnalysis? analysis;
  final Widget? monitoringChart;
  final bool loading;
  final String? error;
  final bool stale;
  final String emptyTitle;
  final String emptyMessage;
  final VoidCallback? onRetry;
  final VoidCallback? onManualEstimate;
  final Widget? forecastControls;
  final ForecastWindow selectedWindow;
  final ValueChanged<ForecastWindow>? onWindowChanged;
  final VoidCallback? onViewForecastAccuracy;
  final Widget? restockDecisionSupport;

  @override
  Widget build(BuildContext context) {
    if (loading && analysis == null && monitoringChart == null) {
      return const SizedBox(
        height: 360,
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (error != null && analysis == null && monitoringChart == null) {
      return _MessageCard(
        icon: LucideIcons.triangleAlert,
        title: 'Forecast unavailable',
        message: error!,
        actionLabel: onRetry == null ? null : 'Try again',
        onAction: onRetry,
      );
    }
    final value = analysis;
    if (value == null) {
      if (monitoringChart != null) return monitoringChart!;
      return _MessageCard(
        icon: LucideIcons.chartNoAxesCombined,
        title: emptyTitle,
        message: emptyMessage,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (value.synthetic)
          const _Notice(
            color: Colors.purple,
            icon: LucideIcons.flaskConical,
            text:
                'Development fixture: this result is synthetic and is not evidence of real-store accuracy.',
          ),
        if (stale)
          const _Notice(
            color: Colors.orange,
            icon: LucideIcons.refreshCw,
            text:
                'This saved forecast is stale. Its dates and demand values are historical; generate a fresh forecast before using restocking guidance.',
          ),
        if (error != null)
          _Notice(
            color: Colors.red,
            icon: LucideIcons.triangleAlert,
            text: error!,
          ),
        if (value.forecast.isColdStart)
          _Notice(
            color: Colors.orange,
            icon: LucideIcons.info,
            text: value.forecast.coldStartReason == 'no_history'
                ? 'No sales history is available: zero is an unknown-demand placeholder, not confirmed zero customer demand.'
                : 'Insufficient history: the forecast uses explicit cold-start behavior and requires review.',
            actionLabel: onManualEstimate == null
                ? null
                : value.recommendation.manualDemandEstimate == null
                ? 'Enter manual estimate'
                : 'Revise manual estimate',
            onAction: onManualEstimate,
          ),
        LayoutBuilder(
          builder: (context, constraints) {
            final forecast =
                monitoringChart ??
                _ForecastCard(
                  analysis: value,
                  controls: forecastControls,
                  selectedWindow: selectedWindow,
                  onWindowChanged: onWindowChanged,
                  onViewForecastAccuracy: onViewForecastAccuracy,
                );
            final recommendation = _RecommendationCard(
              analysis: value,
              comparisonAction: restockDecisionSupport,
            );
            if (MediaQuery.sizeOf(context).width < 1024) {
              return Column(
                children: [
                  forecast,
                  const SizedBox(height: 16),
                  recommendation,
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 2, child: forecast),
                const SizedBox(width: 24),
                Expanded(child: recommendation),
              ],
            );
          },
        ),
        const SizedBox(height: 24),
        _ProductForecastContext(analysis: value),
      ],
    );
  }
}

class _ForecastCard extends StatelessWidget {
  const _ForecastCard({
    required this.analysis,
    required this.selectedWindow,
    this.controls,
    this.onWindowChanged,
    this.onViewForecastAccuracy,
  });

  final ForecastAnalysis analysis;
  final Widget? controls;
  final ForecastWindow selectedWindow;
  final ValueChanged<ForecastWindow>? onWindowChanged;
  final VoidCallback? onViewForecastAccuracy;

  @override
  Widget build(BuildContext context) {
    final forecast = analysis.forecast;
    final chartDays = selectedWindow == ForecastWindow.today
        ? 1
        : selectedWindow.days;
    final viewportWidth = MediaQuery.sizeOf(context).width;
    final contentPadding = viewportWidth >= 640 ? 24.0 : 16.0;
    return Container(
      constraints: MediaQuery.sizeOf(context).width >= 1024
          ? const BoxConstraints(minHeight: 560)
          : null,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _ProductPeriodStrip(
            showFrozenEstimates:
                analysis.dataAdapter == 'frozen_receipt_evaluation',
            forecast: forecast,
            selectedWindow: selectedWindow,
            onWindowChanged: onWindowChanged,
          ),
          Padding(
            padding: EdgeInsets.all(contentPadding),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                LayoutBuilder(
                  builder: (context, constraints) {
                    final title = Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Daily sales and forecast',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: _forecastInk,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${selectedWindow.label} shown • ${forecast.periodStart} onward',
                          style: const TextStyle(
                            fontSize: 12,
                            color: _forecastMuted,
                          ),
                        ),
                      ],
                    );
                    if (MediaQuery.sizeOf(context).width < 640 ||
                        controls == null) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          title,
                          if (controls != null) ...[
                            const SizedBox(height: 12),
                            controls!,
                          ],
                        ],
                      );
                    }
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(child: title),
                        const SizedBox(width: 16),
                        controls!,
                      ],
                    );
                  },
                ),
                const SizedBox(height: 20),
                _OverviewForecastChart(
                  key: const Key('product-demand-trend'),
                  forecastPoints: forecast.daily
                      .take(chartDays)
                      .toList(growable: false),
                  actualPoints: analysis.actualSales
                      .where(
                        (actual) => forecast.daily
                            .take(chartDays)
                            .any(
                              (predicted) =>
                                  _businessDate(predicted.date) ==
                                  _businessDate(actual.date),
                            ),
                      )
                      .toList(growable: false),
                  unit: forecast.unit,
                  includesSimulation:
                      analysis.synthetic ||
                      (analysis.product.sku?.startsWith('SIM-') ?? false),
                  onViewForecastAccuracy: onViewForecastAccuracy,
                  emptyMessage: forecast.isColdStart
                      ? 'No reliable daily forecast is available for this product.'
                      : 'No forecast points were returned.',
                ),
                if (analysis.actualSalesError != null)
                  Text(
                    analysis.actualSalesError!,
                    style: const TextStyle(fontSize: 12, color: Colors.red),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ProductPeriodStrip extends StatelessWidget {
  const _ProductPeriodStrip({
    this.showFrozenEstimates = false,
    required this.forecast,
    required this.selectedWindow,
    required this.onWindowChanged,
  });

  final bool showFrozenEstimates;
  final ForecastSummary forecast;
  final ForecastWindow selectedWindow;
  final ValueChanged<ForecastWindow>? onWindowChanged;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final compact = MediaQuery.sizeOf(context).width < 640;
      final width = compact ? constraints.maxWidth : constraints.maxWidth / 3;
      final firstPoint = forecast.daily.isEmpty ? null : forecast.daily.first;
      final now = _manilaToday();
      final firstPointIsToday =
          firstPoint != null &&
          firstPoint.date.year == now.year &&
          firstPoint.date.month == now.month &&
          firstPoint.date.day == now.day;
      return Wrap(
        children: [
          _ProductPeriodCell(
            width: width,
            compact: compact,
            label: firstPointIsToday
                ? 'Today'
                : firstPoint == null
                ? 'Next forecast day'
                : _forecastDateLabel(firstPoint.date),
            quantity: forecast.isColdStart && !showFrozenEstimates
                ? null
                : forecast.quantityForDays(1),
            unit: forecast.unit,
            note: forecast.isColdStart && !showFrozenEstimates
                ? 'Demand unknown'
                : firstPointIsToday
                ? 'Estimated'
                : 'First forecast day',
          ),
          _ProductPeriodCell(
            width: width,
            compact: compact,
            label: 'Short-term (7 days)',
            quantity: forecast.isColdStart && !showFrozenEstimates
                ? null
                : forecast.quantityForDays(7),
            unit: forecast.unit,
            selected: selectedWindow == ForecastWindow.next7Days,
            onTap: onWindowChanged == null
                ? null
                : () => onWindowChanged!(ForecastWindow.next7Days),
          ),
          _ProductPeriodCell(
            width: width,
            compact: compact,
            label: 'Planning (28 days)',
            quantity: forecast.isColdStart && !showFrozenEstimates
                ? null
                : forecast.quantityForDays(28),
            unit: forecast.unit,
            selected: selectedWindow == ForecastWindow.next28Days,
            onTap: onWindowChanged == null
                ? null
                : () => onWindowChanged!(ForecastWindow.next28Days),
            valueKey: const Key('forecast-total'),
          ),
        ],
      );
    },
  );
}

class _ProductPeriodCell extends StatelessWidget {
  const _ProductPeriodCell({
    required this.width,
    required this.compact,
    required this.label,
    required this.quantity,
    required this.unit,
    this.note,
    this.selected = false,
    this.onTap,
    this.valueKey,
  });

  final double width;
  final bool compact;
  final String label;
  final double? quantity;
  final String unit;
  final String? note;
  final bool selected;
  final VoidCallback? onTap;
  final Key? valueKey;

  @override
  Widget build(BuildContext context) {
    final content = AnimatedContainer(
      duration: const Duration(milliseconds: 150),
      width: width,
      constraints: const BoxConstraints(minHeight: 104),
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 16 : 24,
        vertical: compact ? 16 : 20,
      ),
      decoration: BoxDecoration(
        color: selected ? _forecastBackground : Colors.white,
        border: Border(
          right: const BorderSide(color: _forecastHairline),
          bottom: BorderSide(
            color: selected ? _forecastAccent : _forecastHairline,
            width: selected ? 2 : 1,
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: compact ? 12 : 14,
              color: _forecastMuted,
            ),
          ),
          const SizedBox(height: 5),
          Text(
            key: valueKey,
            quantity == null ? '—' : '${_quantity(quantity!)} $unit',
            style: TextStyle(
              fontSize: compact ? 20 : 24,
              fontWeight: FontWeight.w600,
              letterSpacing: -.3,
              color: _forecastInk,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            note ?? '',
            style: const TextStyle(fontSize: 11, color: _forecastMuted),
          ),
        ],
      ),
    );
    if (onTap == null) return content;
    return InkWell(onTap: onTap, child: content);
  }
}

class _ForecastTechnicalDetails extends StatelessWidget {
  const _ForecastTechnicalDetails({required this.analysis});

  final ForecastAnalysis analysis;

  @override
  Widget build(BuildContext context) {
    final forecast = analysis.forecast;
    return Container(
      decoration: BoxDecoration(
        color: _forecastBackground,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: ExpansionTile(
        key: const Key('forecast-technical-details'),
        title: const Text(
          'Technical model details',
          style: TextStyle(fontWeight: FontWeight.w800),
        ),
        subtitle: const Text('Source, provenance and seasonal context'),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          _Metric('Model', '${forecast.model} v${forecast.version}'),
          _Metric(
            'Execution source',
            analysis.synthetic
                ? 'Development fixture backend'
                : 'Live authenticated Supabase-backed API',
          ),
          _Metric(
            'Historical sales context',
            analysis.synthetic
                ? 'Synthetic development fixture'
                : (analysis.product.sku?.startsWith('SIM-') ?? false)
                ? 'Imported synthetic simulation sales (SIM SKU)'
                : 'Supabase sales history (may include staging or test records)',
          ),
          _Metric('Forecast provenance code', forecast.provenance),
          _Metric('Generated', _timestamp(forecast.generatedAt)),
          _Metric(
            analysis.dataAdapter == 'frozen_receipt_evaluation'
                ? 'Historical cutoff'
                : 'Source data as of',
            _timestamp(forecast.sourceDataAsOf),
          ),
          if (forecast.isExperimental && forecast.seasonalContext != null) ...[
            const Divider(height: 28),
            const Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'Experimental seasonal context',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
            ),
            const SizedBox(height: 8),
            _Metric(
              'Seasonal classification',
              _readable(
                forecast.seasonalContext!.seasonalRelevance,
              ).toUpperCase(),
            ),
            _Metric(
              'Evidence',
              _readable(forecast.seasonalContext!.evidenceLevel),
            ),
            _Metric(
              'Upcoming transition',
              forecast.seasonalContext!.nextTransitionDate == null
                  ? 'No configured transition found'
                  : '${_readable(forecast.seasonalContext!.nextTransition ?? 'unknown')} '
                        'on ${forecast.seasonalContext!.nextTransitionDate!.toIso8601String().split('T').first}',
            ),
            Text(
              forecast.experimentalFallbackReason == null
                  ? 'Seasonal calendar features influence this experimental forecast only. No fixed demand multiplier is applied.'
                  : 'Effective model: ${_snapshotModelLabel(forecast.model)} fallback. ${_forecastWarningMessage(forecast.experimentalFallbackReason!)}',
              style: const TextStyle(color: _forecastMuted, fontSize: 12),
            ),
            const SizedBox(height: 6),
            const Text(
              'Replenishment remains calculated from the existing validated LightGBM model.',
              style: TextStyle(
                color: Color(0xFF9A3412),
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _RecommendationCard extends StatelessWidget {
  const _RecommendationCard({required this.analysis, this.comparisonAction});

  final ForecastAnalysis analysis;
  final Widget? comparisonAction;

  @override
  Widget build(BuildContext context) {
    final historical = analysis.dataAdapter == 'frozen_receipt_evaluation';
    final reference = analysis.preliminaryRestockingInsight;
    final selected = analysis.selectedModelPreliminaryInsight;
    final selectedModel = analysis.forecast.requestedModel;
    final modelLabel = switch (selectedModel) {
      'mean28' => 'Mean28',
      'lightgbm' => 'LightGBM',
      'blend' || 'calibrated_blend' => 'Calibrated Blend',
      'seasonal_experimental' => 'Seasonal Experimental',
      _ => selectedModel,
    };
    final selectedEvidenceMissing =
        selected == null && selectedModel != 'lightgbm';
    final preliminary = selected ?? reference;
    final producerLabel = selectedEvidenceMissing
        ? 'unavailable'
        : '${preliminary.forecastModel} v${preliminary.forecastVersion}';
    final provisional =
        !selectedEvidenceMissing &&
        preliminary.reliability == PreliminaryReliability.provisional;
    final unavailable =
        selectedEvidenceMissing ||
        preliminary.reliability == PreliminaryReliability.unavailable;
    final suggestion = unavailable
        ? null
        : preliminary.suggestedRestockQuantity;
    final predicted = selectedEvidenceMissing
        ? null
        : preliminary.predictedDemand;
    final saleable = preliminary.availableInventory;
    final referenceUsable =
        reference.reliability != PreliminaryReliability.unavailable;
    final selectedDemand = selected?.predictedDemand;
    final referenceDemand = reference.predictedDemand;
    final comparable =
        selectedModel != 'lightgbm' &&
        analysis.preliminaryComparisonEligible &&
        selected != null &&
        selected.reliability == PreliminaryReliability.normal &&
        reference.reliability == PreliminaryReliability.normal &&
        selected.planningHorizonDays == 28 &&
        reference.planningHorizonDays == 28 &&
        selected.inventoryUnit.toLowerCase() ==
            reference.inventoryUnit.toLowerCase() &&
        selectedDemand != null &&
        selectedDemand.isFinite &&
        selectedDemand >= 0 &&
        referenceDemand != null &&
        referenceDemand.isFinite &&
        referenceDemand >= 0;
    final demandDifference = comparable
        ? (selectedDemand! - referenceDemand!).abs()
        : 0.0;
    final largerDemand = comparable
        ? max(selectedDemand!, referenceDemand!)
        : 0.0;
    final disagreement = largerDemand > 0
        ? demandDifference / largerDemand
        : 0.0;
    final strongDisagreement =
        comparable && demandDifference >= 5 && disagreement >= .50;
    final standardDisagreement =
        comparable && demandDifference >= 2 && disagreement >= .30;
    final daily = predicted == null || predicted <= 0
        ? null
        : predicted / preliminary.planningHorizonDays;
    final coverDays = daily == null || saleable == null
        ? null
        : (saleable / daily).floor();
    final viewportWidth = MediaQuery.sizeOf(context).width;
    final cardPadding = viewportWidth >= 640 ? 24.0 : 16.0;
    return Container(
      width: double.infinity,
      constraints: MediaQuery.sizeOf(context).width >= 1024
          ? const BoxConstraints(minHeight: 560)
          : null,
      padding: EdgeInsets.all(cardPadding),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: (suggestion ?? 0) > 0
                  ? _forecastAccentSoft
                  : _forecastBackground,
              borderRadius: BorderRadius.circular(9),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  provisional
                      ? 'Provisional estimate'
                      : 'Preliminary suggested restock',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: _forecastBody,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  'Selected model: $modelLabel',
                  style: const TextStyle(fontSize: 12, color: _forecastMuted),
                ),
                const SizedBox(height: 6),
                if (suggestion == null)
                  const Text(
                    'Unavailable',
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w600,
                      color: _forecastInk,
                    ),
                  )
                else if (suggestion! > 0)
                  Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: _quantity(suggestion!),
                          style: const TextStyle(
                            fontSize: 48,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -1,
                            color: _forecastAccentDark,
                          ),
                        ),
                        TextSpan(
                          text: ' ${preliminary.inventoryUnit}',
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w500,
                            color: _forecastBody,
                          ),
                        ),
                      ],
                    ),
                    key: const Key('preliminary-suggested-quantity'),
                  )
                else
                  const Text(
                    'No restock suggested',
                    key: Key('preliminary-suggested-quantity'),
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w600,
                      color: _forecastInk,
                    ),
                  ),
                const SizedBox(height: 10),
                Text(
                  suggestion == null
                      ? (selectedEvidenceMissing
                            ? 'A matching selected-model preliminary estimate is unavailable. Refresh after the forecasting API is updated.'
                            : preliminary.limitations.isNotEmpty
                            ? preliminary.limitations.join(' ')
                            : 'A valid supporting forecast and saleable inventory are required.')
                      : suggestion! > 0
                      ? 'About ${_withUnit(predicted, preliminary.inventoryUnit)} are expected over ${preliminary.planningHorizonDays} days. ${historical ? 'Reconstructed stock at cutoff' : 'Current saleable stock'} is ${_withUnit(saleable, preliminary.inventoryUnit)}.'
                      : '${historical ? 'Reconstructed stock' : 'Current saleable stock'} should cover the expected ${preliminary.planningHorizonDays}-day demand.',
                  style: const TextStyle(
                    fontSize: 13,
                    color: _forecastBody,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
          if (comparisonAction != null) ...[
            const SizedBox(height: 12),
            comparisonAction!,
          ],
          if (provisional) ...[
            const SizedBox(height: 10),
            Text(
              'Needs administrator review. '
              '${preliminary.reliabilityCode == 'provisional' ? 'This quantity is based on limited sales history.' : 'Supporting forecast reliability is not confirmed by this server.'}'
              '${analysis.forecast.isColdStart ? ' This is a separate supporting estimate; the selected forecast remains unavailable or limited.' : ''}',
              style: const TextStyle(
                fontSize: 13,
                height: 1.45,
                color: _forecastBody,
              ),
            ),
          ],
          if (strongDisagreement || standardDisagreement) ...[
            const SizedBox(height: 10),
            _Notice(
              color: Colors.orange,
              icon: LucideIcons.triangleAlert,
              text: strongDisagreement
                  ? 'Large model disagreement. These models predict significantly different demand. Review both estimates before restocking.'
                  : 'The selected model and LightGBM predict different demand. Review both estimates before restocking.',
            ),
          ],
          if (selectedModel != 'lightgbm' &&
              selected != null &&
              !analysis.preliminaryComparisonEligible) ...[
            const SizedBox(height: 10),
            Text(
              historical
                  ? 'Independent model comparison is not evaluated for cold-start fallback forecasts.'
                  : 'The saved forecasts could not be aligned by date and unit, so a model difference is unavailable.',
              style: TextStyle(fontSize: 12, color: _forecastMuted),
            ),
          ],
          const SizedBox(height: 16),
          _RecommendationMetric(
            historical ? 'Reconstructed stock at cutoff' : 'Saleable stock',
            _withUnit(
              preliminary.availableInventory,
              preliminary.inventoryUnit,
            ),
            key: const Key('preliminary-current-stock'),
          ),
          _RecommendationMetric(
            'Expected demand, ${preliminary.planningHorizonDays} days',
            _withUnit(predicted, preliminary.inventoryUnit),
            key: const Key('preliminary-predicted-demand'),
          ),
          _RecommendationMetric(
            historical ? 'Historical stock lasts' : 'Current stock lasts',
            coverDays == null ? 'Unavailable' : 'About $coverDays days',
          ),
          const SizedBox(height: 14),
          Text(
            'LightGBM preliminary comparison',
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: _forecastInk,
            ),
          ),
          const SizedBox(height: 5),
          _RecommendationMetric(
            'LightGBM expected demand, 28 days',
            (referenceUsable || historical)
                ? _withUnit(reference.predictedDemand, reference.inventoryUnit)
                : 'Unavailable',
          ),
          _RecommendationMetric(
            'LightGBM preliminary shortfall',
            referenceUsable
                ? _withUnit(
                    reference.suggestedRestockQuantity,
                    reference.inventoryUnit,
                  )
                : 'Unavailable',
          ),
          if (reference.reliability != PreliminaryReliability.normal &&
              reference.limitations.isNotEmpty)
            Text(
              reference.limitations.join(' '),
              style: const TextStyle(fontSize: 12, color: _forecastMuted),
            ),
          const SizedBox(height: 10),
          Text(
            'Selected forecast producer: $producerLabel. '
            '${historical ? 'Historical preliminary estimate using reconstructed stock where available. Nothing is ordered. ' : 'Uses the saved 28-day forecast and current saleable stock. Guidance only - nothing is ordered. '}'
            '${selectedEvidenceMissing ? 'Selected-model guidance is unavailable.' : preliminary.limitations.join(' ')}',
            style: const TextStyle(
              fontSize: 12,
              height: 1.45,
              color: _forecastMuted,
            ),
          ),
        ],
      ),
    );
  }
}

class _RecommendationMetric extends StatelessWidget {
  const _RecommendationMetric(this.label, this.value, {super.key});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(vertical: 10),
    decoration: const BoxDecoration(
      border: Border(top: BorderSide(color: _forecastHairline)),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Text(
            label,
            style: const TextStyle(fontSize: 14, color: _forecastMuted),
          ),
        ),
        const SizedBox(width: 16),
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: const TextStyle(fontSize: 14, color: _forecastInk),
          ),
        ),
      ],
    ),
  );
}

class _ProductForecastContext extends StatefulWidget {
  const _ProductForecastContext({required this.analysis});

  final ForecastAnalysis analysis;

  @override
  State<_ProductForecastContext> createState() =>
      _ProductForecastContextState();
}

class _ProductForecastContextState extends State<_ProductForecastContext> {
  bool _showAllLimitations = false;

  @override
  Widget build(BuildContext context) {
    final analysis = widget.analysis;
    final forecast = analysis.forecast;
    final seasonalContext = forecast.seasonalContext;
    final seasonal = forecast.experimentalFallbackReason != null
        ? 'Not applied · ${_forecastWarningMessage(forecast.experimentalFallbackReason!)}'
        : seasonalContext == null
        ? 'Not available for this forecast method'
        : '${_readable(seasonalContext.seasonalRelevance)} · ${_readable(seasonalContext.evidenceLevel)}';
    final quality = forecast.isColdStart
        ? forecast.coldStartReason == 'no_history'
              ? 'No recorded sales history'
              : 'Insufficient history'
        : forecast.warnings.isEmpty
        ? 'No forecast warnings reported'
        : '${forecast.warnings.length} warning(s) reported';

    final additionalLimitations = <String>[
      'Promotions, local projects, or price changes may affect future demand.',
      'Forecast reliability depends on available and accurate sales history.',
      ...forecast.warnings.map(_forecastWarningMessage),
    ];

    final contextPadding = MediaQuery.sizeOf(context).width >= 640
        ? 20.0
        : 16.0;

    final limitationsCard = _ForecastLimitationsCard(
      additionalLimitations: additionalLimitations,
      expanded: _showAllLimitations,
      onToggle: () =>
          setState(() => _showAllLimitations = !_showAllLimitations),
    );

    final about = Container(
      padding: EdgeInsets.symmetric(horizontal: contextPadding, vertical: 16),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _forecastLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'About this forecast',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: _forecastInk,
            ),
          ),
          const SizedBox(height: 4),
          const _ForecastContextMetric(
            'Sales history',
            'Not exposed by this response',
          ),
          _ForecastContextMetric('Data quality', quality),
          _ForecastContextMetric('Seasonal pattern', seasonal),
          const SizedBox(height: 6),
          if (analysis.synthetic ||
              (analysis.product.sku?.startsWith('SIM-') ?? false))
            const Text(
              'Simulation/demo data',
              style: TextStyle(fontSize: 11, color: _forecastFaint),
            ),
        ],
      ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        if (MediaQuery.sizeOf(context).width < 768) {
          return Column(
            children: [limitationsCard, const SizedBox(height: 16), about],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: limitationsCard),
            const SizedBox(width: 24),
            Expanded(child: about),
          ],
        );
      },
    );
  }
}

class _ForecastLimitationsCard extends StatelessWidget {
  const _ForecastLimitationsCard({
    required this.additionalLimitations,
    required this.expanded,
    required this.onToggle,
  });

  static const _alwaysVisibleLimitations = <String>[
    'Predictions are estimates, not guaranteed sales.',
    'Stockouts may cause recorded sales to understate true demand.',
  ];

  final List<String> additionalLimitations;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final horizontalPadding = MediaQuery.sizeOf(context).width >= 640
        ? 20.0
        : 16.0;
    final totalLimitations =
        _alwaysVisibleLimitations.length + additionalLimitations.length;
    return Container(
      width: double.infinity,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: const Color(0xFFFFFBEB),
        border: Border.all(color: const Color(0xFFFDE68A)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Stack(
        children: [
          const Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 4,
            child: ColoredBox(color: Color(0xFFD97706)),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(
              horizontalPadding + 4,
              16,
              horizontalPadding,
              16,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  children: [
                    Icon(
                      LucideIcons.triangleAlert,
                      size: 16,
                      color: Color(0xFFD97706),
                    ),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Important Forecast Limitations',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF92400E),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                for (final limitation in _alwaysVisibleLimitations)
                  _ForecastLimitationBullet(text: limitation),
                AnimatedSize(
                  duration: const Duration(milliseconds: 200),
                  curve: const Cubic(.23, 1, .32, 1),
                  alignment: Alignment.topCenter,
                  child: expanded
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final limitation in additionalLimitations)
                              _ForecastLimitationBullet(text: limitation),
                          ],
                        )
                      : const SizedBox.shrink(),
                ),
                if (additionalLimitations.isNotEmpty)
                  TextButton(
                    onPressed: onToggle,
                    style: TextButton.styleFrom(
                      foregroundColor: const Color(0xFF92400E),
                      padding: const EdgeInsets.only(top: 4),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      textStyle: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    child: Text(
                      expanded
                          ? 'Show less'
                          : 'Read all limitations ($totalLimitations)',
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ForecastLimitationBullet extends StatelessWidget {
  const _ForecastLimitationBullet({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 20, bottom: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(top: 7),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Color(0xFFD97706),
              shape: BoxShape.circle,
            ),
            child: SizedBox(width: 4, height: 4),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(
              fontSize: 14,
              height: 1.4,
              color: _forecastInk,
            ),
          ),
        ),
      ],
    ),
  );
}

class _ForecastContextMetric extends StatelessWidget {
  const _ForecastContextMetric(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(vertical: 8),
    decoration: const BoxDecoration(
      border: Border(bottom: BorderSide(color: _forecastHairline)),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 13, color: _forecastMuted),
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Text(
            value,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.right,
            style: const TextStyle(fontSize: 13, color: _forecastInk),
          ),
        ),
      ],
    ),
  );
}

// FORECAST_ACCURACY_DEMO_START -------------------------------------------------
// TEMPORARY HARDCODED CHAPTER 4 UI PROTOTYPE — DEMO DATA, NOT REAL EVALUATIONS.
// These values have NOT been calculated from Supabase, saved forecasts or sales.
// This widget is gated by --dart-define=FORECAST_ACCURACY_DEMO=true.
// TODO(FORECAST_ACCURACY_DEMO): Delete the widget and demo branch once genuine
// completed saved-forecast evaluations can populate the existing live widgets.
// Illustrative math: (|112-100| + |95-105|) / (100+105) *100 = 10.7% WAPE;
// bias: ((112+95) - (100+105)) / (100+105) *100 = +1.0% (rounded).
class _ForecastAccuracyDemo extends StatefulWidget {
  const _ForecastAccuracyDemo({required this.productName, required this.unit});

  final String productName;
  final String unit;

  @override
  State<_ForecastAccuracyDemo> createState() => _ForecastAccuracyDemoState();
}

class _ForecastAccuracyDemoState extends State<_ForecastAccuracyDemo> {
  bool _showMethodology = false;

  Widget _card(Widget child) => Container(
    width: double.infinity,
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _trackingLine),
      borderRadius: BorderRadius.circular(12),
    ),
    child: child,
  );

  Widget _label(String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 11, color: _trackingMuted),
        ),
        const SizedBox(height: 5),
        Text(
          value,
          style: const TextStyle(
            fontSize: 19,
            fontWeight: FontWeight.w600,
            color: _trackingInk,
          ),
        ),
      ],
    ),
  );

  Widget _monitorRow(String period, String progress, double fraction) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: LayoutBuilder(
          builder: (context, limits) {
            final label = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.productName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: _trackingInk,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  period,
                  style: const TextStyle(fontSize: 12, color: _trackingMuted),
                ),
                const SizedBox(height: 3),
                const Text(
                  'Eligibility: Awaiting period completion',
                  style: TextStyle(fontSize: 11, color: _trackingAccentStrong),
                ),
              ],
            );
            final meter = Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  progress,
                  style: const TextStyle(fontSize: 12, color: _trackingBody),
                ),
                const SizedBox(height: 7),
                ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: LinearProgressIndicator(
                    value: fraction,
                    minHeight: 5,
                    color: _trackingAccent,
                    backgroundColor: _trackingLine,
                  ),
                ),
              ],
            );
            if (limits.maxWidth < 390) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [label, const SizedBox(height: 10), meter],
              );
            }
            return Row(
              children: [
                Expanded(child: label),
                const SizedBox(width: 14),
                SizedBox(width: 116, child: meter),
              ],
            );
          },
        ),
      );

  Widget _tableRow(
    List<String> values,
    List<int> widths, {
    bool header = false,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 13),
      decoration: BoxDecoration(
        color: header ? _trackingSubtle : Colors.white,
        border: const Border(bottom: BorderSide(color: _trackingLine)),
      ),
      child: Row(
        children: [
          for (var i = 0; i < values.length; i++)
            Expanded(
              flex: widths[i],
              child: Padding(
                padding: EdgeInsets.only(left: i == 0 ? 0 : 9),
                child: Text(
                  values[i],
                  maxLines: header ? 3 : 4,
                  overflow: TextOverflow.ellipsis,
                  textAlign: i == 0 ? TextAlign.left : TextAlign.right,
                  style: TextStyle(
                    fontSize: header ? 11 : 12,
                    color: header ? _trackingMuted : _trackingInk,
                    fontWeight: header ? FontWeight.w500 : FontWeight.w600,
                    height: 1.35,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _horizontalTable({
    required double minimumWidth,
    required List<Widget> rows,
  }) => _card(
    LayoutBuilder(
      builder: (context, limits) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SizedBox(
          width: max(minimumWidth, limits.maxWidth),
          child: Column(children: rows),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _card(
          Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 12,
                  runSpacing: 10,
                  children: [
                    const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.insights_outlined,
                          color: _trackingAccent,
                          size: 25,
                        ),
                        SizedBox(width: 10),
                        Text(
                          'Forecast performance preview',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                            color: _trackingInk,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Text(
                  'Illustrative interface for monitoring saved 28-day forecasts '
                  'and evaluating completed periods against recorded customer sales.',
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.45,
                    color: _trackingMuted,
                  ),
                ),
                const SizedBox(height: 18),
                LayoutBuilder(
                  builder: (context, limits) {
                    final values = [
                      _label('Saved forecasts monitored', '4'),
                      _label('Completed eligible evaluations', '2'),
                      _label('Current status', '2 awaiting evaluation'),
                    ];
                    if (limits.maxWidth < 540) {
                      return Wrap(
                        spacing: 22,
                        runSpacing: 14,
                        children: [
                          for (final value in values)
                            SizedBox(
                              width: limits.maxWidth < 350
                                  ? limits.maxWidth
                                  : (limits.maxWidth - 22) / 2,
                              child: value,
                            ),
                        ],
                      );
                    }
                    return Row(
                      children: [
                        for (final value in values) Expanded(child: value),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 16),
                const Divider(color: _trackingLine),
                const SizedBox(height: 12),
                const Text(
                  'Monitored 28-day forecasts',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: _trackingInk,
                  ),
                ),
                _monitorRow('Nov 1–28, 2026', '19 / 28 days', 19 / 28),
                const Divider(height: 1, color: _trackingLine),
                _monitorRow('Nov 15–Dec 12, 2026', '5 / 28 days', 5 / 28),
                const SizedBox(height: 5),
                const Text(
                  'Example monitoring progress only. Periods and '
                  'percentages are not linked to saved forecasts.',
                  style: TextStyle(fontSize: 11, color: _trackingMuted),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
        const Text(
          'Historical Forecast Performance',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w600,
            color: _trackingInk,
          ),
        ),
        const SizedBox(height: 5),
        const Text(
          'Sample evaluation summary by inventory unit · '
          'not measured system accuracy',
          style: TextStyle(fontSize: 12, color: _trackingMuted),
        ),
        const SizedBox(height: 10),
        _horizontalTable(
          minimumWidth: 610,
          rows: [
            _tableRow(
              [
                'Inventory Unit',
                'Eligible Evaluations',
                'WAPE',
                'Forecast Bias',
              ],
              [25, 27, 23, 25],
              header: true,
            ),
            _tableRow([widget.unit, '2', '10.7%', '+1.0%'], [25, 27, 23, 25]),
          ],
        ),
        const SizedBox(height: 18),
        const Text(
          'Completed forecast evaluations · sample records',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: _trackingInk,
          ),
        ),
        const SizedBox(height: 10),
        _horizontalTable(
          minimumWidth: 850,
          rows: [
            _tableRow(
              [
                'Saved / Product',
                'Forecast Period',
                'Forecasted Demand',
                'Actual Sales',
                'Status',
              ],
              [29, 23, 17, 16, 15],
              header: true,
            ),
            _tableRow(
              [
                'Jul 31, 2026\n${widget.productName}',
                'Aug 1–28, 2026',
                '112 ${widget.unit}',
                '100 ${widget.unit}',
                'Evaluated',
              ],
              [29, 23, 17, 16, 15],
            ),
            _tableRow(
              [
                'Aug 31, 2026\n${widget.productName}',
                'Sep 1–28, 2026',
                '95 ${widget.unit}',
                '105 ${widget.unit}',
                'Evaluated',
              ],
              [29, 23, 17, 16, 15],
            ),
          ],
        ),
        const SizedBox(height: 14),
        _card(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                onTap: () =>
                    setState(() => _showMethodology = !_showMethodology),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 13,
                  ),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'How is forecast performance measured?',
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                color: _trackingInk,
                                fontSize: 13,
                              ),
                            ),
                            SizedBox(height: 3),
                            Text(
                              'Data eligibility, WAPE and Bias',
                              style: TextStyle(
                                color: _trackingMuted,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        _showMethodology
                            ? Icons.keyboard_arrow_up
                            : Icons.keyboard_arrow_down,
                        color: _trackingMuted,
                      ),
                    ],
                  ),
                ),
              ),
              if (_showMethodology)
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 0, 16, 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Divider(color: _trackingLine),
                      SizedBox(height: 12),
                      Text(
                        'WAPE = Σ|forecast − actual| ÷ Σactual × 100',
                        style: TextStyle(fontSize: 12, color: _trackingInk),
                      ),
                      SizedBox(height: 8),
                      Text(
                        'Bias = (Σforecast − Σactual) ÷ Σactual × 100',
                        style: TextStyle(fontSize: 12, color: _trackingInk),
                      ),
                      SizedBox(height: 9),
                      Text(
                        'Example: forecast totals 207 and actual sales '
                        'total 205, so WAPE = 22/205 = 10.7% and Bias = '
                        '2/205 = +1.0%. A saved 28-day period must finish '
                        'before real sales can be evaluated.',
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.45,
                          color: _trackingMuted,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        const Text(
          'DEMONSTRATION ONLY: Values above are hardcoded '
          'illustrations for a UI prototype, not measured forecast results.',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: _trackingAccentStrong,
          ),
        ),
      ],
    );
  }
}
// FORECAST_ACCURACY_DEMO_END ---------------------------------------------------

class _TrackingForecastAccuracy extends StatefulWidget {
  const _TrackingForecastAccuracy({
    required this.report,
    required this.loading,
    this.error,
    this.onRetry,
    this.onPageChanged,
  });

  final ForecastPerformanceReport? report;
  final bool loading;
  final String? error;
  final VoidCallback? onRetry;
  final ValueChanged<int>? onPageChanged;

  @override
  State<_TrackingForecastAccuracy> createState() =>
      _TrackingForecastAccuracyState();
}

class _TrackingForecastAccuracyState extends State<_TrackingForecastAccuracy> {
  bool _explanationOpen = false;

  @override
  Widget build(BuildContext context) {
    final report = widget.report;
    final verified = report?.verifiedPerformance;
    if (verified != null) {
      return _TrackingVerifiedAccuracy(
        report: verified,
        loading: widget.loading,
        error: widget.error,
        onRetry: widget.onRetry,
        onPageChanged: widget.onPageChanged,
      );
    }
    Widget content;
    if (widget.loading && report == null) {
      content = const _TrackingAccuracyStateCard(
        icon: LucideIcons.hourglass,
        title: 'Loading forecast accuracy',
        message: 'Retrieving saved forecasts and completed evaluations.',
        loading: true,
      );
    } else if (widget.error != null && report == null) {
      content = _TrackingAccuracyStateCard(
        icon: LucideIcons.triangleAlert,
        title: 'Forecast accuracy unavailable',
        message: widget.error!,
        actionLabel: widget.onRetry == null ? null : 'Retry',
        onAction: widget.onRetry,
      );
    } else if (report == null) {
      content = const _TrackingAccuracyStateCard(
        icon: LucideIcons.chartNoAxesCombined,
        title: 'Forecast accuracy not loaded',
        message: 'Refresh tracking to load saved forecast performance.',
      );
    } else {
      final evaluated = report.items
          .where((item) => item.evaluable)
          .toList(growable: false);
      final monitored = report.items
          .where((item) => !item.evaluable)
          .toList(growable: false);
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _TrackingAccuracyMainCard(
            report: report,
            evaluated: evaluated,
            monitored: monitored,
          ),
          if (report.dataSourceAvailable &&
              report.dataSourceWarning != null) ...[
            const SizedBox(height: 12),
            _TrackingInfoNotice(text: report.dataSourceWarning!),
          ],
          if (widget.error != null) ...[
            const SizedBox(height: 12),
            _TrackingInfoNotice(
              text: widget.error!,
              actionLabel: widget.onRetry == null ? null : 'Retry',
              onAction: widget.onRetry,
            ),
          ],
          const SizedBox(height: 16),
          _TrackingCompletedAccuracy(
            summaries: report.summariesByUnit,
            items: evaluated,
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        content,
        const SizedBox(height: 16),
        _TrackingPerformanceDisclosure(
          open: _explanationOpen,
          report: report,
          onToggle: () => setState(() => _explanationOpen = !_explanationOpen),
        ),
      ],
    );
  }
}

class _TrackingAccuracyStateCard extends StatelessWidget {
  const _TrackingAccuracyStateCard({
    required this.icon,
    required this.title,
    required this.message,
    this.loading = false,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String message;
  final bool loading;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(24),
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _trackingLine),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _TrackingStatusIcon(icon: icon),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: _trackingInk,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                message,
                style: const TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  color: _trackingMuted,
                ),
              ),
              if (loading) ...[
                const SizedBox(height: 18),
                const LinearProgressIndicator(
                  minHeight: 3,
                  color: _trackingAccent,
                  backgroundColor: _trackingLine,
                ),
              ],
              if (actionLabel != null) ...[
                const SizedBox(height: 10),
                TextButton(onPressed: onAction, child: Text(actionLabel!)),
              ],
            ],
          ),
        ),
      ],
    ),
  );
}

class _TrackingStatusIcon extends StatelessWidget {
  const _TrackingStatusIcon({required this.icon});

  final IconData icon;

  @override
  Widget build(BuildContext context) => Container(
    width: 36,
    height: 36,
    decoration: BoxDecoration(
      color: _trackingAccentSoft,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Icon(icon, size: 18, color: _trackingAccent),
  );
}

class _TrackingAccuracyMainCard extends StatelessWidget {
  const _TrackingAccuracyMainCard({
    required this.report,
    required this.evaluated,
    required this.monitored,
  });

  final ForecastPerformanceReport report;
  final List<ForecastPerformanceItem> evaluated;
  final List<ForecastPerformanceItem> monitored;

  @override
  Widget build(BuildContext context) {
    final hasItems = report.items.isNotEmpty;
    final dataUnavailable = !report.dataSourceAvailable;
    final awaitingCompletion = monitored.any(
      (item) => item.evaluationStatus == 'awaiting_completion',
    );
    final title = !hasItems
        ? 'No saved forecasts yet'
        : dataUnavailable
        ? 'Forecast accuracy unavailable'
        : evaluated.isEmpty
        ? awaitingCompletion
              ? 'Awaiting completed forecasts'
              : 'No eligible evaluations yet'
        : 'Forecast performance available';
    final message = !hasItems
        ? 'Accuracy monitoring begins after an immutable 28-day forecast has been saved.'
        : dataUnavailable
        ? (report.dataSourceWarning ??
              'Recorded sales are currently unavailable for evaluation.')
        : evaluated.isEmpty
        ? awaitingCompletion
              ? 'Accuracy becomes eligible the day after each full forecast period ends in Asia/Manila, once completed sales are available.'
              : 'Saved windows are not yet eligible. Review each window below for its specific data limitation.'
        : 'Completed eligible forecasts are compared with recorded customer sales for the same forecast periods.';
    final status = !hasItems
        ? 'No saved forecasts'
        : dataUnavailable
        ? 'Data unavailable'
        : evaluated.isNotEmpty
        ? 'Results available'
        : _trackingEvaluationStatus(monitored);

    // PHASE_3C_LIVE_ACCURACY_DEMO_LAYOUT_V1
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _trackingLine),
        borderRadius: BorderRadius.circular(12),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) => Padding(
          padding: EdgeInsets.all(constraints.maxWidth < 600 ? 16 : 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Icon(
                    LucideIcons.chartNoAxesCombined,
                    color: _trackingAccent,
                    size: 22,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      title,
                      key: !hasItems
                          ? const Key('forecast-performance-empty')
                          : null,
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        color: _trackingInk,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                message,
                style: const TextStyle(
                  fontSize: 13,
                  height: 1.45,
                  color: _trackingBody,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Operational accuracy: LightGBM only. Comparing all four models requires a separate, fair evaluation.',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color: _trackingMuted,
                ),
              ),
              const SizedBox(height: 20),
              _TrackingAccuracySummary(
                saved: report.savedRecommendationCount ?? report.items.length,
                monitored:
                    report.uniqueForecastWindowCount ?? report.items.length,
                evaluated: evaluated.length,
                status: status,
              ),
              const SizedBox(height: 18),
              const Divider(height: 1, color: _trackingLine),
              const SizedBox(height: 16),
              _TrackingMonitoredForecasts(items: monitored),
            ],
          ),
        ),
      ),
    );
  }
}

class _TrackingAccuracySummary extends StatelessWidget {
  const _TrackingAccuracySummary({
    required this.saved,
    required this.monitored,
    required this.evaluated,
    required this.status,
  });

  final int saved;
  final int monitored;
  final int evaluated;
  final String status;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      // Use the actual API values; no demo values or new calculations.
      final cells = [
        _TrackingAccuracySummaryCell(label: 'Saved forecasts', value: '$saved'),
        _TrackingAccuracySummaryCell(
          label: 'Unique forecast windows',
          value: '$monitored',
        ),
        _TrackingAccuracySummaryCell(
          label: 'Completed eligible evaluations',
          value: '$evaluated',
        ),
        _TrackingAccuracySummaryCell(
          label: 'Current status',
          value: status,
          compact: true,
        ),
      ];
      if (constraints.maxWidth < 420) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var index = 0; index < cells.length; index++) ...[
              cells[index],
              if (index != cells.length - 1)
                const Divider(height: 1, color: _trackingLine),
            ],
          ],
        );
      }
      if (constraints.maxWidth < 820) {
        final cellWidth = (constraints.maxWidth - 18) / 2;
        return Wrap(
          spacing: 18,
          runSpacing: 12,
          children: [
            for (final cell in cells) SizedBox(width: cellWidth, child: cell),
          ],
        );
      }
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [for (final cell in cells) Expanded(child: cell)],
      );
    },
  );
}

class _TrackingAccuracySummaryCell extends StatelessWidget {
  const _TrackingAccuracySummaryCell({
    required this.label,
    required this.value,
    this.compact = false,
  });

  final String label;
  final String value;
  final bool compact;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 0, vertical: 6),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 11,
            height: 1.15,
            color: _trackingMuted,
          ),
        ),
        const SizedBox(height: 5),
        Text(
          value,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: compact ? 13 : 20,
            height: compact ? 1.15 : 1,
            fontWeight: FontWeight.w600,
            color: _trackingInk,
          ),
        ),
      ],
    ),
  );
}

class _TrackingMonitoredForecasts extends StatelessWidget {
  const _TrackingMonitoredForecasts({required this.items});

  final List<ForecastPerformanceItem> items;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Text(
        'Monitored unique 28-day forecast windows',
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w500,
          color: _trackingMuted,
        ),
      ),
      const SizedBox(height: 8),
      Container(
        decoration: const BoxDecoration(
          border: Border.symmetric(
            horizontal: BorderSide(color: _trackingLine),
          ),
        ),
        child: items.isEmpty
            ? const Padding(
                padding: EdgeInsets.symmetric(vertical: 20),
                child: Text(
                  'No forecasts are currently awaiting evaluation.',
                  style: TextStyle(fontSize: 13, color: _trackingMuted),
                ),
              )
            : Column(
                children: [
                  for (var index = 0; index < items.length; index++) ...[
                    _TrackingMonitoredForecastRow(item: items[index]),
                    if (index != items.length - 1)
                      const Divider(height: 1, color: _trackingLine),
                  ],
                ],
              ),
      ),
      const SizedBox(height: 10),
      const Text(
        'Each forecast becomes eligible once its period ends and its sales have been recorded.',
        style: TextStyle(fontSize: 12, height: 1.35, color: _trackingMuted),
      ),
    ],
  );
}

class _TrackingMonitoredForecastRow extends StatelessWidget {
  const _TrackingMonitoredForecastRow({required this.item});

  final ForecastPerformanceItem item;

  @override
  Widget build(BuildContext context) {
    final progress = _trackingForecastProgress(
      item.forecastPeriodStart,
      item.forecastPeriodEnd,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.productName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: _trackingInk,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  _trackingPeriod(
                    item.forecastPeriodStart,
                    item.forecastPeriodEnd,
                  ),
                  style: const TextStyle(fontSize: 12, color: _trackingMuted),
                ),
                const SizedBox(height: 2),
                Text(
                  'First eligible: ${_trackingFirstEligibleDate(item)}',
                  style: const TextStyle(fontSize: 11, color: _trackingMuted),
                ),
                if (item.sourceRecommendationCount > 1) ...[
                  const SizedBox(height: 2),
                  Text(
                    '${item.sourceRecommendationCount} saved recommendations, one forecast window',
                    style: const TextStyle(fontSize: 11, color: _trackingMuted),
                  ),
                ],
                if (item.predictionConflict) ...[
                  const SizedBox(height: 2),
                  const Text(
                    'Saved predictions differ; earliest prediction selected.',
                    style: TextStyle(
                      fontSize: 11,
                      color: _trackingAccentStrong,
                    ),
                  ),
                ],
                const SizedBox(height: 2),
                Text(
                  'Eligibility: ${_trackingTitleCase(_readable(item.evaluationStatus))}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11,
                    color: _trackingAccentStrong,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  item.statusExplanation,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11, color: _trackingMuted),
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          SizedBox(
            width: 112,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  progress.label,
                  textAlign: TextAlign.right,
                  style: const TextStyle(fontSize: 12, color: _trackingBody),
                ),
                const SizedBox(height: 5),
                ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: LinearProgressIndicator(
                    value: progress.fraction,
                    minHeight: 4,
                    color: _trackingAccent,
                    backgroundColor: _trackingLine,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _TrackingCompletedAccuracy extends StatelessWidget {
  const _TrackingCompletedAccuracy({
    required this.summaries,
    required this.items,
  });

  final List<ForecastPerformanceSummary> summaries;
  final List<ForecastPerformanceItem> items;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text(
        'Historical Forecast Performance',
        style: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w600,
          color: _trackingInk,
        ),
      ),
      const SizedBox(height: 4),
      const Text(
        'Actual completed-sales evaluations by inventory unit — not restock variance.',
        style: TextStyle(fontSize: 13, color: _trackingMuted),
      ),
      const SizedBox(height: 12),
      if (summaries.isEmpty && items.isEmpty)
        _TrackingAccuracyTableCard(
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 22),
            child: Text(
              'No completed forecast evaluations available yet.',
              style: TextStyle(fontSize: 13, color: _trackingMuted),
            ),
          ),
        )
      else ...[
        const Text(
          'WAPE and Bias Summary',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: _trackingInk,
          ),
        ),
        const SizedBox(height: 8),
        _TrackingAccuracyTableCard(
          child: summaries.isEmpty
              ? const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 18),
                  child: Text(
                    'No accuracy summary is available.',
                    style: TextStyle(fontSize: 12, color: _trackingMuted),
                  ),
                )
              : _TrackingAccuracySummaryTable(summaries: summaries),
        ),
        const SizedBox(height: 20),
        const Text(
          'Completed forecast evaluations',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: _trackingInk,
          ),
        ),
        const SizedBox(height: 8),
        _TrackingAccuracyTableCard(
          child: items.isEmpty
              ? const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 18),
                  child: Text(
                    'No completed evaluations are available.',
                    style: TextStyle(fontSize: 12, color: _trackingMuted),
                  ),
                )
              : _TrackingCompletedAccuracyTable(items: items),
        ),
      ],
    ],
  );
}

class _TrackingAccuracyTableCard extends StatelessWidget {
  const _TrackingAccuracyTableCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _trackingLine),
      borderRadius: BorderRadius.circular(12),
    ),
    child: child,
  );
}

class _TrackingAccuracySummaryTable extends StatelessWidget {
  const _TrackingAccuracySummaryTable({required this.summaries});

  final List<ForecastPerformanceSummary> summaries;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SizedBox(
        width: constraints.maxWidth < 690 ? 690 : constraints.maxWidth,
        child: Column(
          children: [
            const _TrackingAccuracySummaryRow(header: true),
            for (final summary in summaries)
              _TrackingAccuracySummaryRow(summary: summary),
          ],
        ),
      ),
    ),
  );
}

class _TrackingAccuracySummaryRow extends StatelessWidget {
  const _TrackingAccuracySummaryRow({this.summary, this.header = false});

  final ForecastPerformanceSummary? summary;
  final bool header;

  @override
  Widget build(BuildContext context) {
    final value = summary;
    return Container(
      key: value == null
          ? null
          : ValueKey('forecast-performance-summary-${value.inventoryUnit}'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
      decoration: BoxDecoration(
        color: header ? _trackingSubtle : Colors.white,
        border: const Border(bottom: BorderSide(color: _trackingLine)),
      ),
      child: Row(
        children: [
          Expanded(
            flex: 24,
            child: header
                ? const _TrackingHeaderText('Inventory Unit')
                : Text(value!.inventoryUnit, style: _trackingTableValueStyle),
          ),
          Expanded(
            flex: 26,
            child: header
                ? const _TrackingHeaderText('Eligible Evaluations', right: true)
                : Text(
                    '${value!.evaluationCount}',
                    textAlign: TextAlign.right,
                    style: _trackingTableValueStyle,
                  ),
          ),
          Expanded(
            flex: 24,
            child: header
                ? const _TrackingHeaderText('WAPE', right: true)
                : Text(
                    value!.wape == null
                        ? 'Unavailable'
                        : '${value.wape!.toStringAsFixed(1)}%',
                    textAlign: TextAlign.right,
                    style: _trackingTableValueStyle,
                  ),
          ),
          Expanded(
            flex: 26,
            child: header
                ? const _TrackingHeaderText('Forecast Bias', right: true)
                : Text(
                    value!.forecastBias == null
                        ? 'Unavailable'
                        : '${_signedQuantity(value.forecastBias!)}%',
                    textAlign: TextAlign.right,
                    style: _trackingTableValueStyle,
                  ),
          ),
        ],
      ),
    );
  }
}

const _trackingTableValueStyle = TextStyle(
  fontSize: 12.5,
  fontWeight: FontWeight.w500,
  color: _trackingInk,
);

class _TrackingCompletedAccuracyTable extends StatelessWidget {
  const _TrackingCompletedAccuracyTable({required this.items});

  final List<ForecastPerformanceItem> items;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SizedBox(
        width: constraints.maxWidth < 900 ? 900 : constraints.maxWidth,
        child: Column(
          children: [
            const _TrackingAccuracyTableRow(header: true),
            for (final item in items) _TrackingAccuracyTableRow(item: item),
          ],
        ),
      ),
    ),
  );
}

class _TrackingAccuracyTableRow extends StatelessWidget {
  const _TrackingAccuracyTableRow({this.item, this.header = false});

  final ForecastPerformanceItem? item;
  final bool header;

  @override
  Widget build(BuildContext context) {
    final value = item;
    final values = Row(
      children: [
        Expanded(
          flex: 24,
          child: header
              ? const _TrackingHeaderText('Saved / Product')
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _trackingRecordDate(value!.recommendationDate),
                      style: const TextStyle(
                        fontSize: 11,
                        color: _trackingMuted,
                      ),
                    ),
                    Text(
                      _trackingPeriod(
                        value!.forecastPeriodStart,
                        value.forecastPeriodEnd,
                      ),
                      style: const TextStyle(
                        fontSize: 12,
                        color: _trackingMuted,
                      ),
                    ),
                    Text(
                      value.productName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: _trackingInk,
                      ),
                    ),
                    if (value.sourceRecommendationCount > 1)
                      Text(
                        '${value.sourceRecommendationCount} saved recommendations; one evaluation',
                        style: const TextStyle(
                          fontSize: 11,
                          color: _trackingMuted,
                        ),
                      ),
                    if (value.predictionConflict)
                      const Text(
                        'Different predictions; earliest saved selected',
                        style: TextStyle(
                          fontSize: 11,
                          color: _trackingAccentStrong,
                        ),
                      ),
                  ],
                ),
        ),
        Expanded(
          flex: 19,
          child: header
              ? const _TrackingHeaderText('Forecast Period', right: true)
              : Text(
                  _trackingPeriod(
                    value!.forecastPeriodStart,
                    value.forecastPeriodEnd,
                  ),
                  textAlign: TextAlign.right,
                  style: _trackingTableValueStyle,
                ),
        ),
        Expanded(
          flex: 16,
          child: header
              ? const _TrackingHeaderText('Forecasted Demand', right: true)
              : _TrackingQuantityText(
                  value: value!.predictedDemand,
                  unit: value.inventoryUnit,
                  alignRight: true,
                ),
        ),
        Expanded(
          flex: 16,
          child: header
              ? const _TrackingHeaderText('Actual sales', right: true)
              : value!.actualCompletedSales == null
              ? const Text(
                  'Unavailable',
                  textAlign: TextAlign.right,
                  style: TextStyle(fontSize: 12, color: _trackingMuted),
                )
              : _TrackingQuantityText(
                  value: value.actualCompletedSales!,
                  unit: value.inventoryUnit,
                  alignRight: true,
                ),
        ),
        Expanded(
          flex: 13,
          child: header
              ? const _TrackingHeaderText('Status', right: true)
              : Text(
                  _trackingTitleCase(_readable(value!.evaluationStatus)),
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _trackingTableValueStyle,
                ),
        ),
      ],
    );
    return Container(
      key: value == null
          ? null
          : ValueKey('forecast-performance-${value.recommendationId}'),
      padding: EdgeInsets.symmetric(horizontal: 20, vertical: header ? 10 : 11),
      decoration: BoxDecoration(
        color: header ? _trackingSubtle : Colors.white,
        border: const Border(bottom: BorderSide(color: _trackingLine)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          values,
          if (!header) ...[
            const SizedBox(height: 6),
            Text(
              value!.statusExplanation,
              style: const TextStyle(
                fontSize: 11.5,
                height: 1.35,
                color: _trackingMuted,
              ),
            ),
            if (value!.syntheticSales)
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text(
                  'Simulation data; this does not establish real-store accuracy.',
                  key: Key('forecast-performance-synthetic-warning'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: _trackingAccentStrong,
                  ),
                ),
              ),
            if (!value!.stockAvailabilityKnown)
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text(
                  'Stock availability is not proven; recorded sales may understate demand during stockouts.',
                  style: TextStyle(fontSize: 11.5, color: _trackingMuted),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _TrackingCompletedAccuracyList extends StatelessWidget {
  const _TrackingCompletedAccuracyList({required this.items});

  final List<ForecastPerformanceItem> items;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      for (final item in items)
        Container(
          key: ValueKey('forecast-performance-${item.recommendationId}'),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: const BoxDecoration(
            border: Border(bottom: BorderSide(color: _trackingLine)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _trackingPeriod(
                  item.forecastPeriodStart,
                  item.forecastPeriodEnd,
                ),
                style: const TextStyle(fontSize: 12, color: _trackingMuted),
              ),
              Text(
                item.productName,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: _trackingInk,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Forecast ${_quantity(item.predictedDemand)} ${item.inventoryUnit} · '
                'Actual ${item.actualCompletedSales == null ? 'unavailable' : '${_quantity(item.actualCompletedSales!)} ${item.inventoryUnit}'} · '
                'Difference ${item.signedForecastError == null ? '—' : '${_signedQuantity(item.signedForecastError!)} ${item.inventoryUnit}'}',
                style: const TextStyle(fontSize: 12, color: _trackingBody),
              ),
              const SizedBox(height: 5),
              Text(
                item.statusExplanation,
                style: const TextStyle(
                  fontSize: 12,
                  height: 1.35,
                  color: _trackingMuted,
                ),
              ),
              if (item.errorDirection != null)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(
                    'Error direction: ${_trackingTitleCase(_readable(item.errorDirection!))}',
                    style: const TextStyle(fontSize: 12, color: _trackingMuted),
                  ),
                ),
              if (item.syntheticSales)
                const Padding(
                  padding: EdgeInsets.only(top: 5),
                  child: Text(
                    'Simulation data; this does not establish real-store accuracy.',
                    key: Key('forecast-performance-synthetic-warning'),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: _trackingAccentStrong,
                    ),
                  ),
                ),
              if (!item.stockAvailabilityKnown)
                const Padding(
                  padding: EdgeInsets.only(top: 5),
                  child: Text(
                    'Stock availability is not proven; recorded sales may understate demand during stockouts.',
                    style: TextStyle(fontSize: 12, color: _trackingMuted),
                  ),
                ),
            ],
          ),
        ),
    ],
  );
}

class _TrackingPerformanceDisclosure extends StatelessWidget {
  const _TrackingPerformanceDisclosure({
    required this.open,
    required this.report,
    required this.onToggle,
  });

  final bool open;
  final ForecastPerformanceReport? report;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _trackingLine),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: open,
          child: InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
              child: Row(
                children: [
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'How is forecast performance measured?',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: _trackingInk,
                          ),
                        ),
                        SizedBox(height: 2),
                        Text(
                          'Data basis, eligibility, WAPE and Bias',
                          style: TextStyle(fontSize: 12, color: _trackingMuted),
                        ),
                      ],
                    ),
                  ),
                  AnimatedRotation(
                    turns: open ? 0.5 : 0,
                    duration: const Duration(milliseconds: 200),
                    curve: const Cubic(.23, 1, .32, 1),
                    child: const Icon(
                      LucideIcons.chevronDown,
                      size: 16,
                      color: _trackingMuted,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 220),
          curve: const Cubic(.23, 1, .32, 1),
          alignment: Alignment.topCenter,
          child: open
              ? Container(
                  padding: const EdgeInsets.all(16),
                  decoration: const BoxDecoration(
                    border: Border(top: BorderSide(color: _trackingLine)),
                  ),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      const wape = _TrackingPerformanceFormula(
                        title: 'WAPE — Forecast Error',
                        explanation:
                            'Measures total absolute forecast error relative to actual sales. Lower is better.',
                        formula: 'Σ |forecast − actual sales| ÷ Σ actual sales',
                      );
                      const bias = _TrackingPerformanceFormula(
                        title: 'Bias — Forecast Tendency',
                        explanation:
                            'Positive means predicted too much; negative means predicted too little. Near zero means more balanced overall, but does not guarantee small errors.',
                        formula:
                            '(Σ forecast − Σ actual sales) ÷ Σ actual sales',
                      );
                      final formulas = constraints.maxWidth < 680
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                wape,
                                const SizedBox(height: 18),
                                bias,
                              ],
                            )
                          : Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(child: wape),
                                const SizedBox(width: 18),
                                Expanded(child: bias),
                              ],
                            );
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _TrackingAccuracyTransparency(report: report),
                          const SizedBox(height: 18),
                          const Divider(height: 1, color: _trackingLine),
                          const SizedBox(height: 18),
                          formulas,
                          const SizedBox(height: 18),
                          const Text(
                            'Only forecasts whose full 28-day period has ended, with recorded sales for that period, are evaluated. Restock quantities are not part of these measures.',
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.4,
                              color: _trackingMuted,
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    ),
  );
}

class _TrackingAccuracyTransparency extends StatelessWidget {
  const _TrackingAccuracyTransparency({required this.report});

  final ForecastPerformanceReport? report;

  @override
  Widget build(BuildContext context) {
    final currentReport = report;
    final items = currentReport?.items ?? const <ForecastPerformanceItem>[];
    final models = items
        .map(
          (item) =>
              '${item.forecastModel} v${item.forecastVersion} · ${item.trainingHistoryDays}-day history',
        )
        .toSet()
        .toList(growable: false);
    final provenance = items
        .map((item) => _trackingTitleCase(_readable(item.salesProvenance)))
        .toSet()
        .toList(growable: false);
    final eligibleCount = items.where((item) => item.evaluable).length;
    final actualSalesCount = items
        .where((item) => item.actualCompletedSales != null)
        .length;
    final limitations = report?.limitations ?? const <String>[];
    final caveats = limitations.isEmpty
        ? 'No additional report-level caveats were returned. Item-specific stock and simulation warnings still appear with affected results.'
        : limitations.take(2).join(' ') +
              (limitations.length > 2
                  ? ' ${limitations.length - 2} more report-level ${limitations.length == 3 ? 'caveat applies' : 'caveats apply'}.'
                  : '');

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _trackingSubtle,
        border: Border.all(color: _trackingLine),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Forecast accuracy transparency',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: _trackingInk,
            ),
          ),
          const SizedBox(height: 8),
          const _TrackingTransparencyFact(
            label: 'Comparison',
            value:
                'Predicted customer demand versus actual recorded customer sales. Restock quantities are not part of forecast accuracy.',
          ),
          _TrackingTransparencyFact(
            label: 'Model basis',
            value: models.isEmpty
                ? 'Operational accuracy monitors LightGBM only.'
                : models.join(' · '),
          ),
          _TrackingTransparencyFact(
            label: 'Observation policy',
            value: currentReport == null
                ? 'Unique forecast windows are shown after data loads.'
                : '${currentReport.savedRecommendationCount ?? items.length} saved recommendation records represent ${currentReport.uniqueForecastWindowCount ?? items.length} unique forecast windows. ${currentReport.representativePolicy}',
          ),
          _TrackingTransparencyFact(
            label: 'Sales source',
            value: provenance.isEmpty
                ? (report?.dataSourceWarning ??
                      'Recorded-sales provenance is unavailable.')
                : '${provenance.join(', ')} · Business timezone ${report?.businessTimezone ?? 'unavailable'}',
          ),
          _TrackingTransparencyFact(
            label: 'Actual sales',
            value: items.isEmpty
                ? 'Availability is shown after saved forecasts load.'
                : '$actualSalesCount of ${items.length} unique forecast windows currently include completed actual-sales data.',
          ),
          _TrackingTransparencyFact(
            label: 'Eligibility',
            value: items.isEmpty
                ? 'A full 28-day period must end and recorded sales must be available.'
                : '$eligibleCount of ${items.length} unique forecast windows are currently eligible. Period end alone does not guarantee eligibility.',
          ),
          _TrackingTransparencyFact(label: 'Caveats', value: caveats),
        ],
      ),
    );
  }
}

class _TrackingTransparencyFact extends StatelessWidget {
  const _TrackingTransparencyFact({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 88,
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: _trackingMuted,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(
              fontSize: 12,
              height: 1.35,
              color: _trackingBody,
            ),
          ),
        ),
      ],
    ),
  );
}

class _TrackingPerformanceFormula extends StatelessWidget {
  const _TrackingPerformanceFormula({
    required this.title,
    required this.explanation,
    required this.formula,
  });

  final String title;
  final String explanation;
  final String formula;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        title,
        style: const TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: _trackingInk,
        ),
      ),
      const SizedBox(height: 5),
      Text(
        explanation,
        style: const TextStyle(
          fontSize: 13,
          height: 1.45,
          color: _trackingBody,
        ),
      ),
      const SizedBox(height: 9),
      Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: _trackingSubtle,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          formula,
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 12,
            color: _trackingBody,
          ),
        ),
      ),
    ],
  );
}

class _TrackingInfoNotice extends StatelessWidget {
  const _TrackingInfoNotice({
    required this.text,
    this.actionLabel,
    this.onAction,
  });

  final String text;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
    decoration: BoxDecoration(
      color: _trackingAccentSoft,
      border: Border.all(color: const Color(0xFFF6D4BD)),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Row(
      children: [
        const Icon(LucideIcons.info, size: 16, color: _trackingAccent),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(
              fontSize: 12,
              height: 1.35,
              color: _trackingBody,
            ),
          ),
        ),
        if (actionLabel != null)
          TextButton(onPressed: onAction, child: Text(actionLabel!)),
      ],
    ),
  );
}

class _TrackingQuantityText extends StatelessWidget {
  const _TrackingQuantityText({
    required this.value,
    required this.unit,
    this.alignRight = false,
    this.signed = false,
  });

  final double? value;
  final String unit;
  final bool alignRight;
  final bool signed;

  @override
  Widget build(BuildContext context) => Text.rich(
    TextSpan(
      children: [
        TextSpan(
          text: value == null
              ? 'Not recorded'
              : signed
              ? _signedQuantity(value!)
              : _quantity(value),
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w500,
            color: _trackingInk,
          ),
        ),
        TextSpan(
          text: value == null ? '' : ' $unit',
          style: const TextStyle(fontSize: 13, color: _trackingMuted),
        ),
      ],
    ),
    textAlign: alignRight ? TextAlign.right : TextAlign.left,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
  );
}

class _TrackingHeaderText extends StatelessWidget {
  const _TrackingHeaderText(this.text, {this.right = false});

  final String text;
  final bool right;

  @override
  Widget build(BuildContext context) => Text(
    text,
    textAlign: right ? TextAlign.right : TextAlign.left,
    style: const TextStyle(
      fontSize: 12,
      fontWeight: FontWeight.w500,
      color: _trackingMuted,
    ),
  );
}

class _TrackingForecastProgress {
  const _TrackingForecastProgress({
    required this.label,
    required this.fraction,
  });

  final String label;
  final double fraction;
}

_TrackingForecastProgress _trackingForecastProgress(
  String startValue,
  String endValue,
) {
  final start = _trackingDateOnly(startValue);
  final end = _trackingDateOnly(endValue);
  if (start == null || end == null || end.isBefore(start)) {
    return const _TrackingForecastProgress(
      label: 'Schedule unavailable',
      fraction: 0,
    );
  }
  final today = _manilaToday();
  final totalDays = end.difference(start).inDays + 1;
  if (today.isBefore(start)) {
    final startsIn = start.difference(today).inDays;
    return _TrackingForecastProgress(
      label: 'Starts in $startsIn ${startsIn == 1 ? 'day' : 'days'}',
      fraction: 0,
    );
  }
  if (today.isAfter(end)) {
    return const _TrackingForecastProgress(label: 'Period ended', fraction: 1);
  }
  final elapsed = today.difference(start).inDays + 1;
  final daysLeft = end.difference(today).inDays + 1;
  return _TrackingForecastProgress(
    label: '$daysLeft ${daysLeft == 1 ? 'day' : 'days'} left',
    fraction: (elapsed / totalDays).clamp(0.0, 1.0).toDouble(),
  );
}

String _trackingEvaluationStatus(List<ForecastPerformanceItem> items) {
  if (items.isEmpty) return 'Awaiting saved forecast';
  final statuses = items
      .map((item) => _readable(item.evaluationStatus))
      .toSet();
  if (statuses.length == 1) return _trackingTitleCase(statuses.first);
  return 'Awaiting completion';
}

String _trackingTitleCase(String value) => value
    .split(' ')
    .where((part) => part.isNotEmpty)
    .map((part) => '${part[0].toUpperCase()}${part.substring(1)}')
    .join(' ');

DateTime? _trackingDateOnly(String value) {
  final parsed = DateTime.tryParse(value);
  if (parsed == null) return null;
  return DateTime.utc(parsed.year, parsed.month, parsed.day);
}

String _trackingPeriod(String? startValue, String? endValue) {
  if (startValue == null || endValue == null) return 'Not recorded';
  final start = _trackingDateOnly(startValue);
  final end = _trackingDateOnly(endValue);
  if (start == null || end == null) return '$startValue – $endValue';
  return '${_trackingMonth(start.month)} ${start.day} – '
      '${_trackingMonth(end.month)} ${end.day}, ${end.year}';
}

String _trackingMonth(int month) => const [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
][month - 1];

class ForecastPerformancePanel extends StatelessWidget {
  const ForecastPerformancePanel({
    super.key,
    required this.report,
    required this.loading,
    this.error,
    this.onRetry,
  });

  final ForecastPerformanceReport? report;
  final bool loading;
  final String? error;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final value = report;
    final evaluated =
        value?.items.where((item) => item.evaluable).toList(growable: false) ??
        const <ForecastPerformanceItem>[];
    final trend = List<ForecastPerformanceItem>.from(evaluated)
      ..sort((a, b) => a.forecastPeriodEnd.compareTo(b.forecastPeriodEnd));
    return _Card(
      title: 'Forecast Performance',
      icon: LucideIcons.chartNoAxesCombined,
      children: [
        const Text(
          'Compares the original saved 28-day LightGBM prediction with completed customer sales for the same Manila business dates. This is forecast accuracy, not recommendation-versus-restock variance.',
          style: TextStyle(color: Color(0xFF475569), height: 1.4),
        ),
        if (loading) ...[
          const SizedBox(height: 16),
          const LinearProgressIndicator(),
        ],
        if (error != null) ...[
          const SizedBox(height: 14),
          _Notice(
            color: Colors.orange,
            icon: LucideIcons.info,
            text: error!,
            actionLabel: onRetry == null ? null : 'Retry',
            onAction: onRetry,
          ),
        ],
        if (!loading && error == null && value == null) ...[
          const SizedBox(height: 16),
          const Text('Forecast performance has not been loaded.'),
        ],
        if (!loading && error == null && value != null) ...[
          if (value.dataSourceWarning case final warning?) ...[
            const SizedBox(height: 14),
            _Notice(
              color: Colors.orange,
              icon: LucideIcons.databaseZap,
              text: warning,
            ),
          ],
          if (value.items.isEmpty) ...[
            const SizedBox(height: 16),
            const Text(
              'No immutable saved forecasts are available for this product yet.',
              key: Key('forecast-performance-empty'),
            ),
          ],
          for (final summary in value.summariesByUnit) ...[
            const SizedBox(height: 16),
            Container(
              key: ValueKey(
                'forecast-performance-summary-${summary.inventoryUnit}',
              ),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFFEFF6FF),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFBFDBFE)),
              ),
              child: Wrap(
                spacing: 24,
                runSpacing: 8,
                children: [
                  _Metric(
                    '28-day WAPE (${summary.inventoryUnit})',
                    summary.wape == null
                        ? 'Undefined (actual total is zero)'
                        : '${summary.wape!.toStringAsFixed(1)}%',
                  ),
                  _Metric(
                    'Forecast bias',
                    summary.forecastBias == null
                        ? 'Undefined (actual total is zero)'
                        : '${_signedQuantity(summary.forecastBias!)}%',
                  ),
                  _Metric(
                    'Completed evaluations',
                    '${summary.evaluationCount}',
                  ),
                ],
              ),
            ),
          ],
          if (trend.isNotEmpty) ...[
            const SizedBox(height: 16),
            const Text(
              'Historical signed-error trend (predicted − actual)',
              style: TextStyle(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            Wrap(
              key: const Key('forecast-error-trend'),
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final item in trend)
                  Chip(
                    label: Text(
                      '${item.forecastPeriodEnd}: ${_signedQuantity(item.signedForecastError!)} ${item.inventoryUnit}',
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
          ],
          for (final item in value.items) ...[
            const SizedBox(height: 14),
            _ForecastPerformanceCard(item: item),
          ],
        ],
      ],
    );
  }
}

class _ForecastPerformanceCard extends StatelessWidget {
  const _ForecastPerformanceCard({required this.item});

  final ForecastPerformanceItem item;

  @override
  Widget build(BuildContext context) {
    final status = item.evaluationStatus.replaceAll('_', ' ').toUpperCase();
    return Container(
      key: ValueKey('forecast-performance-${item.recommendationId}'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '${item.productName} • ${item.productSku}',
                style: const TextStyle(fontWeight: FontWeight.w900),
              ),
              Chip(label: Text(status), visualDensity: VisualDensity.compact),
            ],
          ),
          const SizedBox(height: 10),
          _Metric(
            'Forecast period',
            '${item.forecastPeriodStart} to ${item.forecastPeriodEnd}',
          ),
          _Metric('Location', item.locationId),
          _Metric(
            'Original model',
            '${item.forecastModel} v${item.forecastVersion} (${item.trainingHistoryDays}-day history)',
          ),
          _Metric(
            'Original saved prediction',
            '${_quantity(item.predictedDemand)} ${item.inventoryUnit}',
          ),
          _Metric(
            'Actual completed sales',
            item.actualCompletedSales == null
                ? 'Not available'
                : '${_quantity(item.actualCompletedSales!)} ${item.inventoryUnit}',
          ),
          _Metric(
            'Signed error (predicted − actual)',
            item.signedForecastError == null
                ? 'Not available'
                : '${_signedQuantity(item.signedForecastError!)} ${item.inventoryUnit} (${item.errorDirection})',
          ),
          _Metric(
            'Absolute error',
            item.absoluteError == null
                ? 'Not available'
                : '${_quantity(item.absoluteError!)} ${item.inventoryUnit}',
          ),
          _Metric(
            'Percentage error',
            item.percentageError == null
                ? 'Undefined when actual sales are zero or unavailable'
                : '${_signedQuantity(item.percentageError!)}%',
          ),
          const SizedBox(height: 8),
          Text(
            item.statusExplanation,
            style: const TextStyle(color: Color(0xFF475569), fontSize: 12),
          ),
          if (item.syntheticSales) ...[
            const SizedBox(height: 8),
            const Text(
              'SIMULATION DATA: This product uses synthetic sales history and does not establish real hardware-store demand accuracy.',
              key: Key('forecast-performance-synthetic-warning'),
              style: TextStyle(
                color: Color(0xFF9A3412),
                fontWeight: FontWeight.w800,
                fontSize: 12,
              ),
            ),
          ],
          if (!item.stockAvailabilityKnown) ...[
            const SizedBox(height: 6),
            const Text(
              'Stock availability during this period is not proven; completed sales may understate unmet demand during stockouts.',
              style: TextStyle(color: Color(0xFF64748B), fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }
}

enum _TrackingMatchFilter { all, matched, unmatched }

class _TrackingRestockRecords extends StatefulWidget {
  const _TrackingRestockRecords({
    super.key,
    required this.hasProductSelection,
    required this.productScope,
    required this.items,
    required this.loading,
    this.error,
    this.onRetry,
    required this.onReconcile,
    required this.mutatingRecommendationId,
  });

  final bool hasProductSelection;
  final Widget productScope;
  final List<RecommendationTrackingItem> items;
  final bool loading;
  final String? error;
  final VoidCallback? onRetry;
  final ValueChanged<RecommendationTrackingItem> onReconcile;
  final int? mutatingRecommendationId;

  @override
  State<_TrackingRestockRecords> createState() =>
      _TrackingRestockRecordsState();
}

class _TrackingRestockRecordsState extends State<_TrackingRestockRecords> {
  static const _pageSize = 5;

  final TextEditingController _searchController = TextEditingController();
  _TrackingMatchFilter _filter = _TrackingMatchFilter.all;
  bool _showAll = false;
  String? _expandedId;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = _searchController.text.trim().toLowerCase();
    final filtered = widget.items
        .where((item) {
          if (query.isNotEmpty &&
              !'${item.productName} ${item.productSku}'.toLowerCase().contains(
                query,
              )) {
            return false;
          }
          return switch (_filter) {
            _TrackingMatchFilter.all => true,
            _TrackingMatchFilter.matched => item.receiptCount > 0,
            _TrackingMatchFilter.unmatched => item.receiptCount == 0,
          };
        })
        .toList(growable: false);
    final visible = _showAll
        ? filtered
        : filtered.take(_pageSize).toList(growable: false);

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: _trackingLine),
        borderRadius: BorderRadius.circular(12),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _TrackingRecordsToolbar(
            controller: _searchController,
            filter: _filter,
            recordCount: filtered.length,
            productScope: widget.productScope,
            onSearchChanged: (_) => setState(() {
              _showAll = false;
              _expandedId = null;
            }),
            onClearSearch: () {
              _searchController.clear();
              setState(() {
                _showAll = false;
                _expandedId = null;
              });
            },
            onFilterChanged: (value) => setState(() {
              _filter = value;
              _showAll = false;
              _expandedId = null;
            }),
          ),
          if (widget.loading)
            const LinearProgressIndicator(
              minHeight: 3,
              color: _trackingAccent,
              backgroundColor: _trackingLine,
            ),
          if (widget.error != null)
            Padding(
              padding: const EdgeInsets.all(12),
              child: _TrackingInfoNotice(
                text: widget.error!,
                actionLabel: widget.onRetry == null ? null : 'Retry',
                onAction: widget.onRetry,
              ),
            ),
          if (!widget.loading && widget.error == null && widget.items.isEmpty)
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 16, vertical: 48),
              child: Column(
                children: [
                  Text(
                    widget.hasProductSelection
                        ? 'No approved, applied recommendation-linked restocks for this product yet. Historical supplier deliveries appear in Stock Movements.'
                        : 'Select a product to review restock records.',
                    key: Key('recommendation-history-empty'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: _trackingInk,
                    ),
                  ),
                  SizedBox(height: 5),
                ],
              ),
            )
          else if (widget.items.isNotEmpty && filtered.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 48),
              child: Column(
                children: [
                  Text(
                    query.isEmpty
                        ? 'No records match this filter'
                        : 'No records match “${_searchController.text.trim()}”',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: _trackingInk,
                    ),
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    'Try a different product name or clear the filter.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: _trackingMuted),
                  ),
                ],
              ),
            )
          else if (filtered.isNotEmpty)
            LayoutBuilder(
              builder: (context, constraints) => constraints.maxWidth >= 768
                  ? _TrackingRecordsDesktop(
                      items: visible,
                      expandedId: _expandedId,
                      onToggle: _toggleRecord,
                      onReconcile: widget.onReconcile,
                      mutatingRecommendationId: widget.mutatingRecommendationId,
                    )
                  : _TrackingRecordsMobile(
                      items: visible,
                      expandedId: _expandedId,
                      onToggle: _toggleRecord,
                      onReconcile: widget.onReconcile,
                      mutatingRecommendationId: widget.mutatingRecommendationId,
                    ),
            ),
          _TrackingRecordsFooter(
            count: filtered.length,
            showAll: _showAll,
            canToggle: filtered.length > _pageSize,
            onToggle: () => setState(() {
              _showAll = !_showAll;
              _expandedId = null;
            }),
          ),
        ],
      ),
    );
  }

  void _toggleRecord(String id) =>
      setState(() => _expandedId = _expandedId == id ? null : id);
}

class _TrackingRecordsToolbar extends StatelessWidget {
  const _TrackingRecordsToolbar({
    required this.controller,
    required this.filter,
    required this.recordCount,
    required this.productScope,
    required this.onSearchChanged,
    required this.onClearSearch,
    required this.onFilterChanged,
  });

  final TextEditingController controller;
  final _TrackingMatchFilter filter;
  final int recordCount;
  final Widget productScope;
  final ValueChanged<String> onSearchChanged;
  final VoidCallback onClearSearch;
  final ValueChanged<_TrackingMatchFilter> onFilterChanged;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(12),
    decoration: const BoxDecoration(
      border: Border(bottom: BorderSide(color: _trackingLine)),
    ),
    child: LayoutBuilder(
      builder: (context, constraints) {
        final search = SizedBox(
          height: 36,
          child: TextField(
            controller: controller,
            onChanged: onSearchChanged,
            style: const TextStyle(fontSize: 13, color: _trackingInk),
            decoration: InputDecoration(
              hintText: 'Search product or SKU',
              hintStyle: const TextStyle(color: _trackingFaint),
              prefixIcon: const Icon(
                LucideIcons.search,
                size: 15,
                color: _trackingFaint,
              ),
              prefixIconConstraints: const BoxConstraints(minWidth: 34),
              suffixIcon: controller.text.isEmpty
                  ? null
                  : IconButton(
                      onPressed: onClearSearch,
                      tooltip: 'Clear search',
                      icon: const Icon(LucideIcons.x, size: 14),
                    ),
              suffixIconConstraints: const BoxConstraints(minWidth: 34),
              contentPadding: const EdgeInsets.symmetric(vertical: 9),
              filled: true,
              fillColor: Colors.white,
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: _trackingLineStrong),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: _trackingAccent),
              ),
            ),
          ),
        );
        final filterControl = AppStyledDropdown<_TrackingMatchFilter>(
          value: filter,
          isDense: true,
          style: const TextStyle(fontSize: 13, color: _trackingBody),
          items: const [
            DropdownMenuItem(
              value: _TrackingMatchFilter.all,
              child: Text(
                'All records',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            DropdownMenuItem(
              value: _TrackingMatchFilter.matched,
              child: Text(
                'With detected stock entry',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            DropdownMenuItem(
              value: _TrackingMatchFilter.unmatched,
              child: Text(
                'No detected stock entry',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
          onChanged: (value) {
            if (value != null) onFilterChanged(value);
          },
        );
        final count = Text(
          '$recordCount ${recordCount == 1 ? 'record' : 'records'}',
          style: const TextStyle(fontSize: 12, color: _trackingMuted),
        );
        if (constraints.maxWidth < 760) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              search,
              const SizedBox(height: 10),
              if (constraints.maxWidth < 600) ...[
                SizedBox(height: 36, child: productScope),
                const SizedBox(height: 10),
                filterControl,
              ] else
                Row(
                  children: [
                    Expanded(child: SizedBox(height: 36, child: productScope)),
                    const SizedBox(width: 10),
                    Expanded(child: filterControl),
                  ],
                ),
              const SizedBox(height: 9),
              count,
            ],
          );
        }
        return Row(
          children: [
            Expanded(flex: 30, child: search),
            const SizedBox(width: 10),
            Expanded(
              flex: 25,
              child: SizedBox(height: 36, child: productScope),
            ),
            const SizedBox(width: 10),
            SizedBox(width: 170, child: filterControl),
            const SizedBox(width: 10),
            count,
          ],
        );
      },
    ),
  );
}

class _TrackingRecordsDesktop extends StatelessWidget {
  const _TrackingRecordsDesktop({
    required this.items,
    required this.expandedId,
    required this.onToggle,
    required this.onReconcile,
    required this.mutatingRecommendationId,
  });

  final List<RecommendationTrackingItem> items;
  final String? expandedId;
  final ValueChanged<String> onToggle;
  final ValueChanged<RecommendationTrackingItem> onReconcile;
  final int? mutatingRecommendationId;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      const _TrackingRecordsHeader(),
      for (final item in items) ...[
        _TrackingDesktopRecordRow(
          item: item,
          open: expandedId == item.recordKey,
          onTap: () => onToggle(item.recordKey),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 200),
          curve: const Cubic(.23, 1, .32, 1),
          alignment: Alignment.topCenter,
          child: expandedId == item.recordKey
              ? _TrackingRecordDetails(
                  item: item,
                  onReconcile: () => onReconcile(item),
                  reconciling:
                      mutatingRecommendationId == item.recommendationId,
                )
              : const SizedBox.shrink(),
        ),
      ],
    ],
  );
}

class _TrackingRecordsHeader extends StatelessWidget {
  const _TrackingRecordsHeader();

  @override
  Widget build(BuildContext context) => Container(
    color: _trackingSubtle,
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    child: const Row(
      children: [
        Expanded(flex: 30, child: _TrackingHeaderText('Date / Product')),
        Expanded(
          flex: 18,
          child: _TrackingHeaderText('Forecasted Demand', right: true),
        ),
        Expanded(
          flex: 18,
          child: _TrackingHeaderText('Suggested Restock', right: true),
        ),
        Expanded(
          flex: 17,
          child: _TrackingHeaderText('Actual Restock', right: true),
        ),
        Expanded(
          flex: 13,
          child: _TrackingHeaderText('Difference', right: true),
        ),
        SizedBox(width: 32),
      ],
    ),
  );
}

class _TrackingDesktopRecordRow extends StatelessWidget {
  const _TrackingDesktopRecordRow({
    required this.item,
    required this.open,
    required this.onTap,
  });

  final RecommendationTrackingItem item;
  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: open ? _trackingAccentSoft.withValues(alpha: 0.6) : Colors.white,
    child: InkWell(
      onTap: onTap,
      hoverColor: _trackingSubtle,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: _trackingLine)),
        ),
        child: Row(
          children: [
            Expanded(
              flex: 30,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _trackingRecordDate(item.recommendationDate),
                    style: const TextStyle(fontSize: 12, color: _trackingMuted),
                  ),
                  Text(
                    item.productName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: _trackingInk,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              flex: 18,
              child: _TrackingQuantityText(
                value: item.predictedDemand,
                unit: item.inventoryUnit,
                alignRight: true,
              ),
            ),
            Expanded(
              flex: 18,
              child: _TrackingQuantityText(
                value: item.suggestedQuantity,
                unit: item.inventoryUnit,
                alignRight: true,
              ),
            ),
            Expanded(flex: 17, child: _TrackingActualRestock(item: item)),
            Expanded(flex: 13, child: _TrackingRestockDifference(item: item)),
            SizedBox(
              width: 32,
              child: AnimatedRotation(
                turns: open ? 0.5 : 0,
                duration: const Duration(milliseconds: 200),
                child: const Icon(
                  LucideIcons.chevronDown,
                  size: 15,
                  color: _trackingFaint,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _TrackingRecordsMobile extends StatelessWidget {
  const _TrackingRecordsMobile({
    required this.items,
    required this.expandedId,
    required this.onToggle,
    required this.onReconcile,
    required this.mutatingRecommendationId,
  });

  final List<RecommendationTrackingItem> items;
  final String? expandedId;
  final ValueChanged<String> onToggle;
  final ValueChanged<RecommendationTrackingItem> onReconcile;
  final int? mutatingRecommendationId;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      for (final item in items) ...[
        Material(
          color: expandedId == item.recordKey
              ? _trackingAccentSoft.withValues(alpha: 0.5)
              : Colors.white,
          child: InkWell(
            onTap: () => onToggle(item.recordKey),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: const BoxDecoration(
                border: Border(bottom: BorderSide(color: _trackingLine)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _trackingRecordDate(item.recommendationDate),
                              style: const TextStyle(
                                fontSize: 12,
                                color: _trackingMuted,
                              ),
                            ),
                            Text(
                              item.productName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                                color: _trackingInk,
                              ),
                            ),
                          ],
                        ),
                      ),
                      AnimatedRotation(
                        turns: expandedId == item.recordKey ? 0.5 : 0,
                        duration: const Duration(milliseconds: 200),
                        child: const Icon(
                          LucideIcons.chevronDown,
                          size: 15,
                          color: _trackingFaint,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: _TrackingMobileValue(
                          label: 'Forecasted',
                          child: _TrackingQuantityText(
                            value: item.predictedDemand,
                            unit: item.inventoryUnit,
                            alignRight: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: _TrackingMobileValue(
                          label: 'Suggested',
                          child: _TrackingQuantityText(
                            value: item.suggestedQuantity,
                            unit: item.inventoryUnit,
                            alignRight: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: _TrackingMobileValue(
                          label: 'Actual',
                          child: _TrackingActualRestock(item: item),
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: _TrackingMobileValue(
                          label: 'Difference',
                          child: _TrackingRestockDifference(item: item),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 200),
          curve: const Cubic(.23, 1, .32, 1),
          alignment: Alignment.topCenter,
          child: expandedId == item.recordKey
              ? _TrackingRecordDetails(
                  item: item,
                  onReconcile: () => onReconcile(item),
                  reconciling:
                      mutatingRecommendationId == item.recommendationId,
                )
              : const SizedBox.shrink(),
        ),
      ],
    ],
  );
}

class _TrackingMobileValue extends StatelessWidget {
  const _TrackingMobileValue({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Text(label, style: const TextStyle(fontSize: 12, color: _trackingMuted)),
      const SizedBox(width: 8),
      Expanded(child: child),
    ],
  );
}

class _TrackingActualRestock extends StatelessWidget {
  const _TrackingActualRestock({required this.item});

  final RecommendationTrackingItem item;

  @override
  Widget build(BuildContext context) {
    if (item.receiptCount == 0) {
      return const Text(
        'No detected stock entry',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.right,
        style: TextStyle(
          fontSize: 12,
          fontStyle: FontStyle.italic,
          color: _trackingMuted,
        ),
      );
    }
    final quantity = item.matchedReceivedQuantity;
    if (quantity == null) {
      return const Text(
        'Unavailable',
        textAlign: TextAlign.right,
        style: TextStyle(fontSize: 12, color: _trackingMuted),
      );
    }
    return _TrackingQuantityText(
      value: quantity,
      unit: item.inventoryUnit,
      alignRight: true,
    );
  }
}

class _TrackingRestockDifference extends StatelessWidget {
  const _TrackingRestockDifference({required this.item});

  final RecommendationTrackingItem item;

  @override
  Widget build(BuildContext context) {
    if (item.receiptCount == 0) {
      return const Text(
        'Unavailable',
        textAlign: TextAlign.right,
        style: TextStyle(fontSize: 12, color: _trackingMuted),
      );
    }
    final difference = item.signedQuantityDifference;
    if (difference == null) {
      return const Text(
        'Not recorded',
        textAlign: TextAlign.right,
        style: TextStyle(fontSize: 12, color: _trackingMuted),
      );
    }
    return _TrackingQuantityText(
      value: difference,
      unit: item.inventoryUnit,
      alignRight: true,
      signed: true,
    );
  }
}

class _TrackingRecordDetails extends StatelessWidget {
  const _TrackingRecordDetails({
    required this.item,
    required this.onReconcile,
    required this.reconciling,
  });

  final RecommendationTrackingItem item;
  final VoidCallback onReconcile;
  final bool reconciling;

  @override
  Widget build(BuildContext context) {
    final fields = <(String, String)>[
      (
        item.transactionId != null ? 'Restock applied' : 'Forecast saved',
        _trackingRecordDate(item.recommendationDate),
      ),
      (
        'Forecast period',
        item.forecastPeriodStart == null || item.forecastPeriodEnd == null
            ? 'Not recorded'
            : '${_trackingPeriod(item.forecastPeriodStart, item.forecastPeriodEnd)} (28 days)',
      ),
      ('Inventory unit', item.inventoryUnit),
      (
        item.isReconstructed
            ? 'Stock before restock'
            : 'On hand when forecast was saved',
        item.availableInventory == null
            ? 'Not recorded'
            : '${_quantity(item.availableInventory)} ${item.inventoryUnit}',
      ),
      ('SKU', item.productSku),
      ('Forecast model', item.forecastLabel),
      if (item.assumptions.isNotEmpty)
        (
          'Historical evidence',
          '${item.evidenceLabel}. ${item.assumptions.join(' ')}',
        ),
    ];
    final details = Wrap(
      spacing: 24,
      runSpacing: 10,
      children: [
        for (final field in fields)
          SizedBox(
            width: 210,
            child: _TrackingDetailField(label: field.$1, value: field.$2),
          ),
      ],
    );
    final evidence = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Detected stock evidence',
          style: TextStyle(fontSize: 12, color: _trackingMuted),
        ),
        const SizedBox(height: 5),
        if (item.receiptCount > 0) ...[
          Text(
            '${item.receiptCount} detected ${item.receiptCount == 1 ? 'stock entry' : 'stock entries'}',
            style: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: _trackingInk,
            ),
          ),
          if (item.matchedReceivedQuantity != null)
            Text(
              '${_quantity(item.matchedReceivedQuantity!)} ${item.inventoryUnit} added to stock',
              style: const TextStyle(fontSize: 12.5, color: _trackingBody),
            ),
          if (item.lastReceiptDate != null)
            Text(
              'Latest detected entry ${_trackingRecordDate(item.lastReceiptDate!)}',
              style: const TextStyle(fontSize: 12.5, color: _trackingBody),
            ),
          const SizedBox(height: 8),
          Text(
            item.signedQuantityDifference == null
                ? 'Historical suggestion not recorded; the actual stock addition is shown above.'
                : 'Suggested restock can be compared with the detected stock addition.',
            style: const TextStyle(
              fontSize: 12,
              height: 1.35,
              color: _trackingMuted,
            ),
          ),
        ] else
          const Text(
            'No stock-entry evidence has been detected for this recommendation. Actual restock remains unavailable and is not treated as zero.',
            style: TextStyle(fontSize: 12.5, height: 1.4, color: _trackingBody),
          ),
        if (item.recommendationId != null &&
            item.reconciliationStateVerified) ...[
          const SizedBox(height: 8),
          const Text(
            'Reconciliation records restock variance. It does not update inventory or measure forecast accuracy.',
            style: TextStyle(fontSize: 12, color: _trackingMuted),
          ),
          _reconciliationAction(),
        ],
      ],
    );
    return Container(
      key: ValueKey('recommendation-history-${item.recordKey}'),
      padding: const EdgeInsets.all(16),
      decoration: const BoxDecoration(
        color: _trackingSubtle,
        border: Border(bottom: BorderSide(color: _trackingLine)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 760) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                details,
                const SizedBox(height: 18),
                const Divider(height: 1, color: _trackingLine),
                const SizedBox(height: 14),
                evidence,
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 14, child: details),
              const SizedBox(width: 20),
              Container(width: 1, height: 150, color: _trackingLine),
              const SizedBox(width: 20),
              Expanded(flex: 10, child: evidence),
            ],
          );
        },
      ),
    );
  }

  Widget _reconciliationAction() =>
      item.recommendationId == null || !item.reconciliationStateVerified
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(top: 12),
          child: TextButton(
            onPressed: item.isReconciled || reconciling ? null : onReconcile,
            child: Text(
              item.isReconciled
                  ? 'Reconciled'
                  : reconciling
                  ? 'Reviewing...'
                  : 'Review reconciliation',
            ),
          ),
        );
}

class _TrackingDetailField extends StatelessWidget {
  const _TrackingDetailField({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: const TextStyle(fontSize: 12, color: _trackingMuted)),
      const SizedBox(height: 2),
      Text(value, style: const TextStyle(fontSize: 12.5, color: _trackingInk)),
    ],
  );
}

class _TrackingRecordsFooter extends StatelessWidget {
  const _TrackingRecordsFooter({
    required this.count,
    required this.showAll,
    required this.canToggle,
    required this.onToggle,
  });

  final int count;
  final bool showAll;
  final bool canToggle;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    decoration: const BoxDecoration(
      border: Border(top: BorderSide(color: _trackingLine)),
    ),
    child: LayoutBuilder(
      builder: (context, constraints) {
        const definition = Text(
          'Difference = Actual Restock − Suggested Restock. Positive means more was restocked than suggested.',
          style: TextStyle(fontSize: 12, color: _trackingMuted),
        );
        final toggle = canToggle
            ? TextButton(
                onPressed: onToggle,
                style: TextButton.styleFrom(
                  foregroundColor: _trackingAccent,
                  padding: EdgeInsets.zero,
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  textStyle: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                child: Text(
                  showAll ? 'Show 5 most recent' : 'View all records ($count)',
                ),
              )
            : const SizedBox.shrink();
        if (constraints.maxWidth < 720) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              definition,
              if (canToggle) ...[const SizedBox(height: 8), toggle],
            ],
          );
        }
        return Row(
          children: [
            Expanded(child: definition),
            if (canToggle) ...[const SizedBox(width: 16), toggle],
          ],
        );
      },
    ),
  );
}

class _TrackingRestockTransparency extends StatelessWidget {
  const _TrackingRestockTransparency();

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    decoration: BoxDecoration(
      color: _trackingSubtle,
      border: Border.all(color: _trackingLine),
      borderRadius: BorderRadius.circular(10),
    ),
    child: const Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(LucideIcons.info, size: 16, color: _trackingAccent),
        SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Restock tracking transparency',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: _trackingInk,
                ),
              ),
              SizedBox(height: 3),
              Text(
                'Suggested restock is compared with actual stock additions detected from recorded stock-entry evidence. Missing evidence is shown as unavailable, never zero. This does not measure customer-demand forecast accuracy.',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color: _trackingMuted,
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

String _trackingRecordDate(DateTime value) {
  final local = value.toLocal();
  return '${_trackingMonth(local.month)} ${local.day}, ${local.year}';
}

String _trackingFirstEligibleDate(ForecastPerformanceItem item) {
  final supplied = DateTime.tryParse(item.firstEligibleEvaluationDate);
  final periodEnd = DateTime.tryParse(item.forecastPeriodEnd);
  final date = supplied ?? periodEnd?.add(const Duration(days: 1));
  if (date == null) return 'Unavailable';
  return '${_trackingMonth(date.month)} ${date.day}, ${date.year}';
}

class RecommendationTrackingPanel extends StatelessWidget {
  const RecommendationTrackingPanel({
    super.key,
    required this.items,
    required this.loading,
    required this.mutatingRecommendationId,
    required this.onMatchReceipt,
    required this.onReconcile,
    this.error,
    this.onRetry,
  });

  final List<RecommendationTrackingItem> items;
  final bool loading;
  final String? error;
  final int? mutatingRecommendationId;
  final VoidCallback? onRetry;
  final ValueChanged<RecommendationTrackingItem> onMatchReceipt;
  final ValueChanged<RecommendationTrackingItem> onReconcile;

  @override
  Widget build(BuildContext context) {
    return _Card(
      title: 'Saved recommendation tracking',
      icon: LucideIcons.clipboardCheck,
      children: [
        const Text(
          'Compare saved recommendation snapshots with later stock additions detected from inventory records. Restock variance is separate from customer-demand forecast accuracy.',
          style: TextStyle(color: Color(0xFF475569), height: 1.4),
        ),
        if (loading) ...[
          const SizedBox(height: 16),
          const LinearProgressIndicator(),
        ],
        if (error != null) ...[
          const SizedBox(height: 14),
          _Notice(
            color: Colors.orange,
            icon: LucideIcons.info,
            text: error!,
            actionLabel: onRetry == null ? null : 'Retry',
            onAction: onRetry,
          ),
        ],
        if (!loading && error == null && items.isEmpty) ...[
          const SizedBox(height: 16),
          const Text(
            'No approved, applied recommendation-linked restocks for this product yet. Historical supplier deliveries appear in Stock Movements.',
            key: Key('recommendation-history-empty'),
          ),
        ],
        for (final item in items) ...[
          const SizedBox(height: 14),
          _RecommendationHistoryCard(
            item: item,
            busy: mutatingRecommendationId == item.recommendationId,
            onMatchReceipt: () => onMatchReceipt(item),
            onReconcile: () => onReconcile(item),
          ),
        ],
      ],
    );
  }
}

class _RecommendationHistoryCard extends StatelessWidget {
  const _RecommendationHistoryCard({
    required this.item,
    required this.busy,
    required this.onMatchReceipt,
    required this.onReconcile,
  });

  final RecommendationTrackingItem item;
  final bool busy;
  final VoidCallback onMatchReceipt;
  final VoidCallback onReconcile;

  @override
  Widget build(BuildContext context) {
    final hasReceipts = item.receiptCount > 0;
    final status = item.evaluationStatus.replaceAll('_', ' ').toUpperCase();
    return Container(
      key: ValueKey('recommendation-history-${item.recommendationId}'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '${item.productName} • ${item.productSku}',
                style: const TextStyle(fontWeight: FontWeight.w900),
              ),
              Chip(label: Text(status), visualDensity: VisualDensity.compact),
            ],
          ),
          const SizedBox(height: 10),
          _Metric('Saved', _timestamp(item.recommendationDate)),
          _Metric(
            'Forecast period',
            _trackingPeriod(item.forecastPeriodStart, item.forecastPeriodEnd),
          ),
          _Metric(
            'Predicted demand',
            '${_quantity(item.predictedDemand)} ${item.inventoryUnit}',
          ),
          _Metric(
            'Inventory when saved',
            '${_quantity(item.availableInventory)} ${item.inventoryUnit}',
          ),
          _Metric(
            'Saved recommendation',
            '${_quantity(item.suggestedQuantity)} ${item.inventoryUnit}',
          ),
          _Metric(
            'Forecast model',
            item.forecastLabel == 'Not recorded'
                ? 'Not recorded'
                : '${item.forecastLabel} (${item.trainingHistoryDays == null ? 'History not recorded' : '${item.trainingHistoryDays}-day history'})',
          ),
          if (item.assumptions.isNotEmpty) ...[
            const SizedBox(height: 8),
            const Text(
              'Saved calculation assumptions',
              style: TextStyle(fontWeight: FontWeight.w800),
            ),
            for (final assumption in item.assumptions)
              Text('• $assumption', style: const TextStyle(fontSize: 12)),
          ],
          const Divider(height: 26),
          _Metric(
            'Detected received quantity',
            hasReceipts
                ? '${_quantity(item.matchedReceivedQuantity!)} ${item.inventoryUnit} across ${item.receiptCount} detected stock entry or entries'
                : 'No stock entry detected — received quantity is unavailable, not zero',
          ),
          _Metric(
            'Signed difference (received − suggested)',
            !hasReceipts
                ? 'Unavailable — no detected stock evidence'
                : item.signedQuantityDifference == null
                ? 'Unavailable'
                : '${_signedQuantity(item.signedQuantityDifference!)} ${item.inventoryUnit}',
          ),
          _Metric(
            'Absolute difference',
            !hasReceipts
                ? 'Unavailable — no detected stock evidence'
                : item.absoluteDifference == null
                ? 'Unavailable'
                : '${_quantity(item.absoluteDifference!)} ${item.inventoryUnit}',
          ),
          _Metric(
            'Percentage variance',
            !hasReceipts
                ? 'Unavailable — no detected stock evidence'
                : item.percentageVariance == null
                ? 'Unavailable or not defined'
                : '${item.percentageVariance!.toStringAsFixed(1)}%',
          ),
          if (item.lastReceiptDate != null)
            _Metric(
              'Latest detected stock entry',
              _timestamp(item.lastReceiptDate!),
            ),
          const SizedBox(height: 8),
          const Text(
            'Stock evidence is detected automatically. This view is informational only.',
            style: TextStyle(color: Color(0xFF475569), fontSize: 12),
          ),
        ],
      ),
    );
  }
}

class RestockReceiptCandidate {
  const RestockReceiptCandidate({
    required this.id,
    required this.quantity,
    required this.createdAt,
    this.note,
  });

  final String id;
  final double quantity;
  final DateTime createdAt;
  final String? note;

  static RestockReceiptCandidate? fromRow(Map<String, dynamic> row) {
    final id = row['id']?.toString().trim() ?? '';
    final quantity = _asDouble(row['quantity_change']);
    final createdAt = DateTime.tryParse(row['created_at']?.toString() ?? '');
    if (id.isEmpty || quantity == null || quantity <= 0 || createdAt == null) {
      return null;
    }
    return RestockReceiptCandidate(
      id: id,
      quantity: quantity,
      createdAt: createdAt,
      note: row['note']?.toString(),
    );
  }
}

class ReceiptAllocationSelection {
  const ReceiptAllocationSelection({
    required this.receipt,
    required this.quantity,
  });

  final RestockReceiptCandidate receipt;
  final double quantity;
}

class ReceiptMatchDialog extends StatefulWidget {
  const ReceiptMatchDialog({
    super.key,
    required this.recommendation,
    required this.receipts,
  });

  final RecommendationTrackingItem recommendation;
  final List<RestockReceiptCandidate> receipts;

  @override
  State<ReceiptMatchDialog> createState() => _ReceiptMatchDialogState();
}

class _ReceiptMatchDialogState extends State<ReceiptMatchDialog> {
  RestockReceiptCandidate? _selected;
  final _quantityController = TextEditingController();

  @override
  void dispose() {
    _quantityController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Match genuine stock receipt'),
      content: SizedBox(
        width: 520,
        child: widget.receipts.isEmpty
            ? const Text(
                'No eligible stock_in receipts exist for this product after the recommendation date.',
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Matching links an existing receipt for comparison only. It does not change stock or create a new transaction.',
                  ),
                  const SizedBox(height: 14),
                  AppStyledDropdown<RestockReceiptCandidate>(
                    decoration: const InputDecoration(
                      labelText: 'Existing stock receipt',
                      border: OutlineInputBorder(),
                    ),
                    items: widget.receipts
                        .map(
                          (receipt) => DropdownMenuItem(
                            value: receipt,
                            child: Text(
                              '${_timestamp(receipt.createdAt)} • ${_quantity(receipt.quantity)} ${widget.recommendation.inventoryUnit}',
                            ),
                          ),
                        )
                        .toList(growable: false),
                    onChanged: (value) {
                      setState(() => _selected = value);
                      if (value != null) {
                        _quantityController.text = _quantity(value.quantity);
                      }
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _quantityController,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: InputDecoration(
                      labelText:
                          'Quantity to allocate (${widget.recommendation.inventoryUnit})',
                      border: const OutlineInputBorder(),
                      helperText:
                          'May be less than the receipt for a partial allocation. The server prevents over-allocation.',
                    ),
                  ),
                ],
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        if (widget.receipts.isNotEmpty)
          FilledButton(
            onPressed: () {
              final quantity = double.tryParse(_quantityController.text.trim());
              final receipt = _selected;
              if (receipt == null ||
                  quantity == null ||
                  !quantity.isFinite ||
                  quantity <= 0 ||
                  quantity > receipt.quantity) {
                AppToast.error(
                  context,
                  'Select a receipt and enter a positive quantity no greater than that receipt.',
                );
                return;
              }
              Navigator.pop(
                context,
                ReceiptAllocationSelection(
                  receipt: receipt,
                  quantity: quantity,
                ),
              );
            },
            child: const Text('Match receipt'),
          ),
      ],
    );
  }
}

class ReconcileRecommendationDialog extends StatefulWidget {
  const ReconcileRecommendationDialog({
    super.key,
    required this.recommendation,
  });

  final RecommendationTrackingItem recommendation;

  @override
  State<ReconcileRecommendationDialog> createState() =>
      _ReconcileRecommendationDialogState();
}

class _ReconcileRecommendationDialogState
    extends State<ReconcileRecommendationDialog> {
  final _noteController = TextEditingController();

  @override
  void dispose() {
    _noteController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final noReceipts = (widget.recommendation.allocatedReceiptCount ?? 0) == 0;
    return AlertDialog(
      title: const Text('Finalize recommendation comparison?'),
      content: SingleChildScrollView(
        child: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Saved recommendation: ${_quantity(widget.recommendation.suggestedQuantity)} ${widget.recommendation.inventoryUnit}',
              ),
              const SizedBox(height: 8),
              Text(
                noReceipts
                    ? 'No receipt is matched. Confirming finalizes the record without interpreting missing receipts as zero received.'
                    : '${widget.recommendation.allocatedReceiptCount} receipt(s), totaling ${_quantity(widget.recommendation.allocatedReceivedQuantity)} ${widget.recommendation.inventoryUnit}, are matched.',
              ),
              if (!noReceipts) ...[
                const SizedBox(height: 8),
                Text(
                  'Variance (received minus suggested): ${widget.recommendation.allocatedReceivedQuantity == null || widget.recommendation.suggestedQuantity == null ? 'Unavailable' : '${_signedQuantity(widget.recommendation.allocatedReceivedQuantity! - widget.recommendation.suggestedQuantity!)} ${widget.recommendation.inventoryUnit}'}',
                ),
              ],
              const SizedBox(height: 12),
              const Text(
                'This finalizes restock variance only. It does not measure forecast accuracy and does not change inventory.',
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _noteController,
                maxLength: 500,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'Owner note (optional)',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _noteController.text),
          child: const Text('Finalize'),
        ),
      ],
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({
    required this.title,
    required this.icon,
    required this.children,
  });

  final String title;
  final IconData icon;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(20),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: _forecastLine),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const SizedBox(width: 2),
            Icon(icon, color: _forecastMuted, size: 18),
            const SizedBox(width: 9),
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: _forecastInk,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        ...children,
      ],
    ),
  );
}

class _Metric extends StatelessWidget {
  const _Metric(this.label, this.value, {super.key});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Text(
            label,
            style: const TextStyle(fontSize: 13, color: _forecastMuted),
          ),
        ),
        const SizedBox(width: 12),
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: _forecastInk,
            ),
          ),
        ),
      ],
    ),
  );
}

class _WarningList extends StatelessWidget {
  const _WarningList({required this.warnings});

  final List<String> warnings;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Text(
        'Data-quality and policy warnings',
        style: TextStyle(fontWeight: FontWeight.w800),
      ),
      const SizedBox(height: 6),
      for (final warning in warnings)
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Text(
            '• ${warning.replaceAll('_', ' ')}',
            style: const TextStyle(color: Color(0xFF9A3412)),
          ),
        ),
    ],
  );
}

class _Notice extends StatelessWidget {
  const _Notice({
    required this.color,
    required this.icon,
    required this.text,
    this.actionLabel,
    this.onAction,
  });

  final MaterialColor color;
  final IconData icon;
  final String text;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    margin: const EdgeInsets.only(bottom: 12),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: color.shade50,
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: color.shade200),
    ),
    child: Row(
      children: [
        Icon(icon, color: color.shade700, size: 20),
        const SizedBox(width: 10),
        Expanded(
          child: Text(text, style: TextStyle(color: color.shade900)),
        ),
        if (actionLabel != null)
          TextButton(onPressed: onAction, child: Text(actionLabel!)),
      ],
    ),
  );
}

class _MessageCard extends StatelessWidget {
  const _MessageCard({
    required this.icon,
    required this.title,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => _Card(
    title: title,
    icon: icon,
    children: [
      Text(message),
      if (actionLabel != null) ...[
        const SizedBox(height: 16),
        OutlinedButton(onPressed: onAction, child: Text(actionLabel!)),
      ],
    ],
  );
}

String _quantity(double? value) {
  if (value == null) return 'Not recorded';
  if (value == value.roundToDouble()) return value.toStringAsFixed(0);
  return value.toStringAsFixed(2);
}

String _overviewQuantity(double? value, String? unit) {
  if (value == null) return 'Not recorded';
  if (!value.isFinite) return 'Unavailable';
  if (value > 0 &&
      value <= 9007199254740991 &&
      const {
        'pcs',
        'pc',
        'piece',
        'pieces',
      }.contains(unit?.trim().toLowerCase())) {
    return '≈${value.toStringAsFixed(0)}';
  }
  return _quantity(value);
}

String _withUnit(double? value, String? unit) =>
    value == null ? 'Unavailable' : '${_quantity(value)} ${unit ?? ''}'.trim();

String _readable(String value) {
  final words = value.trim().replaceAll('_', ' ').replaceAll('-', ' ');
  return words.isEmpty ? 'Unknown' : words;
}

String _forecastWarningMessage(String code) => switch (code) {
  'availability_incomplete_sales_may_understate_unconstrained_demand' =>
    'Stock availability is incomplete; recorded sales may understate customer demand.',
  'bias_calibration_factor_clipped' =>
    'Bias calibration reached its configured limit; review this estimate carefully.',
  'missing_rpc_rows_interpreted_as_zero_sales' =>
    'Days without returned sales rows were treated as zero sales; review the sales coverage evidence.',
  'model_trained_only_on_current_product_location_history' =>
    'The model used only this product’s history at the selected location.',
  'negative_model_predictions_clipped_to_zero' =>
    'Negative model outputs were limited to zero units.',
  'stockout_censored_targets_excluded' =>
    'Days affected by stockouts were excluded from model training targets.',
  'seasonal_context_or_product_context_unavailable' =>
    'The required seasonal or product context was unavailable, so LightGBM produced this forecast.',
  _ => '${_readable(code)} (reported by the saved forecast).',
};

String _timestamp(DateTime value) =>
    value.toLocal().toString().split('.').first;

double? _asDouble(Object? value) {
  if (value is num) return value.toDouble();
  return double.tryParse(value?.toString() ?? '');
}

String _signedQuantity(double value) =>
    value > 0 ? '+${_quantity(value)}' : _quantity(value);

String _newUuid() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes
      .map((value) => value.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
      '${hex.substring(20)}';
}

class ColdStartManualEstimateInput {
  const ColdStartManualEstimateInput({
    required this.dailyQuantity,
    required this.rationale,
    required this.staffConfirmed,
  });

  final double dailyQuantity;
  final String rationale;
  final bool staffConfirmed;
}

class ColdStartManualEstimateDialog extends StatefulWidget {
  const ColdStartManualEstimateDialog({super.key, required this.unit});

  final String unit;

  @override
  State<ColdStartManualEstimateDialog> createState() =>
      _ColdStartManualEstimateDialogState();
}

class _ColdStartManualEstimateDialogState
    extends State<ColdStartManualEstimateDialog> {
  final _quantityController = TextEditingController();
  final _rationaleController = TextEditingController();
  bool _staffConfirmed = false;

  double? get _quantity => double.tryParse(_quantityController.text.trim());

  bool get _valid {
    final quantity = _quantity;
    return quantity != null &&
        quantity >= 0 &&
        quantity.isFinite &&
        _rationaleController.text.trim().isNotEmpty &&
        _staffConfirmed;
  }

  @override
  void dispose() {
    _quantityController.dispose();
    _rationaleController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Cold-start demand estimate'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Enter an explicitly reviewed average daily demand. This is '
            'provisional input, not historical sales evidence.',
          ),
          const SizedBox(height: 12),
          Text(
            'Source: authenticated Admin manual input',
            style: TextStyle(
              color: Colors.grey.shade700,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            key: const Key('manual-demand-quantity'),
            controller: _quantityController,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'Daily demand (${widget.unit})',
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('manual-demand-rationale'),
            controller: _rationaleController,
            maxLength: 240,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(
              labelText: 'Rationale',
              hintText: 'Example: opening-week shelf plan',
              border: OutlineInputBorder(),
            ),
          ),
          CheckboxListTile(
            key: const Key('manual-demand-confirmation'),
            contentPadding: EdgeInsets.zero,
            value: _staffConfirmed,
            onChanged: (checked) =>
                setState(() => _staffConfirmed = checked == true),
            title: const Text(
              'I confirm this estimate and understand it requires human review.',
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        key: const Key('manual-demand-submit'),
        onPressed: _valid
            ? () => Navigator.pop(
                context,
                ColdStartManualEstimateInput(
                  dailyQuantity: _quantity!,
                  rationale: _rationaleController.text.trim(),
                  staffConfirmed: true,
                ),
              )
            : null,
        child: const Text('Use provisional estimate'),
      ),
    ],
  );
}

class ReplenishmentConfigurationDialog extends StatefulWidget {
  const ReplenishmentConfigurationDialog({
    super.key,
    required this.configuration,
    required this.productName,
  });

  final ReplenishmentConfiguration configuration;
  final String productName;

  @override
  State<ReplenishmentConfigurationDialog> createState() =>
      _ReplenishmentConfigurationDialogState();
}

class _ReplenishmentConfigurationDialogState
    extends State<ReplenishmentConfigurationDialog> {
  late final TextEditingController _leadTime;
  late final TextEditingController _reviewPeriod;
  late final TextEditingController _safetyStock;
  late final TextEditingController _moq;
  late final TextEditingController _packSize;
  late final TextEditingController _orderUnit;
  late final TextEditingController _conversion;
  late final TextEditingController _incoming;
  late final TextEditingController _backorders;
  late final TextEditingController _rationale;
  late String _availability;
  late String _dataSource;
  late bool _incomingVerified;
  late bool _backordersVerified;
  bool _confirmed = false;
  String? _validationError;

  String _initialNumber(num? value) => value?.toString() ?? '';

  @override
  void initState() {
    super.initState();
    final value = widget.configuration;
    _leadTime = TextEditingController(
      text: _initialNumber(value.supplierLeadTimeDays),
    );
    _reviewPeriod = TextEditingController(
      text: _initialNumber(value.reviewPeriodDays),
    );
    _safetyStock = TextEditingController(
      text: _initialNumber(value.safetyStock),
    );
    _moq = TextEditingController(
      text: _initialNumber(value.minimumOrderQuantity),
    );
    _packSize = TextEditingController(
      text: _initialNumber(value.supplierPackSize),
    );
    _orderUnit = TextEditingController(text: value.supplierOrderUnit ?? '');
    _conversion = TextEditingController(
      text: _initialNumber(value.unitConversionFactor),
    );
    _incoming = TextEditingController(
      text: _initialNumber(value.confirmedIncomingQuantity),
    );
    _backorders = TextEditingController(
      text: _initialNumber(value.backorderQuantity),
    );
    _rationale = TextEditingController(text: value.rationale ?? '');
    _availability = value.supplierAvailability ?? 'unknown';
    _dataSource = value.dataSource ?? 'admin_estimate';
    _incomingVerified = value.incomingQuantityVerified;
    _backordersVerified = value.backorderQuantityVerified;
  }

  @override
  void dispose() {
    for (final controller in <TextEditingController>[
      _leadTime,
      _reviewPeriod,
      _safetyStock,
      _moq,
      _packSize,
      _orderUnit,
      _conversion,
      _incoming,
      _backorders,
      _rationale,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  int? _optionalInt(TextEditingController controller, String label) {
    final text = controller.text.trim();
    if (text.isEmpty) return null;
    final value = int.tryParse(text);
    if (value == null || value < 0) {
      throw FormatException('$label must be a nonnegative whole number.');
    }
    return value;
  }

  double? _optionalNumber(
    TextEditingController controller,
    String label, {
    bool positive = false,
  }) {
    final text = controller.text.trim();
    if (text.isEmpty) return null;
    final value = double.tryParse(text);
    if (value == null ||
        !value.isFinite ||
        (positive ? value <= 0 : value < 0)) {
      throw FormatException(
        '$label must be a ${positive ? 'positive' : 'nonnegative'} number.',
      );
    }
    return value;
  }

  void _submit() {
    try {
      final leadTime = _optionalInt(_leadTime, 'Lead time');
      final reviewPeriod = _optionalInt(_reviewPeriod, 'Review period');
      final safetyStock = _optionalNumber(_safetyStock, 'Safety stock');
      final moq = _optionalNumber(_moq, 'Minimum order quantity');
      final packSize = _optionalNumber(_packSize, 'Pack size', positive: true);
      final conversion = _optionalNumber(
        _conversion,
        'Unit conversion',
        positive: true,
      );
      final incoming = _optionalNumber(_incoming, 'Incoming quantity');
      final backorders = _optionalNumber(_backorders, 'Backorder quantity');
      final orderUnit = _orderUnit.text.trim();
      final rationale = _rationale.text.trim();
      if ((moq != null || packSize != null) && orderUnit.isEmpty) {
        throw const FormatException(
          'Supplier order unit is required for MOQ or pack size.',
        );
      }
      if (conversion != null && orderUnit.isEmpty) {
        throw const FormatException(
          'Supplier order unit is required for the conversion factor.',
        );
      }
      if (orderUnit.isNotEmpty &&
          orderUnit.toLowerCase() !=
              widget.configuration.inventoryUnit.toLowerCase() &&
          conversion == null) {
        throw const FormatException(
          'Enter how many inventory units are in one supplier order unit.',
        );
      }
      if (_incomingVerified != (incoming != null)) {
        throw const FormatException(
          'Incoming quantity must be entered and explicitly verified together.',
        );
      }
      if (_backordersVerified != (backorders != null)) {
        throw const FormatException(
          'Backorder quantity must be entered and explicitly verified together.',
        );
      }
      if (_dataSource == 'admin_estimate' && rationale.isEmpty) {
        throw const FormatException('Admin estimates require a rationale.');
      }
      if (!_confirmed) {
        throw const FormatException(
          'Confirm the data source and values before saving.',
        );
      }
      Navigator.pop(
        context,
        ReplenishmentConfigurationInput(
          supplierLeadTimeDays: leadTime,
          reviewPeriodDays: reviewPeriod,
          safetyStock: safetyStock,
          minimumOrderQuantity: moq,
          supplierPackSize: packSize,
          supplierOrderUnit: orderUnit.isEmpty ? null : orderUnit,
          unitConversionFactor: conversion,
          confirmedIncomingQuantity: incoming,
          incomingQuantityVerified: _incomingVerified,
          backorderQuantity: backorders,
          backorderQuantityVerified: _backordersVerified,
          supplierAvailability: _availability,
          dataSource: _dataSource,
          sourceCapturedAt: DateTime.now().toUtc(),
          rationale: rationale.isEmpty ? null : rationale,
        ),
      );
    } on FormatException catch (error) {
      setState(() => _validationError = error.message);
    }
  }

  Widget _numberField(
    Key key,
    TextEditingController controller,
    String label,
  ) => TextField(
    key: key,
    controller: controller,
    keyboardType: const TextInputType.numberWithOptions(decimal: true),
    decoration: InputDecoration(
      labelText: label,
      border: const OutlineInputBorder(),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final inventoryUnit = widget.configuration.inventoryUnit;
    return AlertDialog(
      title: const Text('Restocking inputs'),
      content: SizedBox(
        width: 720,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${widget.productName} • Inventory unit: $inventoryUnit',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Text(
                widget.configuration.configured
                    ? 'Saved ${_timestamp(widget.configuration.updatedAt!)} • '
                          '${widget.configuration.manualEstimate ? 'Admin-provided estimate' : 'Verified record'}'
                    : 'No saved configuration. Leave unknown values blank.',
                key: const Key('replenishment-config-status'),
                style: const TextStyle(color: Color(0xFF475569)),
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  SizedBox(
                    width: 220,
                    child: _numberField(
                      const Key('config-lead-time'),
                      _leadTime,
                      'Supplier lead time (days)',
                    ),
                  ),
                  SizedBox(
                    width: 220,
                    child: _numberField(
                      const Key('config-review-period'),
                      _reviewPeriod,
                      'Inventory review period (days)',
                    ),
                  ),
                  SizedBox(
                    width: 220,
                    child: _numberField(
                      const Key('config-safety-stock'),
                      _safetyStock,
                      'Safety stock ($inventoryUnit)',
                    ),
                  ),
                  SizedBox(
                    width: 220,
                    child: TextField(
                      key: const Key('config-order-unit'),
                      controller: _orderUnit,
                      decoration: const InputDecoration(
                        labelText: 'Supplier order unit',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 220,
                    child: _numberField(
                      const Key('config-moq'),
                      _moq,
                      'Minimum order quantity',
                    ),
                  ),
                  SizedBox(
                    width: 220,
                    child: _numberField(
                      const Key('config-pack-size'),
                      _packSize,
                      'Supplier pack size',
                    ),
                  ),
                  SizedBox(
                    width: 220,
                    child: _numberField(
                      const Key('config-conversion'),
                      _conversion,
                      'Inventory units per order unit',
                    ),
                  ),
                  SizedBox(
                    width: 220,
                    child: AppStyledDropdown<String>(
                      key: const Key('config-availability'),
                      initialValue: _availability,
                      decoration: const InputDecoration(
                        labelText: 'Supplier availability',
                        border: OutlineInputBorder(),
                      ),
                      items: const [
                        DropdownMenuItem(
                          value: 'unknown',
                          child: Text('Unknown'),
                        ),
                        DropdownMenuItem(
                          value: 'available',
                          child: Text('Available'),
                        ),
                        DropdownMenuItem(
                          value: 'unavailable',
                          child: Text('Unavailable'),
                        ),
                      ],
                      onChanged: (value) =>
                          setState(() => _availability = value ?? 'unknown'),
                    ),
                  ),
                ],
              ),
              const Divider(height: 32),
              _numberField(
                const Key('config-incoming'),
                _incoming,
                'Confirmed incoming quantity ($inventoryUnit)',
              ),
              CheckboxListTile(
                key: const Key('config-incoming-verified'),
                contentPadding: EdgeInsets.zero,
                value: _incomingVerified,
                onChanged: (value) =>
                    setState(() => _incomingVerified = value == true),
                title: const Text('Incoming quantity is verified'),
              ),
              _numberField(
                const Key('config-backorders'),
                _backorders,
                'Verified backorder quantity ($inventoryUnit)',
              ),
              CheckboxListTile(
                key: const Key('config-backorders-verified'),
                contentPadding: EdgeInsets.zero,
                value: _backordersVerified,
                onChanged: (value) =>
                    setState(() => _backordersVerified = value == true),
                title: const Text('Backorder quantity is verified'),
              ),
              const Divider(height: 32),
              AppStyledDropdown<String>(
                key: const Key('config-data-source'),
                initialValue: _dataSource,
                decoration: const InputDecoration(
                  labelText: 'Data source',
                  border: OutlineInputBorder(),
                ),
                items: const [
                  DropdownMenuItem(
                    value: 'admin_estimate',
                    child: Text('Admin-provided estimate'),
                  ),
                  DropdownMenuItem(
                    value: 'verified_record',
                    child: Text('Verified external record'),
                  ),
                ],
                onChanged: (value) =>
                    setState(() => _dataSource = value ?? 'admin_estimate'),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('config-rationale'),
                controller: _rationale,
                maxLength: 500,
                decoration: const InputDecoration(
                  labelText: 'Source or estimate rationale',
                  border: OutlineInputBorder(),
                ),
              ),
              CheckboxListTile(
                key: const Key('config-save-confirmation'),
                contentPadding: EdgeInsets.zero,
                value: _confirmed,
                onChanged: (value) =>
                    setState(() => _confirmed = value == true),
                title: const Text(
                  'I confirm these values and their source. Saving recalculates guidance but does not create a purchase order or change inventory.',
                ),
              ),
              if (_validationError != null)
                Text(
                  _validationError!,
                  key: const Key('config-validation-error'),
                  style: const TextStyle(color: Colors.red),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('replenishment-config-save'),
          onPressed: _submit,
          child: const Text('Save and recalculate'),
        ),
      ],
    );
  }
}
