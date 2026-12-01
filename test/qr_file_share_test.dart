import 'dart:io';

import 'package:archive/archive.dart';
import 'package:ezshare/services/qr_file_share.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  late http.Client client;
  final shares = <QrFileShare>[];

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('ezshare-qr-test-');
    client = http.Client();
  });

  tearDown(() async {
    client.close();
    for (final share in shares) {
      await share.close();
    }
    shares.clear();
    await temp.delete(recursive: true);
  });

  Future<QrFileShare> start(List<File> files) async {
    final share = await QrFileShare.open(
      files.map((file) => file.path).toList(),
      InternetAddress.loopbackIPv4,
      temporaryDirectory: temp,
    );
    shares.add(share);
    return share;
  }

  test('a QR URL downloads only the selected file as an attachment', () async {
    final selected = await File(
      p.join(temp.path, "café's photo.jpg"),
    ).writeAsBytes([1, 2, 3, 4]);
    await File(p.join(temp.path, 'private.txt')).writeAsString('private');
    final share = await start([selected]);

    final response = await client.get(share.url);
    expect(response.statusCode, 200);
    expect(response.bodyBytes, [1, 2, 3, 4]);
    expect(
      response.headers['content-disposition'],
      "attachment; filename*=UTF-8''caf%C3%A9%27s%20photo.jpg",
    );
    expect((await client.head(share.url)).headers['content-length'], '4');
    expect(
      (await client.get(share.url.replace(path: '/private.txt'))).statusCode,
      404,
    );
    expect((await client.post(share.url)).statusCode, 405);

    shares.remove(share);
    await share.close();
    await expectLater(
      client.get(share.url),
      throwsA(isA<http.ClientException>()),
    );
  });

  test(
    'multiple selected files download in one ZIP with unique names',
    () async {
      final nested = await Directory(p.join(temp.path, 'other')).create();
      final first = await File(
        p.join(temp.path, 'photo.jpg'),
      ).writeAsBytes([1, 2]);
      final second = await File(
        p.join(nested.path, 'photo.jpg'),
      ).writeAsBytes([3, 4]);
      final share = await start([first, second]);

      final response = await client.get(share.url);
      expect(response.statusCode, 200);
      expect(
        response.headers['content-disposition'],
        contains('EZShare%20files.zip'),
      );
      final zip = ZipDecoder().decodeBytes(response.bodyBytes);
      expect(zip.files.map((file) => file.name), [
        'photo.jpg',
        'photo (2).jpg',
      ]);
      expect(zip.files.map((file) => file.content), [
        [1, 2],
        [3, 4],
      ]);
    },
  );
}
