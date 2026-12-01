import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:ezshare/services/transfer_directory.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:dio/dio.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

class SendPage extends StatefulWidget {
  final List<SharedMediaFile>? initialSharedFiles;

  const SendPage({super.key, this.initialSharedFiles});

  @override
  State<SendPage> createState() => _SendPageState();
}

class _SendPageState extends State<SendPage> {
  Uri? _receiver;
  CancelToken? _sendCancellation;
  List<PlatformFile> _selectedFiles = [];
  bool _isSending = false;
  Map<String, double> _uploadProgress = {};

  @override
  void initState() {
    super.initState();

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
    super.dispose();
  }

  Future<void> _startFlow() async {
    // Only pick files if we have none from share intent
    if (_selectedFiles.isEmpty) {
      await _pickFiles();

      if (!mounted || _selectedFiles.isEmpty) {
        // User canceled picking files, just return
        return;
      }
    }

    // If no receiver IP yet, go to QR scan
    if (_receiver == null) {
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
    if (_receiver == null || _selectedFiles.isEmpty) {
      return;
    }

    setState(() {
      _isSending = true;
      _uploadProgress = {};
    });

    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 10),
        followRedirects: false,
      ),
    );
    final cancellation = _sendCancellation = CancelToken();

    try {
      for (final file in _selectedFiles) {
        final filePath = file.path;
        if (filePath == null) throw StateError('File unavailable');

        final fileName = file.name;

        final formData = FormData.fromMap({
          'file': await MultipartFile.fromFile(filePath, filename: fileName),
        });

        await dio.post(
          _receiver!.replace(path: '${_receiver!.path}/upload').toString(),
          cancelToken: cancellation,
          data: formData,
          onSendProgress: (sent, total) {
            if (!mounted) return;
            double progress = total != 0 ? sent / total : 0;
            setState(() {
              _uploadProgress[fileName] = progress;
            });
          },
        );

        if (!mounted) return;
        setState(() {
          _uploadProgress[fileName] = 1.0;
        });
      }

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('All files sent successfully!')),
      );
    } catch (error) {
      if (mounted) {
        final message = error is DioException ? error.response?.data : null;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(message is String ? message : 'Could not send files'),
          ),
        );
      }
    } finally {
      dio.close();
      _sendCancellation = null;
      if (mounted) setState(() => _isSending = false);
    }
  }

  Widget _buildUploadProgress(String fileName) {
    final progress = _uploadProgress[fileName] ?? 0.0;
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
        title: const Text('Send Files'),
        backgroundColor: Colors.black,
        foregroundColor: const Color(0xFFed8627),
        actions: [
          if (!_isSending)
            IconButton(
              icon: const Icon(Icons.refresh),
              onPressed: () {
                // Reset and restart flow
                setState(() {
                  _receiver = null;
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
            if (_receiver != null)
              Text(
                'Receiver: ${_receiver!.authority}',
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
                          _isSending ? 'Sending files...' : 'No files selected',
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
                            leading: const Icon(
                              Icons.insert_drive_file,
                              color: Color(0xFFed8627),
                            ),
                            title: Text(
                              file.name,
                              style: const TextStyle(color: Colors.white),
                            ),
                            subtitle:
                                _uploadProgress.containsKey(file.name)
                                    ? _buildUploadProgress(file.name)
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
        title: const Text('Scan Receiver QR'),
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
