import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart'
    show BaseOptions, CancelToken, Dio, DioException, Options, ResponseType;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

import 'file_receive_service.dart';
import 'transfer_directory.dart';
import 'transfer_notifications.dart';

class LanPeer {
  const LanPeer(this.id, this.name, this.address, this.seen, {this.platform});

  final String id;
  final String name;
  final Uri? address;
  final DateTime seen;
  final String? platform;
  String get platformLabel => switch (platform) {
    'android' => 'Android',
    'windows' => 'Windows',
    _ => 'Unknown platform',
  };
}

class LanPresence extends ChangeNotifier {
  LanPresence._();

  static final instance = LanPresence._();
  static const _port = 45723;
  static const _protocol = 'ezshare-lan-1';
  static const _probe = 'discover';
  static const _pairPrefix = 'lan.peer.';
  static const _peerInfoPrefix = 'lan.peer-info.';
  static final _keyPattern = RegExp(r'^[a-zA-Z0-9_-]{32}$');
  static const _requestLifetime = Duration(seconds: 45);

  final _online = <String, LanPeer>{};
  final _known = <String, LanPeer>{};
  final _paired = <String, ({String name, String key})>{};
  final _used = <String, DateTime>{};
  final _pairing = <String>{};
  SharedPreferences? _prefs;
  HttpServer? _server;
  RawDatagramSocket? _socket;
  Timer? _timer;
  Future<void>? _starting;
  bool _active = false;
  String _id = '';
  String? _code;
  DateTime? _codeExpires;
  int _attempts = 0;
  int _discoveryReplies = 0;
  String? error;

  List<LanPeer> get online =>
      _online.values.toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  Map<String, String> get paired =>
      _paired.map((id, peer) => MapEntry(id, peer.name));
  bool get running => _server != null;
  String? get pairingCode => _code;
  bool isPaired(String id) => _paired.containsKey(id);
  bool isOnline(String id) => _online.containsKey(id);
  Future<LanPeer?> pairedShareTarget(String id) async {
    start();
    await _starting;
    if (!isPaired(id)) return null;
    return devices.where((peer) => peer.id == id).firstOrNull;
  }

  Future<void> _publishShareTargets() async {
    if (!Platform.isAndroid) return;
    try {
      await const MethodChannel(
        'com.gnomera.ezshare/nearby_share',
      ).invokeMethod<void>('setPairedTargets', paired);
    } on PlatformException catch (error) {
      debugPrint('Could not update sharing shortcuts: ${error.message}');
    } on MissingPluginException {
      // The shortcut publisher lives in the Android activity.
    }
  }

  List<LanPeer> get devices => [
    ...online,
    for (final entry in paired.entries)
      if (!isOnline(entry.key))
        _known[entry.key] ??
            LanPeer(
              entry.key,
              entry.value,
              null,
              DateTime.fromMillisecondsSinceEpoch(0),
            ),
  ];

  String? get _platform =>
      Platform.isAndroid
          ? 'android'
          : Platform.isWindows
          ? 'windows'
          : null;
  String? _knownPlatform(Object? value) =>
      value == 'android' || value == 'windows' ? value as String : null;

