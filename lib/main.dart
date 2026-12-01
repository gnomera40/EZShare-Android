// lib/main.dart
import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:ezshare/pages/nearby_page.dart';
import 'package:ezshare/pages/qr_share_page.dart';
import 'package:ezshare/pages/receive_page.dart';
import 'package:ezshare/pages/send_page.dart';
import 'package:ezshare/pages/server_page.dart';
import 'package:ezshare/services/file_receive_service.dart';
import 'package:ezshare/services/background_nearby.dart';
import 'package:ezshare/services/transfer_notifications.dart';
import 'package:ezshare/services/lan_presence.dart';
import 'package:ezshare/services/cached_share.dart';
import 'package:ezshare/widgets/user_header.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:shared_preferences/shared_preferences.dart';

final deviceInfo = DeviceInfoPlugin();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  FlutterForegroundTask.init(
    androidNotificationOptions: AndroidNotificationOptions(
      channelId: 'ezshare_channel_id',
      channelName: 'EZShare Foreground Service',
      channelDescription: 'Keeps EZShare running in background',
      channelImportance: NotificationChannelImportance.HIGH,
      priority: NotificationPriority.HIGH,
    ),
    iosNotificationOptions: IOSNotificationOptions(),
    foregroundTaskOptions: ForegroundTaskOptions(
      eventAction: ForegroundTaskEventAction.nothing(),
      allowWakeLock: true,
      allowWifiLock: true,
      autoRunOnBoot: false,
    ),
  );

  final prefs = await SharedPreferences.getInstance();
  final hasLaunched = prefs.getBool('hasLaunched') ?? false;

  runApp(MyApp(showOnboarding: !hasLaunched));
}

class MyApp extends StatefulWidget {
  final bool showOnboarding;
  const MyApp({super.key, required this.showOnboarding});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  static const _nearbyShare = MethodChannel('com.gnomera.ezshare/nearby_share');
  StreamSubscription<List<SharedMediaFile>>? _intentDataStreamSubscription;
  final ReceiveSharingIntent _receiveSharingIntent =
      ReceiveSharingIntent.instance;
  final _navigator = GlobalKey<NavigatorState>();
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  late final AppLifecycleListener _lanLifecycle;
  StreamSubscription<String>? _receivedSubscription;
  List<SharedMediaFile> _initialFiles = [];
  bool _loading = true;
  bool _inboxOpen = false;

  @override
  void initState() {
    super.initState();

    final background = BackgroundNearby.instance;
    background.attach();
    _lanLifecycle = AppLifecycleListener(
      onResume: background.resume,
      onPause: background.pause,
      onDetach: background.detach,
    );
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      background.resume();
    }
    _receivedSubscription = FileReceiveService.instance.onFileReceived.listen((
      name,
    ) {
      _messenger.currentState?.showSnackBar(
        SnackBar(content: Text('Received $name')),
      );
    });
    if (Platform.isAndroid) {
      _nearbyShare.setMethodCallHandler((call) async {
        if (call.method == 'available') await _openExternalShares();
      });
      TransferNotifications.channel.setMethodCallHandler((call) async {
        if (call.method == 'openInbox') await _openRequestedInbox();
      });
    }

    // Live share (when app is already open)
    _intentDataStreamSubscription = _receiveSharingIntent
        .getMediaStream()
        .listen(
          (files) {
            if (files.isNotEmpty && mounted) {
              _navigator.currentState?.push(
                MaterialPageRoute(
                  builder: (_) => SendPage(initialSharedFiles: files),
                ),
              );
            }
          },
          onError: (err) {
            debugPrint('Could not receive shared media');
          },
        );

