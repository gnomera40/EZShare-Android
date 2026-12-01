import 'dart:io';

Future<void> deleteCachedShare(Iterable<String> paths) async {
  for (final path in paths) {
    final file = File(path);
    try {
      await file.delete();
      await file.parent.delete();
    } on FileSystemException {
      // Android may have reclaimed the cached share.
    }
  }
}
