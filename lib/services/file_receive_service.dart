import 'dart:async';

import 'package:ezshare/models/file_transfer_progress.dart';

class FileReceiveService {
  // Singleton pattern
  FileReceiveService._privateConstructor();
  static final FileReceiveService instance = FileReceiveService._privateConstructor();

  // StreamControllers for progress and completed files
  final StreamController<FileTransferProgress> _progressController = StreamController<FileTransferProgress>.broadcast();
  final StreamController<String> _fileReceivedController = StreamController<String>.broadcast();

  // Streams to listen to
  Stream<FileTransferProgress> get onFileProgress => _progressController.stream;
  Stream<String> get onFileReceived => _fileReceivedController.stream;

  // Call this to update progress during file receiving
  void updateProgress(String fileName, double progress, {bool completed = false}) {
    _progressController.add(FileTransferProgress(
      fileName: fileName,
      progress: progress,
      completed: completed,
    ));
    if (completed) {
      _fileReceivedController.add(fileName);
    }
  }

  // Call this to notify file received without progress (optional)
  void notifyFileReceived(String fileName) {
    _fileReceivedController.add(fileName);
  }

  void dispose() {
    _progressController.close();
    _fileReceivedController.close();
  }
}
