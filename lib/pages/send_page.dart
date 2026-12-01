import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:ezshare/services/transfer_directory.dart';
import 'package:ezshare/services/lan_presence.dart';
import 'package:ezshare/services/transfer_notifications.dart';
import 'package:ezshare/services/cached_share.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:dio/dio.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:path/path.dart' as p;

class SendPage extends StatefulWidget {
  final List<SharedMediaFile>? initialSharedFiles;
  final LanPeer? nearbyPeer;
  final List<String>? nearbySharedPaths;
  final bool manualOnly;
  final bool folderOnly;
  final bool directShare;
  final bool chooseSharedReceiver;

  const SendPage({
    super.key,
    this.initialSharedFiles,
    this.nearbyPeer,
    this.nearbySharedPaths,
    this.manualOnly = false,
    this.folderOnly = false,
    this.directShare = false,
    this.chooseSharedReceiver = false,
  });

  @override
  State<SendPage> createState() => _SendPageState();
}

class _SendPageState extends State<SendPage> {
  Uri? _receiver;
  LanPeer? _nearbyPeer;
  CancelToken? _sendCancellation;
  List<PlatformFile> _selectedFiles = [];
  bool _isSending = false;
  bool _sharedFilesSent = false;
  bool _directShareStarted = false;
  final _sentSharedPaths = <String>{};
  Map<String, double> _uploadProgress = {};
  bool get _isNearbyShare => widget.nearbySharedPaths != null;

