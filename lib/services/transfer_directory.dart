import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shelf/shelf.dart';

String createSessionKey() {
  final random = Random.secure();
  return base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
}

Handler requireSessionKey(String key, Handler handler) {
  return (request) {
    if (request.url.path == key) {
      return Response(307, headers: {'location': '/$key/'});
    }
    if (!request.url.path.startsWith('$key/')) {
      return Response.notFound('Invalid or expired sharing link');
    }
    return handler(request.change(path: '$key/'));
  };
}

Uri? parseSharingLink(String value, {required int defaultPort}) {
  final input = value.trim();
  final uri = Uri.tryParse(input.contains('://') ? input : 'http://$input');
  if (uri == null ||
      !['http', 'https'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    return null;
  }
  final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
  return uri.replace(port: uri.hasPort ? uri.port : defaultPort, path: path);
}

bool _isStagingName(String name) {
  final lower = name.toLowerCase();
  return lower.startsWith('.ezshare-upload-') ||
      lower.startsWith('.ezshare-download-');
}

bool isTransferFilename(String name) {
  if (name.isEmpty ||
      name == '.' ||
      name == '..' ||
      _isStagingName(name) ||
      RegExp(r'[\\/:\x00-\x1f]').hasMatch(name) ||
      name.endsWith('.') ||
      name.endsWith(' ')) {
    return false;
  }
  return !Platform.isWindows ||
      (!RegExp(r'[<>"|?*]').hasMatch(name) &&
          !RegExp(
            r'^(?:CON|PRN|AUX|NUL|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3])(?:\.|$)',
            caseSensitive: false,
          ).hasMatch(name));
}

bool isFolderComponent(String name) =>
    isTransferFilename(name) &&
    name.length <= 255 &&
    !RegExp(r'[<>"|?*\x7f]').hasMatch(name) &&
    !RegExp(
      r'^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[1-9¹²³]|LPT[1-9¹²³])(?:[ ]*\.|$)',
      caseSensitive: false,
    ).hasMatch(name);

String? decodeFolderName(String value) {
  if (value.length > 8192) return null;
  try {
    return utf8.decode(base64Url.decode(value));
  } on FormatException {
    return null;
  }
}

class TransferDirectory {
  TransferDirectory._(this.root);

  final String root;
  static final Set<String> _pending = {};

  static Future<TransferDirectory> openInbox() async {
    final documents = await getApplicationDocumentsDirectory();
    var directory = Directory(p.join(documents.path, 'EZShareReceived'));
    if (Platform.isAndroid) {
      final shared = Directory('/storage/emulated/0/EZShareReceived');
      try {
        await shared.create(recursive: true);
        directory = shared;
      } on FileSystemException {
        // Fall back to app storage when shared storage is unavailable.
      }
    }
    await directory.create(recursive: true);
    return open(directory.path);
  }

  static Future<TransferDirectory> open(String path) async {
    final directory = Directory(path);
    if (!await directory.exists()) {
      throw FileSystemException('Share directory unavailable', path);
    }
    final root = await directory.resolveSymbolicLinks();
    return TransferDirectory._(root);
  }

  Future<String?> resolve(String relativePath) async {
    final segments = relativePath.split('/');
    if (segments.any(
      (part) =>
          part == '..' ||
          part.contains(r'\') ||
          part.contains(':') ||
          part.contains('\u0000') ||
          _isStagingName(part),
    )) {
      return null;
    }
    var path = root;
    for (final segment in segments.where(
      (part) => part.isNotEmpty && part != '.',
    )) {
      path = p.join(path, segment);
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.link) {
        return null;
      }
    }
    try {
      final resolved = await File(path).resolveSymbolicLinks();
      return resolved == root || p.isWithin(root, resolved) ? resolved : null;
    } on FileSystemException {
      return null;
    }
  }

  Stream<FileSystemEntity> entries(Directory directory) => directory
      .list(followLinks: false)
      .where(
        (entry) => entry is! Link && !_isStagingName(p.basename(entry.path)),
      );

  Future<String> createSenderFolder(String sender) async {
    var name = sender
        .replaceAll(RegExp(r'[\\/:<>"|?*\x00-\x1f\x7f]'), '_')
        .replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
    if (!isTransferFilename(name)) {
      name = 'Sender ${name.isEmpty ? 'Unknown' : name}';
    }
    final directory = Directory(p.join(root, name));
    try {
      await directory.create();
    } on FileSystemException {
      if (!await directory.exists()) rethrow;
    }
    if (await resolve(name) == null) {
      throw FileSystemException('Sender folder unavailable', directory.path);
    }
    return name;
  }

  Future<Response> upload(
    Request request, {
    String path = '',
    void Function(int bytes)? onBytes,
    void Function(String name, int? total)? onStarted,
    void Function(String name, int bytes, int? total)? onProgress,
    void Function(String name, bool completed)? onFinished,
    String? folderName,
    bool renameDuplicates = false,
  }) async {
    final contentType = request.headers[HttpHeaders.contentTypeHeader];
    if (contentType == null) {
      return Response(400, body: 'Expected multipart form data');
    }
    ContentType type;
    try {
      type = ContentType.parse(contentType);
    } on FormatException {
      return Response(400, body: 'Invalid content type');
    }
    final boundary = type.parameters['boundary'];
    if (type.mimeType != 'multipart/form-data' ||
        boundary == null ||
        boundary.isEmpty) {
      return Response(400, body: 'Expected multipart form data');
    }
    final target = await resolve(path);
    if (target == null || !await Directory(target).exists()) {
      return Response(404, body: 'Upload directory unavailable');
    }

    // The MIME parser reports malformed endings on its outer stream while a
    // consumer may still be waiting for the active part to finish.
    final parts = StreamController<MimeMultipart>();
    var invalid = false;
    void Function()? abortPart;
    void fail(Object error, StackTrace stack) {
      if (invalid) return;
      invalid = true;
      abortPart?.call();
      parts.addError(const FormatException('Invalid multipart request'), stack);
      unawaited(parts.close());
    }

    late final StreamSubscription<MimeMultipart> parser;
    parser =
        runZonedGuarded(
          () => MimeMultipartTransformer(boundary)
              .bind(
                folderName == null
                    ? request.read()
                    : request.read().timeout(const Duration(seconds: 30)),
              )
              .listen(
                (part) {
                  // Backpressure belongs to the parser so its body stream can
                  // still deliver completion when the last part is consumed.
                  parser.pause();
                  parts.add(part);
                },
                onError: fail,
                onDone: () {
                  if (!invalid) unawaited(parts.close());
                },
              ),
          fail,
        )!;

    Stream<List<int>> readPart(MimeMultipart part) {
      late StreamSubscription<List<int>> subscription;
      final chunks = StreamController<List<int>>(
        onPause: () => subscription.pause(),
        onResume: () => subscription.resume(),
        onCancel: () => subscription.cancel(),
      );
      chunks.onListen = () {
        subscription = part.listen(
          chunks.add,
          onError: chunks.addError,
          onDone: () {
            abortPart = null;
            unawaited(chunks.close());
          },
        );
        abortPart = () {
          chunks.addError(
            const FormatException('Incomplete multipart request'),
          );
          unawaited(chunks.close());
        };
        parser.resume();
        if (invalid) abortPart?.call();
      };
      return chunks.stream;
    }

    Directory? tree;
    var saved = 0;
    var rootSeen = false;
    var folderBytes = 0;
    var folderPublished = false;
    try {
      if (folderName != null) {
        if (!isFolderComponent(folderName)) {
          return Response(400, body: 'Invalid folder name');
        }
        tree = await Directory(target).createTemp('.ezshare-upload-');
        onStarted?.call(folderName, request.contentLength);
      }
      await for (final part in parts.stream) {
        final disposition = part.headers['content-disposition'] ?? '';
        final name = RegExp(
          r'(?:^|;\s*)filename="([^"]*)"',
        ).firstMatch(disposition)?.group(1);
        if (tree != null) {
          final field = RegExp(
            r'(?:^|;\s*)name="([^"]*)"',
          ).firstMatch(disposition)?.group(1);
          if (!rootSeen) {
            if (field != 'root' ||
                !await readPart(part).every((chunk) => chunk.isEmpty)) {
              return Response(400, body: 'Invalid folder transfer');
            }
            rootSeen = true;
            continue;
          }
          final relative = name == null ? null : decodeFolderName(name);
          final components = relative?.split('/');
          if (components == null ||
              components.length > 128 ||
              !components.every(isFolderComponent)) {
            return Response(400, body: 'Invalid folder path');
          }
          final destination = p.joinAll([tree.path, ...components]);
          if (field == 'directory') {
            await Directory(destination).create(recursive: true);
            if (!await readPart(part).every((chunk) => chunk.isEmpty)) {
              return Response(400, body: 'Invalid directory entry');
            }
          } else if (field == 'file') {
            final file = File(destination);
            await file.parent.create(recursive: true);
            await file.create(exclusive: true);
            final output = await file.open(mode: FileMode.write);
            try {
              await for (final chunk in readPart(part)) {
                await output.writeFrom(chunk);
                folderBytes += chunk.length;
                onProgress?.call(
                  folderName!,
                  folderBytes,
                  request.contentLength,
                );
              }
              await output.flush();
            } finally {
              await output.close();
            }
          } else {
            return Response(400, body: 'Invalid folder entry');
          }
          continue;
        }
        if (name == null || name.isEmpty) {
          await readPart(part).drain<void>();
          continue;
        }
        if (!isTransferFilename(name)) {
          return Response(400, body: 'Invalid filename');
        }

        var savedName = name;
        var destination = p.join(target, savedName);
        var reservation =
            Platform.isLinux ? destination : destination.toLowerCase();
        if (renameDuplicates) {
          for (
            var copy = 2;
            _pending.contains(reservation) ||
                FileSystemEntity.typeSync(destination, followLinks: false) !=
                    FileSystemEntityType.notFound;
            copy++
          ) {
            if (copy > 1000) {
              return Response(
                409,
                body: 'Could not find an available filename',
              );
            }
            final extension = p.extension(name);
            final suffix = ' ($copy)$extension';
            var stem = p.basenameWithoutExtension(name);
            while (stem.isNotEmpty &&
                utf8.encode(stem).length + utf8.encode(suffix).length > 255) {
              stem = String.fromCharCodes(
                stem.runes.take(stem.runes.length - 1),
              );
            }
            if (stem.isEmpty) {
              return Response(
                409,
                body: 'Could not find an available filename',
              );
            }
            savedName = '$stem$suffix';
            destination = p.join(target, savedName);
            reservation =
                Platform.isLinux ? destination : destination.toLowerCase();
          }
        }
        if (!_pending.add(reservation)) {
          return Response(409, body: 'A file with that name is being uploaded');
        }
        Directory? staging;
        var completed = false;
        var started = false;
        try {
          if (await FileSystemEntity.type(destination, followLinks: false) !=
              FileSystemEntityType.notFound) {
            return Response(409, body: 'A file with that name already exists');
          }
          staging = await Directory(target).createTemp('.ezshare-upload-');
          final temporary = File(p.join(staging.path, 'data'));
          final output = await temporary.open(mode: FileMode.write);
          final total = int.tryParse(
            part.headers['content-length'] ??
                request.headers[HttpHeaders.contentLengthHeader] ??
                '',
          );
          var bytes = 0;
          started = true;
          try {
            onStarted?.call(savedName, total);
            await for (final chunk in readPart(part)) {
              await output.writeFrom(chunk);
              bytes += chunk.length;
              onBytes?.call(chunk.length);
              onProgress?.call(savedName, bytes, total);
            }
            await output.flush();
          } finally {
            await output.close();
          }
          if (await resolve(path) != target ||
              await FileSystemEntity.type(destination, followLinks: false) !=
                  FileSystemEntityType.notFound) {
            return Response(409, body: 'Upload destination changed');
          }
          await temporary.rename(destination);
          completed = true;
          saved++;
        } finally {
          try {
            await staging?.delete(recursive: true);
          } finally {
            _pending.remove(reservation);
            if (started) onFinished?.call(savedName, completed);
          }
        }
      }
      if (tree != null && folderName != null) {
        if (!rootSeen || await resolve(path) != target) {
          return Response(409, body: 'Folder destination changed');
        }
        for (var copy = 1; copy <= 1000; copy++) {
          final suffix = copy == 1 ? '' : ' ($copy)';
          // Leave room for the suffix without splitting a UTF-8 character.
          var stem = folderName;
          while (utf8.encode(stem).length + suffix.length > 255) {
            stem = String.fromCharCodes(stem.runes.take(stem.runes.length - 1));
          }
          final name = '$stem$suffix';
          final destination = p.join(target, name);
          if (FileSystemEntity.typeSync(destination, followLinks: false) !=
              FileSystemEntityType.notFound) {
            continue;
          }
          tree.renameSync(destination);
          folderPublished = true;
          return Response.ok('Folder received');
        }
        return Response(409, body: 'Could not find an available folder name');
      }
    } on FormatException {
      return Response(400, body: 'Invalid or incomplete upload');
    } on FileSystemException {
      return Response.internalServerError(body: 'Could not save upload');
    } on IOException {
      return Response(400, body: 'Upload interrupted');
    } finally {
      await parser.cancel();
      if (tree != null) {
        try {
          if (!folderPublished) await tree.delete(recursive: true);
        } finally {
          onFinished?.call(folderName!, folderPublished);
        }
      }
    }
    return saved == 0
        ? Response(400, body: 'No files received')
        : Response.ok('Saved $saved file(s)');
  }
}