    // Share launch (cold start)
    _loadInitialMedia();
  }

  Future<void> _loadInitialMedia() async {
    try {
      _initialFiles = await _receiveSharingIntent.getInitialMedia();
      if (_initialFiles.isNotEmpty) await _receiveSharingIntent.reset();
    } catch (_) {
      // Sharing intents may be unavailable on this platform.
    } finally {
      if (mounted) {
        setState(() => _loading = false);
        if (Platform.isAndroid) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            unawaited(_openExternalShares());
            unawaited(_openRequestedInbox());
          });
        }
      }
    }
  }

  Future<void> _openRequestedInbox() async {
    if (!mounted || _loading || _navigator.currentState == null) return;
    final bool? requested;
    try {
      requested = await TransferNotifications.channel.invokeMethod<bool>(
        'takeOpenInbox',
      );
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
    if (!mounted || requested != true || _inboxOpen) return;
    _inboxOpen = true;
    try {
      if (await TransferNotifications.openInboxInFiles() || !mounted) return;
      await _navigator.currentState!.push<void>(
        MaterialPageRoute(builder: (_) => const ReceivePage(inboxOnly: true)),
      );
    } finally {
      _inboxOpen = false;
    }
  }

  Future<void> _openExternalShares() async {
    if (!mounted || _loading || _navigator.currentState == null) return;
    try {
      final shares = await _nearbyShare.invokeListMethod<Map<Object?, Object?>>(
        'takePending',
      );
      if (!mounted || shares == null) return;
      for (final share in shares) {
        final paths = (share['paths'] as List<Object?>).cast<String>();
        final id = share['peer'] as String?;
        final peer =
            id == null
                ? null
                : await LanPresence.instance.pairedShareTarget(id);
        if (!mounted || (id != null && peer == null)) {
          await deleteCachedShare(paths);
          if (mounted) {
            _messenger.currentState?.showSnackBar(
              const SnackBar(content: Text('This device is no longer paired')),
            );
          }
          continue;
        }
        _navigator.currentState!.push<void>(
          MaterialPageRoute(
            builder:
                (_) =>
                    share['mode'] == 'qr'
                        ? QrSharePage(paths: paths)
                        : SendPage(
                          nearbySharedPaths: paths,
                          nearbyPeer: peer,
                          directShare: id != null,
                          chooseSharedReceiver: share['mode'] == 'files',
                        ),
          ),
        );
      }
    } on PlatformException {
      _messenger.currentState?.showSnackBar(
        const SnackBar(content: Text('Could not open shared files')),
      );
    } on MissingPluginException {
      // The bridge is only available in the Android activity.
    }
  }

  @override
  void dispose() {
    if (Platform.isAndroid) {
      _nearbyShare.setMethodCallHandler(null);
      TransferNotifications.channel.setMethodCallHandler(null);
    }
    _intentDataStreamSubscription?.cancel();
    _receivedSubscription?.cancel();
    _lanLifecycle.dispose();
    BackgroundNearby.instance.release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const MaterialApp(
        home: Scaffold(body: Center(child: CircularProgressIndicator())),
      );
    }

    Widget startScreen;
    if (_initialFiles.isNotEmpty) {
      startScreen = SendPage(initialSharedFiles: _initialFiles);
    } else {
      startScreen =
          widget.showOnboarding
              ? const OnboardingScreen()
              : const HomeScaffold();
    }

    return MaterialApp(
      builder:
          (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(0.8)),
            child: child!,
          ),
      navigatorKey: _navigator,
      scaffoldMessengerKey: _messenger,
      title: 'EZShare',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        fontFamily: 'Segoe UI',
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFed8627),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: startScreen,
    );
  }
}

