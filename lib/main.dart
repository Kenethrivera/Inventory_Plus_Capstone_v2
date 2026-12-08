import 'package:flutter/foundation.dart';
import 'package:flutter_litert/flutter_litert.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'ui/login_page.dart';
import 'ui/main_screen.dart';
import 'logic/inventory_controller.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'login/auth_service.dart';
import 'login/session_storage.dart';
import 'navigation/main_section.dart';
import 'services/main_section_url.dart';
import 'services/realtime/realtime_sync_service.dart';
import 'services/app_logger.dart';
import 'ui/widgets/startup_restoration_surface.dart';

Future<void> main() async {
  final startupStopwatch = Stopwatch()..start();
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS)) {
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
    ]);
  }
  AppLogger.configure();
  final initialRequestedPath = readMainSectionPath();

  if (kDebugMode) debugPrint('[Startup] Flutter entry');

  try {
    await dotenv.load(fileName: "lib/.env");
    // Use const String.fromEnvironment to read Vercel's injected keys
    // await Supabase.initialize(
    //   url: const String.fromEnvironment('SUPABASE_URL'),
    //   anonKey: const String.fromEnvironment('SUPABASE_ANON_KEY'),
    // );

    const simulationUrl = String.fromEnvironment('SIMULATION_SUPABASE_URL');
    const simulationKey = String.fromEnvironment('SIMULATION_SUPABASE_ANON_KEY');
    if (simulationUrl.isNotEmpty &&
        Uri.tryParse(simulationUrl)?.host !=
            'skhguhocqjdhtsplncri.supabase.co') {
      throw StateError('Simulation launch requires the simulation project');
    }
    if (simulationUrl.isNotEmpty && simulationKey.isEmpty) {
      throw StateError('Simulation launch requires its anon key');
    }
    await Supabase.initialize(
      url: simulationUrl.isNotEmpty ? simulationUrl : dotenv.env['SUPABASE_URL']!,
      anonKey: simulationUrl.isNotEmpty ? simulationKey : dotenv.env['SUPABASE_ANON_KEY']!,
    );
    if (kDebugMode) {
      debugPrint(
        '[Startup] Supabase initialized '
        'elapsed=${startupStopwatch.elapsedMilliseconds}ms',
      );
    }
  } catch (e) {
    debugPrint("Initialization Error: $e");
  }

  final inventoryController = InventoryController();
  final realtimeSyncService = RealtimeSyncService();

  inventoryController.bindRealtimeSync(realtimeSyncService);

  runApp(
    InventoryApp(
      controller: inventoryController,
      realtimeSync: realtimeSyncService,
      initialRequestedPath: initialRequestedPath,
    ),
  );
  if (kDebugMode) {
    debugPrint(
      '[Startup] runApp requested '
      'elapsed=${startupStopwatch.elapsedMilliseconds}ms',
    );
  }
}

Future<void> initDetectorRuntime() async {
  if (kIsWeb) {
    await initializeWeb(); // loads the LiteRT.js/TFLite.js runtime in-browser
  }
}

class InventoryApp extends StatelessWidget {
  final InventoryController controller;
  final RealtimeSyncService realtimeSync;
  final String initialRequestedPath;

  const InventoryApp({
    super.key,
    required this.controller,
    required this.realtimeSync,
    required this.initialRequestedPath,
  });

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Inventory Plus',
      debugShowCheckedModeBanner: false,
      builder: (context, child) {
        final mediaQuery = MediaQuery.of(context);
        return MediaQuery(
          data: mediaQuery.copyWith(
            textScaler: _CompactTextScaler(mediaQuery.textScaler),
          ),
          child: child ?? const SizedBox.shrink(),
        );
      },
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFC83D08),
        ),
        useMaterial3: true,
      ),
      initialRoute: '/',
      routes: {
        '/': (context) => AuthWrapper(
          controller: controller,
          realtimeSync: realtimeSync,
          requestedPath: initialRequestedPath,
        ),
        '/login': (context) => LoginPage(controller: controller),
      },
      onGenerateRoute: (settings) {
        final section = MainSection.fromPath(settings.name);
        if (settings.name == '/main' || section != null) {
          if (settings.arguments is! AuthenticatedMainRoute) {
            return MaterialPageRoute<void>(
              settings: settings,
              builder: (context) => AuthWrapper(
                controller: controller,
                realtimeSync: realtimeSync,
                requestedPath: settings.name ?? '/main',
              ),
            );
          }
          return MaterialPageRoute<void>(
            settings: settings,
            builder: (context) => MainScreen(
              controller: controller,
              realtimeSync: realtimeSync,
              initialSection: section,
            ),
          );
        }
        return null;
      },
    );
  }
}

class _CompactTextScaler extends TextScaler {
  const _CompactTextScaler(this.base);

  static const double compactFrom = 12.0;
  static const double largeTextFactor = 0.8;
  final TextScaler base;

  @override
  double scale(double fontSize) => base.scale(
    fontSize <= compactFrom
        ? fontSize
        : compactFrom + (fontSize - compactFrom) * largeTextFactor,
  );

  @override
  double get textScaleFactor => scale(1.0);

