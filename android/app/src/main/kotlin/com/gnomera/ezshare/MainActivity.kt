package com.gnomera.ezshare

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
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
        val notificationId = AtomicInteger((System.currentTimeMillis() % Int.MAX_VALUE).toInt())
    }

    private val pendingNearbyShares = mutableListOf<List<String>>()
    private var nearbyChannel: MethodChannel? = null
    private var transferChannel: MethodChannel? = null
    private var openInboxPending = false

    override fun onCreate(savedInstanceState: Bundle?) {
        openInboxPending = intent.action == OPEN_INBOX
        val nearbyIntent = intent.takeIf(::isNearbyShare)
        if (nearbyIntent != null) setIntent(Intent())
        super.onCreate(savedInstanceState)
        if (nearbyIntent != null) readNearbyShare(nearbyIntent)
    }

    override fun onNewIntent(intent: Intent) {
        if (isNearbyShare(intent)) {
            // Keep this share out of the plugin's regular SEND stream.
            super.onNewIntent(Intent())
            readNearbyShare(intent)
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
                if (call.method == "takePending") {
                    result.success(pendingNearbyShares.toList())
                    pendingNearbyShares.clear()
                } else {
                    result.notImplemented()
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

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        NearbyBackgroundService.onStopped = null
        stopService(Intent(this, NearbyBackgroundService::class.java))
        super.cleanUpFlutterEngine(flutterEngine)
    }

    @Suppress("DEPRECATION")
    private fun showTransferNotification(title: String, body: String) {
        if (!canNotify()) return
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val notification = transferBuilder(manager, incoming = false)
            .setContentTitle(title)
            .setContentText(body.lineSequence().first())
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setAutoCancel(true)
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
        if (completed == false) {
            manager.cancel(tag, 0)
            return
        }
        if (!canNotify()) return
        val receiving = completed != true
        val builder = transferBuilder(manager, incoming = true)
            .setContentTitle(if (receiving) "Receiving file" else "File received")
            .setContentText(name)
            .setOngoing(receiving)
            .setAutoCancel(!receiving)
            .setOnlyAlertOnce(true)
            .setDefaults(0)
            .setSound(null)
            .setVibrate(null)
        if (receiving) {
            val progress = percent ?: -1
            builder.setProgress(100, progress.coerceAtLeast(0), progress < 0)
                .setCategory(Notification.CATEGORY_PROGRESS)
        }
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

    private fun isNearbyShare(intent: Intent): Boolean =
        intent.component?.className == "$packageName.NearbyShare" &&
            (intent.action == Intent.ACTION_SEND || intent.action == Intent.ACTION_SEND_MULTIPLE)

    @Suppress("DEPRECATION")
    private fun readNearbyShare(intent: Intent) {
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
            val paths = uris.mapNotNull { uri -> copySharedFile(uri) }
            // Avoid sending only part of a multi-file selection.
            val share = if (paths.size == uris.size) paths else {
                paths.forEach { File(it).parentFile?.deleteRecursively() }
                emptyList()
            }
            runOnUiThread {
                if (!isDestroyed) {
                    pendingNearbyShares.add(share)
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