  void start() {
    _active = true;
    if (_starting != null || running) return;
    _starting = _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    HttpServer? server;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_prefs == null) {
        _id = prefs.getString('lan.id') ?? createSessionKey();
        if (!await prefs.setString('lan.id', _id)) {
          throw StateError('Could not save device identity');
        }
        for (final key in prefs.getKeys().where(
          (k) => k.startsWith(_pairPrefix),
        )) {
          final saved = prefs.getStringList(key);
          if (saved?.length == 2 && _keyPattern.hasMatch(saved![1])) {
            _paired[key.substring(_pairPrefix.length)] = (
              name: saved[0],
              key: saved[1],
            );
            final id = key.substring(_pairPrefix.length);
            final info = prefs.getStringList('$_peerInfoPrefix$id');
            if (info?.length == 2) {
              final uri = Uri.tryParse(info![0]);
              final address =
                  uri != null &&
                          uri.scheme == 'http' &&
                          InternetAddress.tryParse(uri.host)?.type ==
                              InternetAddressType.IPv4 &&
                          uri.hasPort
                      ? uri
                      : null;
              _known[id] = LanPeer(
                id,
                saved[0],
                address,
                DateTime.fromMillisecondsSinceEpoch(0),
                platform: _knownPlatform(info[1]),
              );
            }
          }
        }
        _prefs = prefs;
        unawaited(_publishShareTargets());
      }
      if (!_active) return;
      server = await shelf_io.serve(_handle, InternetAddress.anyIPv4, 0);
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        _port,
        reuseAddress: false,
      );
      if (!_active) {
        socket.close();
        await server.close(force: true);
        return;
      }
      _server = server;
      _socket = socket;
      socket.broadcastEnabled = true;
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        Datagram? packet;
        while ((packet = socket.receive()) != null) {
          _observe(packet!);
        }
      });
      _timer = Timer.periodic(const Duration(seconds: 3), (_) => _announce());
      error = null;
      unawaited(_announce());
    } catch (exception) {
      await server?.close(force: true);
      if (_active) error = 'Could not start nearby discovery. Tap Retry.';
      debugPrint('Could not start nearby discovery: $exception');
    } finally {
      notifyListeners();
    }
  }

  void stop() {
    _active = false;
    _timer?.cancel();
    _socket?.close();
    _socket = null;
    unawaited(_server?.close(force: true));
    _server = null;
    _code = null;
    notifyListeners();
  }

  String get _name {
    final name = _prefs?.getString('username')?.trim() ?? '';
    return name.isEmpty
        ? 'EZShare device'
        : String.fromCharCodes(name.runes.take(48));
  }

  Future<void> _announce() async {
    final socket = _socket;
    final server = _server;
    if (socket == null || server == null) return;
    _discoveryReplies = 0;
    final now = DateTime.now();
    final count = _online.length;
    _online.removeWhere(
      (_, peer) => now.difference(peer.seen) > const Duration(seconds: 10),
    );
    _used.removeWhere((_, expiry) => now.isAfter(expiry));
    final codeExpired = _code != null && now.isAfter(_codeExpires!);
    if (codeExpired) _code = null;
    if (codeExpired || count != _online.length) notifyListeners();

    String? broadcast;
    try {
      broadcast = await NetworkInfo().getWifiBroadcast();
    } catch (_) {
      // Limited broadcast also works on LAN adapters without Wi-Fi metadata.
    }
    if (_socket != socket) return;
    final announcement = _announcement(server.port);
    final platform = _platform;
    final extended =
        platform == null
            ? null
            : _announcement(server.port, platform: platform);
    final probe = utf8.encode(jsonEncode([_protocol, _probe, _id]));
    for (final address in {
      if (broadcast != null) broadcast,
      '255.255.255.255',
    }) {
      try {
        final destination = InternetAddress(address);
        socket.send(announcement, destination, _port);
        if (extended != null) socket.send(extended, destination, _port);
        socket.send(probe, destination, _port);
      } on SocketException {
        // Connectivity can change while the app is open.
      } on ArgumentError {
        // Some adapters return an empty broadcast address.
      }
    }
  }

  List<int> _announcement(int port, {String? platform}) => utf8.encode(
    jsonEncode([_protocol, _id, _name, port, if (platform != null) platform]),
  );

  void _observe(Datagram packet) {
    if (packet.data.length > 512) return;
    try {
      final data = jsonDecode(utf8.decode(packet.data));
      if (data case [
        _protocol,
        _probe,
        String id,
      ] when id != _id && _keyPattern.hasMatch(id)) {
        final socket = _socket;
        final server = _server;
        if (socket != null && server != null && _discoveryReplies < 32) {
          _discoveryReplies++;
          try {
            socket.send(
              _announcement(server.port),
              packet.address,
              packet.port,
            );
            final platform = _platform;
            if (platform != null) {
              socket.send(
                _announcement(server.port, platform: platform),
                packet.address,
                packet.port,
              );
            }
          } on SocketException {
            // The sender may have left the network.
          }
        }
        return;
      }
      if (data is! List || (data.length != 4 && data.length != 5)) return;
      final advertisedPlatform =
          data.length == 5 ? _knownPlatform(data[4]) : null;
      if (data.take(4).toList()
          case [String protocol, String id, String name, int port]
          when protocol == _protocol &&
              id != _id &&
              _keyPattern.hasMatch(id) &&
              name.isNotEmpty &&
              name.runes.length <= 48 &&
              port > 0 &&
              port <= 65535) {
        final address = Uri(
          scheme: 'http',
          host: packet.address.address,
          port: port,
        );
        final previous = _online[id];
        final platform =
            advertisedPlatform ?? previous?.platform ?? _known[id]?.platform;
        final peer = LanPeer(
          id,
          name,
          address,
          DateTime.now(),
          platform: platform,
        );
        _online[id] = peer;
        if (isPaired(id)) _remember(peer);
        if (previous?.name != name ||
            previous?.address != address ||
            previous?.platform != platform) {
          notifyListeners();
        }
      }
    } on FormatException {
      // Ignore traffic from other applications on the discovery port.
    }
  }

  void _remember(LanPeer peer) {
    final previous = _known[peer.id];
    _known[peer.id] = peer;
    if (previous?.address == peer.address &&
        previous?.platform == peer.platform) {
      return;
    }
    unawaited(_writePeerInfo(peer));
  }

  Future<void> _writePeerInfo(LanPeer peer) async {
    try {
      await _prefs!.setStringList('$_peerInfoPrefix${peer.id}', [
        peer.address?.toString() ?? '',
        peer.platform ?? '',
      ]);
    } catch (_) {
      debugPrint('Could not save device discovery information');
    }
  }

  void enablePairing() {
    if (!running) return;
    _code = Random.secure().nextInt(1000000).toString().padLeft(6, '0');
    _codeExpires = DateTime.now().add(const Duration(minutes: 2));
    _attempts = 5;
    notifyListeners();
  }

  Future<void> _savePeer(String id, String name, String key) async {
    if (!await _prefs!.setStringList('$_pairPrefix$id', [name, key])) {
      throw StateError('Could not save pairing');
    }
    _paired[id] = (name: name, key: key);
    unawaited(_publishShareTargets());
    if (_online[id] case final peer?) _remember(peer);
    notifyListeners();
  }

  Future<void> forget(String id) async {
    if (!_pairing.add(id)) throw StateError('Pairing in progress');
    try {
      if (!await _prefs!.remove('$_pairPrefix$id')) {
        throw StateError('Could not remove pairing');
      }
      _paired.remove(id);
      unawaited(_publishShareTargets());
      _known.remove(id);
      await _prefs!.remove('$_peerInfoPrefix$id');
      notifyListeners();
    } finally {
      _pairing.remove(id);
    }
  }

  Future<void> pair(String id, String code) async {
    final peer = _online[id];
    final address = peer?.address;
    if (peer == null || address == null || !_pairing.add(id)) {
      throw StateError('Device unavailable');
    }
    final dio = _controlClient();
    try {
      final response = await dio.post<String>(
        address.replace(path: '/lan/pair').toString(),
        options: Options(
          headers: {
            'x-ezshare-device': _id,
            'x-ezshare-target': id,
            'x-ezshare-name': base64Url.encode(utf8.encode(_name)),
            if (_platform case final platform?) 'x-ezshare-platform': platform,
            'x-ezshare-pairing-code': code,
          },
        ),
      );
      final key = response.data;
      if (key == null || !_keyPattern.hasMatch(key)) {
        throw StateError('Invalid pairing response');
      }
      await _savePeer(id, peer.name, key);
    } finally {
      dio.close(force: true);
      _pairing.remove(id);
    }
  }

  Dio _controlClient({bool quick = false}) => Dio(
    BaseOptions(
      connectTimeout: Duration(milliseconds: quick ? 900 : 4000),
      receiveTimeout: Duration(milliseconds: quick ? 1100 : 5000),
      followRedirects: false,
      responseType: ResponseType.plain,
    ),
  );

  String _proof(
    String key,
    String role,
    String sender,
    String receiver,
    String nonce,
  ) =>
      Hmac(sha256, base64Url.decode(key))
          .convert(utf8.encode('$_protocol/$role/$sender/$receiver/$nonce'))
          .toString();

  bool _matches(String expected, String? actual) {
    if (actual == null || actual.length != expected.length) return false;
    var difference = 0;
    for (var i = 0; i < expected.length; i++) {
      difference |= expected.codeUnitAt(i) ^ actual.codeUnitAt(i);
    }
    return difference == 0;
  }

  Future<({Uri url, Map<String, String> headers})> prepareUpload(
    LanPeer selected,
    CancelToken cancellation,
  ) async {
    final id = selected.id;
    final key = _paired[id]?.key;
    if (key == null) throw StateError('Pair with this device again');
    final elapsed = Stopwatch()..start();
    const timeout = Duration(seconds: 6);
    unawaited(_announce());
    while (elapsed.elapsed < timeout && !cancellation.isCancelled) {
      final address =
          _online[id]?.address ?? _known[id]?.address ?? selected.address;
      if (address != null) {
        final dio = _controlClient(quick: true);
        try {
          return await _verify(
            address,
            id,
            key,
            dio,
            cancellation,
          ).timeout(timeout - elapsed.elapsed);
        } on DioException catch (error) {
          if (cancellation.isCancelled) rethrow;
          if (error.response?.statusCode == 403) {
            throw StateError('Pair with this device again');
          }
        } on TimeoutException {
          break;
        } finally {
          dio.close(force: true);
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    throw StateError(
      'Could not reach ${selected.name}. Check that EZShare is online.',
    );
  }

  Future<({Uri url, Map<String, String> headers})> _verify(
    Uri address,
    String id,
    String key,
    Dio dio,
    CancelToken cancellation,
  ) async {
    final challenge = createSessionKey();
    final headers = {
      'x-ezshare-device': _id,
      'x-ezshare-target': id,
      'x-ezshare-nonce': challenge,
    };
    final response = await dio.post<String>(
      address.replace(path: '/lan/verify').toString(),
      cancelToken: cancellation,
      options: Options(
        headers: {
          ...headers,
          'x-ezshare-proof': _proof(key, 'verify', _id, id, challenge),
        },
      ),
    );
    final parts = response.data?.split('.');
    if (parts == null || parts.length != 2 || !_keyPattern.hasMatch(parts[0])) {
      throw StateError('Invalid receiver response');
    }
    final exchange = '$challenge/${parts[0]}';
    if (!_matches(_proof(key, 'receiver', _id, id, exchange), parts[1])) {
      throw StateError('Could not verify receiver');
    }
    final senderName = base64Url.encode(utf8.encode(_name));
    return (
      url: address.replace(path: '/lan/upload'),
      headers: {
        ...headers,
        'x-ezshare-proof': _proof(key, 'upload', _id, id, exchange),
        'x-ezshare-sender-name': senderName,
        'x-ezshare-sender-name-proof': _proof(
          key,
          'sender-name',
          _id,
          id,
          '$exchange/$senderName',
        ),
      },
    );
  }

  final _challenges = <String, ({String value, DateTime expires})>{};

  Future<Response> _handle(Request request) async {
    if (!_active ||
        request.method != 'POST' ||
        request.headers['x-ezshare-target'] != _id) {
      return Response.notFound('Receiver unavailable');
    }
    final sender = request.headers['x-ezshare-device'] ?? '';
    if (sender == _id || !_keyPattern.hasMatch(sender)) return Response(400);
    if (request.url.path == 'lan/pair') return _acceptPair(request, sender);
    final key = _paired[sender]?.key;
    final nonce = request.headers['x-ezshare-nonce'] ?? '';
    if (key == null) return Response.forbidden('Pair with this device again');
    if (!_keyPattern.hasMatch(nonce)) return Response(400);
    final requestId = '$sender/$nonce';
    final now = DateTime.now();
    if (request.url.path == 'lan/verify') {
      if (!_matches(
        _proof(key, 'verify', sender, _id, nonce),
        request.headers['x-ezshare-proof'],
      )) {
        return Response.forbidden('Pair with this device again');
      }
      _challenges.removeWhere((_, challenge) => now.isAfter(challenge.expires));
      if (_used.containsKey(requestId) || _challenges.length >= 256) {
        return Response(429);
      }
      final value = createSessionKey();
      _challenges[requestId] = (
        value: value,
        expires: now.add(_requestLifetime),
      );
      return Response.ok(
        '$value.${_proof(key, 'receiver', sender, _id, '$nonce/$value')}',
      );
    }
    final folderTransfer = request.url.path == 'lan/folder';
    if (!folderTransfer && request.url.path != 'lan/upload') {
      return Response.notFound('Not found');
    }
    final challenge = _challenges[requestId];
    if (challenge == null ||
        now.isAfter(challenge.expires) ||
        !_matches(
          _proof(key, 'upload', sender, _id, '$nonce/${challenge.value}'),
          request.headers['x-ezshare-proof'],
        )) {
      return Response.forbidden('Transfer authorization failed');
    }
    _challenges.remove(requestId);
    _used[requestId] = challenge.expires;
    try {
      final folderName =
          folderTransfer
              ? decodeFolderName(request.headers['x-ezshare-folder'] ?? '')
              : null;
      if (folderTransfer &&
          (folderName == null || !isFolderComponent(folderName))) {
        return Response(400, body: 'Invalid folder name');
      }
      final storage = await TransferDirectory.openInbox();
      final encodedName = request.headers['x-ezshare-sender-name'];
      var senderName = _paired[sender]?.name ?? 'Unknown sender';
      if (encodedName != null &&
          encodedName.length <= 256 &&
          _matches(
            _proof(
              key,
              'sender-name',
              sender,
              _id,
              '$nonce/${challenge.value}/$encodedName',
            ),
            request.headers['x-ezshare-sender-name-proof'],
          )) {
        try {
          final name = utf8.decode(base64Url.decode(encodedName)).trim();
          if (name.isNotEmpty && name.runes.length <= 48) senderName = name;
        } on FormatException {
          // Use the stored pairing name if the optional name is malformed.
        }
      }
      final folder = await storage.createSenderFolder(senderName);
      final notifications = IncomingTransferNotifications();
      return await storage.upload(
        request,
        path: folder,
        folderName: folderName,
        renameDuplicates: true,
        onStarted: notifications.started,
        onProgress: notifications.progress,
        onFinished: (name, completed) {
          notifications.finished(name, completed);
          if (completed && !folderTransfer) {
            FileReceiveService.instance.notifyFileReceived('$folder/$name');
          }
        },
      );
    } on FileSystemException {
      return Response.internalServerError(
        body: 'Could not open received files folder',
      );
    }
  }

  Future<Response> _acceptPair(Request request, String sender) async {
    if (_code == null || DateTime.now().isAfter(_codeExpires!)) {
      return Response.forbidden('Generate a pairing code on the other device');
    }
    if (!_matches(_code!, request.headers['x-ezshare-pairing-code'])) {
      if (--_attempts == 0) {
        _code = null;
        notifyListeners();
      }
      return Response.forbidden('Incorrect pairing code');
    }
    if (!_pairing.add(sender)) {
      return Response(409, body: 'Pairing already in progress');
    }
    _code = null;
    notifyListeners();
    try {
      final encoded = request.headers['x-ezshare-name'] ?? '';
      if (encoded.length > 256) return Response(400);
      final name = utf8.decode(base64Url.decode(encoded));
      if (name.isEmpty || name.runes.length > 48) return Response(400);
      final key = createSessionKey();
      await _savePeer(sender, name, key);
      final platform = _knownPlatform(request.headers['x-ezshare-platform']);
      if (platform != null && _known[sender]?.platform == null) {
        _remember(
          LanPeer(
            sender,
            name,
            _known[sender]?.address,
            DateTime.now(),
            platform: platform,
          ),
        );
        notifyListeners();
      }
      return Response.ok(key, headers: {'cache-control': 'no-store'});
    } on FormatException {
      return Response(400);
    } catch (_) {
      return Response.internalServerError(body: 'Could not save pairing');
    } finally {
      _pairing.remove(sender);
    }
  }
}
