package com.gnomera.ezshare

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Process
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger

class MainActivity : FlutterActivity() {
    private companion object {
        const val TRANSFERS = "ezshare_transfers"
        const val INCOMING = "ezshare_incoming"
        const val OPEN_INBOX = "com.gnomera.ezshare.OPEN_INBOX"
        const val SHARE_CATEGORY = "com.gnomera.ezshare.PAIRED_DEVICE"
        const val PEER_SHORTCUT = "paired-"
        val notificationId = AtomicInteger((System.currentTimeMillis() % Int.MAX_VALUE).toInt())
    }

    private val pendingShares = mutableListOf<Map<String, Any>>()
    private var nearbyChannel: MethodChannel? = null
    private var transferChannel: MethodChannel? = null
    private var openInboxPending = false

    override fun onCreate(savedInstanceState: Bundle?) {
        openInboxPending = intent.action == OPEN_INBOX
        val shareIntent = intent.takeIf { shareMode(it) != null }
        if (shareIntent != null) setIntent(Intent())
        super.onCreate(savedInstanceState)
        if (shareIntent != null) readShare(shareIntent, requireNotNull(shareMode(shareIntent)))
    }

    override fun onNewIntent(intent: Intent) {
        val mode = shareMode(intent)
        if (mode != null) {
            // Keep this share out of the plugin's regular SEND stream.
            super.onNewIntent(Intent())
            readShare(intent, mode)
        } else {
            super.onNewIntent(intent)
            if (intent.action == OPEN_INBOX) {
                openInboxPending = true
                transferChannel?.invokeMethod("openInbox", null)
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val backgroundChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.gnomera.ezshare/background_nearby",
        )
        NearbyBackgroundService.onStopped = { byUser -> backgroundChannel.invokeMethod("stopped", byUser) }
        backgroundChannel.setMethodCallHandler { call, result ->
            val service = Intent(this, NearbyBackgroundService::class.java)
            try {
                when (call.method) {
                    "start" -> {
                        if (Build.VERSION.SDK_INT >= 26) startForegroundService(service)
                        else startService(service)
                        result.success(null)
                    }
                    "stop" -> {
                        stopService(service)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: RuntimeException) {
                result.error("background_nearby", error.message, null)
            }
        }
        nearbyChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.gnomera.ezshare/nearby_share",
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "takePending" -> {
                        result.success(pendingShares.toList())
                        pendingShares.clear()
                    }
                    "setPairedTargets" -> {
                        try {
                            publishPairedTargets(call.arguments as? Map<*, *> ?: emptyMap<String, String>())
                            result.success(null)
                        } catch (error: RuntimeException) {
                            result.error("paired_shortcuts", error.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
        transferChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.gnomera.ezshare/transfers",
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "show" -> {
                        val title = call.argument<String>("title")
                        val body = call.argument<String>("body")
                        if (title != null && body != null) showTransferNotification(title, body)
                        result.success(null)
                    }
                    "takeOpenInbox" -> {
                        result.success(openInboxPending)
                        openInboxPending = false
                    }
                    "openInboxInFiles" -> {
                        result.success(openInboxInFiles(call.argument<String>("path")))
                    }
                    "incomingProgress", "finishIncoming" -> {
                        val id = call.argument<String>("id")
                        val name = call.argument<String>("name")
                        if (id != null && name != null) {
                            showIncomingTransfer(
                                id, name, call.argument<Int>("percent"),
                                call.argument<Boolean>("completed"),
                            )
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun openInboxInFiles(path: String?): Boolean {
        if (path == null || Build.VERSION.SDK_INT < 26) return false
        return try {
            val shared = Environment.getExternalStorageDirectory().canonicalFile
            val inbox = File(shared, "EZShareReceived").canonicalFile
            if (File(path).canonicalFile != inbox || !inbox.isDirectory ||
                inbox.parentFile != shared || inbox.name != "EZShareReceived"
            ) return false
            val directory = DocumentsContract.buildDocumentUri(
                "com.android.externalstorage.documents",
                "primary:EZShareReceived",
            )
            val picker = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                putExtra(DocumentsContract.EXTRA_INITIAL_URI, directory)
            }
            val filesPackage = packageManager.queryIntentActivities(
                picker, PackageManager.MATCH_DEFAULT_ONLY or PackageManager.MATCH_SYSTEM_ONLY,
            ).firstOrNull()?.activityInfo?.packageName
            if (filesPackage != null) {
                val browse = Intent(Intent.ACTION_VIEW)
                    .setDataAndType(directory, DocumentsContract.Document.MIME_TYPE_DIR)
                    .setPackage(filesPackage)
                try {
                    startActivity(browse)
                    return true
                } catch (_: ActivityNotFoundException) {
                    // Some system file pickers have no browsing activity.
                } catch (_: SecurityException) {
                    // Let the picker open the initial folder instead.
                }
            }
            startActivity(picker)
            true
        } catch (_: ActivityNotFoundException) {
            false
        } catch (_: SecurityException) {
            false
        } catch (_: java.io.IOException) {
            false
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        NearbyBackgroundService.onStopped = null
        stopService(Intent(this, NearbyBackgroundService::class.java))
        super.cleanUpFlutterEngine(flutterEngine)
    }

    @Suppress("DEPRECATION")
    private fun showTransferNotification(title: String, body: String, received: Boolean = false) {
        if (!canNotify()) return
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val notification = transferBuilder(manager, incoming = false)
            .setContentTitle(title)
            .setContentText(body.lineSequence().first())
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setAutoCancel(true)
            .apply {
                if (received && Build.VERSION.SDK_INT < 26) {
                    setDefaults(Notification.DEFAULT_SOUND)
                }
            }
            .build()
        try {
            manager.notify(notificationId.incrementAndGet(), notification)
        } catch (_: SecurityException) {
            // Notification permission may have changed during the transfer.
        }
    }

    private fun canNotify(): Boolean =
        Build.VERSION.SDK_INT < 33 ||
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    @Suppress("DEPRECATION")
    private fun showIncomingTransfer(id: String, name: String, percent: Int?, completed: Boolean?) {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val tag = "incoming-" + id
        if (completed != null) {
            manager.cancel(tag, 0)
            if (completed) showTransferNotification("File received", name, received = true)
            return
        }
        if (!canNotify()) return
        val progress = percent ?: -1
        val builder = transferBuilder(manager, incoming = true)
            .setContentTitle("Receiving file")
            .setContentText(name)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setDefaults(0)
            .setSound(null)
            .setVibrate(null)
            .setProgress(100, progress.coerceAtLeast(0), progress < 0)
            .setCategory(Notification.CATEGORY_PROGRESS)
        try {
            manager.notify(tag, 0, builder.build())
        } catch (_: SecurityException) {
            // Notification permission may have changed during the transfer.
        }
    }

    @Suppress("DEPRECATION")
    private fun transferBuilder(manager: NotificationManager, incoming: Boolean): Notification.Builder {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            val channel = if (incoming) {
                NotificationChannel(INCOMING, "Incoming files", NotificationManager.IMPORTANCE_LOW).apply {
                    setSound(null, null)
                    enableVibration(false)
                    setShowBadge(false)
                }
            } else {
                NotificationChannel(TRANSFERS, "File transfers", NotificationManager.IMPORTANCE_DEFAULT)
            }
            manager.createNotificationChannel(channel)
            Notification.Builder(this, channel.id)
        } else {
            Notification.Builder(this)
        }
        val openInbox = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java).setAction(OPEN_INBOX),
            PendingIntent.FLAG_IMMUTABLE,
        )
        return builder
            .setSmallIcon(android.R.drawable.stat_notify_sync_noanim)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setContentIntent(openInbox)
    }

    private fun shareMode(intent: Intent): String? {
        if (intent.action != Intent.ACTION_SEND && intent.action != Intent.ACTION_SEND_MULTIPLE) {
            return null
        }
        if (intent.component?.className == "$packageName.QrCodeShare") return "qr"
        return if (shortcutPeer(intent) != null) "paired" else null
    }

    private fun shortcutPeer(intent: Intent): String? {
        if (Build.VERSION.SDK_INT < 29) return null
        return intent.getStringExtra(Intent.EXTRA_SHORTCUT_ID)
            ?.takeIf { it.startsWith(PEER_SHORTCUT) }
            ?.removePrefix(PEER_SHORTCUT)
            ?.takeIf { it.matches(Regex("[A-Za-z0-9_-]{32}")) }
    }

    private fun publishPairedTargets(peers: Map<*, *>) {
        if (Build.VERSION.SDK_INT < 29) return
        val shortcuts = getSystemService(ShortcutManager::class.java) ?: return
        val targets = peers.mapNotNull { (id, value) ->
            val peer = (id as? String)?.takeIf { it.matches(Regex("[A-Za-z0-9_-]{32}")) }
            val name = (value as? String)?.trim()?.takeIf { it.isNotEmpty() }
            if (peer == null || name == null) null else (PEER_SHORTCUT + peer) to name
        }.sortedBy { it.second.lowercase() }
            .take(shortcuts.maxShortcutCountPerActivity)
            .toMap()
        val existing = shortcuts.dynamicShortcuts.filter { it.id.startsWith(PEER_SHORTCUT) }
        val stale = existing.map { it.id }.filter { it !in targets }
        if (stale.isNotEmpty()) shortcuts.removeDynamicShortcuts(stale)
        val current = existing.associate { it.id to it.shortLabel.toString() }
        val changes = targets.entries.mapIndexedNotNull { rank, (id, name) ->
            if (current[id] == name) return@mapIndexedNotNull null
            ShortcutInfo.Builder(this, id)
                .setShortLabel(name)
                .setLongLabel(name)
                .setRank(rank)
                .setCategories(setOf(SHARE_CATEGORY))
                .setIcon(Icon.createWithResource(this, applicationInfo.icon))
                .setActivity(android.content.ComponentName(this, MainActivity::class.java))
                .setIntent(Intent(Intent.ACTION_MAIN, null, this, MainActivity::class.java))
                .build()
        }
        if (changes.isNotEmpty()) shortcuts.addDynamicShortcuts(changes)
    }

    @Suppress("DEPRECATION")
    private fun readShare(intent: Intent, mode: String) {
        val peer = shortcutPeer(intent)
        val uris = try {
            when (intent.action) {
                Intent.ACTION_SEND_MULTIPLE ->
                    intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
                else -> listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
            }.ifEmpty {
                intent.clipData?.let { clip ->
                    (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
                }.orEmpty()
            }.filterIsInstance<Uri>().distinct()
        } catch (_: RuntimeException) {
            emptyList()
        }

        Thread {
            val paths = uris.mapNotNull { uri ->
                if (mode != "paired" || checkUriPermission(
                        uri, Process.myPid(), Process.myUid(), Intent.FLAG_GRANT_READ_URI_PERMISSION,
                    ) == PackageManager.PERMISSION_GRANTED
                ) copySharedFile(uri) else null
            }
            // Avoid sending only part of a multi-file selection.
            val share = if (paths.size == uris.size) paths else {
                paths.forEach { File(it).parentFile?.deleteRecursively() }
                emptyList()
            }
            runOnUiThread {
                if (!isDestroyed) {
                    pendingShares.add(buildMap {
                        put("mode", mode)
                        put("paths", share)
                        if (mode == "paired" && peer != null) put("peer", peer)
                    })
                    nearbyChannel?.invokeMethod("available", null)
                } else {
                    share.forEach { File(it).parentFile?.deleteRecursively() }
                }
            }
        }.start()
    }

    private fun copySharedFile(uri: Uri): String? {
        if (uri.scheme != "content") return null
        var directory: File? = null
        return try {
            val displayName = contentResolver.query(
                uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }
            val name = displayName?.replace(Regex("[\\\\/:\"\\p{Cntrl}]"), "_")
                ?.trim()?.trimEnd('.')?.takeIf { it.isNotEmpty() } ?: "shared-file"
            directory = File(cacheDir, "nearby-share-${UUID.randomUUID()}")
            if (!directory.mkdir()) return null
            val file = File(directory, name)
            val source = contentResolver.openInputStream(uri)
                ?: throw java.io.IOException("Shared file unavailable")
            source.use { input -> file.outputStream().use { input.copyTo(it) } }
            file.absolutePath
        } catch (_: Exception) {
            directory?.deleteRecursively()
            null
        }
    }
}
