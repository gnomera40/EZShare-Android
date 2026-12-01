import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'transfer_directory.dart';

class TransferNotifications {
  static const channel = MethodChannel('com.gnomera.ezshare/transfers');

  static Future<bool> openInboxInFiles() async {
    if (!Platform.isAndroid) return false;
    try {
      final inbox = await TransferDirectory.openInbox();
      return await channel.invokeMethod<bool>('openInboxInFiles', {
            'path': inbox.root,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    } on FileSystemException {
      return false;
    }
  }

  static Future<void> sent(List<String> names) async {
    if (names.isEmpty) return;
    final title =
        names.length == 1 ? 'File sent' : '${names.length} files sent';
    final body = names.take(3).join('\n');
    final remaining = names.length - 3;
    await _invoke('show', {
      'title': title,
      'body': remaining > 0 ? '$body\n+$remaining more' : body,
    });
  }

  static Future<void> _invoke(
    String method,
    Map<String, Object> arguments,
  ) async {
    if (!Platform.isAndroid) return;
    try {
      await channel.invokeMethod<void>(method, arguments);
    } on PlatformException {
      // Transfer completion is independent of notification delivery.
    } on MissingPluginException {
      // The native bridge is available in the Android app.
    }
  }
}

/// One instance per incoming multipart upload.
class IncomingTransferNotifications {
  static int _nextId = 0;
  static final _sessionId = DateTime.now().microsecondsSinceEpoch;
  final _files = <String, _IncomingProgress>{};

  void started(String name, int? total) {
    if (!Platform.isAndroid) return;
    final notice = _IncomingProgress('$_sessionId-${_nextId++}', total);
    _files[name] = notice;
    _show(name, notice, 0);
  }

  void progress(String name, int bytes, int? total) {
    final notice = _files[name];
    if (notice == null || notice.clock.elapsedMilliseconds < 500) return;
    final size = notice.total;
    if (size == null || size <= 0) return;
    final percent = (bytes * 100 ~/ size).clamp(0, 99).toInt();
    if (percent == notice.percent) return;
    _show(name, notice, percent);
  }

  void finished(String name, bool completed) {
    final notice = _files.remove(name);
    if (notice == null) return;
    unawaited(
      TransferNotifications._invoke('finishIncoming', {
        'id': notice.id,
        'name': name,
        'completed': completed,
      }),
    );
  }

  void _show(String name, _IncomingProgress notice, int percent) {
    notice.percent = percent;
    notice.clock.reset();
    unawaited(
      TransferNotifications._invoke('incomingProgress', {
        'id': notice.id,
        'name': name,
        'percent': (notice.total ?? 0) > 0 ? percent : -1,
      }),
    );
  }
}

class _IncomingProgress {
  _IncomingProgress(this.id, this.total);
  final String id;
  final int? total;
  final clock = Stopwatch()..start();
  int percent = 0;
}
