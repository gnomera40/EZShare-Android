// lib/pages/server_page.dart

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:file_picker/file_picker.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'package:ezshare/server.dart';
import 'package:ezshare/foreground_handler.dart';
import 'package:ezshare/connect_page.dart';
import 'package:ezshare/services/transfer_directory.dart';
import 'package:flutter/services.dart';

class ServerPage extends StatefulWidget {
  const ServerPage({super.key});

  @override
  State<ServerPage> createState() => _ServerPageState();
}

class _ServerPageState extends State<ServerPage> {
  Timer? _speedTimer;
  bool _changingServer = false;
  bool _foregroundStarted = false;

  HttpServer? _server;
  String _sharedDirectory = '';
  bool _serverRunning = false;
  String? _sharingLink;

  double _mbps = 0.0;
  double _mbPerSec = 0.0;
  final TextEditingController _portController = TextEditingController(
    text: '8080',
  );
  double _uploadMbps = 0;
  double _uploadMBps = 0;
  int _uploadedBytes = 0;
  int _downloadedBytes = 0;

  @override
  void initState() {
    super.initState();
    _setDefaultDirectory();
  }

  Future<void> _setDefaultDirectory() async {
    try {
      final documents = await getApplicationDocumentsDirectory();
      final directory = await Directory(
        '${documents.path}/EZShareShared',
      ).create(recursive: true);
      if (mounted && _sharedDirectory.isEmpty) {
        setState(() => _sharedDirectory = directory.path);
      }
    } catch (_) {
      _showSnack('Choose a folder to share');
    }
  }

