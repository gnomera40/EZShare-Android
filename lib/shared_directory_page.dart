import 'dart:async';
import 'dart:convert';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';
import 'dart:io';
import 'package:ezshare/services/transfer_directory.dart';
import 'dart:ui';

import 'package:android_intent_plus/android_intent.dart';
import 'package:android_intent_plus/flag.dart';
import 'package:mime/mime.dart';

class SharedDirectoryPage extends StatefulWidget {
  final String serverName;
  final String baseUrl;
  final String currentPath;

  const SharedDirectoryPage({
    super.key,
    required this.baseUrl,
    this.currentPath = '/',
    required this.serverName,
  });

  @override
  State<SharedDirectoryPage> createState() => _SharedDirectoryPageState();
}

class SharedItem {
  final String name;
  final bool isDirectory;
  final int modifiedTime;

  SharedItem({
    required this.name,
    required this.isDirectory,
    required this.modifiedTime,
  });

  factory SharedItem.fromJson(Map<String, dynamic> json) {
    return SharedItem(
      name: json['name'],
      isDirectory: json['isDirectory'],
      modifiedTime: json['modifiedTime'] ?? 0,
    );
  }
}

void openFileWithIntent(File file) async {
  final mimeType = lookupMimeType(file.path) ?? '*/*';

  final intent = AndroidIntent(
    action: 'action_view',
    data: Uri.file(file.path).toString(),
    type: mimeType,
    flags: <int>[Flag.FLAG_GRANT_READ_URI_PERMISSION],
  );

  try {
    await intent.launch();
  } catch (e) {
    debugPrint('Could not launch file: $e');
  }
}

