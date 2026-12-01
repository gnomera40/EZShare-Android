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
    return Scaffold(
      body: Column(
        children: [
          // Expanded scrollable content
          Expanded(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 500),
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Center(
                          child: Text(
                            "📂 Directory:",
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Center(
                          child: Text(
                            _sharedDirectory,
                            textAlign: TextAlign.center,
                          ),
                        ),
                        const SizedBox(height: 16),
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton.icon(
                            onPressed:
                                _changingServer || _serverRunning
                                    ? null
                                    : _pickDirectory,
                            icon: const Icon(Icons.folder),
                            label: const Text("Change Folder"),
                            style: ElevatedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              textStyle: const TextStyle(fontSize: 16),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                style: const TextStyle(fontSize: 12),
                                controller: _portController,
                                enabled: !_changingServer && !_serverRunning,
                                keyboardType: TextInputType.number,
                                decoration: InputDecoration(
                                  labelText: "Port",
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              flex: 2,
                              child: ElevatedButton.icon(
                                onPressed:
                                    _changingServer
                                        ? null
                                        : (_serverRunning
                                            ? _stopServer
                                            : _startServer),
                                icon: Icon(
                                  _serverRunning
                                      ? Icons.stop
                                      : Icons.play_arrow,
                                  color: Colors.black,
                                ),
                                label: Text(
                                  _serverRunning
                                      ? "Stop Server"
                                      : "Start Server",
                                  style: const TextStyle(
                                    color: Colors.black,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor:
                                      _serverRunning
                                          ? Colors.red
                                          : const Color(0xFFed8627),
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 14,
                                  ),
                                  textStyle: const TextStyle(fontSize: 16),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        if (_serverRunning && _sharingLink != null) ...[
                          TextButton.icon(
                            onPressed:
                                () => Clipboard.setData(
                                  ClipboardData(text: _sharingLink!),
                                ),
                            icon: const Icon(Icons.copy),
                            label: const Text('Copy sharing link'),
                          ),
                          const SizedBox(height: 30),
                          Center(
                            child: Text(
                              _sharingLink!,
                              style: const TextStyle(
                                color: Colors.blueAccent,
                                fontSize: 16,
                              ),
                              textAlign: TextAlign.center,
                            ),
                          ),
                          const SizedBox(height: 20),
                          Center(
                            child: Container(
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(12),
                                boxShadow: const [
                                  BoxShadow(
                                    color: Colors.black12,
                                    blurRadius: 6,
                                  ),
                                ],
                              ),
                              child: QrImageView(
                                data: _sharingLink!,
                                version: QrVersions.auto,
                                size: 120,
                              ),
                            ),
                          ),
                          const SizedBox(height: 24),
                          Center(
                            child: Text(
                              'Download: ${_mbps.toStringAsFixed(2)} Mbps (${_mbPerSec.toStringAsFixed(2)} MiB/s)\n'
                              'Upload: ${_uploadMbps.toStringAsFixed(2)} Mbps (${_uploadMBps.toStringAsFixed(2)} MiB/s)',
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),

          // Fixed bottom Connect button
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
              child: SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed:
                      () => Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => const ConnectPage()),
                      ),
                  icon: const Icon(Icons.link),
                  label: const Text("Connect"),
                  style: ElevatedButton.styleFrom(
                    minimumSize: const Size.fromHeight(
                      80,
                    ), // <-- makes button at least 60 px tall
                    padding: const EdgeInsets.symmetric(vertical: 19),
                    textStyle: const TextStyle(fontSize: 16),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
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