  @override
  void initState() {
    super.initState();
    _nearbyPeer = widget.nearbyPeer;
    if (widget.nearbySharedPaths case final paths?) {
      _selectedFiles =
          paths
              .map(
                (path) => PlatformFile(
                  name: File(path).uri.pathSegments.last,
                  path: path,
                  size: 0,
                ),
              )
              .toList();
      if (widget.directShare && _selectedFiles.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_sendFiles());
        });
      }
      if (widget.chooseSharedReceiver && _selectedFiles.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_startFlow());
        });
      }
      return;
    }

    if (widget.initialSharedFiles != null &&
        widget.initialSharedFiles!.isNotEmpty) {
      _selectedFiles =
          widget.initialSharedFiles!.map((sharedFile) {
            return PlatformFile(
              name: sharedFile.path.split('/').last,
              path: sharedFile.path,
              size: File(sharedFile.path).lengthSync(),
            );
          }).toList();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _startFlow();
    });
  }

  @override
  void dispose() {
    _sendCancellation?.cancel();
    if (widget.nearbySharedPaths case final paths?) {
      unawaited(deleteCachedShare(paths));
    }
    super.dispose();
  }

  Widget _nearbyShareRecipients() {
    if (_selectedFiles.isEmpty) {
      return const Text('No shared files could be opened.');
    }
    final lan = LanPresence.instance;
    return ListenableBuilder(
      listenable: lan,
      builder: (context, _) {
        final peers =
            lan.devices.where((peer) => lan.isPaired(peer.id)).toList();
        if (peers.isEmpty) {
          return Text(
            lan.error ??
                (lan.paired.isEmpty
                    ? 'Pair a device in EZShare’s Nearby tab first.'
                    : 'Looking for paired devices. Keep EZShare open on the other device.'),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Send to a paired device'),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 200),
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final peer in peers)
                    ListTile(
                      leading: const Icon(Icons.devices),
                      title: Text(peer.name),
                      subtitle: Text(
                        '${peer.platformLabel} · ${lan.isOnline(peer.id) ? 'Online' : 'Offline'}',
                      ),
                      trailing: const Icon(Icons.send),
                      onTap: () {
                        if (_isSending) return;
                        if (_nearbyPeer?.id != peer.id) {
                          _sentSharedPaths.clear();
                        }
                        _nearbyPeer = peer;
                        _sendFiles();
                      },
                    ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _startFlow() async {
    // Only pick files if we have none from share intent
    if (_selectedFiles.isEmpty) {
      if (widget.folderOnly) {
        try {
          final path = await FilePicker.platform.getDirectoryPath();
          if (path != null && mounted) {
            setState(() {
              _selectedFiles = [
                PlatformFile(name: p.basename(path), path: path, size: 0),
              ];
            });
          }
        } on Exception {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Could not open folder picker')),
            );
          }
        }
      } else {
        await _pickFiles();
      }

      if (!mounted || _selectedFiles.isEmpty) {
        // User canceled picking files, just return
        return;
      }
    }

    if (!widget.manualOnly && _receiver == null && _nearbyPeer == null) {
      final lan = LanPresence.instance;
      final paired =
          lan.devices.where((peer) => lan.isPaired(peer.id)).toList();
      if (paired.isNotEmpty) {
        final destination = await showDialog<({LanPeer? peer})>(
          context: context,
          builder:
              (context) => SimpleDialog(
                title: const Text('Choose a receiver'),
                children: [
                  for (final peer in paired)
                    SimpleDialogOption(
                      onPressed: () => Navigator.pop(context, (peer: peer)),
                      child: Text(
                        '${peer.name} · ${peer.platformLabel} · '
                        '${lan.isOnline(peer.id) ? 'Online' : 'Offline'}',
                      ),
                    ),
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(context, (peer: null)),
                    child: const Text('Scan QR or enter receiver manually'),
                  ),
                ],
              ),
        );
        if (!mounted || destination == null) return;
        setState(() => _nearbyPeer = destination.peer);
      }
    }

    if (_receiver == null && _nearbyPeer == null) {
      final scannedIp = await Navigator.push<Uri>(
        context,
        MaterialPageRoute(builder: (_) => const QrScannerPage()),
      );

      if (!mounted) return;
      if (scannedIp != null) {
        setState(() {
          _receiver = scannedIp;
        });
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Receiver QR scan cancelled')),
        );
        return;
      }
    }

    await _sendFiles();
  }

  Future<void> _pickFiles() async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      withData: false,
      type: FileType.any,
    );

    if (mounted && result != null) {
      setState(() {
        _selectedFiles = result.files;
        _uploadProgress.clear();
      });
    }
  }

  Future<void> _sendFiles() async {
    if (_isSending ||
        (_receiver == null && _nearbyPeer == null) ||
        _selectedFiles.isEmpty) {
      return;
    }

    setState(() {
      _isSending = true;
      _directShareStarted = widget.directShare;
      _uploadProgress = {
        for (final file in _selectedFiles)
          if (_sentSharedPaths.contains(file.path)) file.path!: 1.0,
      };
    });

    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 10),
        followRedirects: false,
      ),
    );
    final cancellation = _sendCancellation = CancelToken();
    final sent = <String>[];

    try {
      for (final file in _selectedFiles) {
        final filePath = file.path;
        if (filePath == null) throw StateError('File unavailable');
        if (_sentSharedPaths.contains(filePath)) continue;

        final fileName = file.name;

        final formData =
            widget.folderOnly
                ? await _folderBody(filePath, fileName, cancellation)
                : FormData.fromMap({
                  'file': await MultipartFile.fromFile(
                    filePath,
                    filename: fileName,
                  ),
                });

        final peer = _nearbyPeer;
        final destination =
            peer == null
                ? null
                : await LanPresence.instance.prepareUpload(peer, cancellation);
        final uploadUrl =
            destination?.url ??
            _receiver!.replace(path: '${_receiver!.path}/upload');
        await dio.post(
          (widget.folderOnly
                  ? uploadUrl.replace(path: '/lan/folder')
                  : uploadUrl)
              .toString(),
          options: Options(
            headers: {
              ...?destination?.headers,
              if (widget.folderOnly)
                'x-ezshare-folder': base64Url.encode(utf8.encode(fileName)),
            },
          ),
          cancelToken: cancellation,
          data: formData,
          onSendProgress: (sent, total) {
            if (!mounted) return;
            double progress = total != 0 ? sent / total : 0;
            setState(() {
              _uploadProgress[filePath] = progress;
            });
          },
        );

        sent.add(fileName);
        if (!mounted) return;
        setState(() {
          _uploadProgress[filePath] = 1.0;
          if (_isNearbyShare) _sentSharedPaths.add(filePath);
        });
      }

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            widget.folderOnly ? 'Folder sent' : 'All files sent successfully!',
          ),
        ),
      );
      if (_isNearbyShare) setState(() => _sharedFilesSent = true);
    } catch (error) {
      if (mounted) {
        final message = error is DioException ? error.response?.data : null;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              widget.folderOnly &&
                      error is DioException &&
                      error.response?.statusCode == 404
                  ? 'Update EZShare on the receiving device to transfer folders.'
                  : message is String && message.isNotEmpty
                  ? message
                  : error is StateError
                  ? error.message
                  : 'Could not send files',
            ),
          ),
        );
      }
    } finally {
      unawaited(TransferNotifications.sent(sent));
      dio.close();
      _sendCancellation = null;
      if (mounted) setState(() => _isSending = false);
    }
  }

  Future<FormData> _folderBody(
    String path,
    String name,
    CancelToken cancellation,
  ) async {
    if (!isFolderComponent(name)) throw StateError('Unsupported folder name');
    final form = FormData();
    form.fields.add(const MapEntry('root', ''));
    await for (final entry in Directory(
      path,
    ).list(recursive: true, followLinks: false)) {
      if (cancellation.isCancelled) throw cancellation.cancelError!;
      final components = p.split(p.relative(entry.path, from: path));
      if (components.length > 128 || !components.every(isFolderComponent)) {
        throw StateError('Folder contains an unsupported name');
      }
      final encoded = base64Url.encode(utf8.encode(components.join('/')));
      if (encoded.length > 8192) throw StateError('Folder nesting is too deep');
      if (entry is Directory) {
        form.files.add(
          MapEntry(
            'directory',
            MultipartFile.fromBytes(const [], filename: encoded),
          ),
        );
      } else if (entry is File) {
        form.files.add(
          MapEntry(
            'file',
            await MultipartFile.fromFile(entry.path, filename: encoded),
          ),
        );
      } else {
        throw StateError('Linked files and folders cannot be transferred');
      }
    }
    return form;
  }

  Widget _buildUploadProgress(String? path) {
    final progress = _uploadProgress[path] ?? 0.0;
    return LinearProgressIndicator(
      value: progress,
      color: progress == 1 ? Colors.green : Colors.orange,
      backgroundColor: Colors.grey[800],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.folderOnly
              ? 'Send folder'
              : _isNearbyShare
              ? 'Send to Nearby'
              : 'Send Files',
        ),
        backgroundColor: Colors.black,
        foregroundColor: const Color(0xFFed8627),
        actions: [
          if (!_isSending && !_isNearbyShare)
            IconButton(
              icon: const Icon(Icons.refresh),
              onPressed: () {
                // Reset and restart flow
                setState(() {
                  _receiver = null;
                  _nearbyPeer = widget.nearbyPeer;
                  _selectedFiles.clear();
                  _uploadProgress.clear();
                });
                _startFlow();
              },
            ),
        ],
      ),
      backgroundColor: Colors.black,
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            if (widget.folderOnly && _selectedFiles.isEmpty && !_isSending)
              TextButton(
                onPressed: _startFlow,
                child: const Text('Choose folder'),
              ),
            if (_isNearbyShare &&
                !widget.directShare &&
                !_isSending &&
                !_sharedFilesSent)
              _nearbyShareRecipients(),
            if (_directShareStarted &&
                !_isSending &&
                !_sharedFilesSent &&
                _selectedFiles.isNotEmpty)
              FilledButton(onPressed: _sendFiles, child: const Text('Retry')),
            if (_receiver != null || _nearbyPeer != null)
              Text(
                'Receiver: ${_nearbyPeer?.name ?? _receiver!.authority}',
                style: const TextStyle(
                  color: Color(0xFFed8627),
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
            const SizedBox(height: 20),
            Expanded(
              child:
                  _selectedFiles.isEmpty
                      ? Center(
                        child: Text(
                          _isSending
                              ? 'Sending files...'
                              : widget.directShare
                              ? 'Could not open the shared files'
                              : 'No files selected',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 16,
                          ),
                        ),
                      )
                      : ListView.builder(
                        itemCount: _selectedFiles.length,
                        itemBuilder: (context, index) {
                          final file = _selectedFiles[index];
                          return ListTile(
                            leading: Icon(
                              widget.folderOnly
                                  ? Icons.folder
                                  : Icons.insert_drive_file,
                              color: Color(0xFFed8627),
                            ),
                            title: Text(
                              file.name,
                              style: const TextStyle(color: Colors.white),
                            ),
                            subtitle:
                                _uploadProgress.containsKey(file.path)
                                    ? _buildUploadProgress(file.path)
                                    : null,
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

class QrScannerPage extends StatefulWidget {
  const QrScannerPage({super.key});

  @override
  State<QrScannerPage> createState() => _QrScannerPageState();
}

class _QrScannerPageState extends State<QrScannerPage> {
  final MobileScannerController controller = MobileScannerController();
  bool _scanned = false;

  Future<void> _pairWithCode() async {
    final receiver = await showDialog<Uri>(
      context: context,
      builder: (_) => const _PairingDialog(),
    );
    if (!mounted || _scanned || receiver == null) return;
    _scanned = true;
    Navigator.pop(context, receiver);
  }

  Future<void> _showManualLinkDialog() async {
    final formKey = GlobalKey<FormState>();
    String input = '';
    final result = await showDialog<Uri>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: const Text('Enter receiver link'),
            content: Form(
              key: formKey,
              child: TextFormField(
                keyboardType: TextInputType.url,
                onChanged: (value) => input = value,
                validator:
                    (value) =>
                        parseSharingLink(value ?? '', defaultPort: 8080) == null
                            ? 'Enter a valid receiver link'
                            : null,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              ElevatedButton(
                onPressed: () {
                  if (formKey.currentState!.validate()) {
                    Navigator.pop(
                      context,
                      parseSharingLink(input, defaultPort: 8080),
                    );
                  }
                },
                child: const Text('Connect'),
              ),
            ],
          ),
    );
    if (!mounted || _scanned || result == null) return;
    _scanned = true;
    Navigator.pop(context, result);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Connect to Receiver'),
        backgroundColor: Colors.black,
        foregroundColor: const Color(0xFFed8627),
        actions: [
          IconButton(
            icon: const Icon(Icons.edit),
            tooltip: 'Enter receiver link',
            onPressed: _showManualLinkDialog,
          ),
        ],
      ),
      backgroundColor: Colors.black,
      bottomNavigationBar: SafeArea(
        child: TextButton.icon(
          onPressed: _pairWithCode,
          icon: const Icon(Icons.pin),
          label: const Text('Pair with code'),
        ),
      ),
      body: MobileScanner(
        controller: controller,
        onDetect: (capture) {
          if (_scanned || ModalRoute.of(context)?.isCurrent != true) return;
          for (final barcode in capture.barcodes) {
            final link = parseSharingLink(
              barcode.rawValue ?? '',
              defaultPort: 8080,
            );
            if (link == null) continue;
            _scanned = true;
            Navigator.pop(context, link);
            break;
          }
        },
      ),
    );
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }
}

class _PairingDialog extends StatefulWidget {
  const _PairingDialog();

  @override
  State<_PairingDialog> createState() => _PairingDialogState();
}

class _PairingDialogState extends State<_PairingDialog> {
  final _address = TextEditingController();
  final _code = TextEditingController();
  final _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 5),
      receiveTimeout: const Duration(seconds: 5),
      followRedirects: false,
      responseType: ResponseType.plain,
    ),
  );
  bool _pairing = false;
  String? _error;

  Future<void> _pair() async {
    final address = parseSharingLink(_address.text, defaultPort: 0);
    final code = _code.text.trim();
    if (address == null ||
        address.port < 1 ||
        address.port > 65535 ||
        address.path.isNotEmpty ||
        !RegExp(r'^\d{6}$').hasMatch(code)) {
      setState(
        () =>
            _error =
                'Enter the receiver address with its port and the six-digit code.',
      );
      return;
    }
    setState(() {
      _pairing = true;
      _error = null;
    });
    try {
      final response = await _dio.post<String>(
        address.replace(path: '/pair').toString(),
        options: Options(headers: {'x-ezshare-pairing-code': code}),
      );
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      final key = response.data;
      if (key != null && RegExp(r'^[A-Za-z0-9_-]{32}$').hasMatch(key)) {
        Navigator.pop(context, address.replace(path: '/$key'));
        return;
      }
      setState(() => _error = 'The receiver returned an invalid response.');
    } on DioException catch (error) {
      if (!mounted) return;
      setState(() {
        _error = switch (error.response?.statusCode) {
          403 => 'Incorrect code. Check the code shown on the receiver.',
          429 => 'Pairing is locked. Generate a new code on the receiver.',
          404 => 'This receiver may require a QR code or receiver link.',
          _ => 'Could not reach the receiver. Check the address and Wi-Fi.',
        };
      });
    }
    if (mounted) setState(() => _pairing = false);
  }

  @override
  void dispose() {
    _dio.close(force: true);
    _address.dispose();
    _code.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: const Text('Pair with code'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('Open Receive Files on the other device.'),
          TextField(
            controller: _address,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(labelText: 'Receiver address'),
          ),
          TextField(
            controller: _code,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'Pairing code'),
          ),
          if (_error != null) Text(_error!),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _pairing ? null : _pair,
          child: Text(_pairing ? 'Pairing…' : 'Pair'),
        ),
      ],
    );
  }
}