class _SharedDirectoryPageState extends State<SharedDirectoryPage>
    with WidgetsBindingObserver {
  CancelToken? _cancelToken;
  ValueNotifier<double> downloadProgressNotifier = ValueNotifier(0.0);
  ValueNotifier<String> downloadingFileNotifier = ValueNotifier('');
  String? _tempPreviewFilePath;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) async {
    if (state == AppLifecycleState.resumed && _tempPreviewFilePath != null) {
      final tempFile = File(_tempPreviewFilePath!);
      if (await tempFile.exists()) {
        try {
          await tempFile.delete();
        } catch (e) {
          debugPrint('Could not delete preview: $e');
        }
      }
      _tempPreviewFilePath = null;
    }
  }

  @override
  void dispose() {
    _cancelToken?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    // Don't forget to dispose them to avoid memory leaks
    downloadProgressNotifier.dispose();
    downloadingFileNotifier.dispose();
    super.dispose();
  }

  int _currentIndex = 0;
  String _sortOption = 'A-Z';

  void showLoadingDialog() {
    showDialog(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.black.withValues(alpha: 0.3),
      builder: (context) {
        return BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 4, sigmaY: 4),
          child: Dialog(
            backgroundColor: Theme.of(
              context,
            ).colorScheme.surface.withValues(alpha: 0.95),
            elevation: 10,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(
                    valueColor: AlwaysStoppedAnimation<Color>(
                      Theme.of(context).colorScheme.primary,
                    ),
                    strokeWidth: 4,
                  ),
                  const SizedBox(height: 24),
                  Text(
                    "Fetching files...",
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w500,
                      color: Theme.of(context).textTheme.bodyLarge?.color,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  void hideLoadingDialog() {
    if (Navigator.canPop(context)) {
      Navigator.of(context).pop(); // dismiss the loading dialog
    }
  }

  void onTabTapped(int index) {
    setState(() {
      _currentIndex = index;
      if (_currentIndex == 1) {
        fetchDownloadedFiles();
      }
    });
  }

  Widget buildExplorerTab() {
    return SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 10),
            child: Text(
              '📁 $currentPath',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w500,
                color: Colors.white70,
              ),
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: EdgeInsets.all(12),
              itemCount: items.length,
              itemBuilder: (context, index) {
                final item = items[index];
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6.0),
                  child: buildFileItem(item),
                );
              },
            ),
          ),
          if (isSelecting)
            Container(
              color: Colors.black87,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Wrap(
                spacing: 12,
                runSpacing: 8,
                alignment: WrapAlignment.start,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TextButton(
                    onPressed: () {
                      setState(() {
                        selectedFiles = {
                          for (var item in items)
                            if (!item.isDirectory) item.name,
                        };
                      });
                    },
                    child: Text("Select All"),
                  ),
                  TextButton(
                    onPressed: () {
                      setState(() {
                        selectedFiles.clear();
                        isSelecting = false;
                      });
                    },
                    child: Text("Deselect All"),
                  ),
                  ElevatedButton.icon(
                    onPressed:
                        selectedFiles.isEmpty ? null : downloadSelectedFiles,
                    icon: Icon(Icons.download),
                    label: Text("Download Selected"),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Color(0xFFed8627),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget buildDownloadsTab() {
    return RefreshIndicator(
      onRefresh: fetchDownloadedFiles,
      child:
          downloadedFiles.isEmpty
              ? ListView(
                children: [
                  SizedBox(height: 40),
                  Center(
                    child: Text(
                      'No downloaded files found.',
                      style: TextStyle(color: Colors.white70),
                    ),
                  ),
                ],
              )
              : ListView.builder(
                itemCount: downloadedFiles.length,
                itemBuilder: (context, index) {
                  final fileEntity = downloadedFiles[index];

                  if (fileEntity is! File) return SizedBox.shrink();

                  final file = fileEntity;
                  final fileName = p.basename(file.path);

                  return ListTile(
                    leading: Icon(
                      Icons.insert_drive_file,
                      color: Color(0xFFed8627),
                    ),
                    title: Text(
                      fileName,
                      style: TextStyle(color: Colors.white),
                    ),
                    subtitle: Text(
                      '${(file.statSync().size / 1024).toStringAsFixed(1)} KB',
                      style: TextStyle(color: Colors.white54),
                    ),
                    onTap: () async {
                      final result = await OpenFilex.open(file.path);
                      if (result.type != ResultType.done) {
                        debugPrint("Could not open file: ${result.message}");
                      }
                    },
                    trailing: IconButton(
                      icon: Icon(Icons.delete, color: Colors.redAccent),
                      onPressed: () async {
                        final confirmed = await showDialog<bool>(
                          context: context,
                          builder:
                              (ctx) => AlertDialog(
                                title: Text("Delete File"),
                                content: Text(
                                  "Are you sure you want to delete \"$fileName\"?",
                                ),
                                actions: [
                                  TextButton(
                                    onPressed:
                                        () => Navigator.of(ctx).pop(false),
                                    child: Text("Cancel"),
                                  ),
                                  TextButton(
                                    onPressed:
                                        () => Navigator.of(ctx).pop(true),
                                    child: Text(
                                      "Delete",
                                      style: TextStyle(color: Colors.redAccent),
                                    ),
                                  ),
                                ],
                              ),
                        );

                        if (confirmed == true) {
                          try {
                            await file.delete();
                            fetchDownloadedFiles(); // refresh list
                            showError('Deleted "$fileName"');
                          } catch (e) {
                            showError('Failed to delete: $e');
                          }
                        }
                      },
                    ),
                  );
                },
              ),
    );
  }

  List<FileSystemEntity> downloadedFiles = [];
  bool isLoadingDownloads = false;
  bool isDownloading = false;
  double downloadProgress = 0.0;
  String downloadingFile = '';

  Set<String> selectedFiles = {};
  bool isSelecting = false;
  List<SharedItem> items = [];
  late String currentPath = widget.currentPath;

  String _remoteFileUrl(String name) {
    final segments = [
      ...currentPath.split('/').where((part) => part.isNotEmpty),
      name,
    ];
    return '${widget.baseUrl}/files/${segments.map(Uri.encodeComponent).join('/')}';
  }

  @override
  void initState() {
    WidgetsBinding.instance.addObserver(this);
    super.initState();
    fetchFiles();
  }

  void sortItems(List<SharedItem> itemList) {
    // Keep ".." item (go back) at top
    final backItem = itemList.where((e) => e.name == '..').toList();
    final contentItems = itemList.where((e) => e.name != '..').toList();

    switch (_sortOption) {
      case 'A-Z':
        contentItems.sort(
          (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        );
        break;
      case 'Z-A':
        contentItems.sort(
          (a, b) => b.name.toLowerCase().compareTo(a.name.toLowerCase()),
        );
        break;
      case 'Newest':
        contentItems.sort((a, b) => b.modifiedTime.compareTo(a.modifiedTime));
        break;
      case 'Oldest':
        contentItems.sort((a, b) => a.modifiedTime.compareTo(b.modifiedTime));
        break;
    }

    itemList
      ..clear()
      ..addAll([...backItem, ...contentItems]);
  }

  Future<void> selectFiles() async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      withData: false,
    );
    if (!mounted || result == null) return;

    await uploadFiles(result.files);
  }

  void _showSuccessDialog() {
    showDialog(
      context: context,
      builder: (_) {
        return AlertDialog(
          title: Text("Upload Complete"),
          content: Text("Your file has been uploaded successfully."),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text("OK"),
            ),
          ],
        );
      },
    );
  }

  Future<void> uploadFiles(List<PlatformFile> files) async {
    if (files.isEmpty) return;

    final progressNotifier = ValueNotifier<double>(0.0);
    final fileNameNotifier = ValueNotifier<String>('');

    // Show dialog once
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) {
        return AlertDialog(
          backgroundColor: const Color(0xff2b2b2b),
          title: const Text(
            "Uploading...",
            style: TextStyle(color: Colors.white),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ValueListenableBuilder<String>(
                valueListenable: fileNameNotifier,
                builder:
                    (_, fileName, __) => Text(
                      fileName,
                      style: const TextStyle(color: Colors.white70),
                      overflow: TextOverflow.ellipsis,
                    ),
              ),
              const SizedBox(height: 20),
              ValueListenableBuilder<double>(
                valueListenable: progressNotifier,
                builder:
                    (_, progress, __) => LinearProgressIndicator(
                      value: progress,
                      color: const Color(0xFFed8627),
                      backgroundColor: Colors.grey[800],
                    ),
              ),
              const SizedBox(height: 10),
              ValueListenableBuilder<double>(
                valueListenable: progressNotifier,
                builder:
                    (_, progress, __) => Text(
                      '${(progress * 100).toStringAsFixed(0)}%',
                      style: const TextStyle(color: Colors.white),
                    ),
              ),
            ],
          ),
        );
      },
    );

    final dio = Dio();

    try {
      for (final file in files) {
        final path = file.path;
        if (path == null) throw StateError('File unavailable');

        fileNameNotifier.value = file.name;
        progressNotifier.value = 0.0;

        final formData = FormData.fromMap({
          'files': await MultipartFile.fromFile(path, filename: file.name),
        });

        final uploadUrl =
            '${widget.baseUrl}/upload?path=${Uri.encodeComponent(currentPath)}';

        await dio.post(
          uploadUrl,
          data: formData,
          onSendProgress: (sent, total) {
            if (total != -1) {
              progressNotifier.value = sent / total;
            }
          },
          options: Options(
            contentType: 'multipart/form-data',
            headers: {HttpHeaders.acceptEncodingHeader: "identity"},
          ),
        );
      }

      if (!mounted) return;
      Navigator.of(context).pop(); // Close progress dialog
      _showSuccessDialog();
      fetchFiles();
    } catch (error) {
      if (!mounted) return;
      Navigator.of(context).pop();
      final message = error is DioException ? error.response?.data : null;
      showError(message is String ? message : 'Upload failed');
      fetchFiles();
    } finally {
      dio.close();
    }
  }

  Future<Directory> _downloadDirectory() async {
    if (Platform.isAndroid) {
      final shared = Directory('/storage/emulated/0/Download/EzShare');
      try {
        return await shared.create(recursive: true);
      } on FileSystemException {
        // Use application storage when shared storage is unavailable.
      }
    }
    return getApplicationDocumentsDirectory();
  }

  Future<String> _unusedDownloadPath(Directory directory, String name) async {
    if (!isTransferFilename(name)) {
      throw const FormatException('Invalid filename');
    }
    final destination = p.join(directory.path, name);
    if (await FileSystemEntity.type(destination, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException('A file with that name already exists', name);
    }
    return destination;
  }

  Future<String> _downloadToDirectory(
    Dio dio,
    Directory directory,
    String name,
  ) async {
    final destination = await _unusedDownloadPath(directory, name);
    final staging = await directory.createTemp('.ezshare-download-');
    final file = File(p.join(staging.path, 'data'));
    try {
      await dio.download(
        _remoteFileUrl(name),
        file.path,
        cancelToken: _cancelToken,
        onReceiveProgress: (received, total) {
          if (mounted && total > 0) {
            downloadProgressNotifier.value = (received / total).clamp(0.0, 1.0);
          }
        },
      );
      await _unusedDownloadPath(directory, name);
      await file.rename(destination);
      return destination;
    } finally {
      await staging.delete(recursive: true);
    }
  }

  Future<void> fetchDownloadedFiles() async {
    try {
      setState(() => isLoadingDownloads = true);
      final downloadDir = await _downloadDirectory();

      if (!mounted) return;
      final files =
          downloadDir.listSync().whereType<File>().toList()..sort(
            (a, b) => b.statSync().modified.compareTo(a.statSync().modified),
          ); // newest first

      setState(() {
        downloadedFiles = files;
        isLoadingDownloads = false;
      });
    } catch (e) {
      if (!mounted) return;
      showError("Failed to load downloads: $e");
      setState(() => isLoadingDownloads = false);
    }
  }

  IconData getFileIcon(String fileName, bool isDirectory) {
    if (fileName == '..') return Icons.arrow_back;
    if (isDirectory) return Icons.folder;

    final extension = p.extension(fileName).toLowerCase();

    if (['.mp3', '.wav', '.ogg', '.m4a', '.flac'].contains(extension)) {
      return Icons.music_note;
    } else if (['.mp4', '.mkv', '.avi', '.mov', '.webm'].contains(extension)) {
      return Icons.movie;
    } else if ([
      '.jpg',
      '.jpeg',
      '.png',
      '.gif',
      '.bmp',
      '.webp',
    ].contains(extension)) {
      return Icons.image;
    } else if (['.pdf'].contains(extension)) {
      return Icons.picture_as_pdf;
    } else if (['.txt', '.doc', '.docx', '.md'].contains(extension)) {
      return Icons.description;
    } else if (['.zip', '.rar', '.7z', '.tar', '.gz'].contains(extension)) {
      return Icons.archive;
    }

    return Icons.insert_drive_file; // default
  }

  void showDownloadProgressDialog({required VoidCallback onCancel}) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) {
        return PopScope(
          canPop: false,
          child: AlertDialog(
            title: ValueListenableBuilder<String>(
              valueListenable: downloadingFileNotifier,
              builder: (context, fileName, _) {
                return Text('Downloading $fileName');
              },
            ),
            content: ValueListenableBuilder<double>(
              valueListenable: downloadProgressNotifier,
              builder: (context, progress, _) {
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    LinearProgressIndicator(value: progress),
                    SizedBox(height: 16),
                    Text('${(progress * 100).toStringAsFixed(0)}%'),
                  ],
                );
              },
            ),
            actions: [TextButton(onPressed: onCancel, child: Text('Cancel'))],
          ),
        );
      },
    );
  }

  void toggleSelection(SharedItem item) {
    if (selectedFiles.contains(item.name)) {
      selectedFiles.remove(item.name);
      if (selectedFiles.isEmpty) isSelecting = false;
    } else {
      selectedFiles.add(item.name);
    }
  }

  Future<void> previewFile(String fileName) async {
    var showingProgress = false;
    try {
      final dio = Dio(
        BaseOptions(
          headers: {HttpHeaders.acceptEncodingHeader: "identity"},
          responseType: ResponseType.stream,
        ),
      );

      // Use temporary directory for preview
      final cache = await getTemporaryDirectory();
      final tempDir = await cache.createTemp('ezshare-preview-');
      final savePath = await _unusedDownloadPath(tempDir, fileName);

      // Build URL from currentPath and baseUrl
      final url = _remoteFileUrl(fileName);

      if (!mounted) return;
      _cancelToken = CancelToken();
      showingProgress = true;
      showDownloadProgressDialog(
        onCancel: () {
          if (_cancelToken != null && !_cancelToken!.isCancelled) {
            _cancelToken!.cancel("Preview cancelled by user");
          }
        },
      );

      downloadingFileNotifier.value = fileName;
      downloadProgressNotifier.value = 0.0;

      await dio.download(
        url,
        savePath,
        cancelToken: _cancelToken,
        onReceiveProgress: (received, total) {
          if (mounted && total > 0) {
            downloadProgressNotifier.value = received / total;
          }
        },
        options: Options(responseType: ResponseType.stream),
      );

      if (!mounted) return;
      Navigator.pop(context);
      showingProgress = false;

      // Open file with default app
      final result = await OpenFilex.open(savePath);
      if (!mounted) return;
      if (result.type != ResultType.done) {
        showError("Could not preview file: ${result.message}");
      }

      _tempPreviewFilePath = savePath;
    } catch (_) {
      if (!mounted) return;
      if (showingProgress) Navigator.pop(context);
      showError('Could not preview file');
    } finally {
      _cancelToken = null;
    }
  }

  Future<void> downloadSelectedFiles() async {
    try {
      final dio = Dio(
        BaseOptions(
          headers: {HttpHeaders.acceptEncodingHeader: "identity"},
          responseType: ResponseType.stream,
        ),
      );

      final downloadDir = await _downloadDirectory();

      if (!mounted) return;
      _cancelToken = CancelToken();
      setState(() {
        isDownloading = true;
      });

      showDownloadProgressDialog(
        onCancel: () {
          if (_cancelToken != null && !_cancelToken!.isCancelled) {
            _cancelToken!.cancel("Download cancelled by user");
          }
        },
      );

      for (final fileName in selectedFiles) {
        downloadingFileNotifier.value = fileName;
        downloadProgressNotifier.value = 0.0;

        await _downloadToDirectory(dio, downloadDir, fileName);
      }

      if (!mounted) return;
      if (Navigator.canPop(context)) {
        Navigator.pop(context);
      } // Close dialog
      showError('Downloaded ${selectedFiles.length} file(s)');

      if (!mounted) return;
      setState(() {
        selectedFiles.clear();
        isSelecting = false;
        isDownloading = false;
      });
    } catch (e) {
      if (!mounted) return;
      if (isDownloading) Navigator.pop(context);
      showError('Download error: $e');
      if (!mounted) return;
      setState(() {
        isDownloading = false;
      });
    } finally {
      _cancelToken = null;
    }
  }

  Future<void> fetchFiles([String path = '']) async {
    try {
      final encodedPath = Uri.encodeComponent(
        path.isEmpty ? currentPath : path,
      );
      final url = '${widget.baseUrl}/list?path=$encodedPath';
      final response = await http
          .get(Uri.parse(url))
          .timeout(const Duration(seconds: 8));
      if (!mounted) return;

      if (response.statusCode == 200) {
        final Map<String, dynamic> jsonData = json.decode(response.body);
        final List<dynamic> data = jsonData['items'];

        List<SharedItem> fetchedItems =
            data
                .map((item) => SharedItem.fromJson(item))
                .where((item) => isTransferFilename(item.name))
                .toList();

        // Insert back button if not in root
        if (currentPath != '/' && currentPath.isNotEmpty) {
          fetchedItems.insert(
            0,
            SharedItem(name: '..', isDirectory: true, modifiedTime: 0),
          );
        }

        sortItems(fetchedItems); // ✅ sort right here

        setState(() {
          items = fetchedItems;
          selectedFiles.clear();
          isSelecting = false;
        });
      } else {
        showError('Failed to fetch files: ${response.statusCode}');
      }
    } catch (e) {
      showError('Connection failed: $e');
    }
  }

  Future<void> navigateDirectory(String name) async {
    if (name == '..') {
      final parent = p.posix.dirname(currentPath);
      currentPath = parent == '.' ? '/' : parent;
    } else {
      currentPath = p.posix.join(currentPath, name);
    }

    await fetchFiles(); // Await this so loading dialog persists
  }

  void openFile(String fileName) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder:
          (context) => SafeArea(
            child: Wrap(
              children: [
                ListTile(
                  leading: Icon(Icons.remove_red_eye),
                  title: Text('Open'),
                  onTap: () async {
                    Navigator.pop(context); // Close the popup menu
                    await previewFile(fileName);
                  },
                ),
                ListTile(
                  leading: Icon(Icons.download),
                  title: Text('Save'),
                  onTap: () async {
                    if (!mounted) return;

                    final navigator = Navigator.maybeOf(context);
                    if (navigator != null && navigator.canPop()) {
                      navigator.pop(); // close previous dialog safely
                    }

                    final dio = Dio(
                      BaseOptions(
                        headers: {HttpHeaders.acceptEncodingHeader: "identity"},
                        responseType: ResponseType.stream,
                      ),
                    );

                    _cancelToken = CancelToken();
                    var showingProgress = false;

                    try {
                      final downloadDir = await _downloadDirectory();

                      downloadingFileNotifier.value = fileName;
                      downloadProgressNotifier.value = 0.0;

                      if (!mounted) return;
                      showingProgress = true;
                      showDownloadProgressDialog(
                        onCancel: () {
                          if (_cancelToken != null &&
                              !_cancelToken!.isCancelled) {
                            _cancelToken!.cancel("Download cancelled by user");
                          }
                        },
                      );

                      final savePath = await _downloadToDirectory(
                        dio,
                        downloadDir,
                        fileName,
                      );

                      if (!mounted) return;

                      // Use saved navigator reference here, no need to get Navigator again
                      if (navigator != null && navigator.canPop()) {
                        navigator.pop(); // close progress dialog safely
                      }

                      showError('Downloaded "$fileName" to $savePath');
                    } catch (e) {
                      if (!mounted) return;

                      if (showingProgress) navigator?.pop();

                      if (e is DioException && CancelToken.isCancel(e)) {
                        showError('Download cancelled');
                      } else {
                        showError('Download failed: $e');
                      }
                    } finally {
                      dio.close();
                      _cancelToken = null;
                    }
                  },
                ),
              ],
            ),
          ),
    );
  }

  void showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: Duration(seconds: 1)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: PopScope(
        canPop: currentPath == '/' || currentPath.isEmpty,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && currentPath != '/' && currentPath.isNotEmpty) {
            navigateDirectory('..');
          }
        },
        child: Scaffold(
          appBar: AppBar(
            title: Text(widget.serverName),
            backgroundColor: const Color(0xFF895020),
            actions:
                _currentIndex == 0
                    ? [
                      PopupMenuButton<String>(
                        icon: Icon(Icons.sort),
                        onSelected: (value) {
                          setState(() {
                            _sortOption = value;
                          });
                          fetchFiles(); // re-fetch and re-sort
                        },
                        itemBuilder:
                            (context) => [
                              PopupMenuItem(
                                value: 'A-Z',
                                child: Text('Sort A–Z'),
                              ),
                              PopupMenuItem(
                                value: 'Z-A',
                                child: Text('Sort Z–A'),
                              ),
                              PopupMenuItem(
                                value: 'Newest',
                                child: Text('Sort by Newest'),
                              ),
                              PopupMenuItem(
                                value: 'Oldest',
                                child: Text('Sort by Oldest'),
                              ),
                            ],
                      ),
                    ]
                    : null,
          ),
          floatingActionButton: FloatingActionButton(
            onPressed: selectFiles,
            child: Icon(Icons.upload),
          ),
          body: SafeArea(
            child:
                _currentIndex == 0 ? buildExplorerTab() : buildDownloadsTab(),
          ),

          bottomNavigationBar: BottomNavigationBar(
            backgroundColor: Color(0xFF2a2a2a),
            selectedItemColor: Color(0xFFed8627),
            unselectedItemColor: Colors.white54,
            currentIndex: _currentIndex,
            onTap: onTabTapped,
            items: [
              BottomNavigationBarItem(
                icon: Icon(Icons.folder),
                label: 'Explorer',
              ),
              BottomNavigationBarItem(
                icon: Icon(Icons.download),
                label: 'Downloads',
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget buildFileItem(SharedItem item) {
    return Material(
      color: Color(0xff1f1f1f),
      borderRadius: BorderRadius.circular(3),

      child: InkWell(
        borderRadius: BorderRadius.circular(3),
        onTap: () async {
          if (item.isDirectory) {
            showLoadingDialog();
            await Future.delayed(Duration(milliseconds: 50));
            await navigateDirectory(item.name);
            hideLoadingDialog();
            return;
          }

          if (isSelecting) {
            if (selectedFiles.contains(item.name)) {
              toggleSelection(item);
            } else {
              openFile(item.name);
            }
          } else {
            openFile(item.name);
          }
        },
        onLongPress: () {
          if (!item.isDirectory) {
            setState(() {
              isSelecting = true;
              selectedFiles.add(item.name);
            });
          }
        },
        splashColor: Color(0xFFed8627).withValues(alpha: 0.3),
        highlightColor: Color(0xFFed8627).withValues(alpha: 0.15),
        child: Container(
          padding: EdgeInsets.all(12),
          decoration: BoxDecoration(
            color:
                isSelecting && selectedFiles.contains(item.name)
                    ? Color(0xFFed8627).withValues(
                      alpha: 0.1,
                    ) // subtle highlight
                    : Color(0xff1f1f1f),
            borderRadius: BorderRadius.circular(3),
            border: Border.all(color: Color(0xFFed8627)),
          ),

          child: Row(
            children: [
              Icon(
                getFileIcon(item.name, item.isDirectory),
                color: Color(0xFFed8627),
              ),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  item.name,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Colors.white),
                ),
              ),
              if (!item.isDirectory && isSelecting)
                Checkbox(
                  value: selectedFiles.contains(item.name),
                  onChanged: (value) {
                    setState(() {
                      if (value == true) {
                        selectedFiles.add(item.name);
                      } else {
                        selectedFiles.remove(item.name);
                        if (selectedFiles.isEmpty) isSelecting = false;
                      }
                    });
                  },
                  activeColor: Color(0xFFed8627),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
