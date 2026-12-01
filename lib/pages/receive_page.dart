import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:open_filex/open_filex.dart';
import 'package:ezshare/services/transfer_directory.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter/material.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

class ReceivePage extends StatefulWidget {
  const ReceivePage({super.key});

  @override
  State<ReceivePage> createState() => _ReceivePageState();
}

class _ReceivePageState extends State<ReceivePage> {
  String _formatBytes(int bytes, [int decimals = 2]) {
    if (bytes <= 0) return "0 B";
    const suffixes = ["B", "KB", "MB", "GB", "TB"];
    final i = (math.log(bytes) / math.log(1024)).floor();
    final size = bytes / math.pow(1024, i);
    return "${size.toStringAsFixed(decimals)} ${suffixes[i]}";
  }

  String _username = '';
  String _ipAddress = '';

  final List<String> _receivedFiles = [];
  final Map<String, double> _downloadingFiles = {}; // fileName -> progress 0-1

  HttpServer? _server;
  String? _receiverLink;
  String? _error;
  late String defaultDirectory;

  @override
  void initState() {
    super.initState();
    _startServer();
  }

  @override
  void dispose() {
    unawaited(_server?.close(force: true));
    super.dispose();
  }

  Future<void> _startServer() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final username = prefs.getString('username') ?? 'Unknown User';
      final ip = await NetworkInfo().getWifiIP();
      if (!mounted) return;
      if (ip == null || ip.isEmpty) {
        setState(() => _error = 'Connect to Wi-Fi to receive files');
        return;
      }
      final documents = await getApplicationDocumentsDirectory();
      var directory = Directory(p.join(documents.path, 'EZShareReceived'));
      if (Platform.isAndroid) {
        final shared = Directory('/storage/emulated/0/EZShareReceived');
        try {
          await shared.create(recursive: true);
          directory = shared;
        } on FileSystemException {
          // Continue with the app's documents folder without storage access.
        }
      }
      await directory.create(recursive: true);
      final storage = await TransferDirectory.open(directory.path);
      final existing =
          await storage
              .entries(directory)
              .where((entry) => entry is File)
              .map((entry) => p.basename(entry.path))
              .toList();
      if (!mounted) return;
      defaultDirectory = storage.root;
      final key = createSessionKey();
      final server = await shelf_io.serve(
        requireSessionKey(key, (request) {
          if (request.method == 'GET' && request.url.path == 'info') {
            return Response.ok('EZShare Receiver');
          }
          if (request.method != 'POST' || request.url.path != 'upload') {
            return Response.notFound('Not found');
          }
          return storage.upload(
            request,
            onProgress: (name, bytes, total) {
              if (!mounted) return;
              setState(
                () =>
                    _downloadingFiles[name] =
                        total != null && total > 0
                            ? (bytes / total).clamp(0.0, 1.0).toDouble()
                            : 0.0,
              );
            },
            onFinished: (name, completed) {
              if (!mounted) return;
              setState(() {
                _downloadingFiles.remove(name);
                if (completed) _receivedFiles.insert(0, name);
              });
            },
          );
        }),
        InternetAddress(ip),
        0,
      );
      if (!mounted) {
        await server.close(force: true);
        return;
      }
      _server = server;
      final link =
          Uri(
            scheme: 'http',
            host: ip,
            port: server.port,
            path: '/$key',
          ).toString();
      setState(() {
        _username = username;
        _ipAddress = ip;
        _receiverLink = link;
        _receivedFiles.addAll(existing);
      });
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not start receiving files');
    }
  }

  Widget _buildFileProgressTile(String fileName, double progress) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      leading: const Icon(Icons.downloading, color: Color(0xFFed8627)),
      title: Text(
        fileName,
        style: const TextStyle(color: Colors.white),
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: LinearProgressIndicator(
        value: progress,
        color: const Color(0xFFed8627),
        backgroundColor: Colors.white10,
        minHeight: 5,
      ),
      trailing: Text(
        '${(progress * 100).toStringAsFixed(0)}%',
        style: const TextStyle(color: Colors.white70, fontSize: 12),
      ),
    );
  }

  Widget _buildReceivedFileTile(String fileName) {
    final filePath = p.join(defaultDirectory, fileName);
    final file = File(filePath);

    String sizeText = '';
    if (file.existsSync()) {
      final sizeInBytes = file.lengthSync();
      sizeText = _formatBytes(sizeInBytes);
    }

    return InkWell(
      onTap: () async {
        final result = await OpenFilex.open(filePath);
        if (result.type != ResultType.done) {
          debugPrint("Could not open file: ${result.message}");
        }
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
        child: Row(
          children: [
            const Icon(
              Icons.insert_drive_file,
              color: Color(0xFFed8627),
              size: 18,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    fileName,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    sizeText,
                    style: const TextStyle(color: Colors.white54, fontSize: 11),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            IconButton(
              icon: const Icon(Icons.close, size: 16, color: Colors.redAccent),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              onPressed: () async {
                if (await file.exists()) {
                  await file.delete();
                }
                setState(() {
                  _receivedFiles.remove(fileName);
                });
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  @override
  Widget build(BuildContext context) {
    final downloadingCount = _downloadingFiles.length;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Receive Files'),
        backgroundColor: Colors.black,
        foregroundColor: const Color(0xFFed8627),
        elevation: 0,
      ),
      backgroundColor: Colors.black,
      body: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Centered IP & QR section
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _username,
                    style: const TextStyle(
                      fontSize: 22,
                      color: Colors.white70,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 24),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.wifi, color: Color(0xFFed8627)),
                      SizedBox(width: 8),
                      Text(
                        _ipAddress,
                        style: TextStyle(
                          fontSize: 22,
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),

                  if (_receiverLink != null) ...[
                    // QR with rounded corners & subtle shadow
                    Container(
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(20),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.3),
                            blurRadius: 8,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(20),
                        child: QrImageView(
                          data: _receiverLink!,
                          version: QrVersions.auto,
                          size: 140,
                          backgroundColor: Colors.white,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed:
                          () => Clipboard.setData(
                            ClipboardData(text: _receiverLink!),
                          ),
                      icon: const Icon(Icons.copy),
                      label: const Text('Copy receiver link'),
                    ),
                  ] else
                    Text(
                      _error ?? 'Starting receiver?',
                      style: const TextStyle(fontSize: 16),
                    ),
                ],
              ),
            ),

            const SizedBox(height: 36),

            if (downloadingCount > 0) ...[
              Text(
                'Downloading ($downloadingCount)',
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 12),
              Expanded(
                flex: 0,
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: downloadingCount,
                  itemBuilder: (context, index) {
                    final fileName = _downloadingFiles.keys.elementAt(index);
                    final progress = _downloadingFiles[fileName] ?? 0.0;
                    return _buildFileProgressTile(fileName, progress);
                  },
                ),
              ),
              const SizedBox(height: 24),
            ],

            Expanded(
              child:
                  _receivedFiles.isEmpty
                      ? Center(
                        child: Text(
                          downloadingCount > 0
                              ? 'Waiting for downloads to complete...'
                              : 'Files received will be displayed here.',
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: 16,
                          ),
                        ),
                      )
                      : ListView.builder(
                        itemCount: _receivedFiles.length,
                        itemBuilder: (context, index) {
                          final fileName = _receivedFiles[index];
                          return _buildReceivedFileTile(fileName);
                        },
                      ),
            ),
          ],
        ),
      ),
    );
  }
}