  Future<void> _startServer() async {
    if (_changingServer || _server != null) return;
    final port = int.tryParse(_portController.text.trim());
    if (port == null || port < 1 || port > 65535) {
      _showSnack('Enter a port from 1 to 65535');
      return;
    }
    if (_sharedDirectory.isEmpty) {
      _showSnack('Choose a folder to share');
      return;
    }
    setState(() => _changingServer = true);
    try {
      final ip = await _getLocalIp();
      if (ip == null) {
        _showSnack('Connect to a local network before sharing');
        return;
      }
      if (!mounted) return;
      final key = createSessionKey();
      _downloadedBytes = 0;
      _uploadedBytes = 0;
      final server = await startFileServer(
        _sharedDirectory,
        sessionKey: key,
        port: port,
        address: InternetAddress(ip),
        onDownload: (bytes) => _downloadedBytes += bytes,
        onUpload: (bytes) => _uploadedBytes += bytes,
      );
      if (!mounted) {
        await server.close(force: true);
        return;
      }
      _server = server;

      if (Platform.isAndroid) {
        final result = await FlutterForegroundTask.startService(
          notificationTitle: 'EZShare Running',
          notificationText: 'Sharing on $ip:$port',
          callback: startCallback,
        );
        _foregroundStarted = result is ServiceRequestSuccess;
        if (!mounted) {
          await _closeServer();
          return;
        }
        if (!_foregroundStarted) {
          _showSnack('Background service unavailable. Keep EZShare open.');
        }
      }

      _speedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        setState(() {
          _mbps = _downloadedBytes * 8 / 1000000;
          _mbPerSec = _downloadedBytes / 1048576;
          _uploadMbps = _uploadedBytes * 8 / 1000000;
          _uploadMBps = _uploadedBytes / 1048576;
          _downloadedBytes = 0;
          _uploadedBytes = 0;
        });
      });
      setState(() {
        _serverRunning = true;
        _sharingLink =
            Uri(
              scheme: 'http',
              host: ip,
              port: server.port,
              path: '/$key',
            ).toString();
      });
    } catch (_) {
      await _closeServer();
      _showSnack('Could not start sharing. Check the folder and port.');
    } finally {
      if (mounted) setState(() => _changingServer = false);
    }
  }

  Future<void> _closeServer() async {
    _speedTimer?.cancel();
    final server = _server;
    _server = null;
    await server?.close(force: true);
    if (_foregroundStarted) {
      _foregroundStarted = false;
      await FlutterForegroundTask.stopService();
    }
  }

  Future<void> _stopServer() async {
    if (_changingServer) return;
    setState(() => _changingServer = true);
    try {
      await _closeServer();
    } finally {
      if (mounted) {
        setState(() {
          _changingServer = false;
          _serverRunning = false;
          _sharingLink = null;
          _mbps = 0;
          _mbPerSec = 0;
          _uploadMbps = 0;
          _uploadMBps = 0;
        });
      }
    }
  }

  Future<String?> _getLocalIp() async {
    final wifiIp = await NetworkInfo().getWifiIP();
    if (wifiIp != null &&
        InternetAddress.tryParse(wifiIp)?.type == InternetAddressType.IPv4) {
      return wifiIp;
    }
    final interfaces = await NetworkInterface.list(
      includeLoopback: false,
      type: InternetAddressType.IPv4,
    );
    for (var iface in interfaces) {
      for (var addr in iface.addresses) {
        final octets = addr.rawAddress;
        if (octets[0] == 10 ||
            (octets[0] == 192 && octets[1] == 168) ||
            (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31)) {
          return addr.address;
        }
      }
    }
    return null;
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 1)),
    );
  }

  Future<void> _pickDirectory() async {
    final selected = await FilePicker.platform.getDirectoryPath();
    if (selected != null) {
      if (!mounted || _changingServer || _serverRunning) return;
      setState(() {
        _sharedDirectory = selected;
      });
    }
  }

  @override
  void dispose() {
    unawaited(_closeServer());
    _portController.dispose();

    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    const orange = Color(0xFFed8627);
    final sharingLink = _sharingLink;
    final locked = _serverRunning || _changingServer;

    return Material(
      color: const Color(0xFF0C0B0A),
      child: SafeArea(
        top: false,
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
              children: [
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [Color(0xFF402618), Color(0xFF171210)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(color: const Color(0xFF5B3620)),
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(15),
                        decoration: BoxDecoration(
                          color: const Color(0xFF5B3620),
                          borderRadius: BorderRadius.circular(17),
                        ),
                        child: Icon(
                          _serverRunning
                              ? Icons.wifi_tethering
                              : Icons.dns_outlined,
                          color: orange,
                          size: 31,
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Folder server',
                              style: theme.textTheme.headlineSmall,
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _serverRunning
                                  ? 'Sharing on your local network'
                                  : 'Share a folder through a browser.',
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                _panel(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.folder_outlined, color: orange),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Shared folder',
                                  style: theme.textTheme.titleMedium,
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  _sharedDirectory.isEmpty
                                      ? 'Choose a folder'
                                      : _sharedDirectory,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          TextButton(
                            onPressed: locked ? null : _pickDirectory,
                            child: const Text('Change'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          SizedBox(
                            width: 104,
                            child: TextField(
                              controller: _portController,
                              enabled: !locked,
                              keyboardType: TextInputType.number,
                              inputFormatters: [
                                FilteringTextInputFormatter.digitsOnly,
                              ],
                              decoration: InputDecoration(
                                labelText: 'Port',
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: FilledButton.icon(
                              style: FilledButton.styleFrom(
                                minimumSize: const Size.fromHeight(46),
                                backgroundColor:
                                    _serverRunning
                                        ? const Color(0xFF54321F)
                                        : orange,
                                foregroundColor:
                                    _serverRunning
                                        ? Colors.white
                                        : Colors.black,
                              ),
                              onPressed:
                                  _changingServer
                                      ? null
                                      : (_serverRunning
                                          ? _stopServer
                                          : _startServer),
                              icon: Icon(
                                _serverRunning
                                    ? Icons.stop_outlined
                                    : Icons.play_arrow,
                              ),
                              label: Text(
                                _serverRunning ? 'Stop server' : 'Start server',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (sharingLink != null) ...[
                  const SizedBox(height: 16),
                  _panel(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          'Share this session',
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 14),
                        Center(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(12),
                            child: QrImageView(
                              data: sharingLink,
                              size: 154,
                              backgroundColor: Colors.white,
                              padding: const EdgeInsets.all(10),
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        SelectableText(
                          sharingLink,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall,
                        ),
                        const SizedBox(height: 4),
                        TextButton.icon(
                          onPressed: () async {
                            await Clipboard.setData(
                              ClipboardData(text: sharingLink),
                            );
                            _showSnack('Sharing link copied');
                          },
                          icon: const Icon(Icons.copy_outlined),
                          label: const Text('Copy link'),
                        ),
                        const Divider(),
                        Row(
                          children: [
                            Expanded(
                              child: _speed(
                                'Download',
                                Icons.south,
                                _mbps,
                                _mbPerSec,
                              ),
                            ),
                            Expanded(
                              child: _speed(
                                'Upload',
                                Icons.north,
                                _uploadMbps,
                                _uploadMBps,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                TextButton.icon(
                  onPressed:
                      () => Navigator.push<void>(
                        context,
                        MaterialPageRoute(builder: (_) => const ConnectPage()),
                      ),
                  icon: const Icon(Icons.link),
                  label: const Text('Connect to a folder server'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _panel({required Widget child}) => Container(
    padding: const EdgeInsets.all(15),
    decoration: BoxDecoration(
      color: const Color(0xFF1B1816),
      borderRadius: BorderRadius.circular(19),
      border: Border.all(color: const Color(0xFF37302A)),
    ),
    child: child,
  );

  Widget _speed(String label, IconData icon, double mbps, double mibps) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: const Color(0xFFed8627), size: 16),
              const SizedBox(width: 5),
              Text(label, style: theme.textTheme.labelMedium),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            '${mibps.toStringAsFixed(2)} MiB/s',
            style: theme.textTheme.titleMedium,
          ),
          Text(
            '${mbps.toStringAsFixed(2)} Mbps',
            style: theme.textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
