import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:open_filex/open_filex.dart';
import 'package:ezshare/services/file_receive_service.dart';
import 'package:ezshare/services/transfer_directory.dart';
import 'package:ezshare/services/transfer_notifications.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:mime/mime.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

class ReceivePage extends StatefulWidget {
  const ReceivePage({super.key, this.inboxOnly = false});

  final bool inboxOnly;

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
  final Set<String> _selectedFiles = {};
  bool _selecting = false;
  bool _deleting = false;
  final Map<String, double> _downloadingFiles = {}; // fileName -> progress 0-1

  HttpServer? _server;
  String? _receiverLink;
  String _pairingCode = '';
  int _pairingAttempts = 0;
  String? _error;
  String? _inboxPath;
  StreamSubscription<String>? _receipts;

  @override
  void initState() {
    super.initState();
    _receipts = FileReceiveService.instance.onFileReceived.listen((name) {
      if (_inboxPath == null) return;
      setState(() {
        _receivedFiles.remove(name);
        _receivedFiles.insert(0, name);
      });
    });
    if (!widget.inboxOnly) _resetPairingCode();
    _startServer();
  }

  void _resetPairingCode() {
    _pairingCode = math.Random.secure()
        .nextInt(1000000)
        .toString()
        .padLeft(6, '0');
    _pairingAttempts = 5;
  }

  @override
  void dispose() {
    unawaited(_receipts?.cancel());
    unawaited(_server?.close(force: true));
    super.dispose();
  }

