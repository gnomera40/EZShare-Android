import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../services/cached_share.dart';
import '../services/qr_file_share.dart';

class QrSharePage extends StatefulWidget {
  const QrSharePage({super.key, required this.paths});

  final List<String> paths;

  @override
  State<QrSharePage> createState() => _QrSharePageState();
}

class _QrSharePageState extends State<QrSharePage> {
  late final Future<QrFileShare?> _startup;
  Future<void>? _cleanup;
  Uri? _url;
  bool _preparing = true;

  @override
  void initState() {
    super.initState();
    _startup = _start();
  }

  Future<QrFileShare?> _start() async {
    try {
      if (widget.paths.isEmpty) {
        _showError('No shared files could be opened');
        return null;
      }
      final wifi = await NetworkInfo().getWifiIP();
      final address = wifi == null ? null : InternetAddress.tryParse(wifi);
      if (!mounted) return null;
      if (address == null || address.type != InternetAddressType.IPv4) {
        _showError('Connect to Wi-Fi to share files by QR code');
        return null;
      }
      final temporaryDirectory = await getTemporaryDirectory();
      if (!mounted) return null;
      final share = await QrFileShare.open(
        widget.paths,
        address,
        temporaryDirectory: temporaryDirectory,
      );
      if (mounted) setState(() => _url = share.url);
      return share;
    } catch (_) {
      _showError('Could not start QR sharing');
      return null;
    } finally {
      if (mounted) setState(() => _preparing = false);
    }
  }

  void _showError(String message) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    });
  }

  Future<void> _close(Future<QrFileShare?> startup, List<String> paths) async {
    try {
      final share = await startup;
      await share?.close();
    } finally {
      await deleteCachedShare(paths);
    }
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  void _stop() => unawaited(_cleanup ??= _close(_startup, widget.paths));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        minimum: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final size = math.min(
                    360.0,
                    math.min(constraints.maxWidth, constraints.maxHeight),
                  );
                  return Center(
                    child:
                        _url != null
                            ? ClipRRect(
                              borderRadius: BorderRadius.circular(20),
                              child: QrImageView(
                                data: _url.toString(),
                                size: size,
                                padding: const EdgeInsets.all(20),
                                backgroundColor: Colors.white,
                              ),
                            )
                            : _preparing
                            ? const CircularProgressIndicator()
                            : null,
                  );
                },
              ),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(54),
              ),
              onPressed: () {
                _stop();
                Navigator.pop(context);
              },
              child: const Text('FINISH'),
            ),
          ],
        ),
      ),
    );
  }
}
