import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import 'transfer_directory.dart';

class QrFileShare {
  QrFileShare._(this._server, this.url, this._archive);

  final HttpServer _server;
  final Uri url;
  final Directory? _archive;

  static Future<QrFileShare> open(
    List<String> paths,
    InternetAddress address, {
    required Directory temporaryDirectory,
  }) async {
    if (paths.isEmpty) throw ArgumentError('No files to share');
    Directory? archive;
    try {
      File file;
      if (paths.length == 1) {
        file = File(paths.single);
      } else {
        archive = await temporaryDirectory.createTemp('ezshare-qr-');
        final zipPath = p.join(archive.path, 'EZShare files.zip');
        await _createArchive(paths, zipPath);
        file = File(zipPath);
      }
      final size = await file.length();
      final name = Uri.encodeComponent(
        p.basename(file.path),
      ).replaceAll("'", '%27');
      final key = createSessionKey();
      final server = await HttpServer.bind(address, 0);
      final session = QrFileShare._(
        server,
        Uri(
          scheme: 'http',
          host: address.address,
          port: server.port,
          path: '/$key',
        ),
        archive,
      );
      server.listen((request) {
        unawaited(_serve(request, session.url.path, file, name, size));
      });
      return session;
    } catch (_) {
      await _deleteArchive(archive);
      rethrow;
    }
  }

  Future<void> close() async {
    try {
      await _server.close(force: true);
    } finally {
      await _deleteArchive(_archive);
    }
  }

  static Future<void> _serve(
    HttpRequest request,
    String path,
    File file,
    String name,
    int size,
  ) async {
    final response = request.response;
    try {
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      if (request.uri.path != path) {
        response.statusCode = HttpStatus.notFound;
      } else if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
      } else {
        response.headers
          ..contentType = ContentType.binary
          ..set('Content-Disposition', "attachment; filename*=UTF-8''$name");
        response.contentLength = size;
        if (request.method == 'GET') await response.addStream(file.openRead());
      }
      await response.close();
    } on IOException {
      // A browser can cancel an in-progress download.
      try {
        (await response.detachSocket(writeHeaders: false)).destroy();
      } on IOException {
        // The browser already closed the connection.
      } on StateError {
        // Headers or the response may already have been sent.
      }
    } on StateError {
      // The session may have already been closed with Finish.
    }
  }

  static Future<void> _deleteArchive(Directory? archive) async {
    try {
      await archive?.delete(recursive: true);
    } on FileSystemException {
      // Cache cleanup can race with platform storage reclamation.
    }
  }
}

void _writeArchive(List<String> paths, String outputPath) {
  final output = OutputFileStream(outputPath);
  final encoder = ZipEncoder()..startEncode(output);
  final used = <String>{};
  try {
    for (final path in paths) {
      final original = p.basename(path);
      final extension = p.extension(original);
      final stem = p.basenameWithoutExtension(original);
      var name = original;
      var copy = 2;
      while (!used.add(name.toLowerCase())) {
        name = '$stem (${copy++})$extension';
      }
      final input = InputFileStream(path);
      try {
        final entry =
            ArchiveFile.stream(name, input)
              ..compression = CompressionType.none
              ..lastModTime =
                  File(path).lastModifiedSync().millisecondsSinceEpoch ~/ 1000;
        encoder.add(entry);
      } finally {
        input.closeSync();
      }
    }
    encoder.endEncode();
  } finally {
    output.closeSync();
  }
}

Future<void> _createArchive(List<String> paths, String outputPath) =>
    Isolate.run(() => _writeArchive(paths, outputPath));
