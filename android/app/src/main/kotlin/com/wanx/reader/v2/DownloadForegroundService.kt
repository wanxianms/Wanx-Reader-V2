package com.wanx.reader.v2

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import io.flutter.plugin.common.MethodChannel

/**
 * Foreground service that only carries download notifications.
 * Actual downloading stays in Dart; notification actions are forwarded
 * to Dart through [actionChannel] (set by MainActivity).
 */
class DownloadForegroundService : Service() {

    private data class TaskNotif(
        val key: String,
        val title: String,
        val text: String,
        val done: Int,
        val total: Int,
        val state: String, // running | paused
    )

    private val tasks = LinkedHashMap<String, TaskNotif>()
    private var foregroundStarted = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_SHOW -> {
                val key = intent.getStringExtra(EXTRA_KEY) ?: return START_NOT_STICKY
                tasks[key] = TaskNotif(
                    key = key,
                    title = intent.getStringExtra(EXTRA_TITLE) ?: "下载",
                    text = intent.getStringExtra(EXTRA_TEXT) ?: "",
                    done = intent.getIntExtra(EXTRA_DONE, 0),
                    total = intent.getIntExtra(EXTRA_TOTAL, 0),
                    state = intent.getStringExtra(EXTRA_STATE) ?: STATE_RUNNING,
                )
                refresh()
            }
            ACTION_REMOVE -> {
                val key = intent.getStringExtra(EXTRA_KEY)
                if (key != null) {
                    tasks.remove(key)
                    notificationManager().cancel(notificationId(key))
                }
                refresh()
            }
            ACTION_PAUSE, ACTION_RESUME, ACTION_CANCEL -> {
                val key = intent.getStringExtra(EXTRA_KEY) ?: return START_NOT_STICKY
                val action = when (intent.action) {
                    ACTION_PAUSE -> "pause"
                    ACTION_RESUME -> "resume"
                    else -> "cancel"
                }
                // Optimistic local state so the notification reacts at once;
                // Dart confirms with a follow-up ACTION_SHOW / ACTION_REMOVE.
                val current = tasks[key]
                if (current != null) {
                    when (action) {
                        "pause" -> tasks[key] = current.copy(state = STATE_PAUSED, text = "已暂停")
                        "resume" -> tasks[key] = current.copy(state = STATE_RUNNING, text = "继续下载中")
                        "cancel" -> {
                            tasks.remove(key)
                            notificationManager().cancel(notificationId(key))
                        }
                    }
                }
                refresh()
                // Persist first: if the Flutter process is dead
                // (this service can be started by the tap alone),
                // the channel call goes nowhere and Dart consumes
                // the action from SharedPreferences on next launch.
                val pendingId = PendingDownloadActions.add(this, action, key)
                actionChannel?.invokeMethod(
                    "downloadAction",
                    hashMapOf(
                        "action" to action,
                        "key" to key,
                        "id" to pendingId,
                    ),
                )
            }
            else -> refresh()
        }
        return START_NOT_STICKY
    }

    // Android 15+ dataSync foreground services have a time budget;
    // when it expires the system calls this and we must stop promptly.
    // Download state is persisted in Dart, so the task can be resumed.
    override fun onTimeout(startId: Int) {
        stopForeground(STOP_FOREGROUND_REMOVE)
        foregroundStarted = false
        stopSelf()
    }

    private fun refresh() {
        // Single resident (ongoing) notification: cancel any legacy
        // per-task notifications so only one entry is ever shown.
        for (task in tasks.values) {
            notificationManager().cancel(notificationId(task.key))
        }
        if (tasks.isEmpty()) {
            if (foregroundStarted) {
                stopForeground(STOP_FOREGROUND_REMOVE)
                foregroundStarted = false
            }
            notificationManager().cancel(SUMMARY_ID)
            stopSelf()
            return
        }
        val primary = tasks.values.firstOrNull { it.state == STATE_RUNNING }
            ?: tasks.values.first()
        val summary = buildNotification(primary, tasks.size)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    SUMMARY_ID, summary,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                )
            } else {
                startForeground(SUMMARY_ID, summary)
            }
            foregroundStarted = true
        } catch (e: Exception) {
            notificationManager().notify(SUMMARY_ID, summary)
            foregroundStarted = false
        }
    }

    private fun buildNotification(task: TaskNotif, taskCount: Int = 1): Notification {
        val builder = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(
                if (task.state == STATE_PAUSED) {
                    android.R.drawable.stat_sys_download_done
                } else {
                    android.R.drawable.stat_sys_download
                },
            )
            .setContentTitle(if (taskCount > 1) "${task.title} 等 $taskCount 本" else task.title)
            .setContentText(task.text)
            .setOngoing(true)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            .setContentIntent(openAppIntent())
        if (task.total > 0) {
            builder.setProgress(task.total, task.done.coerceIn(0, task.total), false)
        }
        if (task.state == STATE_RUNNING) {
            builder.addAction(action(ACTION_PAUSE, task.key, "暂停"))
        } else {
            builder.addAction(action(ACTION_RESUME, task.key, "继续"))
        }
        builder.addAction(action(ACTION_CANCEL, task.key, "取消"))
        return builder.build()
    }

    private fun action(action: String, key: String, label: String): Notification.Action {
        val intent = Intent(this, DownloadForegroundService::class.java).apply {
            this.action = action
            putExtra(EXTRA_KEY, key)
        }
        val pending = PendingIntent.getService(
            this,
            (action + key).hashCode(),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Action.Builder(null, label, pending).build()
    }

    private fun openAppIntent(): PendingIntent {
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        return PendingIntent.getActivity(
            this, 0, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun notificationManager(): NotificationManager =
        getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID, "书籍下载", NotificationManager.IMPORTANCE_LOW,
            ).apply { description = "整本下载进度与暂停/继续/取消" }
            notificationManager().createNotificationChannel(channel)
        }
    }

    companion object {
        /** Set by MainActivity; forwards notification actions to Dart. */
        @Volatile
        var actionChannel: MethodChannel? = null

        private const val CHANNEL_ID = "wanx_downloads"
        private const val SUMMARY_ID = 9001
        private const val STATE_RUNNING = "running"
        private const val STATE_PAUSED = "paused"

        const val ACTION_SHOW = "com.wanx.reader.v2.download.SHOW"
        const val ACTION_REMOVE = "com.wanx.reader.v2.download.REMOVE"
        const val ACTION_PAUSE = "com.wanx.reader.v2.download.PAUSE"
        const val ACTION_RESUME = "com.wanx.reader.v2.download.RESUME"
        const val ACTION_CANCEL = "com.wanx.reader.v2.download.CANCEL"

        const val EXTRA_KEY = "key"
        const val EXTRA_TITLE = "title"
        const val EXTRA_TEXT = "text"
        const val EXTRA_DONE = "done"
        const val EXTRA_TOTAL = "total"
        const val EXTRA_STATE = "state"

        fun notificationId(key: String): Int = 10000 + (key.hashCode() and 0x3FFF)

        private const val COMPLETE_CHANNEL_ID = "wanx_download_complete"

        /**
         * One-shot completion notification (not ongoing, swipeable,
         * tap opens the app). Posted directly via NotificationManager
         * so no foreground-service start is needed just to announce
         * completion.
         */
        fun showComplete(context: Context, key: String, title: String, text: String) {
            val manager = context.getSystemService(
                Context.NOTIFICATION_SERVICE,
            ) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        COMPLETE_CHANNEL_ID, "下载完成",
                        NotificationManager.IMPORTANCE_DEFAULT,
                    ).apply { description = "整本下载完成或失败提醒" },
                )
            }
            val open = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val pending = PendingIntent.getActivity(
                context, notificationId(key), open,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val notification = Notification.Builder(context, COMPLETE_CHANNEL_ID)
                .setSmallIcon(android.R.drawable.stat_sys_download_done)
                .setContentTitle(title)
                .setContentText(text)
                .setAutoCancel(true)
                .setContentIntent(pending)
                .build()
            try {
                manager.notify(notificationId(key), notification)
            } catch (e: SecurityException) {
                // No notification permission; in-app toast already shown.
            }
        }
    }
}
