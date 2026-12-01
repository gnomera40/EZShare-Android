import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'dart:developer';

class EZShareForegroundTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    log('Foreground service started');
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    log('Repeating foreground task at: $timestamp');
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    log('Foreground service destroyed');
  }

  @override
  void onNotificationButtonPressed(String id) {
    log('Notification button "$id" pressed.');
  }

  @override
  void onNotificationPressed() {
    FlutterForegroundTask.launchApp();
  }

  @override
  void onNotificationDismissed() {
    log('Notification dismissed');
  }
}

@pragma('vm:entry-point')
void startCallback() {
  FlutterForegroundTask.setTaskHandler(EZShareForegroundTaskHandler());
}