  Future<void> _startServer() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final username = prefs.getString('username') ?? 'Unknown User';
      final storage = await TransferDirectory.openInbox();
      if (!mounted) return;
      _inboxPath = storage.root;
      final existing = <String>[];
      final directories = [Directory(storage.root)];
      while (directories.isNotEmpty) {
        await for (final entry in storage.entries(directories.removeLast())) {
          if (entry is File) {
            existing.add(p.relative(entry.path, from: storage.root));
          } else if (entry is Directory) {
            directories.add(entry);
          }
        }
      }
      if (!mounted) return;
      setState(() {
        _receivedFiles.addAll(
          existing.where((name) => !_receivedFiles.contains(name)),
        );
      });
      if (widget.inboxOnly) return;
      final ip = await NetworkInfo().getWifiIP();
      if (!mounted) return;
      if (ip == null || ip.isEmpty) {
        setState(() => _error = 'Connect to Wi-Fi to receive files');
        return;
      }
      final key = createSessionKey();
      final transfer = requireSessionKey(key, (request) {
        if (request.method == 'GET' && request.url.path == 'info') {
          return Response.ok('EZShare Receiver');
        }
        if (request.method != 'POST' || request.url.path != 'upload') {
          return Response.notFound('Not found');
        }
        final notifications = IncomingTransferNotifications();
        return storage.upload(
          request,
          onStarted: notifications.started,
          onProgress: (name, bytes, total) {
            notifications.progress(name, bytes, total);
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
            notifications.finished(name, completed);
            if (completed) FileReceiveService.instance.notifyFileReceived(name);
            if (!mounted) return;
            setState(() => _downloadingFiles.remove(name));
          },
        );
      });
      final server = await shelf_io.serve(
        (request) {
          if (request.method == 'POST' && request.url.path == 'pair') {
            if (!mounted) return Response(503);
            if (_pairingAttempts == 0) {
              return Response(429);
            }
            final code = request.headers['x-ezshare-pairing-code'];
            if (code != _pairingCode) {
              setState(() => _pairingAttempts--);
              return Response.forbidden('Incorrect pairing code');
            }
            setState(_resetPairingCode);
            return Response.ok(key, headers: {'cache-control': 'no-store'});
          }
          return transfer(request);
        },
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
      });
    } catch (_) {
      if (mounted) {
        setState(
          () =>
              _error =
                  widget.inboxOnly
                      ? 'Could not open received files'
                      : 'Could not start receiving files',
        );
      }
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
    final file = File(p.join(_inboxPath!, fileName));
    final stat = file.statSync();
    final selected = _selectedFiles.contains(fileName);
    return ListTile(
      key: ValueKey(fileName),
      contentPadding: EdgeInsets.zero,
      leading: _thumbnail(file),
      title: Text(fileName, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle:
          stat.type == FileSystemEntityType.file
              ? Text(_formatBytes(stat.size))
              : null,
      selected: selected,
      onLongPress: _deleting ? null : () => _toggleSelection(fileName),
      onTap:
          _deleting
              ? null
              : () async {
                if (_selecting) {
                  _toggleSelection(fileName);
                  return;
                }
                final result = await OpenFilex.open(file.path);
                if (result.type != ResultType.done && mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Could not open the file')),
                  );
                }
              },
      trailing:
          _selecting
              ? Checkbox(
                value: selected,
                onChanged: _deleting ? null : (_) => _toggleSelection(fileName),
              )
              : null,
    );
  }

  int get _thumbnailPixels =>
      (48 * MediaQuery.devicePixelRatioOf(context)).ceil();

  ResizeImage _thumbnailImage(File file, int pixels) => ResizeImage(
    FileImage(file),
    width: pixels,
    height: pixels,
    policy: ResizeImagePolicy.fit,
  );

  Widget _thumbnail(File file) {
    const fallback = SizedBox.square(
      dimension: 48,
      child: Icon(Icons.insert_drive_file, color: Color(0xFFed8627)),
    );
    if (lookupMimeType(file.path)?.startsWith('image/') != true) {
      return fallback;
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: Image(
        image: _thumbnailImage(file, _thumbnailPixels),
        width: 48,
        height: 48,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => fallback,
      ),
    );
  }

  void _toggleSelection(String name) {
    setState(() {
      _selecting = true;
      if (!_selectedFiles.add(name)) _selectedFiles.remove(name);
    });
  }

  Future<void> _deleteSelected() async {
    final names = _selectedFiles.toList();
    final root = _inboxPath;
    if (root == null || names.isEmpty || _deleting) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: Text(
              names.length == 1
                  ? 'Delete this file?'
                  : 'Delete ${names.length} files?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Delete'),
              ),
            ],
          ),
    );
    if (confirmed != true || !mounted) return;
    final pixels = _thumbnailPixels;
    setState(() => _deleting = true);
    final removed = <String>{};
    for (final name in names) {
      final file = File(p.join(root, name));
      try {
        final type = await FileSystemEntity.type(file.path, followLinks: false);
        if (type == FileSystemEntityType.file) {
          await file.delete();
          unawaited(_thumbnailImage(file, pixels).evict());
        } else if (type != FileSystemEntityType.notFound) {
          continue;
        }
        removed.add(name);
      } on FileSystemException {
        // Leave an unsuccessful item selected for retry.
      }
    }
    if (!mounted) return;
    setState(() {
      _receivedFiles.removeWhere(
        (name) =>
            removed.contains(name) && !File(p.join(root, name)).existsSync(),
      );
      _selectedFiles.removeAll(removed);
      _selecting = _selectedFiles.isNotEmpty;
      _deleting = false;
    });
    if (removed.length != names.length) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Some files could not be deleted')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final downloadingCount = _downloadingFiles.length;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _selecting
              ? '${_selectedFiles.length} selected'
              : widget.inboxOnly
              ? 'Received Files'
              : 'Receive Files',
        ),
        actions: [
          if (_selecting) ...[
            IconButton(
              tooltip: 'Delete selected files',
              onPressed:
                  _selectedFiles.isEmpty || _deleting ? null : _deleteSelected,
              icon: const Icon(Icons.delete_outline),
            ),
            IconButton(
              tooltip: 'Clear selection',
              onPressed:
                  _deleting
                      ? null
                      : () => setState(() {
                        _selectedFiles.clear();
                        _selecting = false;
                      }),
              icon: const Icon(Icons.close),
            ),
          ] else if (_receivedFiles.isNotEmpty)
            IconButton(
              tooltip: 'Select files',
              onPressed: () => setState(() => _selecting = true),
              icon: const Icon(Icons.checklist),
            ),
        ],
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
            if (widget.inboxOnly && _error != null) Text(_error!),
            if (!widget.inboxOnly) ...[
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
                          _receiverLink == null
                              ? _ipAddress
                              : Uri.parse(_receiverLink!).authority,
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
                      TextButton.icon(
                        onPressed: () => setState(_resetPairingCode),
                        icon: const Icon(Icons.refresh),
                        label: Text(
                          _pairingAttempts == 0
                              ? 'Pairing locked. Generate new code'
                              : 'Pairing code: $_pairingCode',
                        ),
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
            ],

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