class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({super.key});

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final TextEditingController _usernameController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _loadSavedUsername();
  }

  @override
  void dispose() {
    _usernameController.dispose();
    super.dispose();
  }

  Future<void> _loadSavedUsername() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    final savedUsername = prefs.getString('username');
    if (savedUsername != null && savedUsername.isNotEmpty) {
      setState(() {
        _usernameController.text = savedUsername;
      });
    } else {
      String deviceModel;

      if (Platform.isAndroid) {
        final androidInfo = await deviceInfo.androidInfo;
        deviceModel = androidInfo.model;
      } else if (Platform.isIOS) {
        final iosInfo = await deviceInfo.iosInfo;
        deviceModel = iosInfo.utsname.machine;
      } else {
        deviceModel = 'Unknown Device';
      }

      if (!mounted) return;
      setState(() {
        _usernameController.text = deviceModel;
      });
    }
  }

  Future<void> _handlePermissions() async {
    await _requestNotificationPermission();
    await _requestStoragePermission();
  }

  Future<void> _requestNotificationPermission() async {
    if (!Platform.isAndroid) return;
    if (await Permission.notification.isDenied) {
      await Permission.notification.request();
    }
  }

  Future<void> _requestStoragePermission() async {
    if (Platform.isAndroid) {
      final androidInfo = await deviceInfo.androidInfo;
      final sdkInt = androidInfo.version.sdkInt;

      bool granted = false;

      if (sdkInt >= 30) {
        var status = await Permission.manageExternalStorage.status;
        granted = status.isGranted;
        if (!granted) {
          granted = await Permission.manageExternalStorage.request().isGranted;
        }
      } else {
        var status = await Permission.storage.status;
        granted = status.isGranted;
        if (!granted) {
          granted = await Permission.storage.request().isGranted;
        }
      }
    }

    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    await prefs.setString('username', _usernameController.text.trim());
    await prefs.setBool('hasLaunched', true);
    if (!mounted) return;
    unawaited(BackgroundNearby.instance.startConfigured());
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (_) => const HomeScaffold()),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                "📦 Welcome to EZShare",
                style: TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 20),
              TextField(
                controller: _usernameController,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white),
                cursorColor: const Color(0xFFed8627),
                decoration: InputDecoration(
                  hintText: "Enter your username",
                  hintStyle: TextStyle(
                    color: Colors.white.withValues(alpha: 0.6),
                  ),
                  filled: true,
                  fillColor: Colors.grey[900],
                  contentPadding: const EdgeInsets.symmetric(
                    vertical: 16,
                    horizontal: 20,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: const BorderSide(
                      color: Color(0xFFed8627),
                      width: 2,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      bottomNavigationBar: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 30),
        child: ElevatedButton(
          onPressed: _handlePermissions,
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFFed8627),
            foregroundColor: Colors.black,
            padding: const EdgeInsets.symmetric(vertical: 16),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          ),
          child: const Text("Get Started"),
        ),
      ),
    );
  }
}

class HomeScaffold extends StatefulWidget {
  const HomeScaffold({super.key});

  @override
  State<HomeScaffold> createState() => _HomeScaffoldState();
}

class _HomeScaffoldState extends State<HomeScaffold> {
  int _selectedIndex = 0;
  String _username = 'User';

  final List<Widget> _pages = [const NearbyPage(), const ServerPage()];

  @override
  void initState() {
    super.initState();
    _loadUsername();
  }

  Future<void> _loadUsername() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _username = prefs.getString('username') ?? 'User';
    });
  }

  Future<void> _showEditUsernameDialog(BuildContext context) async {
    final TextEditingController controller = TextEditingController(
      text: _username,
    );

    await showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: Colors.grey[900],
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          title: const Text(
            "Edit Username",
            style: TextStyle(color: Colors.white),
          ),
          content: TextField(
            controller: controller,
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              hintText: "Enter new username",
              hintStyle: TextStyle(color: Colors.white70),
              filled: true,
              fillColor: Colors.black,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide.none,
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context), // Back button
              child: const Text(
                "Back",
                style: TextStyle(color: Colors.white70),
              ),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFed8627),
                foregroundColor: Colors.black,
              ),
              onPressed: () async {
                final newUsername = controller.text.trim();
                if (newUsername.isNotEmpty) {
                  final prefs = await SharedPreferences.getInstance();
                  await prefs.setString('username', newUsername);
                  if (!mounted || !context.mounted) return;
                  setState(() {
                    _username = newUsername;
                  });
                }
                Navigator.pop(context); // Close popup after saving
              },
              child: const Text("Save"),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text("EZShare"),
        centerTitle: true,
        backgroundColor: const Color(0xFF895020),
      ),
      body: Column(
        children: [
          UserHeader(
            username: _username,
            onSettingsTap: () {
              _showEditUsernameDialog(context);
            },
          ),
          Expanded(
            child: IndexedStack(index: _selectedIndex, children: _pages),
          ),
        ],
      ),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _selectedIndex,
        backgroundColor: Colors.black,
        selectedItemColor: const Color(0xFFed8627),
        unselectedItemColor: Colors.white60,
        onTap: (index) => setState(() => _selectedIndex = index),
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.wifi), label: 'Nearby'),
          BottomNavigationBarItem(
            icon: Icon(Icons.dns_outlined),
            label: 'Server',
          ),
        ],
      ),
    );
  }
}
