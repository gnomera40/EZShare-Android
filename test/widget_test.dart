import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ezshare/server.dart';
import 'package:ezshare/services/transfer_directory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

void main() {
  final realHttp = HttpClient();
  TestWidgetsFlutterBinding.ensureInitialized();
  final client = IOClient(realHttp);
  tearDownAll(client.close);

  late Directory temp;
  late Directory root;
  late TransferDirectory storage;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('ezshare-test-');
    root = await Directory(p.join(temp.path, 'shared')).create();
    storage = await TransferDirectory.open(root.path);
  });

  tearDown(() async => temp.delete(recursive: true));

  test('session links preserve their port and path', () {
    final key = createSessionKey();
    final link = parseSharingLink(
      'http://127.0.0.1:12345/$key/',
      defaultPort: 8080,
    );
    expect(link?.path, '/$key');
    expect(link?.port, 12345);
    expect(parseSharingLink('', defaultPort: 8080), isNull);
  });

  test('directory resolver only accepts paths within the share', () async {
    final normal = await Directory(p.join(root.path, 'nested')).create();
    expect(
      await storage.resolve('/nested'),
      await normal.resolveSymbolicLinks(),
    );
    expect(await storage.resolve('../'), isNull);
    expect(await storage.resolve('missing'), isNull);
  });

  test('an upload buffered before the inbox opens returns a response', () async {
    final server = await shelf_io.serve(
      (request) async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        return storage.upload(request);
      },
      InternetAddress.loopbackIPv4,
      0,
    );
    try {
      final response = await client
          .post(
            Uri.parse('http://127.0.0.1:${server.port}/upload'),
            headers: {
              'content-type': 'multipart/form-data; boundary=ezsharetest',
              'connection': 'close',
            },
            body:
                '--ezsharetest\r\nContent-Disposition: form-data; name="file"; filename="lan.txt"\r\n\r\nLAN test\n\r\n--ezsharetest--\r\n',
          )
          .timeout(const Duration(seconds: 3));
      expect(response.statusCode, 200);
      expect(
        await File(p.join(root.path, 'lan.txt')).readAsString(),
        'LAN test\n',
      );
    } finally {
      await server.close(force: true);
    }
  });

  test('Nearby uploads preserve multiple files with the same name', () async {
    String part(String data) =>
        '--multiple\r\nContent-Disposition: form-data; name="file"; '
        'filename="photo.jpg"\r\n\r\n$data\r\n';
    final response = await storage.upload(
      Request(
        'POST',
        Uri.parse('http://localhost/lan/upload'),
        headers: {'content-type': 'multipart/form-data; boundary=multiple'},
        body: '${part('first')}${part('second')}--multiple--\r\n',
      ),
      renameDuplicates: true,
    );
    expect(response.statusCode, 200);
    expect(File(p.join(root.path, 'photo.jpg')).readAsStringSync(), 'first');
    expect(
      File(p.join(root.path, 'photo (2).jpg')).readAsStringSync(),
      'second',
    );
  });

  test(
    'folder uploads preserve hierarchy, empty folders and duplicates',
    () async {
      String part(String type, String path, [String data = '']) {
        final encoded = base64Url.encode(utf8.encode(path));
        return '--folder-test\r\nContent-Disposition: form-data; name="$type"; '
            'filename="$encoded"\r\n\r\n$data\r\n';
      }

      Future<Response> upload(String entries) => storage.upload(
        Request(
          'POST',
          Uri.parse('http://localhost/lan/folder'),
          headers: {
            'content-type': 'multipart/form-data; boundary=folder-test',
          },
          body:
              '--folder-test\r\nContent-Disposition: form-data; name="root"\r\n\r\n\r\n'
              '$entries--folder-test--\r\n',
        ),
        folderName: 'Photos.v1',
      );

      for (final folder in ['Photos.v1', 'Photos.v1 (2)']) {
        final response = await upload(
          part('directory', 'nested/empty') +
              part('file', 'nested/photo.txt', 'contents'),
        );
        expect(response.statusCode, 200);
        expect(
          Directory(p.join(root.path, folder, 'nested', 'empty')).existsSync(),
          isTrue,
        );
        expect(
          File(
            p.join(root.path, folder, 'nested', 'photo.txt'),
          ).readAsStringSync(),
          'contents',
        );
      }
      final invalid = await upload(part('file', '../escape.txt', 'invalid'));
      expect(invalid.statusCode, 400);
      expect(File(p.join(root.path, 'escape.txt')).existsSync(), isFalse);
      expect(
        root.listSync().map((item) => p.basename(item.path)),
        unorderedEquals(['Photos.v1', 'Photos.v1 (2)']),
      );
    },
  );

  test(
    'an incomplete upload leaves neither a file nor a staging directory',
    () async {
      final request = Request(
        'POST',
        Uri.parse('http://localhost/upload'),
        headers: {'content-type': 'multipart/form-data; boundary=example'},
        body:
            '--example\r\nContent-Disposition: form-data; name="file"; filename="partial.txt"\r\n\r\npartial',
      );
      final response = await storage.upload(request);
      expect(response.statusCode, 400);
      expect(await root.list().toList(), isEmpty);
    },
  );

  test('streamed uploads reserve their destination until they finish', () async {
    final body = StreamController<List<int>>();
    final wroteFirstChunk = Completer<void>();
    final upload = storage.upload(
      Request(
        'POST',
        Uri.parse('http://localhost/upload'),
        headers: {'content-type': 'multipart/form-data; boundary=example'},
        body: body.stream,
      ),
      onBytes: (_) {
        if (!wroteFirstChunk.isCompleted) wroteFirstChunk.complete();
      },
    );
    body.add(
      utf8.encode(
        '--example\r\nContent-Disposition: form-data; name="file"; filename="stream.txt"\r\n\r\nfirst',
      ),
    );
    try {
      await wroteFirstChunk.future;
      final duplicate = await storage.upload(
        Request(
          'POST',
          Uri.parse('http://localhost/upload'),
          headers: {'content-type': 'multipart/form-data; boundary=example'},
          body:
              '--example\r\nContent-Disposition: form-data; name="file"; filename="stream.txt"\r\n\r\nother\r\n--example--\r\n',
        ),
      );
      expect(duplicate.statusCode, 409);
      expect(await File(p.join(root.path, 'stream.txt')).exists(), isFalse);
      body.add(utf8.encode('second\r\n--example--\r\n'));
    } finally {
      await body.close();
    }
    expect((await upload).statusCode, 200);
    expect(
      await File(p.join(root.path, 'stream.txt')).readAsString(),
      'firstsecond',
    );
  });

  test(
    'Share Server protects each route and saves all files in the selected folder',
    () async {
      SharedPreferences.setMockInitialValues({'username': 'Test share'});
      final key = createSessionKey();
      var uploadBytes = 0;
      var downloadBytes = 0;
      final server = await startFileServer(
        root.path,
        sessionKey: key,
        port: 0,
        onUpload: (count) => uploadBytes += count,
        onDownload: (count) => downloadBytes += count,
      );
      addTearDown(() => server.close(force: true));
      final base = 'http://127.0.0.1:${server.port}';
      final share = '$base/$key';
      expect((await client.get(Uri.parse('$base/info'))).statusCode, 404);
      expect((await client.post(Uri.parse('$base/upload'))).statusCode, 404);
      expect((await client.get(Uri.parse(share))).statusCode, 200);
      expect(
        (await client.get(Uri.parse('$share/info'))).body,
        contains('Test share'),
      );

      final folder = await Directory(p.join(root.path, 'nested #')).create();
      final target = Uri.parse(
        '$share/upload',
      ).replace(queryParameters: {'path': '/nested #'});
      final upload = http.MultipartRequest('POST', target)
        ..files.addAll([
          http.MultipartFile.fromString('files', 'one', filename: 'one.txt'),
          http.MultipartFile.fromString('files', 'two', filename: 'two #.txt'),
        ]);
      final response = await http.Response.fromStream(
        await client.send(upload),
      );
      expect(response.statusCode, 200);
      expect(response.body, 'Saved 2 file(s)');
      expect(uploadBytes, 6);
      expect(await File(p.join(folder.path, 'one.txt')).readAsString(), 'one');

      final url = '$share/files/nested%20%23/two%20%23.txt';
      expect((await client.get(Uri.parse(url))).body, 'two');
      expect(downloadBytes, 3);

      final duplicate = http.MultipartRequest('POST', target)
        ..files.add(
          http.MultipartFile.fromString(
            'files',
            'changed',
            filename: 'one.txt',
          ),
        );
      final duplicateResponse = await http.Response.fromStream(
        await client.send(duplicate),
      );
      expect(duplicateResponse.statusCode, 409);
      expect(await File(p.join(folder.path, 'one.txt')).readAsString(), 'one');
    },
  );
}
