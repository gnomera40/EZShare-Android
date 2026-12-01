import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'lan_presence.dart';

class BackgroundNearby extends ChangeNotifier {
  BackgroundNearby._();

  static final instance = BackgroundNearby._();
  static const _channel = MethodChannel(
    'com.gnomera.ezshare/background_nearby',
  );
  static const _preference = 'receiveInBackground';

  bool enabled = false;
  bool changing = false;
  bool _foreground = false;

  void attach() {
    if (!Platform.isAndroid) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'stopped') {
        enabled = false;
        if (!_foreground) LanPresence.instance.stop();
        notifyListeners();
        if (call.arguments == true) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setBool(_preference, false);
        }
      }
    });
  }

  void resume() {
    _foreground = true;
    LanPresence.instance.start();
    startConfigured();
  }

  Future<void> startConfigured() async {
    if (!Platform.isAndroid || enabled || changing) return;
    final prefs = await SharedPreferences.getInstance();
    if (!_foreground ||
        prefs.getBool('hasLaunched') != true ||
        prefs.getBool(_preference) == false) {
      return;
    }
    try {
      await setEnabled(true, remember: false);
    } on PlatformException {
      // Foreground receiving remains available if Android rejects the service.
    } on MissingPluginException {
      // The native service is only available in the Android app.
    }
  }

  void pause() {
    _foreground = false;
    if (!enabled) LanPresence.instance.stop();
  }

  void detach() {
    _foreground = false;
    enabled = false;
    LanPresence.instance.stop();
  }

  Future<void> setEnabled(bool value, {bool remember = true}) async {
    if (!Platform.isAndroid || changing || value == enabled) return;
    changing = true;
    enabled = value;
    notifyListeners();
    try {
      await _channel.invokeMethod<void>(value ? 'start' : 'stop');
      if (enabled) LanPresence.instance.start();
      if (remember) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_preference, value);
      }
    } catch (_) {
      enabled = !value;
      rethrow;
    } finally {
      changing = false;
      if (!enabled && !_foreground) LanPresence.instance.stop();
      notifyListeners();
    }
  }

  void release() {
    if (Platform.isAndroid) _channel.setMethodCallHandler(null);
    detach();
  }
}
