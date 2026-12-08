import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../data/inventory.dart';
import '../logic/inventory_controller.dart';
import '../logic/product_level.dart';
import 'store_map.dart';
import 'widgets/app_toast.dart';
import 'widgets/app_dialog.dart';
import 'widgets/app_styled_dropdown.dart';

const Color _primaryBlue = Color(0xFFC83D08);
const Color _lightBg = Color(0xFFF7F5F3);
const String _fontFam = 'Hellix'; // Or 'Outline'
const Color _mobileBg = Color(0xFFF7F5F3);
const Color _mobilePanel = Colors.white;
const Color _mobileLine = Color(0xFFE7E1DB);
const Color _mobileMuted = Color(0xFF827872);
const Color _mobileOrange = Color(0xFFC83D08);
// Shelf-first batch assignment: leave each product's current level as is.
const String _keepLevel = '__keep__';

class MapEditorPage extends StatefulWidget {
  final InventoryController controller;

  const MapEditorPage({super.key, required this.controller});

  @override
  State<MapEditorPage> createState() => _MapEditorPageState();
}

class _MapEditorPageState extends State<MapEditorPage> {
  final GlobalKey<StoreMapState> _storeMapKey = GlobalKey<StoreMapState>();
  final TextEditingController _nudgeDistanceController = TextEditingController(
    text: '1',
  );
  MapElement? _manageSelected;
  String? _previewElementId;
  String? _mobileWidthControlsId;
  MapMode _mode = MapMode.manage;
  MapViewStyle _viewStyle = MapViewStyle.twoD;
  ElementType? _placementType;
  String? _productToAssignId;
  String? _selectedItemId;
  String _assignFilter = 'All';
  String _assignmentSearch = '';
  // Mobile "Assign items": the product list is a collapsible sheet so the
  // map keeps most of the screen.
  bool _mobileItemsExpanded = false;
  // Hidden for now: the "Products here" list and "Assign a product" picker in
  // the Manage layout fixture panel. Products are placed from Assign items.
  // Set to true to show it again.
  static const bool _showManageAssignedProducts = false;
  // Desktop shelf-first: clicking a rack or shelf with no product selected
  // turns the "Items to place" list into a checklist for that fixture.
  String? _bulkTargetId;
  final Set<String> _bulkPicked = <String>{};
  String _bulkLevel = _keepLevel;
  bool _hideWalls = false;
  List<MapElement> _draftLayout = <MapElement>[];
  List<MapElement> _baselineLayout = <MapElement>[];
  List<MapElement> _historyCurrent = <MapElement>[];
  final List<List<MapElement>> _undoStack = <List<MapElement>>[];
  final List<List<MapElement>> _redoStack = <List<MapElement>>[];
  String _baselineSignature = '';
  String? _draftLocationId;
  String? _draftUserId;
  bool _isLayoutReady = false;
  bool _isSaving = false;
  bool _assignmentInFlight = false;
  bool _remoteChangePending = false;
  bool _remoteChangeToastShown = false;
  bool _layoutUiRefreshQueued = false;
  bool _allowRoutePop = false;
  Object? _layoutLoadError;
  StreamSubscription<List<MapElement>>? _layoutSubscription;
  StreamSubscription<List<InventoryItem>>? _inventorySubscription;

  @override
  void initState() {
    super.initState();
    _layoutSubscription = widget.controller.mapLayoutSnapshots.listen(
      _handleCanonicalLayout,
    );
    _inventorySubscription = widget.controller.inventorySnapshots.listen((_) {
      if (!mounted) return;
      if (_isLayoutReady &&
          _draftUserId != null &&
          _draftUserId != widget.controller.currentUserId) {
        _resetDraftForCurrentScope();
      } else {
        setState(() {});
      }
    });
    unawaited(_initializeLayout());
  }

