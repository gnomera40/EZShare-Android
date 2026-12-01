import 'dart:io';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'dart:convert';
import 'package:ezshare/services/transfer_directory.dart';

const double _appVersion = 1.01;

Future<HttpServer> startFileServer(
  String directoryPath, {
  required String sessionKey,
  int port = 8080,
  InternetAddress? address,
  void Function(int bytes)? onDownload,
  void Function(int bytes)? onUpload,
}) async {
  final storage = await TransferDirectory.open(directoryPath);
  final root = storage.root;
  const escape = HtmlEscape();
  final prefix = '/$sessionKey';
  String fileUrl(String path) =>
      '$prefix/files/${path.split('/').map(Uri.encodeComponent).join('/')}';
  final DateTime serverStartTime = DateTime.now();
  final router = Router();
  final prefs = await SharedPreferences.getInstance();
  final username = prefs.getString('username') ?? 'EZShare';

  router.get('/info', (Request request) {
    return Response.ok(
      jsonEncode({
        'serverName': username,
        'version': _appVersion,
        'uptimeSeconds': DateTime.now().difference(serverStartTime).inSeconds,
      }),
      headers: {'Content-Type': 'application/json'},
    );
  });

  router.get('/list', (Request request) async {
    final fullPath = await storage.resolve(
      request.url.queryParameters['path'] ?? '',
    );
    if (fullPath == null || !await Directory(fullPath).exists()) {
      return Response.notFound('Directory not found');
    }
    final entities = await storage.entries(Directory(fullPath)).toList();

    final items =
        entities.map((entity) {
          final name = p.basename(entity.path);
          final isDirectory = FileSystemEntity.isDirectorySync(entity.path);

          DateTime modified;
          try {
            modified = entity.statSync().modified;
          } catch (_) {
            modified = DateTime.fromMillisecondsSinceEpoch(0); // fallback
          }

          return {
            'name': name,
            'isDirectory': isDirectory,
            'path': p.split(p.relative(entity.path, from: root)).join('/'),
            'modifiedTime': modified.millisecondsSinceEpoch,
          };
        }).toList();

    return Response.ok(
      jsonEncode({'items': items}),
      headers: {'Content-Type': 'application/json'},
    );
  });

  router.get(
    '/',
    (_) => Response(307, headers: {'location': '$prefix/files/'}),
  );

  router.get('/files/<path|.*>', (Request request) async {
    final decodedPath = request.url.pathSegments.skip(1).join('/');
    final sortParam =
        request.requestedUri.queryParameters['sort'] ?? 'name_asc';
    final fullPath = await storage.resolve(decodedPath);
    if (fullPath == null) return Response.notFound('Path not found');
    final file = File(fullPath);
    final dir = Directory(fullPath);

    if (await file.exists()) {
      final mimeType = lookupMimeType(fullPath) ?? 'application/octet-stream';

      final trackedStream = file.openRead().map((chunk) {
        onDownload?.call(chunk.length);
        return chunk;
      });
      final fileLength = await file.length();
      return Response.ok(
        trackedStream,
        headers: {
          HttpHeaders.contentTypeHeader: mimeType,
          'content-disposition':
              "attachment; filename*=UTF-8''${Uri.encodeComponent(p.basename(fullPath)).replaceAll("'", '%27')}",
          'x-content-type-options': 'nosniff',
          'content-security-policy': 'sandbox',
          HttpHeaders.contentLengthHeader: fileLength.toString(),
        },
      );
    } else if (await dir.exists()) {
      final entries = await storage.entries(dir).toList();

      switch (sortParam) {
        case 'name_desc':
          entries.sort(
            (a, b) => p
                .basename(b.path)
                .toLowerCase()
                .compareTo(p.basename(a.path).toLowerCase()),
          );
          break;
        case 'date_desc':
          entries.sort(
            (a, b) => b.statSync().modified.compareTo(a.statSync().modified),
          );
          break;
        case 'date_asc':
          entries.sort(
            (a, b) => a.statSync().modified.compareTo(b.statSync().modified),
          );
          break;
        default:
          entries.sort(
            (a, b) => p
                .basename(a.path)
                .toLowerCase()
                .compareTo(p.basename(b.path).toLowerCase()),
          );
      }

      final buffer = StringBuffer('''
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>EZShare</title>
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <style>
    body {
      font-family: sans-serif;
      margin: 0;
      background: #1f1f1f;
      padding: 100px 0 60px;
    }

#uploadForm {
  display: flex;
  flex-direction: column; /* stack line + progress bar */
  gap: 0.5rem;
}

.form-actions {
  display: flex;
  justify-content: space-between;
  align-items: center;
  flex-wrap: nowrap;
  width: 100%;
  gap: 0.75rem;
}

#fileInput {
  flex-grow: 1;
  min-width: 0;
}

.button-group {
  display: flex;
  gap: 0.5rem;
  white-space: nowrap;
}

#uploadProgress {
  width: 100%;
  height: 8px;
  display: none;
}


    .item a {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  display: block;
}

    .item {
      background: #fff;
      padding: 0.75rem 1rem;
      margin: 0.5rem 1rem;
      border-radius: 10px;
      display: flex;
      justify-content: space-between;
      align-items: center;
      box-shadow: 0 2px 4px rgba(0,0,0,0.1);
      text-decoration: none;
      color: #333;
      max-width: 500px;
      width: 90%;
      margin-left: auto;
      margin-right: auto;
      box-sizing: border-box;
    }
    .item:hover {
      background: #eaeaea;
    }
    .upload-form {
      position: fixed;
      top: 0;
      left: 0;
      right: 0;
      z-index: 1000;
      padding: 0.5rem 1rem;
      background: #f1f1f1;
      border-bottom: 1px solid #ccc;
      box-shadow: 0 2px 4px rgba(0,0,0,0.1);
    }
    .form-actions {
      display: flex;
      align-items: center;
      white-space: nowrap;
      overflow: hidden;
    }
    #file-count {
      margin-left: 0.75rem;
      font-size: 0.85rem;
      color: #555;
      flex-shrink: 1;
      max-width: 120px;
      overflow: hidden;
      text-overflow: ellipsis;
      white-space: nowrap;
    }
    .button-group {
      margin-left: auto;
      display: flex;
      gap: 0.5rem;
    }
    button {
      padding: 0.3rem 0.75rem;
      font-size: 0.85rem;
      background: #007bff;
      color: white;
      border: none;
      border-radius: 5px;
      cursor: pointer;
      flex-shrink: 0;
    }
    button:hover {
      background: #0056b3;
    }
    .bottom-button {
      position: fixed;
      bottom: 0;
      left: 0;
      right: 0;
      background: #fff;
      border-top: 1px solid #ccc;
      padding: 0.75rem 1rem;
      display: flex;
      justify-content: center;
      box-shadow: 0 -2px 4px rgba(0,0,0,0.1);
    }
    .bottom-button button {
      background: #ed8627;
    }
    .bottom-button button:hover {
      background: #d4731c;
    }
    .indexDiv {
      color: white;
      padding: 0.75rem 1rem;
      margin: 0.5rem 1rem;
      border-radius: 10px;
      display: flex;
      justify-content: space-between;
      align-items: center;
      box-shadow: 0 2px 4px rgba(0,0,0,0.1);
      text-decoration: none;
      max-width: 500px;
      width: 90%;
      margin-left: auto;
      margin-right: auto;
      box-sizing: border-box;
    }
    .bottom-button span {
      color: #333;
      font-size: 0.9rem;
      padding: 0 1rem;
      white-space: nowrap;
    }
    .sort-controls {
      margin-top: 1rem;
      display: flex;
      justify-content: center;
      gap: 0.5rem;
    }

    .drop-zone {
      border: 2px dashed #aaa;
      padding: 1rem;
      border-radius: 10px;
      transition: background 0.3s;
    }

    .drop-zone.dragover {
      background: #e1e7ff;
      border-color: #4e7bff;
    }
  </style>
</head>
<body>

<div class="upload-form">
  <form id="uploadForm" enctype="multipart/form-data">
    <div id="dropZone" class="drop-zone">
      <div class="form-actions">
        <input type="file" name="files" id="fileInput" multiple>
        <div class="button-group">
          <button type="submit" style="background-color: #ed8627;">Upload Files</button>
          <button type="button" id="stopUpload" style="background-color: #dc3545; display: none;">Stop Upload</button>
        </div>
      </div>
      <progress id="uploadProgress" value="0" max="100"></progress>
    </div>
  </form>
</div>



    <div class="sort-controls">
      <button onclick="applySort('name_asc')">A–Z</button>
      <button onclick="applySort('name_desc')">Z–A</button>
      <button onclick="applySort('date_desc')">Newest</button>
      <button onclick="applySort('date_asc')">Oldest</button>
    </div>
  </div>

  <div class="bottom-button">
    <span style="margin-right: auto; align-self: center; color: #ed8627; font-weight: 700; font-size: 15px;">EZShare</span>
    <span style="margin-left: auto; align-self: center;">GNOMERA</span>
  </div>

  <h2 class="indexDiv">📁 /${escape.convert(decodedPath)}</h2>
  ${fullPath != root ? '''
    <a class="item" href="${p.dirname(fullPath) == root ? '$prefix/files/' : fileUrl(p.split(p.relative(p.dirname(fullPath), from: root)).join('/'))}">
      ...
    </a>
  ''' : ''}
''');

      for (final entity in entries) {
        final name = p.basename(entity.path);
        final relativePath = [
          ...request.url.pathSegments.skip(1).where((part) => part.isNotEmpty),
          name,
        ].join('/');
        final href = escape.convert(fileUrl(relativePath));
        final label = escape.convert(name);
        final isDir = FileSystemEntity.isDirectorySync(entity.path);
        final emoji = isDir ? '📁' : '📄';

        if (isDir) {
          buffer.write('''
            <a class="item" href="$href">
              <span style="overflow: hidden; text-overflow: ellipsis; white-space: nowrap; display: block;">$emoji $label</span>
            </a>
          ''');
        } else {
          final ext = p.extension(name).toLowerCase();
          final isImage = [
            '.jpg',
            '.jpeg',
            '.png',
            '.gif',
            '.webp',
          ].contains(ext);
          final isAudio = ['.mp3', '.wav', '.ogg'].contains(ext);
          final isVideo = ['.mp4', '.webm', '.mov', '.avi'].contains(ext);
          buffer.write('''
            <div class="item">
              <a href="$href" style="color: inherit; text-decoration: none; flex-grow: 1;">$emoji $label</a>
              ${isImage || isAudio || isVideo ? '<button type="button" data-preview="$href" data-kind="${isAudio
                  ? 'audio'
                  : isVideo
                  ? 'video'
                  : 'image'}">${isImage ? 'Preview' : 'Play'}</button>' : ''}
            </div>
          ''');
        }
      }

      buffer.write('''
    <div id="previewModal" style="display:none; position:fixed; top:0; left:0; width:100%; height:100%; background-color:rgba(0,0,0,0.8); justify-content:center; align-items:center; z-index:2000;">
      <div id="previewContent" style="max-width:90%; max-height:90%; text-align:center;">
      </div>
    </div>

  <script>

  let xhr = null;

  const stopBtn = document.getElementById('stopUpload');
  const progressBar = document.getElementById('uploadProgress');

  document.getElementById('uploadForm').addEventListener('submit', function (e) {

  
    e.preventDefault();

    const form = e.target;
    const formData = new FormData(form);

    if (xhr && xhr.readyState !== XMLHttpRequest.DONE && xhr.readyState !== XMLHttpRequest.UNSENT) return;
    const currentPath = ${jsonEncode(decodedPath).replaceAll('<', r'\u003c')};
    xhr = new XMLHttpRequest();
    xhr.open('POST', `$prefix/upload?path=\${encodeURIComponent(currentPath)}`);
    progressBar.value = 0;
    progressBar.style.display = 'block';
    stopBtn.style.display = 'inline-block'; // Show the stop button

    xhr.upload.addEventListener('progress', function (e) {
      if (e.lengthComputable) {
        const percent = (e.loaded / e.total) * 100;
        progressBar.value = percent;
      }
    });

    xhr.onload = function () {
      if (xhr.status === 303 || xhr.status === 200) {
        alert('Upload completed');
        window.location.reload();
      } else {
        alert('Upload failed.');
      }
      progressBar.style.display = 'none';
      stopBtn.style.display = 'none'; // Hide after upload finishes
    };

    xhr.onerror = function () {
      alert('Upload error occurred.');
      progressBar.style.display = 'none';
      stopBtn.style.display = 'none';
    };

    xhr.send(formData);
  });

  const dropZone = document.getElementById('dropZone');
const fileInput = document.getElementById('fileInput');

// Highlight drop area when dragging files over
['dragenter', 'dragover'].forEach(event => {
  dropZone.addEventListener(event, e => {
    e.preventDefault();
    e.stopPropagation();
    dropZone.classList.add('dragover');
  });
});

// Remove highlight on drag leave or drop
['dragleave', 'drop'].forEach(event => {
  dropZone.addEventListener(event, e => {
    e.preventDefault();
    e.stopPropagation();
    dropZone.classList.remove('dragover');
  });
});

// Handle dropped files
dropZone.addEventListener('drop', e => {
  const files = e.dataTransfer.files;
  fileInput.files = files; // Assign dropped files to input

  // Optional: auto-submit form after drop
  document.getElementById('uploadForm').dispatchEvent(new Event('submit'));
});


  // Handle Stop Upload button
  stopBtn.addEventListener('click', function () {
    if (xhr) {
      xhr.abort(); // Cancel upload
      progressBar.style.display = 'none';
      stopBtn.style.display = 'none'; // Hide after stopping
      alert('Upload cancelled.');
    }
  });



  document.querySelectorAll('[data-preview]').forEach(button => {
    button.addEventListener('click', () => showPreview(button.dataset.preview, button.dataset.kind));
  });

  function showPreview(fileUrl, type = 'image') {
    const modal = document.getElementById('previewModal');
    const container = document.getElementById('previewContent');
    container.innerHTML = ''; // Clear previous content

    if (type === 'image') {
      const img = document.createElement('img');
      img.src = fileUrl;
      img.id = 'previewImage';
      img.style.maxWidth = '100%';
      img.style.maxHeight = '100%';
      img.style.objectFit = 'contain';

      img.style.borderRadius = '8px';
      container.appendChild(img);
    } else if (type === 'audio') {
      const audio = document.createElement('audio');
      audio.src = fileUrl;
      audio.controls = true;
      audio.style.maxWidth = '100%';
      container.appendChild(audio);
    } else if (type === 'video') {
      const video = document.createElement('video');
      video.src = fileUrl;
      video.controls = true;
      video.style.maxWidth = '100%';
      video.style.maxHeight = '100%';
      video.style.objectFit = 'contain';
      container.appendChild(video);
    }

    modal.style.display = 'flex';
  }

  // Close modal when clicked
  document.getElementById('previewModal').addEventListener('click', function () {
    this.style.display = 'none';
    document.getElementById('previewContent').innerHTML = '';
  });

  // Apply sorting
  function applySort(sort) {
    const base = window.location.pathname;
    window.location.href = base + '?sort=' + sort;
  }
</script>

</body>
</html>
''');

      return Response.ok(
        buffer.toString(),
        headers: {
          HttpHeaders.contentTypeHeader: 'text/html; charset=utf-8',
          'referrer-policy': 'no-referrer',
          'cache-control': 'no-store',
        },
      );
    } else {
      return Response.notFound('File or directory not found');
    }
  });

  router.post(
    '/upload',
    (Request request) => storage.upload(
      request,
      path: request.url.queryParameters['path'] ?? '',
      onBytes: onUpload,
    ),
  );

  return shelf_io.serve(
    requireSessionKey(sessionKey, router.call),
    address ?? InternetAddress.loopbackIPv4,
    port,
  );
}
