// lib/models/file_transfer_progress.dart

class FileTransferProgress {
  final String fileName;
  final double progress; // Value between 0.0 and 1.0
  final bool completed;

  FileTransferProgress({
    required this.fileName,
    required this.progress,
    this.completed = false,
  });
}