  Future<void> _initializeLayout() async {
    try {
      await widget.controller.fetchMapLayout();
      if (!mounted) return;

      final List<MapElement> canonical = widget.controller.currentMapLayout;
      setState(() {
        _draftLayout = widget.controller.cloneMapLayout(canonical);
        _baselineLayout = widget.controller.cloneMapLayout(canonical);
        _resetHistory(canonical);
        _baselineSignature = widget.controller.mapLayoutSignature(canonical);
        _draftLocationId = widget.controller.activeLocationId;
        _draftUserId = widget.controller.currentUserId;
        _isLayoutReady = true;
        _layoutLoadError = null;
      });
      final selectable = canonical.where(
        (element) =>
            element.type == ElementType.rack ||
            element.type == ElementType.shelf,
      );
      if (selectable.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted)
            _storeMapKey.currentState?.selectManageElement(selectable.first.id);
        });
      }
    } catch (error) {
      if (!mounted) return;
      setState(() => _layoutLoadError = error);
    }
  }

  bool get _hasDirtyDraft =>
      _isLayoutReady &&
      widget.controller.mapLayoutSignature(_draftLayout) != _baselineSignature;

  Map<String, MapElement> get _assignmentTargets => {
    for (final element in _draftLayout)
      if (element.type == ElementType.rack || element.type == ElementType.shelf)
        element.id: element,
  };

  // 3D selection is separate from the editable 2D fixture selection.
  MapElement? get _previewElement {
    final id = _previewElementId;
    if (id == null) return null;
    for (final element in _draftLayout) {
      if (element.id == id) return element;
    }
    return null;
  }

  void _selectPreviewElement(MapElement element) {
    if (_viewStyle != MapViewStyle.threeD || !mounted) return;
    if (element.type != ElementType.rack &&
        element.type != ElementType.shelf) return;
    setState(() => _previewElementId = element.id);
  }

  void _setViewStyle(MapViewStyle style) {
    if (_viewStyle == style) return;
    setState(() {
      _viewStyle = style;
      _previewElementId = null;
      if (style == MapViewStyle.threeD) _placementType = null;
    });
  }

  int get _assignedCount {
    final targets = _assignmentTargets;
    return widget.controller.allItems
        .where((item) => targets.containsKey(item.locationId))
        .length;
  }

  MapElement? get _bulkTarget {
    final id = _bulkTargetId;
    return id == null ? null : _assignmentTargets[id];
  }

  /// Desktop shelf-first: show checkboxes in the list for [element].
  void _startShelfFirstAssign(MapElement element) {
    if (_hasDirtyDraft || _remoteChangePending) {
      AppToast.error(
        context,
        'Save or reload the map before assigning products.',
      );
      return;
    }
    if (_isSaving || _assignmentInFlight) return;
    if (!_assignmentTargets.containsKey(element.id)) return;
    setState(() {
      if (_bulkTargetId != element.id) {
        _bulkPicked.clear();
        _bulkLevel = _keepLevel;
      }
      _bulkTargetId = element.id;
      _selectedItemId = null;
    });
  }

  void _cancelShelfFirstAssign() {
    setState(() {
      _bulkTargetId = null;
      _bulkPicked.clear();
      _bulkLevel = _keepLevel;
    });
  }

  void _submitShelfFirstAssign() {
    final target = _bulkTarget;
    if (target == null || _bulkPicked.isEmpty) return;
    final ids = _bulkPicked.toList();
    final level = _bulkLevel;
    _cancelShelfFirstAssign();
    unawaited(_assignProductsToFixture(ids, target, level));
  }

  String? get _selectedAssignmentTargetId {
    final selected = _selectedItemId;
    if (selected == null) return null;
    for (final item in widget.controller.allItems) {
      if (item.id == selected) {
        return _assignmentTargets[item.locationId]?.id;
      }
    }
    return null;
  }

  void _resetHistory(Iterable<MapElement> layout) {
    _historyCurrent = widget.controller.cloneMapLayout(layout);
    _undoStack.clear();
    _redoStack.clear();
  }

  void _recordLayoutEdit() {
    if (_isSaving || !_isLayoutReady) return;
    if (widget.controller.mapLayoutSignature(_draftLayout) ==
        widget.controller.mapLayoutSignature(_historyCurrent))
      return;
    _undoStack.add(_historyCurrent);
    if (_undoStack.length > 50) _undoStack.removeAt(0);
    _historyCurrent = widget.controller.cloneMapLayout(_draftLayout);
    _redoStack.clear();

    // Let StoreMap paint the moved fixture before rebuilding the whole editor.
    if (_layoutUiRefreshQueued) return;
    _layoutUiRefreshQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _layoutUiRefreshQueued = false;
      if (mounted) setState(() {});
    });
  }

  void _undo() {
    if (_viewStyle == MapViewStyle.threeD ||
        _mode != MapMode.manage ||
        _isSaving ||
        _undoStack.isEmpty) {
      return;
    }
    _storeMapKey.currentState?.clearManageSelection();
    setState(() {
      _redoStack.add(_historyCurrent);
      _historyCurrent = _undoStack.removeLast();
      _draftLayout = widget.controller.cloneMapLayout(_historyCurrent);
      _manageSelected = null;
    });
  }

  void _redo() {
    if (_viewStyle == MapViewStyle.threeD ||
        _mode != MapMode.manage ||
        _isSaving ||
        _redoStack.isEmpty) {
      return;
    }
    _storeMapKey.currentState?.clearManageSelection();
    setState(() {
      _undoStack.add(_historyCurrent);
      _historyCurrent = _redoStack.removeLast();
      _draftLayout = widget.controller.cloneMapLayout(_historyCurrent);
      _manageSelected = null;
    });
  }

  void _handleCanonicalLayout(List<MapElement> canonical) {
    if (!mounted || !_isLayoutReady || _isSaving) return;

    if (_draftLocationId != widget.controller.activeLocationId) {
      _resetDraftForCurrentScope(canonical: canonical);
      unawaited(_reloadLatestLayout());
      return;
    }

    final String canonicalSignature = widget.controller.mapLayoutSignature(
      canonical,
    );
    if (canonicalSignature == _baselineSignature) {
      if (_remoteChangePending) {
        setState(() {
          _remoteChangePending = false;
          _remoteChangeToastShown = false;
        });
      }
      return;
    }

    if (_hasDirtyDraft) {
      setState(() => _remoteChangePending = true);
      if (!_remoteChangeToastShown) {
        _remoteChangeToastShown = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            AppToast.error(
              context,
              'A newer saved layout is available. Your draft was kept.',
            );
          }
        });
      }
      return;
    }

    setState(() {
      _draftLayout = widget.controller.cloneMapLayout(canonical);
      _baselineLayout = widget.controller.cloneMapLayout(canonical);
      _resetHistory(canonical);
      _baselineSignature = canonicalSignature;
      _remoteChangePending = false;
      _remoteChangeToastShown = false;
      _manageSelected = null;
    });
  }

  void _resetDraftForCurrentScope({List<MapElement>? canonical}) {
    final List<MapElement> current =
        canonical ?? widget.controller.currentMapLayout;
    setState(() {
      _draftLayout = widget.controller.cloneMapLayout(current);
      _baselineLayout = widget.controller.cloneMapLayout(current);
      _resetHistory(current);
      _baselineSignature = widget.controller.mapLayoutSignature(current);
      _draftLocationId = widget.controller.activeLocationId;
      _draftUserId = widget.controller.currentUserId;
      _remoteChangePending = false;
      _remoteChangeToastShown = false;
      _manageSelected = null;
    });
  }

  @override
  void dispose() {
    _layoutSubscription?.cancel();
    _inventorySubscription?.cancel();
    _nudgeDistanceController.dispose();
    super.dispose();
  }

  Future<void> _saveDraft({bool clear = false}) async {
    if (_isSaving) return;
    setState(() => _isSaving = true);

    try {
      final MapLayoutSaveResult result = await widget.controller
          .saveMapLayoutIfUnchanged(
            draft: clear ? <MapElement>[] : _draftLayout,
            baseline: _baselineLayout,
            baselineSignature: _baselineSignature,
            expectedLocationId: _draftLocationId ?? '',
            expectedUserId: _draftUserId ?? '',
            clear: clear,
          );
      if (!mounted) return;

      if (result.status == MapLayoutSaveStatus.conflict) {
        setState(() => _remoteChangePending = true);
        await _showSaveConflictDialog();
        return;
      }

      setState(() {
        _draftLayout = widget.controller.cloneMapLayout(result.layout);
        _baselineLayout = widget.controller.cloneMapLayout(result.layout);
        _resetHistory(result.layout);
        _baselineSignature = result.signature;
        _draftLocationId = widget.controller.activeLocationId;
        _draftUserId = widget.controller.currentUserId;
        _remoteChangePending = false;
        _remoteChangeToastShown = false;
        _manageSelected = null;
      });
      AppToast.success(
        context,
        clear ? 'Map layout cleared' : 'Store layout saved successfully!',
      );
    } catch (error) {
      if (mounted) {
        AppToast.error(
          context,
          clear
              ? 'Could not clear the map. Your draft was kept.'
              : 'Could not save the map. Your draft was kept.',
        );
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _showSaveConflictDialog() async {
    final bool reload =
        await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (dialogContext) => AppDialog(
            icon: LucideIcons.triangleAlert,
            color: Colors.orange.shade700,
            title: 'Newer Map Layout Found',
            subtitle: 'Your draft was not overwritten',
            child: const Text(
              'The saved store map differs from the version used for this '
              'draft. You can keep editing your current draft, or reload the '
              'newest saved layout. '
              'Reloading will discard your local changes.',
              style: TextStyle(fontFamily: _fontFam, fontSize: 13),
            ),
            actions: [
              OutlinedButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Keep Editing'),
              ),
              ElevatedButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.orange.shade700,
                ),
                child: const Text(
                  'Reload Latest',
                  style: TextStyle(color: Colors.white),
                ),
              ),
            ],
          ),
        ) ??
        false;

    if (reload && mounted) await _reloadLatestLayout();
  }

  Future<void> _confirmReloadLatest() async {
    final bool reload =
        await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AppDialog(
            icon: LucideIcons.refreshCw,
            color: Colors.orange.shade700,
            title: 'Reload Latest Layout?',
            subtitle: 'Discard this local draft',
            child: const Text(
              'The newest saved layout will replace your unsaved local '
              'changes. This cannot be undone.',
              style: TextStyle(fontFamily: _fontFam, fontSize: 13),
            ),
            actions: [
              OutlinedButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Keep Editing'),
              ),
              ElevatedButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.orange.shade700,
                ),
                child: const Text(
                  'Discard & Reload',
                  style: TextStyle(color: Colors.white),
                ),
              ),
            ],
          ),
        ) ??
        false;

    if (reload && mounted) await _reloadLatestLayout();
  }

  Future<void> _reloadLatestLayout() async {
    try {
      await widget.controller.fetchMapLayout(force: true);
      if (!mounted) return;

      final List<MapElement> canonical = widget.controller.currentMapLayout;
      setState(() {
        _draftLayout = widget.controller.cloneMapLayout(canonical);
        _baselineLayout = widget.controller.cloneMapLayout(canonical);
        _resetHistory(canonical);
        _baselineSignature = widget.controller.mapLayoutSignature(canonical);
        _draftLocationId = widget.controller.activeLocationId;
        _draftUserId = widget.controller.currentUserId;
        _remoteChangePending = false;
        _remoteChangeToastShown = false;
        _manageSelected = null;
      });
    } catch (error) {
      if (mounted) {
        AppToast.error(context, 'Could not load the newest saved layout.');
      }
    }
  }

  Future<void> _confirmDiscardAndLeave() async {
    final bool discard =
        await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AppDialog(
            icon: LucideIcons.triangleAlert,
            color: Colors.orange.shade700,
            title: 'Discard Unsaved Map Changes?',
            subtitle: _remoteChangePending
                ? 'A newer saved layout is also available'
                : 'Your local draft has not been saved',
            child: const Text(
              'Leaving will discard your local map changes. The latest saved '
              'layout in Supabase will remain unchanged.',
              style: TextStyle(fontFamily: _fontFam, fontSize: 13),
            ),
            actions: [
              OutlinedButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Keep Editing'),
              ),
              ElevatedButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.orange.shade700,
                ),
                child: const Text(
                  'Discard & Leave',
                  style: TextStyle(color: Colors.white),
                ),
              ),
            ],
          ),
        ) ??
        false;

    if (!discard || !mounted) return;
    setState(() => _allowRoutePop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  @override
  Widget build(BuildContext context) => _buildDashboardMap(context);

  Widget _buildDashboardMap(BuildContext context) {
    if (!_isLayoutReady) {
      return ColoredBox(
        color: _lightBg,
        child: Center(
          child: _layoutLoadError == null
              ? const CircularProgressIndicator(color: _primaryBlue)
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('Could not load the store map.'),
                    const SizedBox(height: 12),
                    OutlinedButton(
                      onPressed: () {
                        setState(() => _layoutLoadError = null);
                        unawaited(_initializeLayout());
                      },
                      child: const Text('Retry'),
                    ),
                  ],
                ),
        ),
      );
    }
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyZ, control: true): _undo,
        const SingleActivator(LogicalKeyboardKey.keyY, control: true): _redo,
        const SingleActivator(
          LogicalKeyboardKey.keyZ,
          control: true,
          shift: true,
        ): _redo,
        const SingleActivator(LogicalKeyboardKey.keyZ, meta: true): _undo,
        const SingleActivator(LogicalKeyboardKey.keyZ, meta: true, shift: true):
            _redo,
      },
      child: Focus(
        autofocus: true,
        child: PopScope(
          canPop: _allowRoutePop || !_hasDirtyDraft,
          onPopInvokedWithResult: (didPop, result) {
            if (!didPop) unawaited(_confirmDiscardAndLeave());
          },
          child: Scaffold(
            backgroundColor: _lightBg,
            body: LayoutBuilder(
              builder: (context, constraints) {
                final desktop = constraints.maxWidth >= 920;
                if (!desktop) return _buildMobileEditor(constraints);
                final horizontal = desktop ? 32.0 : 16.0;
                return SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(horizontal, 32, horizontal, 28),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 16,
                        runSpacing: 16,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          SizedBox(
                            width: desktop
                                ? constraints.maxWidth - 340
                                : constraints.maxWidth - horizontal * 2,
                            child: const Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Store map',
                                  style: TextStyle(
                                    color: Color(0xFF171717),
                                    fontSize: 25,
                                    fontWeight: FontWeight.w700,
                                    fontFamily: _fontFam,
                                  ),
                                ),
                                SizedBox(height: 5),
                                Text(
                                  'Lay out the floor, place fixtures and assign products. Helpers see the saved map on their phones.',
                                  style: TextStyle(
                                    color: Color(0xFF827872),
                                    fontSize: 14,
                                    fontFamily: _fontFam,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (_viewStyle == MapViewStyle.twoD)
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                OutlinedButton(
                                  onPressed: _hasDirtyDraft && !_isSaving
                                      ? _discardDraft
                                      : null,
                                  child: const Text('Discard'),
                                ),
                                const SizedBox(width: 8),
                                FilledButton(
                                  style: FilledButton.styleFrom(
                                    backgroundColor: _primaryBlue,
                                  ),
                                  onPressed: _hasDirtyDraft && !_isSaving
                                      ? () => unawaited(_saveDraft())
                                      : null,
                                  child: Text(
                                    _isSaving ? 'Saving…' : 'Save map',
                                  ),
                                ),
                              ],
                            ),
                        ],
                      ),
                      const SizedBox(height: 24),
                      if (_remoteChangePending) _buildRemoteChangeBanner(),
                      _buildMapToolbar(),
                      const SizedBox(height: 14),
                      if (_viewStyle == MapViewStyle.threeD)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(child: _buildMapCanvas()),
                            if (_previewElement != null) ...[
                              const SizedBox(width: 16),
                              SizedBox(
                                width: 300,
                                child: _build3DProductsCard(_previewElement!),
                              ),
                            ],
                          ],
                        )
                      else
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(child: _buildMapCanvas()),
                            const SizedBox(width: 18),
                            SizedBox(
                              width: _mode == MapMode.selection ? 400 : 340,
                              child: _mode == MapMode.selection
                                  ? _buildAssignmentPanel()
                                  : _buildFixturePanel(),
                            ),
                          ],
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMobileEditor(BoxConstraints constraints) {
    final compact = constraints.maxWidth < 390;
    return ColoredBox(
      color: _mobileBg,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 10, 8, 6),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Store map',
                        style: TextStyle(
                          color: Color(0xFF201D1A),
                          fontFamily: _fontFam,
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (_viewStyle == MapViewStyle.twoD) ...[
                      OutlinedButton(
                        onPressed: _hasDirtyDraft && !_isSaving
                            ? _discardDraft
                            : null,
                        style: OutlinedButton.styleFrom(
                          foregroundColor: const Color(0xFF201D1A),
                          disabledForegroundColor: _mobileMuted,
                          side: const BorderSide(color: _mobileLine),
                          padding: EdgeInsets.symmetric(
                            horizontal: compact ? 9 : 14,
                          ),
                          visualDensity: VisualDensity.compact,
                        ),
                        child: const Text('Discard'),
                      ),
                      const SizedBox(width: 7),
                      FilledButton(
                        onPressed: _hasDirtyDraft && !_isSaving
                            ? () => unawaited(_saveDraft())
                            : null,
                        style: FilledButton.styleFrom(
                          backgroundColor: _primaryBlue,
                          foregroundColor: Colors.white,
                          disabledBackgroundColor: const Color(0xFFEDEAE6),
                          disabledForegroundColor: _mobileMuted,
                          padding: EdgeInsets.symmetric(
                            horizontal: compact ? 9 : 14,
                          ),
                          visualDensity: VisualDensity.compact,
                        ),
                        child: Text(_isSaving ? 'Saving…' : 'Save map'),
                      ),
                    ] else
                      _buildMobileViewSwitch(),
                  ],
                ),
              ),
              if (_viewStyle == MapViewStyle.twoD) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.all(3),
                        decoration: _mobilePanelDecoration(),
                        child: Row(
                          children: [
                            _mobileModeTab(
                              MapMode.manage,
                              'Manage layout',
                              LucideIcons.pencil,
                            ),
                            _mobileModeTab(
                              MapMode.selection,
                              'Assign items',
                              LucideIcons.link,
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _buildMobileViewSwitch(),
                  ],
                ),
              ],
              const SizedBox(height: 8),
              if (_viewStyle == MapViewStyle.twoD &&
                  _mode == MapMode.manage) ...[
                _buildMobilePlacementToolbar(),
                const SizedBox(height: 8),
              ],
              if (_remoteChangePending) _buildRemoteChangeBanner(),
              Expanded(child: _buildMapCanvas(mobile: true)),
              if (_viewStyle == MapViewStyle.threeD &&
                  _previewElement != null) ...[
                const SizedBox(height: 8),
                _build3DProductsCard(_previewElement!, compact: true),
              ],
              if (_viewStyle == MapViewStyle.twoD &&
                  _mode == MapMode.manage) ...[
                const SizedBox(height: 8),
                Text(
                  '${_draftLayout.length} elements · Drag to move · Use zoom buttons to zoom',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: _mobileMuted, fontSize: 11),
                ),
              ],
              if (_viewStyle == MapViewStyle.twoD &&
                  _mode == MapMode.selection) ...[
                const SizedBox(height: 8),
                _buildMobileItemsSheet(constraints),
              ],
            ],
          ),
        ),
      ),
    );
  }

  BoxDecoration _mobilePanelDecoration() => BoxDecoration(
    color: _mobilePanel,
    borderRadius: BorderRadius.circular(14),
    border: Border.all(color: _mobileLine),
  );

  Widget _buildMobileViewSwitch() => Container(
    padding: const EdgeInsets.all(3),
    decoration: _mobilePanelDecoration(),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _mobileViewTab(MapViewStyle.twoD, 'Floor'),
        _mobileViewTab(MapViewStyle.threeD, '3D'),
      ],
    ),
  );

  Widget _mobileModeTab(MapMode mode, String label, IconData icon) {
    final selected = _mode == mode;
    return Expanded(
      child: Material(
        color: selected ? const Color(0xFFFFF0E8) : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          onTap: () => _switchMode(mode),
          borderRadius: BorderRadius.circular(10),
          child: SizedBox(
            height: 36,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  icon,
                  size: 15,
                  color: selected ? _mobileOrange : _mobileMuted,
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: selected ? _mobileOrange : _mobileMuted,
                      fontSize: 12,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _mobileViewTab(MapViewStyle style, String label) {
    final selected = _viewStyle == style;
    return TextButton(
      onPressed: () => _setViewStyle(style),
      style: TextButton.styleFrom(
        foregroundColor: selected ? _mobileOrange : _mobileMuted,
        backgroundColor: selected
            ? const Color(0xFFFFF0E8)
            : Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 9),
        visualDensity: VisualDensity.compact,
      ),
      child: Text(label, style: const TextStyle(fontSize: 12)),
    );
  }

  Widget _buildMobilePlacementToolbar() => Row(
    children: [
      Expanded(
        child: Container(
          height: 44,
          padding: const EdgeInsets.all(3),
          decoration: _mobilePanelDecoration(),
          child: ListView(
            scrollDirection: Axis.horizontal,
            children: [
              _mobilePlacementTool('Select', null),
              for (final type in const [
                ElementType.door,
                ElementType.rack,
                ElementType.shelf,
                ElementType.cashier,
                ElementType.wall,
              ])
                _mobilePlacementTool(_elementLabel(type), type),
              TextButton(
                onPressed: _draftLayout.isEmpty || _isSaving
                    ? null
                    : _confirmClearDraft,
                style: TextButton.styleFrom(foregroundColor: _mobileOrange),
                child: const Text('Clear'),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(width: 8),
      Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 2),
        decoration: _mobilePanelDecoration(),
        child: Row(
          children: [
            _mobileHistoryButton(
              'Undo',
              LucideIcons.undo2,
              _undoStack.isEmpty ? null : _undo,
            ),
            _mobileHistoryButton(
              'Redo',
              LucideIcons.redo2,
              _redoStack.isEmpty ? null : _redo,
            ),
          ],
        ),
      ),
    ],
  );

  Widget _mobilePlacementTool(String label, ElementType? type) {
    final selected = _placementType == type;
    final enabled = _viewStyle == MapViewStyle.twoD || type == null;
    return TextButton(
      onPressed: enabled ? () => setState(() => _placementType = type) : null,
      style: TextButton.styleFrom(
        foregroundColor: selected ? _mobileOrange : _mobileMuted,
        backgroundColor: selected
            ? const Color(0xFFFFF0E8)
            : Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 11),
      ),
      child: Text(label, style: const TextStyle(fontSize: 13)),
    );
  }

  Widget _mobileHistoryButton(
    String tooltip,
    IconData icon,
    VoidCallback? action,
  ) => IconButton(
    tooltip: tooltip,
    onPressed: action,
    constraints: const BoxConstraints.tightFor(width: 34, height: 34),
    padding: EdgeInsets.zero,
    icon: Icon(
      icon,
      size: 17,
      color: action == null ? _mobileMuted : const Color(0xFF201D1A),
    ),
  );

  void _switchMode(MapMode mode) {
    if (_mode == mode) return;
    _storeMapKey.currentState?.clearManageSelection();
    setState(() {
      _mode = mode;
      _placementType = null;
      _manageSelected = null;
      _mobileWidthControlsId = null;
      _selectedItemId = null;
      _productToAssignId = null;
      _mobileItemsExpanded = false;
      _bulkTargetId = null;
      _bulkPicked.clear();
      _bulkLevel = _keepLevel;
    });
  }

  Widget _buildModeTabs() => Container(
    padding: const EdgeInsets.all(3),
    decoration: _mapPanelDecoration(),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _modeTab(MapMode.manage, 'Manage layout', LucideIcons.pencil),
        _modeTab(MapMode.selection, 'Assign items', LucideIcons.link),
      ],
    ),
  );

  Widget _modeTab(MapMode mode, String label, IconData icon) {
    final selected = _mode == mode;
    return TextButton.icon(
      onPressed: () => _switchMode(mode),
      style: TextButton.styleFrom(
        foregroundColor: selected ? Colors.white : const Color(0xFF514A45),
        backgroundColor: selected
            ? const Color(0xFF1C1C1C)
            : Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      ),
      icon: Icon(icon, size: 15),
      label: Text(label, style: const TextStyle(fontSize: 12)),
    );
  }

  Widget _buildMapToolbar() {
    final editingTools = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_mode == MapMode.manage)
          Container(
            padding: const EdgeInsets.all(3),
            decoration: _mapPanelDecoration(),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _mapTool('Select', LucideIcons.mousePointer2, null),
                for (final type in ElementType.values)
                  _mapTool(_elementLabel(type), _elementIcon(type), type),
              ],
            ),
          ),
        if (_mode == MapMode.manage) const SizedBox(width: 10),
        if (_mode == MapMode.manage)
          Container(
            padding: const EdgeInsets.all(3),
            decoration: _mapPanelDecoration(),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: 'Undo',
                  onPressed: _undoStack.isEmpty ? null : _undo,
                  constraints: const BoxConstraints.tightFor(
                    width: 34,
                    height: 34,
                  ),
                  padding: EdgeInsets.zero,
                  icon: const Icon(LucideIcons.undo2, size: 17),
                ),
                IconButton(
                  tooltip: 'Redo',
                  onPressed: _redoStack.isEmpty ? null : _redo,
                  constraints: const BoxConstraints.tightFor(
                    width: 34,
                    height: 34,
                  ),
                  padding: EdgeInsets.zero,
                  icon: const Icon(LucideIcons.redo2, size: 17),
                ),
                TextButton.icon(
                  onPressed: _draftLayout.isEmpty || _isSaving
                      ? null
                      : _confirmClearDraft,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  icon: const Icon(LucideIcons.eraser, size: 17),
                  label: const Text('Clear'),
                ),
              ],
            ),
          ),
      ],
    );
    final viewToggle = Container(
      padding: const EdgeInsets.all(3),
      decoration: _mapPanelDecoration(),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _viewTool(MapViewStyle.twoD, 'Floor plan', LucideIcons.square),
          _viewTool(MapViewStyle.threeD, '3D view', LucideIcons.box),
        ],
      ),
    );
    final zoomControls = Container(
      padding: const EdgeInsets.all(3),
      decoration: _mapPanelDecoration(),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _mapZoomButton(
            'Zoom in',
            LucideIcons.plus,
            () => _storeMapKey.currentState?.zoomIn(),
          ),
          _mapZoomButton(
            'Zoom out',
            LucideIcons.minus,
            () => _storeMapKey.currentState?.zoomOut(),
          ),
          _mapZoomButton(
            'Center map',
            LucideIcons.focus,
            () => _storeMapKey.currentState?.recenterMap(),
          ),
        ],
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: constraints.maxWidth),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_viewStyle == MapViewStyle.twoD &&
                      _mode == MapMode.manage) ...[
                    editingTools,
                    const SizedBox(width: 10),
                  ],
                  zoomControls,
                  const SizedBox(width: 20),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_viewStyle == MapViewStyle.twoD) ...[
                    _buildModeTabs(),
                    const SizedBox(width: 10),
                  ],
                  viewToggle,
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _mapZoomButton(
    String tooltip,
    IconData icon,
    VoidCallback onPressed,
  ) => IconButton(
    tooltip: tooltip,
    onPressed: onPressed,
    constraints: const BoxConstraints.tightFor(width: 34, height: 34),
    padding: EdgeInsets.zero,
    icon: Icon(icon, size: 17, color: const Color(0xFF302C29)),
  );

  Widget _mapTool(String label, IconData icon, ElementType? type) {
    final selected = _placementType == type;
    final enabled = _viewStyle == MapViewStyle.twoD || type == null;
    return TextButton.icon(
      onPressed: !enabled ? null : () => setState(() => _placementType = type),
      style: TextButton.styleFrom(
        foregroundColor: selected ? Colors.white : const Color(0xFF292725),
        backgroundColor: selected
            ? const Color(0xFF1C1C1C)
            : Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 10),
      ),
      icon: Icon(icon, size: 15),
      label: Text(label, style: const TextStyle(fontSize: 12)),
    );
  }

  Widget _viewTool(MapViewStyle style, String label, IconData icon) {
    final selected = _viewStyle == style;
    return TextButton.icon(
      onPressed: () => _setViewStyle(style),
      style: TextButton.styleFrom(
        foregroundColor: selected ? _primaryBlue : const Color(0xFF302C29),
        backgroundColor: selected
            ? const Color(0xFFFFF0E8)
            : Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
      ),
      icon: Icon(icon, size: 15),
      label: Text(label, style: const TextStyle(fontSize: 12)),
    );
  }

  BoxDecoration _mapPanelDecoration() => BoxDecoration(
    color: Colors.white,
    borderRadius: BorderRadius.circular(11),
    border: Border.all(color: const Color(0xFFE7E1DB)),
  );

  String _elementLabel(ElementType type) => switch (type) {
    ElementType.wall => 'Wall',
    ElementType.door => 'Door',
    ElementType.rack => 'Rack',
    ElementType.shelf => 'Shelf',
    ElementType.cashier => 'Cashier',
  };

  IconData _elementIcon(ElementType type) => switch (type) {
    ElementType.wall => LucideIcons.grid3x3,
    ElementType.door => LucideIcons.doorOpen,
    ElementType.rack => LucideIcons.columns3,
    ElementType.shelf => LucideIcons.rows3,
    ElementType.cashier => LucideIcons.rectangleHorizontal,
  };

  Widget _buildMapCanvas({bool mobile = false}) {
    final matches = _draftLayout.where(
      (element) => element.id == _manageSelected?.id,
    );
    final selected = matches.isEmpty ? null : matches.first;
    final panelAtTop = selected != null && _mobileSelectionNearBottom(selected);
    return Container(
      height: mobile ? null : 640,
      decoration: mobile ? _mobilePanelDecoration() : _mapPanelDecoration(),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          Column(
            children: [
              if (_placementType != null && _viewStyle == MapViewStyle.twoD)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  color: const Color(0xFFFFF0E8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _placementType == ElementType.door
                              ? '${mobile ? 'Tap' : 'Click'} a wall to place a door.'
                              : '${mobile ? 'Tap' : 'Click'} anywhere on the grid to place a ${_elementLabel(_placementType!).toLowerCase()}.',
                          style: TextStyle(
                            color: mobile ? _mobileOrange : _primaryBlue,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () => setState(() => _placementType = null),
                        child: Text(
                          'Cancel',
                          style: TextStyle(
                            color: mobile ? _mobileOrange : _primaryBlue,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (!mobile &&
                  _viewStyle == MapViewStyle.twoD &&
                  _mode == MapMode.selection)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  color: const Color(0xFFFFF0E8),
                  child: Text(
                    _hasDirtyDraft || _remoteChangePending
                        ? 'Save or reload the map before assigning products.'
                        : _bulkTarget != null
                        ? 'Tick products in the list, then press Assign. Click another rack or shelf to switch.'
                        : _selectedItemId == null
                        ? 'Select a product from the list, or click a rack or shelf to add several products at once.'
                        : 'Tap a rack or shelf to place the selected product.',
                    style: TextStyle(
                      color: mobile ? _mobileOrange : _primaryBlue,
                      fontSize: 12,
                    ),
                  ),
                ),
              Expanded(
                child: StoreMap(
                  key: _storeMapKey,
                  controller: widget.controller,
                  layout: _draftLayout,
                  mode: _viewStyle == MapViewStyle.threeD
                      ? MapMode.view
                      : _mode,
                  viewStyle: _viewStyle,
                  showItemPopup: false,
                  onElementSelected: _viewStyle == MapViewStyle.threeD
                      ? _selectPreviewElement
                      : _mode == MapMode.selection
                      ? (mobile ? _openShelfAssignSheet : _startShelfFirstAssign)
                      : null,
                  hideWalls: _hideWalls,
                  fitEntireMap: true,
                  showZoomControls: false,
                  showMobileToolbar: false,
                  placementType:
                      _viewStyle == MapViewStyle.twoD && _mode == MapMode.manage
                      ? _placementType
                      : null,
                  selectedItemId:
                      _viewStyle == MapViewStyle.twoD &&
                          _mode == MapMode.selection
                      ? _selectedItemId
                      : null,
                  highlightId: _viewStyle == MapViewStyle.threeD
                      ? _previewElementId
                      : _mode == MapMode.selection
                      ? (!mobile ? _bulkTarget?.id : null) ??
                            _selectedAssignmentTargetId
                      : null,
                  itemAssignmentEnabled:
                      _viewStyle == MapViewStyle.twoD &&
                      !_hasDirtyDraft &&
                      !_remoteChangePending &&
                      !_isSaving &&
                      !_assignmentInFlight,
                  onItemAssignmentRequested: _assignProduct,
                  onSelectionAssigned: _viewStyle == MapViewStyle.threeD
                      ? null
                      : () => setState(() => _selectedItemId = null),
                  onPlacementCompleted: _viewStyle == MapViewStyle.threeD
                      ? null
                      : () => setState(() {}),
                  onManageSelectionChanged: (element) {
                    if (mounted) {
                      setState(() {
                        if (_manageSelected?.id != element?.id) {
                          _mobileWidthControlsId = null;
                        }
                        _manageSelected = element;
                        _productToAssignId = null;
                      });
                    }
                  },
                  onLayoutEdited: _viewStyle == MapViewStyle.twoD
                      ? _recordLayoutEdit
                      : null,
                ),
              ),
              if (!mobile &&
                  _viewStyle == MapViewStyle.twoD &&
                  _mode == MapMode.manage)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    border: Border(top: BorderSide(color: Color(0xFFE7E1DB))),
                  ),
                  child: Text(
                    '${_draftLayout.length} elements    Drag to move · Delete to remove',
                    style: const TextStyle(
                      color: Color(0xFF827872),
                      fontSize: 11,
                    ),
                  ),
                ),
            ],
          ),
          if (mobile &&
              _viewStyle == MapViewStyle.twoD &&
              _mode == MapMode.selection)
            Positioned(
              left: 10,
              right: 60,
              top: 10,
              child: _buildMobileAssignHint(),
            ),
          if (mobile)
            Positioned(
              right: 8,
              top: 0,
              bottom: 0,
              child: Center(child: _buildMobileZoomControls()),
            ),
          if (mobile &&
              _viewStyle == MapViewStyle.twoD &&
              _mode == MapMode.manage &&
              selected != null)
            Positioned(
              left: 10,
              right: 10,
              top: panelAtTop ? 10 : null,
              bottom: panelAtTop ? null : 10,
              child: _buildMobileSelectedPanel(selected),
            ),
        ],
      ),
    );
  }

  /// Read-only product details live outside the 3D canvas, not on top of it.
  Widget _build3DProductsCard(MapElement element, {bool compact = false}) {
    final assigned =
        widget.controller.allItems
            .where((item) => item.locationId == element.id)
            .toList(growable: false)
          ..sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
          );
    final title = element.label.trim().isEmpty
        ? _elementLabel(element.type)
        : element.label.trim();
    final maxVisibleRows = compact ? 2 : 3;
    final rowsToDisplay = assigned.length > maxVisibleRows
        ? maxVisibleRows
        : assigned.length;

    return Container(
      width: double.infinity,
      constraints: BoxConstraints(maxHeight: compact ? 225 : 320),
      decoration: compact ? _mobilePanelDecoration() : _mapPanelDecoration(),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xFF201D1A),
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '${_elementLabel(element.type)} · ${assigned.length} ${assigned.length == 1 ? 'product' : 'products'}',
                        style: const TextStyle(
                          color: _mobileMuted,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Close product details',
                  onPressed: () => setState(() => _previewElementId = null),
                  icon: const Icon(LucideIcons.x, size: 17),
                  constraints: const BoxConstraints.tightFor(
                    width: 34,
                    height: 34,
                  ),
                  padding: EdgeInsets.zero,
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: _mobileLine),
          if (assigned.isEmpty)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'No products are assigned to this fixture.',
                style: TextStyle(color: _mobileMuted, fontSize: 12),
              ),
            )
          else
            SizedBox(
              height: rowsToDisplay * 60.0,
              child: ListView.separated(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                itemCount: assigned.length,
                separatorBuilder: (_, _) =>
                    const Divider(height: 1, color: _mobileLine),
                itemBuilder: (context, index) {
                  final item = assigned[index];
                  return SizedBox(
                    height: 52,
                    child: Row(
                      children: [
                        _mapProductImage(item),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 12,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                item.sku,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: _mobileMuted,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  bool _mobileSelectionNearBottom(MapElement selected) {
    if (_draftLayout.isEmpty) return false;
    var minY = double.infinity;
    var maxY = -double.infinity;
    for (final element in _draftLayout) {
      if (element.position.dy < minY) minY = element.position.dy;
      final bottom = element.position.dy + element.size.height;
      if (bottom > maxY) maxY = bottom;
    }
    return selected.position.dy + selected.size.height / 2 > (minY + maxY) / 2;
  }

  Widget _buildMobileZoomControls() => Container(
    padding: const EdgeInsets.symmetric(vertical: 4),
    decoration: _mobilePanelDecoration(),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _mobileZoomButton(
          'Zoom in',
          LucideIcons.plus,
          () => _storeMapKey.currentState?.zoomIn(),
        ),
        _mobileZoomButton(
          'Zoom out',
          LucideIcons.minus,
          () => _storeMapKey.currentState?.zoomOut(),
        ),
        _mobileZoomButton(
          'Center map',
          LucideIcons.focus,
          () => _storeMapKey.currentState?.recenterMap(),
        ),
      ],
    ),
  );

  Widget _mobileZoomButton(
    String tooltip,
    IconData icon,
    VoidCallback action,
  ) => IconButton(
    tooltip: tooltip,
    onPressed: action,
    constraints: const BoxConstraints.tightFor(width: 38, height: 38),
    padding: EdgeInsets.zero,
    icon: Icon(icon, color: const Color(0xFF201D1A), size: 18),
  );

  Widget _buildMobileSelectedPanel(MapElement element) {
    final type = _elementLabel(element.type);
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: _mobilePanelDecoration(),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: element.label.trim().isEmpty
                      ? type
                      : element.label.trim(),
                  style: const TextStyle(
                    color: Color(0xFF201D1A),
                    fontWeight: FontWeight.w700,
                  ),
                ),
                TextSpan(
                  text: '  ${type.toUpperCase()}',
                  style: const TextStyle(color: _mobileMuted, fontSize: 12),
                ),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 6),
          if (_mobileWidthControlsId == element.id)
            _buildMobileWidthControls(element)
          else
            SizedBox(
              height: 52,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final action in <Widget>[
                      _mobileActionTile(
                        'Label',
                        LucideIcons.pencil,
                        () => _editMobileLabel(element),
                      ),
                      _mobileActionTile(
                        'Move',
                        LucideIcons.move,
                        _showMobileMoveControls,
                      ),
                      _mobileActionTile(
                        'Rotate',
                        LucideIcons.rotateCw,
                        () => _storeMapKey.currentState?.applySidebarAction(
                          MapSidebarAction.rotate,
                        ),
                      ),
                      _mobileActionTile(
                        'Increase',
                        LucideIcons.moveHorizontal,
                        canResizeMapElementWidth(element, grow: true) ||
                                canResizeMapElementWidth(element, grow: false)
                            ? () => setState(
                                () => _mobileWidthControlsId = element.id,
                              )
                            : null,
                      ),
                      if (element.type == ElementType.wall)
                        _mobileActionTile(
                          'Auto-align',
                          LucideIcons.magnet,
                          () => _storeMapKey.currentState?.applySidebarAction(
                            MapSidebarAction.autoAlignWall,
                          ),
                          color: const Color(0xFFFF568C),
                        ),
                      if (element.type == ElementType.rack ||
                          element.type == ElementType.shelf)
                        _mobileActionTile(
                          'Products',
                          LucideIcons.package,
                          () => _showMobileProducts(element),
                          color: _mobileOrange,
                        ),
                      if (element.type == ElementType.door)
                        _mobileActionTile(
                          'Door type',
                          LucideIcons.doorOpen,
                          _showMobileDoorTypes,
                          color: _mobileOrange,
                        ),
                      _mobileActionTile(
                        'Copy',
                        LucideIcons.copy,
                        () => _storeMapKey.currentState?.applySidebarAction(
                          MapSidebarAction.duplicate,
                        ),
                      ),
                      _mobileActionTile(
                        'Delete',
                        LucideIcons.trash2,
                        () => _storeMapKey.currentState?.applySidebarAction(
                          MapSidebarAction.delete,
                        ),
                        color: const Color(0xFFEF3333),
                      ),
                    ])
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: SizedBox(width: 56, height: 52, child: action),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMobileWidthControls(MapElement element) {
    final canShrink = canResizeMapElementWidth(element, grow: false);
    final canGrow = canResizeMapElementWidth(element, grow: true);
    final verticalWall =
        element.type == ElementType.wall && element.size.height > element.size.width;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            _mobileWidthButton(
              verticalWall ? 'T−' : 'L−',
              verticalWall ? LucideIcons.arrowDown : LucideIcons.arrowRight,
              verticalWall ? 'Decrease from top' : 'Decrease from left',
              MapSidebarAction.widthLeftMinus,
              canShrink,
            ),
            const SizedBox(width: 5),
            _mobileWidthButton(
              verticalWall ? 'T+' : 'L+',
              verticalWall ? LucideIcons.arrowUp : LucideIcons.arrowLeft,
              verticalWall ? 'Increase from top' : 'Increase from left',
              MapSidebarAction.widthLeftPlus,
              canGrow,
            ),
            const SizedBox(width: 5),
            _mobileWidthButton(
              verticalWall ? 'B−' : 'R−',
              verticalWall ? LucideIcons.arrowUp : LucideIcons.arrowLeft,
              verticalWall ? 'Decrease from bottom' : 'Decrease from right',
              MapSidebarAction.widthRightMinus,
              canShrink,
            ),
            const SizedBox(width: 5),
            _mobileWidthButton(
              verticalWall ? 'B+' : 'R+',
              verticalWall ? LucideIcons.arrowDown : LucideIcons.arrowRight,
              verticalWall ? 'Increase from bottom' : 'Increase from right',
              MapSidebarAction.widthRightPlus,
              canGrow,
            ),
          ],
        ),
        const SizedBox(height: 7),
        SizedBox(
          width: double.infinity,
          height: 38,
          child: FilledButton.icon(
            onPressed: () => setState(() => _mobileWidthControlsId = null),
            style: FilledButton.styleFrom(
              backgroundColor: _mobileOrange,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            icon: const Icon(LucideIcons.check, size: 17),
            label: const Text('Done'),
          ),
        ),
      ],
    );
  }

  Widget _mobileWidthButton(
    String label,
    IconData direction,
    String tooltip,
    MapSidebarAction action,
    bool enabled,
  ) => Expanded(
    child: Tooltip(
      message: tooltip,
      child: OutlinedButton(
        onPressed: enabled
            ? () => _storeMapKey.currentState?.applySidebarAction(action)
            : null,
        style: OutlinedButton.styleFrom(
          foregroundColor: const Color(0xFF201D1A),
          disabledForegroundColor: _mobileMuted,
          backgroundColor: _mobileBg,
          side: const BorderSide(color: _mobileLine),
          minimumSize: const Size(0, 52),
          padding: EdgeInsets.zero,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(direction, size: 13),
            const SizedBox(width: 2),
            Text(
              label,
              maxLines: 1,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _mobileActionTile(
    String label,
    IconData icon,
    VoidCallback? action, {
    Color color = const Color(0xFF201D1A),
  }) => Material(
    color: const Color(0xFFF7F5F3),
    borderRadius: BorderRadius.circular(12),
    child: InkWell(
      onTap: action,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        decoration: BoxDecoration(
          border: Border.all(color: _mobileLine),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 16, color: action == null ? _mobileMuted : color),
            const SizedBox(height: 2),
            Text(
              label,
              maxLines: 1,
              style: TextStyle(
                color: action == null ? _mobileMuted : color,
                fontSize: 10,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Future<void> _editMobileLabel(MapElement element) async {
    final controller = TextEditingController(text: element.label);
    final label = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AppDialog(
        icon: LucideIcons.pencil,
        color: _primaryBlue,
        title: 'Edit label',
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            style: FilledButton.styleFrom(backgroundColor: _primaryBlue),
            child: const Text('Save'),
          ),
        ],
        child: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(
            labelText: 'Fixture label',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (value) => Navigator.pop(dialogContext, value.trim()),
        ),
      ),
    );
    controller.dispose();
    if (label == null || !mounted) return;
    _updateSelectedElement(element, element.copyWith(label: label));
  }

  void _showMobileMoveControls() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: _mobilePanel,
      isScrollControlled: true,
      builder: (sheetContext) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
        ),
        child: SafeArea(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Move fixture',
                    style: TextStyle(
                      color: Color(0xFF201D1A),
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Drag on the map or choose a nudge distance.',
                    style: TextStyle(color: _mobileMuted),
                  ),
                  const SizedBox(height: 12),
                  _buildNudgeDistanceField(),
                  const SizedBox(height: 12),
                  _mobileMoveButton(
                    LucideIcons.arrowUp,
                    'Up',
                    MapSidebarAction.up,
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _mobileMoveButton(
                        LucideIcons.arrowLeft,
                        'Left',
                        MapSidebarAction.left,
                      ),
                      const SizedBox(width: 42),
                      _mobileMoveButton(
                        LucideIcons.arrowRight,
                        'Right',
                        MapSidebarAction.right,
                      ),
                    ],
                  ),
                  _mobileMoveButton(
                    LucideIcons.arrowDown,
                    'Down',
                    MapSidebarAction.down,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _mobileMoveButton(
    IconData icon,
    String label,
    MapSidebarAction action,
  ) => IconButton(
    tooltip: label,
    onPressed: () => _applyNudgeAction(action),
    icon: Icon(icon, color: const Color(0xFF201D1A)),
  );

  void _showMobileDoorTypes() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: _mobilePanel,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Door type',
                style: TextStyle(
                  color: Color(0xFF201D1A),
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
              for (final style in DoorStyle.values)
                ListTile(
                  title: Text(
                    style.label,
                    style: const TextStyle(color: Color(0xFF201D1A)),
                  ),
                  onTap: () {
                    _storeMapKey.currentState?.setSelectedDoorStyle(style);
                    Navigator.pop(sheetContext);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _showMobileProducts(MapElement element) {
    final products = widget.controller.allItems
        .where((item) => item.locationId == element.id)
        .toList();
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: _mobilePanel,
      builder: (sheetContext) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(sheetContext).height * 0.55,
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              children: [
                Text(
                  'Products · ${products.length}',
                  style: const TextStyle(
                    color: Color(0xFF201D1A),
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 10),
                Expanded(
                  child: products.isEmpty
                      ? const Center(
                          child: Text(
                            'No products assigned yet.',
                            style: TextStyle(color: _mobileMuted),
                          ),
                        )
                      : ListView.builder(
                          itemCount: products.length,
                          itemBuilder: (context, index) {
                            final product = products[index];
                            return ListTile(
                              dense: true,
                              title: Text(
                                product.name,
                                style: const TextStyle(
                                  color: Color(0xFF201D1A),
                                ),
                              ),
                              subtitle: Text(
                                product.sku,
                                style: const TextStyle(color: _mobileMuted),
                              ),
                            );
                          },
                        ),
                ),
                const SizedBox(height: 10),
                FilledButton(
                  onPressed: () {
                    Navigator.pop(sheetContext);
                    _switchMode(MapMode.selection);
                  },
                  style: FilledButton.styleFrom(backgroundColor: _primaryBlue),
                  child: const Text('Assign items'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _discardDraft() {
    _storeMapKey.currentState?.clearManageSelection();
    setState(() {
      _draftLayout = widget.controller.cloneMapLayout(_baselineLayout);
      _resetHistory(_baselineLayout);
      _manageSelected = null;
      _placementType = null;
    });
  }

  Future<void> _confirmClearDraft() async {
    final clear = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        icon: LucideIcons.triangleAlert,
        color: const Color(0xFFDC2626),
        title: 'Clear the floor plan?',
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            style: OutlinedButton.styleFrom(
              foregroundColor: const Color(0xFF201D1A),
              side: const BorderSide(color: Color(0xFFE7E1DB)),
              padding: const EdgeInsets.symmetric(vertical: 14),
            ),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFDC2626),
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(vertical: 14),
            ),
            child: const Text('Clear'),
          ),
        ],
        child: const Text(
          'All fixtures will be removed from this draft. You can undo before saving.',
          style: TextStyle(color: Color(0xFF827872), fontSize: 14, height: 1.5),
        ),
      ),
    );
    if (clear != true || !mounted) return;
    _storeMapKey.currentState?.clearManageSelection();
    setState(() {
      _draftLayout.clear();
      _manageSelected = null;
      _placementType = null;
    });
    _recordLayoutEdit();
  }

  Widget _buildAssignmentPanel({bool mobile = false}) {
    final targets = _assignmentTargets;
    final allItems = widget.controller.allItems;
    final assignedCount = _assignedCount;
    // Desktop shelf-first checklist; mobile uses its bottom sheet instead.
    final bulk = mobile ? null : _bulkTarget;
    final bulkHere = bulk == null
        ? 0
        : allItems.where((item) => item.locationId == bulk.id).length;
    final items = allItems.where((item) {
      if (bulk != null && item.locationId == bulk.id) return false;
      final assigned = targets.containsKey(item.locationId);
      if (_assignFilter == 'Assigned' && !assigned) return false;
      if (_assignFilter == 'Unassigned' && assigned) return false;
      final query = _assignmentSearch.trim().toLowerCase();
      return query.isEmpty ||
          item.name.toLowerCase().contains(query) ||
          item.sku.toLowerCase().contains(query);
    }).toList();
    items.sort((a, b) {
      if (a.id == _selectedItemId) return -1;
      if (b.id == _selectedItemId) return 1;
      final aAssigned = targets.containsKey(a.locationId);
      final bAssigned = targets.containsKey(b.locationId);
      if (aAssigned != bAssigned) return aAssigned ? 1 : -1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });

    return Container(
      height: 640,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: _mobileLine),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (bulk != null)
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Add to ${_fixtureLabel(bulk)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              '$bulkHere already here',
                              style: const TextStyle(
                                color: Color(0xFF514A45),
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('map-bulk-assign-close'),
                        tooltip: 'Cancel',
                        onPressed: _cancelShelfFirstAssign,
                        icon: const Icon(LucideIcons.x, size: 18),
                      ),
                    ],
                  )
                else
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Items to place',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Text(
                        '$assignedCount of ${allItems.length} assigned',
                        style: const TextStyle(
                          color: Color(0xFF514A45),
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                const SizedBox(height: 9),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: allItems.isEmpty
                        ? 0
                        : assignedCount / allItems.length,
                    minHeight: 6,
                    color: _primaryBlue,
                    backgroundColor: const Color(0xFFECE8E4),
                  ),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  height: 48,
                  child: TextField(
                    onChanged: (value) =>
                        setState(() => _assignmentSearch = value),
                    style: const TextStyle(fontSize: 14),
                    decoration: InputDecoration(
                      hintText: 'Search items or SKU...',
                      hintStyle: const TextStyle(color: _mobileMuted),
                      prefixIcon: const Icon(LucideIcons.search, size: 20),
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(vertical: 13),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(13),
                        borderSide: const BorderSide(color: _mobileLine),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(13),
                        borderSide: const BorderSide(color: _mobileLine),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: _assignmentFilterChip('All', allItems.length),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _assignmentFilterChip(
                        'Unassigned',
                        allItems.length - assignedCount,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _assignmentFilterChip('Assigned', assignedCount),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (targets.isEmpty)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'Add a rack or shelf in Manage layout before placing products.',
                style: TextStyle(color: Color(0xFF827872), fontSize: 12),
              ),
            ),
          Expanded(
            child: items.isEmpty
                ? const Center(
                    child: Text(
                      'No products match this filter.',
                      style: TextStyle(color: Color(0xFF827872), fontSize: 12),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    itemCount: items.length,
                    itemBuilder: (context, index) {
                      final item = items[index];
                      final assignedTarget = targets[item.locationId];
                      final picked =
                          bulk != null && _bulkPicked.contains(item.id);
                      final selected =
                          bulk == null ? _selectedItemId == item.id : picked;
                      final level = item.shelfLevel?.trim();
                      final fixtureLabel = assignedTarget == null
                          ? null
                          : assignedTarget.label.isNotEmpty
                          ? assignedTarget.label
                          : '${_elementLabel(assignedTarget.type)} assigned';
                      final assignmentLabel = assignedTarget == null
                          ? 'Unassigned · ${item.sku}'
                          : '$fixtureLabel${level != null && level.isNotEmpty ? ' · Level $level' : ''}';
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 3),
                        child: Material(
                          color: selected
                              ? const Color(0xFFFFF8F4)
                              : Colors.white,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(13),
                            side: BorderSide(
                              color: selected
                                  ? _primaryBlue
                                  : Colors.transparent,
                            ),
                          ),
                          child: InkWell(
                            key: ValueKey('map-assign-product-${item.id}'),
                            borderRadius: BorderRadius.circular(13),
                            onTap: () => setState(() {
                              if (bulk != null) {
                                if (!_bulkPicked.remove(item.id)) {
                                  _bulkPicked.add(item.id);
                                }
                                return;
                              }
                              _selectedItemId = selected ? null : item.id;
                              // Product-first on mobile: hide the list so the
                              // whole map is free for the shelf tap.
                              if (mobile && !selected && assignedTarget == null) {
                                _mobileItemsExpanded = false;
                              }
                            }),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 10,
                              ),
                              child: Column(
                                children: [
                                  Row(
                                    children: [
                                      if (bulk != null) ...[
                                        Checkbox(
                                          key: ValueKey(
                                            'map-bulk-assign-${item.id}',
                                          ),
                                          value: picked,
                                          activeColor: _primaryBlue,
                                          visualDensity: VisualDensity.compact,
                                          onChanged: (value) => setState(() {
                                            if (value == true) {
                                              _bulkPicked.add(item.id);
                                            } else {
                                              _bulkPicked.remove(item.id);
                                            }
                                          }),
                                        ),
                                        const SizedBox(width: 4),
                                      ],
                                      _mapProductImage(
                                        item,
                                        assignmentCard: true,
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              item.name,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontSize: 14,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            Text(
                                              assignmentLabel,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: assignedTarget == null
                                                    ? const Color(0xFF745849)
                                                    : _primaryBlue,
                                                fontSize: 12,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      if (assignedTarget != null)
                                        const Icon(
                                          LucideIcons.circleCheck,
                                          size: 16,
                                          color: Color(0xFF168044),
                                        ),
                                    ],
                                  ),
                                  if (bulk == null &&
                                      selected &&
                                      assignedTarget != null) ...[
                                    const SizedBox(height: 6),
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: TextButton(
                                        onPressed:
                                            _hasDirtyDraft ||
                                                _remoteChangePending ||
                                                _isSaving ||
                                                _assignmentInFlight
                                            ? null
                                            : () => unawaited(
                                                _assignProduct(item.id, null),
                                              ),
                                        child: const Text(
                                          'Remove from map',
                                          style: TextStyle(fontSize: 11),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
          if (bulk != null) _buildShelfFirstFooter(),
        ],
      ),
    );
  }

  /// Level picker and Assign button for the desktop shelf-first checklist.
  Widget _buildShelfFirstFooter() {
    final count = _bulkPicked.length;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: _mobileLine)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Text(
                'Level',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: AppStyledDropdown<String>(
                  value: _bulkLevel,
                  decoration: _mapInputDecoration(),
                  items: [
                    const DropdownMenuItem<String>(
                      value: _keepLevel,
                      child: Text('Keep current level'),
                    ),
                    const DropdownMenuItem<String>(
                      value: '',
                      child: Text('No level'),
                    ),
                    for (var number = 1; number <= maxProductLevel; number++)
                      DropdownMenuItem<String>(
                        value: '$number',
                        child: Text('Level $number'),
                      ),
                  ],
                  onChanged: (value) {
                    if (value != null) setState(() => _bulkLevel = value);
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _cancelShelfFirstAssign,
                  child: const Text('Cancel'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 2,
                child: FilledButton(
                  key: const ValueKey('map-bulk-assign-submit'),
                  onPressed:
                      count == 0 ||
                          _hasDirtyDraft ||
                          _remoteChangePending ||
                          _isSaving ||
                          _assignmentInFlight
                      ? null
                      : _submitShelfFirstAssign,
                  style: FilledButton.styleFrom(backgroundColor: _primaryBlue),
                  child: Text(
                    count == 0
                        ? 'Select products'
                        : 'Assign $count product${count == 1 ? '' : 's'}',
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _fixtureLabel(MapElement element) =>
      element.label.isEmpty ? _elementLabel(element.type) : element.label;

  InventoryItem? get _selectedItem {
    final id = _selectedItemId;
    if (id == null) return null;
    for (final item in widget.controller.allItems) {
      if (item.id == id) return item;
    }
    return null;
  }

  /// Instruction chip that floats over the mobile map instead of taking a row.
  Widget _buildMobileAssignHint() {
    final selected = _selectedItem;
    final text = _hasDirtyDraft || _remoteChangePending
        ? 'Save or reload the map before assigning products.'
        : selected == null
        ? 'Tap a shelf or rack to add products.'
        : 'Tap a shelf or rack to place ${selected.name}.';
    return IgnorePointer(
      child: Align(
        alignment: Alignment.topLeft,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: const Color(0xFFFFF0E8),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: const Color(0xFFF6CDB8)),
          ),
          child: Text(
            text,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: _mobileOrange,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }

  /// Mobile product list: a one-line bar by default, expanded on demand.
  Widget _buildMobileItemsSheet(BoxConstraints constraints) {
    if (_mobileItemsExpanded) {
      final height = (constraints.maxHeight * 0.5).clamp(280.0, 440.0);
      return SizedBox(
        height: height,
        child: Column(
          children: [
            InkWell(
              key: const ValueKey('map-assign-sheet-collapse'),
              onTap: () => setState(() => _mobileItemsExpanded = false),
              child: const Padding(
                padding: EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(LucideIcons.chevronDown, size: 16, color: _mobileMuted),
                    SizedBox(width: 4),
                    Text(
                      'Hide list',
                      style: TextStyle(color: _mobileMuted, fontSize: 12),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 4),
            Expanded(child: _buildAssignmentPanel(mobile: true)),
          ],
        ),
      );
    }

    final selected = _selectedItem;
    final unassigned = widget.controller.allItems.length - _assignedCount;
    return Material(
      color: _mobilePanel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: _mobileLine),
      ),
      child: InkWell(
        key: const ValueKey('map-assign-sheet-peek'),
        borderRadius: BorderRadius.circular(14),
        onTap: selected == null
            ? () => setState(() => _mobileItemsExpanded = true)
            : null,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 8, 6),
          child: SizedBox(
            height: 40,
            child: Row(
              children: [
                Icon(
                  selected == null ? LucideIcons.package : LucideIcons.mapPin,
                  size: 18,
                  color: selected == null
                      ? const Color(0xFF201D1A)
                      : _mobileOrange,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    selected == null
                        ? '$unassigned unassigned · Browse products'
                        : 'Placing ${selected.name}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFF201D1A),
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (selected != null)
                  TextButton(
                    onPressed: () => setState(() => _selectedItemId = null),
                    child: const Text('Cancel'),
                  )
                else
                  const Padding(
                    padding: EdgeInsets.only(right: 6),
                    child: Icon(
                      LucideIcons.chevronUp,
                      size: 18,
                      color: _mobileMuted,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Shelf-first: tap a rack or shelf, tick several products, assign at once.
  void _openShelfAssignSheet(MapElement element) {
    if (_hasDirtyDraft || _remoteChangePending) {
      AppToast.error(
        context,
        'Save or reload the map before assigning products.',
      );
      return;
    }
    if (_isSaving || _assignmentInFlight) return;
    if (!_assignmentTargets.containsKey(element.id)) return;
    final label = _fixtureLabel(element);
    final picked = <String>{};
    var query = '';
    var level = _keepLevel;
    String? error;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: _mobilePanel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, update) {
          final targets = _assignmentTargets;
          final allItems = widget.controller.allItems;
          final here = allItems
              .where((item) => item.locationId == element.id)
              .length;
          final q = query.trim().toLowerCase();
          final candidates =
              allItems
                  .where(
                    (item) =>
                        item.locationId != element.id &&
                        (q.isEmpty ||
                            item.name.toLowerCase().contains(q) ||
                            item.sku.toLowerCase().contains(q)),
                  )
                  .toList()
                ..sort((a, b) {
                  final aAssigned = targets.containsKey(a.locationId);
                  final bAssigned = targets.containsKey(b.locationId);
                  if (aAssigned != bAssigned) return aAssigned ? 1 : -1;
                  return a.name.toLowerCase().compareTo(b.name.toLowerCase());
                });

          return SafeArea(
            child: Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: SizedBox(
                height: MediaQuery.sizeOf(context).height * 0.72,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 8, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Add to $label',
                                  style: const TextStyle(
                                    color: Color(0xFF201D1A),
                                    fontSize: 17,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                Text(
                                  '$here already here',
                                  style: const TextStyle(
                                    color: _mobileMuted,
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: 'Close',
                            onPressed: () => Navigator.pop(sheetContext),
                            icon: const Icon(LucideIcons.x, size: 20),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: SizedBox(
                          height: 44,
                          child: TextField(
                            key: const ValueKey('map-shelf-assign-search'),
                            onChanged: (value) => update(() => query = value),
                            style: const TextStyle(fontSize: 14),
                            decoration: InputDecoration(
                              hintText: 'Search items or SKU...',
                              hintStyle: const TextStyle(color: _mobileMuted),
                              prefixIcon: const Icon(
                                LucideIcons.search,
                                size: 18,
                              ),
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                vertical: 12,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                                borderSide: const BorderSide(
                                  color: _mobileLine,
                                ),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                                borderSide: const BorderSide(
                                  color: _mobileLine,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Expanded(
                        child: candidates.isEmpty
                            ? const Center(
                                child: Text(
                                  'No products match.',
                                  style: TextStyle(
                                    color: _mobileMuted,
                                    fontSize: 12,
                                  ),
                                ),
                              )
                            : ListView.builder(
                                itemCount: candidates.length,
                                itemBuilder: (_, index) {
                                  final item = candidates[index];
                                  final current = targets[item.locationId];
                                  return CheckboxListTile(
                                    key: ValueKey(
                                      'map-shelf-assign-${item.id}',
                                    ),
                                    value: picked.contains(item.id),
                                    onChanged: (value) => update(() {
                                      if (value == true) {
                                        picked.add(item.id);
                                      } else {
                                        picked.remove(item.id);
                                      }
                                      error = null;
                                    }),
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    controlAffinity:
                                        ListTileControlAffinity.leading,
                                    activeColor: _primaryBlue,
                                    title: Text(
                                      item.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    subtitle: Text(
                                      current == null
                                          ? 'Unassigned · ${item.sku}'
                                          : 'Now on ${_fixtureLabel(current)} · moves here',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: current == null
                                            ? const Color(0xFF745849)
                                            : _primaryBlue,
                                      ),
                                    ),
                                  );
                                },
                              ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(right: 8, top: 8),
                        child: Row(
                          children: [
                            const Text(
                              'Level',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: AppStyledDropdown<String>(
                                value: level,
                                decoration: _mapInputDecoration(),
                                items: [
                                  const DropdownMenuItem<String>(
                                    value: _keepLevel,
                                    child: Text('Keep current level'),
                                  ),
                                  const DropdownMenuItem<String>(
                                    value: '',
                                    child: Text('No level'),
                                  ),
                                  for (
                                    var number = 1;
                                    number <= maxProductLevel;
                                    number++
                                  )
                                    DropdownMenuItem<String>(
                                      value: '$number',
                                      child: Text('Level $number'),
                                    ),
                                ],
                                onChanged: (value) {
                                  if (value != null) update(() => level = value);
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Text(
                            error!,
                            style: const TextStyle(
                              color: Color(0xFFDC2626),
                              fontSize: 12,
                            ),
                          ),
                        ),
                      const SizedBox(height: 10),
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: SizedBox(
                          width: double.infinity,
                          height: 46,
                          child: FilledButton(
                            key: const ValueKey('map-shelf-assign-submit'),
                            onPressed: () {
                              if (picked.isEmpty) {
                                update(
                                  () => error =
                                      'Select at least one product first.',
                                );
                                return;
                              }
                              Navigator.pop(sheetContext);
                              unawaited(
                                _assignProductsToFixture(
                                  picked.toList(),
                                  element,
                                  level,
                                ),
                              );
                            },
                            style: FilledButton.styleFrom(
                              backgroundColor: _primaryBlue,
                            ),
                            child: Text(
                              picked.isEmpty
                                  ? 'Assign products'
                                  : 'Assign ${picked.length} product${picked.length == 1 ? '' : 's'}',
                            ),
                          ),
                        ),
                      ),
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

  Future<void> _assignProductsToFixture(
    List<String> itemIds,
    MapElement element,
    String level,
  ) async {
    if (_assignmentInFlight ||
        _isSaving ||
        _hasDirtyDraft ||
        _remoteChangePending) {
      AppToast.error(
        context,
        'Save or reload the map before assigning products.',
      );
      return;
    }
    setState(() => _assignmentInFlight = true);
    var placed = 0;
    var failed = 0;
    try {
      for (final id in itemIds) {
        final item = widget.controller.findAnyItemById(id);
        if (item == null) {
          failed++;
          continue;
        }
        final previousLevel = item.shelfLevel?.trim() ?? '';
        var levelSaved = false;
        try {
          if (level != _keepLevel && level != previousLevel) {
            await widget.controller.updateItemLevel(id, level);
            levelSaved = true;
          }
          await widget.controller.assignItemToLocation(id, element.id);
          placed++;
        } catch (_) {
          failed++;
          if (levelSaved) {
            try {
              await widget.controller.updateItemLevel(id, previousLevel);
            } catch (_) {}
          }
        }
      }
    } finally {
      if (mounted) setState(() => _assignmentInFlight = false);
    }
    if (!mounted) return;
    final label = _fixtureLabel(element);
    if (failed == 0) {
      AppToast.success(
        context,
        '$placed product${placed == 1 ? '' : 's'} assigned to $label.',
      );
    } else if (placed == 0) {
      AppToast.error(context, 'Could not assign products to $label.');
    } else {
      AppToast.error(
        context,
        '$placed assigned to $label. $failed could not be assigned.',
      );
    }
  }

  Widget _assignmentFilterChip(String label, int count) {
    final selected = _assignFilter == label;
    return SizedBox(
      height: 40,
      child: OutlinedButton(
        onPressed: () => setState(() => _assignFilter = label),
        style: OutlinedButton.styleFrom(
          foregroundColor: selected ? Colors.white : const Color(0xFF201D1A),
          backgroundColor: selected ? _primaryBlue : Colors.white,
          side: BorderSide(color: selected ? _primaryBlue : _mobileLine),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(28),
          ),
        ),
        child: label == 'All'
            ? Text(
                'All $count',
                maxLines: 1,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              )
            : Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    label,
                    maxLines: 1,
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text('$count', style: const TextStyle(fontSize: 10)),
                ],
              ),
      ),
    );
  }

  Widget _buildFixturePanel() {
    final selectedId = _manageSelected?.id;
    final matches = _draftLayout.where((element) => element.id == selectedId);
    final element = matches.isEmpty ? null : matches.first;
    return Container(
      height: 640,
      decoration: _mapPanelDecoration(),
      clipBehavior: Clip.antiAlias,
      child: element == null
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'Select a fixture on the map to edit it and assign products.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Color(0xFF827872), fontSize: 13),
                ),
              ),
            )
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: _lightBg,
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: const Color(0xFFE7E1DB)),
                        ),
                        child: Text(
                          _elementLabel(element.type),
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        tooltip: 'Rotate',
                        onPressed: () => _storeMapKey.currentState
                            ?.applySidebarAction(MapSidebarAction.rotate),
                        icon: const Icon(LucideIcons.rotateCw, size: 17),
                      ),
                      if (element.type == ElementType.wall)
                        IconButton(
                          tooltip: 'Auto-align wall',
                          onPressed: () =>
                              _storeMapKey.currentState?.applySidebarAction(
                                MapSidebarAction.autoAlignWall,
                              ),
                          icon: const Icon(LucideIcons.magnet, size: 17),
                        ),
                      IconButton(
                        tooltip: 'Duplicate',
                        onPressed: () => _storeMapKey.currentState
                            ?.applySidebarAction(MapSidebarAction.duplicate),
                        icon: const Icon(LucideIcons.copy, size: 17),
                      ),
                      IconButton(
                        tooltip: 'Delete',
                        onPressed: () => _storeMapKey.currentState
                            ?.applySidebarAction(MapSidebarAction.delete),
                        icon: const Icon(
                          LucideIcons.trash2,
                          size: 17,
                          color: Color(0xFFD11A1A),
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1, color: Color(0xFFE7E1DB)),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Label',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 7),
                        TextFormField(
                          key: ValueKey('map-label-${element.id}'),
                          initialValue: element.label,
                          style: const TextStyle(fontSize: 13),
                          decoration: _mapInputDecoration(),
                          onFieldSubmitted: (value) => _updateSelectedElement(
                            element,
                            element.copyWith(label: value.trim()),
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          'Use “Rack A · Fasteners” to show a short name on the map.',
                          style: TextStyle(
                            color: Color(0xFF827872),
                            fontSize: 11,
                          ),
                        ),
                        const SizedBox(height: 22),
                        _buildManageSelectionControls(element),
                        if (_showManageAssignedProducts &&
                            (element.type == ElementType.rack ||
                                element.type == ElementType.shelf)) ...[
                          const SizedBox(height: 22),
                          _buildAssignedProducts(element),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _buildManageSelectionControls(MapElement element) {
    final canShrink = canResizeMapElementWidth(element, grow: false);
    final canGrow = canResizeMapElementWidth(element, grow: true);
    final verticalWall =
        element.type == ElementType.wall && element.size.height > element.size.width;
    final doorStyle = element.type == ElementType.door
        ? DoorStyle.fromWidth(element.size.width)
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 1, color: Color(0xFFE7E1DB)),
        const SizedBox(height: 18),
        const Text(
          'Manage fixture',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 12),
        _manageSectionLabel('NUDGE'),
        const SizedBox(height: 8),
        _buildNudgeDistanceField(),
        const SizedBox(height: 10),
        Center(child: _manageMiniButton('▲', MapSidebarAction.up)),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _manageMiniButton('◀', MapSidebarAction.left),
            const SizedBox(width: 42),
            _manageMiniButton('▶', MapSidebarAction.right),
          ],
        ),
        Center(child: _manageMiniButton('▼', MapSidebarAction.down)),
        const SizedBox(height: 14),
        if (element.type == ElementType.door) ...[
          _manageSectionLabel('DOOR TYPE'),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final style in DoorStyle.values)
                ChoiceChip(
                  label: Text(style.label),
                  selected: doorStyle == style,
                  selectedColor: const Color(0xFFFFF0E8),
                  checkmarkColor: _primaryBlue,
                  side: BorderSide(
                    color: doorStyle == style
                        ? _primaryBlue
                        : const Color(0xFFE7E1DB),
                  ),
                  labelStyle: TextStyle(
                    color: doorStyle == style
                        ? _primaryBlue
                        : const Color(0xFF292725),
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                  onSelected: (_) =>
                      _storeMapKey.currentState?.setSelectedDoorStyle(style),
                ),
            ],
          ),
        ] else ...[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: const Color(0xFFFCFAF8),
              border: Border.all(color: const Color(0xFFE7E1DB)),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Resize',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 14),
                Text(verticalWall ? 'Top edge' : 'Left edge',
                    style: const TextStyle(fontSize: 12)),
                const SizedBox(height: 7),
                Row(
                  children: [
                    Expanded(
                      child: _manageAction(
                        '−',
                        MapSidebarAction.widthLeftMinus,
                        icon: verticalWall
                            ? LucideIcons.arrowDown
                            : LucideIcons.arrowRight,
                        enabled: canShrink,
                        hoverEdge: MapResizeEdge.left,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _manageAction(
                        '+',
                        MapSidebarAction.widthLeftPlus,
                        icon: verticalWall
                            ? LucideIcons.arrowUp
                            : LucideIcons.arrowLeft,
                        enabled: canGrow,
                        hoverEdge: MapResizeEdge.left,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Text(verticalWall ? 'Bottom edge' : 'Right edge',
                    style: const TextStyle(fontSize: 12)),
                const SizedBox(height: 7),
                Row(
                  children: [
                    Expanded(
                      child: _manageAction(
                        '−',
                        MapSidebarAction.widthRightMinus,
                        icon: verticalWall
                            ? LucideIcons.arrowUp
                            : LucideIcons.arrowLeft,
                        enabled: canShrink,
                        hoverEdge: MapResizeEdge.right,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _manageAction(
                        '+',
                        MapSidebarAction.widthRightPlus,
                        icon: verticalWall
                            ? LucideIcons.arrowDown
                            : LucideIcons.arrowRight,
                        enabled: canGrow,
                        hoverEdge: MapResizeEdge.right,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _manageSectionLabel(String text) => Text(
    text,
    style: const TextStyle(
      color: Color(0xFF827872),
      fontSize: 10,
      fontWeight: FontWeight.w700,
      letterSpacing: 0.7,
    ),
  );

  Widget _buildNudgeDistanceField() => Row(
    children: [
      const Expanded(
        child: Text('Distance (grid cells)', style: TextStyle(fontSize: 12)),
      ),
      const Tooltip(
        message: '1 = one square · 0.1 = one tenth',
        child: Icon(LucideIcons.info, size: 15, color: Color(0xFF827872)),
      ),
      const SizedBox(width: 10),
      SizedBox(
        width: 118,
        child: TextField(
          controller: _nudgeDistanceController,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
          ],
          style: const TextStyle(fontSize: 13),
          decoration: _mapInputDecoration().copyWith(
            hintText: '0.1',
            suffixText: 'cells',
          ),
        ),
      ),
    ],
  );

  void _applyNudgeAction(MapSidebarAction action) {
    final cells = double.tryParse(_nudgeDistanceController.text.trim());
    if (cells == null || !cells.isFinite || cells <= 0 || cells > 100) {
      AppToast.error(context, 'Enter a nudge distance above 0 and up to 100.');
      return;
    }
    _storeMapKey.currentState?.applySidebarAction(
      action,
      nudgeDistance: cells * 40,
    );
  }

  Widget _manageMiniButton(String label, MapSidebarAction action) => Padding(
    padding: const EdgeInsets.all(2),
    child: SizedBox(
      width: 44,
      height: 34,
      child: OutlinedButton(
        onPressed: () => _applyNudgeAction(action),
        style: _manageButtonStyle(),
        child: Text(label, style: const TextStyle(fontSize: 12)),
      ),
    ),
  );

  Widget _manageAction(
    String label,
    MapSidebarAction action, {
    IconData? icon,
    bool enabled = true,
    MapResizeEdge? hoverEdge,
  }) {
    final button = SizedBox(
      width: double.infinity,
      child: OutlinedButton(
        onPressed: enabled
            ? () => _storeMapKey.currentState?.applySidebarAction(action)
            : null,
        style: OutlinedButton.styleFrom(
          foregroundColor: const Color(0xFF292725),
          side: const BorderSide(color: Color(0xFFD8D0C9)),
          minimumSize: const Size(0, 46),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 16),
              const SizedBox(width: 5),
            ],
            Text(label, style: const TextStyle(fontSize: 13)),
          ],
        ),
      ),
    );
    if (hoverEdge == null) return button;
    return MouseRegion(
      onEnter: enabled
          ? (_) => _storeMapKey.currentState?.setResizePreviewEdge(hoverEdge)
          : null,
      onExit: (_) => _storeMapKey.currentState?.setResizePreviewEdge(null),
      child: button,
    );
  }

  ButtonStyle _manageButtonStyle() => OutlinedButton.styleFrom(
    foregroundColor: const Color(0xFF292725),
    side: const BorderSide(color: Color(0xFFE7E1DB)),
    minimumSize: const Size(0, 36),
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
  );

  InputDecoration _mapInputDecoration() => InputDecoration(
    isDense: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: const BorderSide(color: Color(0xFFE7E1DB)),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: const BorderSide(color: Color(0xFFE7E1DB)),
    ),
  );

  void _updateSelectedElement(MapElement previous, MapElement updated) {
    final index = _draftLayout.indexWhere(
      (element) => element.id == previous.id,
    );
    if (index < 0) return;
    if (!(_storeMapKey.currentState?.canUpdateElement(updated) ?? true)) {
      AppToast.error(context, 'That position overlaps another fixture.');
      return;
    }
    setState(() {
      _draftLayout[index] = updated;
      _manageSelected = updated;
    });
    _recordLayoutEdit();
  }

  Widget _buildAssignedProducts(MapElement element) {
    final assigned = widget.controller.allItems
        .where((item) => item.locationId == element.id)
        .toList(growable: false);
    final available = widget.controller.allItems
        .where((item) => item.locationId == null || item.locationId!.isEmpty)
        .toList(growable: false);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 1, color: Color(0xFFE7E1DB)),
        const SizedBox(height: 18),
        Text(
          'Products here · ${assigned.length}',
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 10),
        for (final item in assigned)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                _mapProductImage(item),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        item.shelfLevel?.isNotEmpty == true
                            ? 'Level ${item.shelfLevel}'
                            : item.sku,
                        style: const TextStyle(
                          color: Color(0xFF827872),
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Remove ${item.name} from this fixture',
                  onPressed:
                      _hasDirtyDraft ||
                          _remoteChangePending ||
                          _assignmentInFlight
                      ? null
                      : () => unawaited(_assignProduct(item.id, null)),
                  icon: const Icon(LucideIcons.x, size: 15),
                ),
              ],
            ),
          ),
        if (assigned.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text(
              'No products assigned yet.',
              style: TextStyle(color: Color(0xFF827872), fontSize: 12),
            ),
          ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: AppStyledDropdown<String>(
                value: available.any((item) => item.id == _productToAssignId)
                    ? _productToAssignId
                    : null,
                decoration: _mapInputDecoration(),
                hint: const Text(
                  'Assign a product…',
                  style: TextStyle(fontSize: 12),
                ),
                items: available
                    .map(
                      (item) => DropdownMenuItem(
                        value: item.id,
                        child: Text(
                          item.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    )
                    .toList(growable: false),
                onChanged: (value) =>
                    setState(() => _productToAssignId = value),
              ),
            ),
            const SizedBox(width: 7),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: _primaryBlue),
              onPressed:
                  _productToAssignId == null ||
                      _hasDirtyDraft ||
                      _remoteChangePending ||
                      _assignmentInFlight
                  ? null
                  : () => unawaited(
                      _assignProduct(_productToAssignId!, element.id),
                    ),
              child: const Text('Add'),
            ),
          ],
        ),
        if (_hasDirtyDraft) ...[
          const SizedBox(height: 7),
          const Text(
            'Save the map before assigning products.',
            style: TextStyle(color: Color(0xFF827872), fontSize: 11),
          ),
        ],
      ],
    );
  }

  Widget _mapProductImage(InventoryItem item, {bool assignmentCard = false}) {
    final fallback = Icon(
      assignmentCard ? LucideIcons.box : LucideIcons.package,
      size: assignmentCard ? 20 : 18,
      color: assignmentCard ? const Color(0xFF68615B) : const Color(0xFFAAA19B),
    );
    return Container(
      width: assignmentCard ? 46 : 36,
      height: assignmentCard ? 46 : 36,
      decoration: assignmentCard
          ? BoxDecoration(
              color: const Color(0xFFF2EFEC),
              borderRadius: BorderRadius.circular(12),
            )
          : _mapPanelDecoration(),
      clipBehavior: Clip.antiAlias,
      child: item.imageUrl.trim().isEmpty
          ? fallback
          : Image.network(
              item.imageUrl,
              fit: BoxFit.cover,
              loadingBuilder: (_, image, progress) =>
                  progress == null ? image : fallback,
              errorBuilder: (_, _, _) => fallback,
            ),
    );
  }

  Future<String?> _askAssignmentLevel(InventoryItem item, MapElement element) {
    var level = item.shelfLevel?.trim() ?? '';
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, updateDialog) => AppDialog(
          icon: LucideIcons.mapPin,
          color: _primaryBlue,
          title: 'Place product',
          subtitle: item.name,
          actions: [
            OutlinedButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: isValidProductLevel(level)
                  ? () => Navigator.pop(dialogContext, level)
                  : null,
              style: FilledButton.styleFrom(backgroundColor: _primaryBlue),
              child: const Text('Place product'),
            ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Move to ${element.label.isEmpty ? _elementLabel(element.type) : element.label}',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 16),
              const Text(
                'Level',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 7),
              AppStyledDropdown<String>(
                value: level,
                decoration: _mapInputDecoration(),
                items: [
                  if (level.isNotEmpty && !isValidProductLevel(level))
                    DropdownMenuItem<String>(
                      value: level,
                      enabled: false,
                      child: Text('Invalid level: $level'),
                    ),
                  const DropdownMenuItem<String>(
                    value: '',
                    child: Text('No level'),
                  ),
                  for (var number = 1; number <= maxProductLevel; number++)
                    DropdownMenuItem<String>(
                      value: '$number',
                      child: Text('Level $number'),
                    ),
                ],
                onChanged: (value) {
                  if (value != null) updateDialog(() => level = value);
                },
              ),
              const SizedBox(height: 12),
              const Text(
                'Choose 1–10, or No level. Staff will see it in order queues.',
                style: TextStyle(fontSize: 11, color: Color(0xFF827872)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<bool> _assignProduct(String itemId, String? elementId) async {
    if (_assignmentInFlight ||
        _isSaving ||
        _hasDirtyDraft ||
        _remoteChangePending) {
      return false;
    }
    final item = widget.controller.findAnyItemById(itemId);
    if (item == null) {
      AppToast.error(context, 'Product is no longer available.');
      return false;
    }
    setState(() => _assignmentInFlight = true);
    final previousLevel = item.shelfLevel?.trim() ?? '';
    var levelSaved = false;
    try {
      if (elementId != null) {
        final element = _assignmentTargets[elementId];
        if (element == null) {
          AppToast.error(context, 'Choose a rack or shelf on the map.');
          return false;
        }
        final level = await _askAssignmentLevel(item, element);
        if (!mounted || level == null) return false;
        if (level != previousLevel) {
          await widget.controller.updateItemLevel(itemId, level);
          levelSaved = true;
        }
      }
      await widget.controller.assignItemToLocation(itemId, elementId);
      if (!mounted) return true;
      setState(() => _productToAssignId = null);
      AppToast.success(
        context,
        elementId == null
            ? 'Product removed from this fixture.'
            : 'Product assigned.',
      );
      return true;
    } catch (_) {
      var rollbackFailed = false;
      if (levelSaved) {
        try {
          await widget.controller.updateItemLevel(itemId, previousLevel);
        } catch (_) {
          rollbackFailed = true;
        }
      }
      if (mounted) {
        AppToast.error(
          context,
          rollbackFailed
              ? 'Product was not placed. Check its level in Inventory.'
              : 'Could not update product assignment.',
        );
      }
      return false;
    } finally {
      if (mounted) setState(() => _assignmentInFlight = false);
    }
  }

  Widget _buildRemoteChangeBanner() {
    return Container(
      width: double.infinity,
      color: const Color(0xFFFFF7ED),
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
      child: Row(
        children: [
          Icon(
            LucideIcons.triangleAlert,
            size: 18,
            color: Colors.orange.shade800,
          ),
          const SizedBox(width: 10),
          const Expanded(
            child: Text(
              'A newer saved layout is available. Your unsaved draft is '
              'still intact.',
              style: TextStyle(
                fontFamily: _fontFam,
                fontWeight: FontWeight.w600,
                color: Color(0xFF9A3412),
              ),
            ),
          ),
          TextButton(
            onPressed: _isSaving ? null : _confirmReloadLatest,
            child: const Text('Reload latest'),
          ),
        ],
      ),
    );
  }

  // Desktop-only drag palette. The map's existing DragTarget<ElementType>
  // receives the same type values as the mobile + toolbar.
}