  @override
  bool operator ==(Object other) =>
      other is _CompactTextScaler && other.base == base;

  @override
  int get hashCode => Object.hash(_CompactTextScaler, base);
}

class AuthWrapper extends StatefulWidget {
  final InventoryController controller;
  final RealtimeSyncService realtimeSync;
  final String requestedPath;

  const AuthWrapper({
    super.key,
    required this.controller,
    required this.realtimeSync,
    required this.requestedPath,
  });

  @override
  State<AuthWrapper> createState() => _AuthWrapperState();
}

class _AuthWrapperState extends State<AuthWrapper> {
  _AuthRestoreState _restoreState = _AuthRestoreState.restoring;
  bool _restoreInFlight = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkAuth();
    });
  }

  Future<void> _checkAuth() async {
    if (_restoreInFlight) return;
    _restoreInFlight = true;
    if (mounted) {
      setState(() => _restoreState = _AuthRestoreState.restoring);
    }
    final stopwatch = Stopwatch()..start();
    if (kDebugMode) debugPrint('[Startup] Auth restore started');

    try {
      final sessionStorage = AppSessionStorage();
      final sessionToken = await sessionStorage.readTokenForRestore();

      if (sessionToken == null || sessionToken.isEmpty) {
        await sessionStorage.clear();
        await _routeToLogin();
        return;
      }

      try {
        final userProfile = await AuthService().restoreSession(sessionToken);

        if (userProfile == null) {
          await sessionStorage.clear();
          await _routeToLogin();
          return;
        }

        final assignedLocationId = userProfile['location_id']?.toString();
        final userId = userProfile['id']?.toString();
        final role = userProfile['role']?.toString();
        if (assignedLocationId == null ||
            assignedLocationId.isEmpty ||
            userId == null ||
            userId.isEmpty ||
            role == null ||
            role.isEmpty) {
          throw const FormatException(
            'Session restoration returned an incomplete profile.',
          );
        }

        widget.controller.setLoggedInUser(
          name: userProfile['name']?.toString() ?? 'User',
          id: userId,
          role: role,
          email: userProfile['email']?.toString(),
          sessionToken: sessionToken,
        );
        widget.controller.setActiveLocation(assignedLocationId);

        if (!mounted) return;
        setState(() => _restoreState = _AuthRestoreState.authenticated);
        if (kDebugMode) {
          debugPrint(
            '[Startup] Restored profile, role, location, and session '
            'elapsed=${stopwatch.elapsedMilliseconds}ms',
          );
        }
        final requestedSection = MainSection.fromPath(widget.requestedPath);
        final restoredSection = MainSection.resolveForRole(
          requestedSection,
          role,
        );
        try {
          await widget.realtimeSync.start(
            locationId: assignedLocationId,
            userId: userId,
            userRole: role,
          );
        } catch (error, stackTrace) {
          // Realtime transport failure is not proof that the restored
          // application session is invalid. MainScreen will safely retry the
          // same idempotent session start after its first frame.
          debugPrint('[Startup] Realtime restore start failed: $error');
          debugPrintStack(stackTrace: stackTrace);
          try {
            await widget.realtimeSync.stop();
          } catch (stopError, stopStackTrace) {
            debugPrint('[Startup] Partial realtime cleanup failed: $stopError');
            debugPrintStack(stackTrace: stopStackTrace);
          }
        }
        if (!mounted) return;
        Navigator.pushReplacementNamed(
          context,
          restoredSection.routePath,
          arguments: const AuthenticatedMainRoute(),
        );
        if (kDebugMode) {
          debugPrint('[Startup] MainScreen route requested');
        }
      } catch (error, stackTrace) {
        debugPrint('[Startup] Session restore temporarily failed: $error');
        debugPrintStack(stackTrace: stackTrace);
        if (mounted) {
          setState(() => _restoreState = _AuthRestoreState.failed);
        }
      }
    } catch (error, stackTrace) {
      debugPrint('[Startup] Session storage restore failed: $error');
      debugPrintStack(stackTrace: stackTrace);
      if (mounted) {
        setState(() => _restoreState = _AuthRestoreState.failed);
      }
    } finally {
      _restoreInFlight = false;
    }
  }

  Future<void> _routeToLogin() async {
    if (!mounted) return;
    setState(() => _restoreState = _AuthRestoreState.invalid);
    Navigator.pushReplacementNamed(context, '/login');
    if (kDebugMode) debugPrint('[Startup] LoginPage route requested');
  }

  @override
  Widget build(BuildContext context) {
    if (_restoreState == _AuthRestoreState.failed) {
      return Scaffold(
        backgroundColor: const Color(0xFFF4F6F8),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.cloud_off_outlined,
                    color: Color(0xFF64748B),
                    size: 32,
                  ),
                  const SizedBox(height: 14),
                  const Text(
                    'Unable to restore your session',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Color(0xFF0F172A),
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Check your connection and try again. Your saved session '
                    'has not been cleared.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF64748B), height: 1.4),
                  ),
                  const SizedBox(height: 18),
                  FilledButton.icon(
                    onPressed: _checkAuth,
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('Retry'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return const StartupRestorationSurface();
  }
}

enum _AuthRestoreState { restoring, authenticated, invalid, failed }
