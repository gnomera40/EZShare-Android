package com.gnomera.ezshare.nativeapp;

import android.Manifest;
import android.app.NativeActivity;
import android.content.ActivityNotFoundException;
import android.content.ClipData;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.database.Cursor;
import android.graphics.Insets;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.provider.OpenableColumns;
import android.provider.Settings;
import android.provider.DocumentsContract;
import android.provider.DocumentsContract.Document;
import android.view.View;
import android.view.WindowInsets;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.List;

public final class MainActivity extends NativeActivity {
    private static final int PICK_FILES = 1;
    private static final int PICK_FOLDER = 3;
    private static final int WRITE_STORAGE = 4;
    private static final int MAX_FOLDER_DEPTH = 128;
    private boolean rustReady;
    private boolean askedForStorage;

    static {
        System.loadLibrary("ezshare_android");
    }

    private static native void nativeForeground(boolean foreground);
    private static native void nativeSharedStorageChanged();
    private static native void nativePlatformError(String message);
    private static native void nativeInsets(int top, int bottom);
    private static native void nativePicked(String[] paths, String error, boolean shared);

    @Override
    protected void onCreate(Bundle savedState) {
        super.onCreate(savedState);
        View content = findViewById(android.R.id.content);
        content.addOnLayoutChangeListener((view, left, top, right, bottom,
                oldLeft, oldTop, oldRight, oldBottom) -> publishInsets());
    }

    @Override
    protected void onResume() {
        super.onResume();
        nativeForeground(true);
        nativeSharedStorageChanged();
        getWindow().getDecorView().post(this::publishInsets);
    }

    @Override
    protected void onPostResume() {
        super.onPostResume();
        if (!askedForStorage) {
            askedForStorage = true;
            if (!hasStorageAccess()) requestSharedStorage();
        }
    }

    @Override
    protected void onPause() {
        nativeForeground(false);
        super.onPause();
    }

    private boolean hasStorageAccess() {
        return Build.VERSION.SDK_INT >= 30
            ? Environment.isExternalStorageManager()
            : checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE)
                == PackageManager.PERMISSION_GRANTED;
    }

    public String sharedStoragePath() {
        if (!hasStorageAccess() || !Environment.MEDIA_MOUNTED.equals(Environment.getExternalStorageState())) {
            return null;
        }
        return new File(Environment.getExternalStorageDirectory(), "EZShareReceived").getAbsolutePath();
    }

    public void requestSharedStorage() {
        runOnUiThread(() -> {
            try {
                if (Build.VERSION.SDK_INT >= 30) {
                    startActivity(new Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                        Uri.fromParts("package", getPackageName(), null)));
                } else {
                    requestPermissions(new String[] { Manifest.permission.WRITE_EXTERNAL_STORAGE },
                        WRITE_STORAGE);
                }
            } catch (RuntimeException error) {
                nativePlatformError("Could not open Android storage settings.");
            }
        });
    }

    public void openReceivedFolder() {
        runOnUiThread(() -> {
            String path = sharedStoragePath();
            if (path == null || !new File(path).isDirectory()) {
                nativePlatformError("The received folder is unavailable.");
                return;
            }
            Uri folder = DocumentsContract.buildDocumentUri(
                "com.android.externalstorage.documents", "primary:EZShareReceived");
            Intent picker = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .setType("*/*");
            List<ResolveInfo> handlers = getPackageManager().queryIntentActivities(
                picker, PackageManager.MATCH_DEFAULT_ONLY | PackageManager.MATCH_SYSTEM_ONLY);
            for (ResolveInfo handler : handlers) {
                Intent browse = new Intent(Intent.ACTION_VIEW)
                    .setDataAndType(folder, Document.MIME_TYPE_DIR)
                    .setPackage(handler.activityInfo.packageName);
                try {
                    startActivity(browse);
                    return;
                } catch (ActivityNotFoundException | SecurityException ignored) {
                    // Some Android document pickers only support selecting files.
                }
            }
            if (Build.VERSION.SDK_INT >= 26) {
                picker.putExtra(DocumentsContract.EXTRA_INITIAL_URI, folder);
                try {
                    startActivity(picker);
                    return;
                } catch (ActivityNotFoundException | SecurityException ignored) {
                    // Report the missing Files activity below.
                }
            }
            nativePlatformError("Could not open the received folder in Files.");
        });
    }

    public void openRelease(String url) {
        runOnUiThread(() -> {
            try {
                startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(url)));
            } catch (ActivityNotFoundException | SecurityException error) {
                nativePlatformError("Could not open the GitHub release.");
            }
        });
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(requestCode, permissions, results);
        if (requestCode == WRITE_STORAGE) nativeSharedStorageChanged();
    }

    @SuppressWarnings("deprecation")
    private void publishInsets() {
        View decor = getWindow().getDecorView();
        WindowInsets insets = decor.getRootWindowInsets();
        if (insets == null) return;
        int top;
        int bottom;
        if (Build.VERSION.SDK_INT >= 30) {
            Insets safe = insets.getInsets(WindowInsets.Type.systemBars()
                | WindowInsets.Type.displayCutout());
            top = safe.top;
            bottom = safe.bottom;
        } else {
            top = insets.getStableInsetTop();
            bottom = insets.getStableInsetBottom();
        }
        View content = findViewById(android.R.id.content);
        int[] origin = new int[2];
        int[] bounds = new int[2];
        decor.getLocationOnScreen(origin);
        content.getLocationOnScreen(bounds);
        int contentTop = bounds[1] - origin[1];
        int contentBottom = decor.getHeight() - contentTop - content.getHeight();
        nativeInsets(Math.max(0, top - contentTop), Math.max(0, bottom - contentBottom));
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        if (rustReady) importShare();
    }

    public void acceptShares() {
        runOnUiThread(() -> {
            rustReady = true;
            importShare();
        });
    }

    @SuppressWarnings("deprecation")
    private void importShare() {
        Intent intent = getIntent();
        if (intent == null) return;
        String action = intent.getAction();
        if (!Intent.ACTION_SEND.equals(action) && !Intent.ACTION_SEND_MULTIPLE.equals(action)) return;
        setIntent(new Intent(Intent.ACTION_MAIN));
        List<Uri> items = selectedUris(intent);
        if (items.isEmpty() && Intent.ACTION_SEND.equals(action)) {
            Uri uri = intent.getParcelableExtra(Intent.EXTRA_STREAM);
            if (uri != null) items.add(uri);
        } else if (items.isEmpty()) {
            ArrayList<Uri> streams = intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM);
            if (streams != null) items.addAll(streams);
        }
        items.removeIf(uri -> uri == null || !"content".equals(uri.getScheme()));
        new Thread(() -> stageFiles(items, true), "ezshare-share-intent").start();
    }

    public void chooseFiles() {
        runOnUiThread(() -> {
            Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .setType("*/*")
                .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
            try {
                startActivityForResult(intent, PICK_FILES);
            } catch (RuntimeException error) {
                nativePicked(new String[0], "Could not open the Android file picker.", false);
            }
        });
    }

    public void chooseFolder() {
        runOnUiThread(() -> {
            try {
                startActivityForResult(new Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION), PICK_FOLDER);
            } catch (RuntimeException error) {
                nativePicked(new String[0], "Could not open the Android folder picker.", false);
            }
        });
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == PICK_FILES) {
            if (resultCode != RESULT_OK || data == null) {
                nativePicked(new String[0], null, false);
                return;
            }
            List<Uri> items = selectedUris(data);
            new Thread(() -> stageFiles(items, false), "ezshare-file-picker").start();
        } else if (requestCode == PICK_FOLDER) {
            Uri tree = resultCode == RESULT_OK && data != null ? data.getData() : null;
            if (tree == null) {
                nativePicked(new String[0], null, false);
            } else {
                new Thread(() -> stageFolder(tree), "ezshare-folder-picker").start();
            }
        }
    }

    private static List<Uri> selectedUris(Intent data) {
        List<Uri> items = new ArrayList<>();
        ClipData clip = data.getClipData();
        if (clip != null) {
            for (int i = 0; i < clip.getItemCount(); i++) {
                Uri uri = clip.getItemAt(i).getUri();
                if (uri != null) items.add(uri);
            }
        } else if (data.getData() != null) {
            items.add(data.getData());
        }
        return items;
    }

    private void stageFiles(List<Uri> items, boolean shared) {
        List<File> temporary = new ArrayList<>();
        try {
            File batch = createBatch(temporary);
            List<String> paths = new ArrayList<>();
            for (Uri uri : items) {
                File directory = createDirectory(new File(batch, String.valueOf(paths.size())), temporary);
                File destination = new File(directory, fileName(uri));
                stageFile(uri, destination, temporary);
                paths.add(destination.getAbsolutePath());
            }
            if (paths.isEmpty()) batch.delete();
            nativePicked(paths.toArray(new String[0]), null, shared);
        } catch (IOException | RuntimeException error) {
            discard(temporary);
            nativePicked(new String[0], "Could not read the selected files.", shared);
        }
    }

    private void stageFolder(Uri tree) {
        List<File> temporary = new ArrayList<>();
        try {
            String rootId = DocumentsContract.getTreeDocumentId(tree);
            Uri root = DocumentsContract.buildDocumentUriUsingTree(tree, rootId);
            File batch = createBatch(temporary);
            File slot = createDirectory(new File(batch, "0"), temporary);
            File folder = createDirectory(new File(slot, fileName(root)), temporary);
            stageChildren(tree, rootId, folder, 0, temporary);
            nativePicked(new String[] { folder.getAbsolutePath() }, null, false);
        } catch (IOException | RuntimeException error) {
            discard(temporary);
            nativePicked(new String[0], "Could not read the selected folder or store a temporary copy.", false);
        }
    }

    private void stageChildren(Uri tree, String parentId, File parent, int depth,
                               List<File> temporary) throws IOException {
        Uri children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, parentId);
        String[] columns = { Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE };
        try (Cursor cursor = getContentResolver().query(children, columns, null, null, null)) {
            if (cursor == null) throw new IOException("Folder unavailable");
            while (cursor.moveToNext()) {
                if (depth >= MAX_FOLDER_DEPTH) throw new IOException("Folder nesting is too deep");
                String id = cursor.getString(0);
                File destination = new File(parent, safeName(cursor.getString(1)));
                if (Document.MIME_TYPE_DIR.equals(cursor.getString(2))) {
                    createDirectory(destination, temporary);
                    stageChildren(tree, id, destination, depth + 1, temporary);
                } else {
                    stageFile(DocumentsContract.buildDocumentUriUsingTree(tree, id), destination,
                        temporary);
                }
            }
        }
    }

    private File createBatch(List<File> temporary) throws IOException {
        File batch = File.createTempFile("ezshare-", ".selection", getCacheDir());
        temporary.add(batch);
        if (!batch.delete() || !batch.mkdir()) throw new IOException("Cache unavailable");
        return batch;
    }

    private static File createDirectory(File destination, List<File> temporary) throws IOException {
        if (!destination.mkdir()) throw new IOException("Could not create temporary folder");
        temporary.add(destination);
        return destination;
    }

    private void stageFile(Uri uri, File destination, List<File> temporary) throws IOException {
        if (!destination.createNewFile()) throw new IOException("Duplicate file name");
        temporary.add(destination);
        try (InputStream input = getContentResolver().openInputStream(uri);
             OutputStream output = new FileOutputStream(destination)) {
            copy(input, output);
        }
    }

    private static void discard(List<File> files) {
        for (int index = files.size() - 1; index >= 0; index--) files.get(index).delete();
    }

    private String fileName(Uri uri) {
        try (Cursor cursor = getContentResolver().query(
                uri, new String[] { OpenableColumns.DISPLAY_NAME }, null, null, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                return safeName(cursor.getString(0));
            }
        }
        return "shared-file";
    }

    private static String safeName(String name) {
        if (name != null) {
            name = name.replaceAll("[<>:\"/\\\\|?*\\p{Cntrl}]", "_").trim();
            if (!name.isEmpty() && !name.equals(".") && !name.equals("..")) return name;
        }
        return "shared-file";
    }

    private static void copy(InputStream input, OutputStream output) throws IOException {
        if (input == null || output == null) throw new IOException("File unavailable");
        byte[] buffer = new byte[64 * 1024];
        int size;
        while ((size = input.read(buffer)) != -1) output.write(buffer, 0, size);
    }
}
