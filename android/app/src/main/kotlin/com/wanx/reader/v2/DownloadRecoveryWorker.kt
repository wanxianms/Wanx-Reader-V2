package com.wanx.reader.v2

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import java.util.concurrent.TimeUnit

/**
 * WorkManager backstop for interrupted downloads. Dart persists task
 * state; if the process was killed (or the dataSync foreground-service
 * budget expired), this worker periodically checks the unfinished flag
 * Dart left in SharedPreferences and prompts the user to reopen the
 * app, where startup recovery resumes from chapter cache. It never
 * downloads by itself and does nothing when no task is unfinished.
 */
class DownloadRecoveryWorker(
    context: Context,
    params: WorkerParameters,
) : Worker(context, params) {

    override fun doWork(): Result {
        val prefs = applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (!prefs.getBoolean(KEY_UNFINISHED, false)) return Result.success()
        val title = prefs.getString(KEY_TITLE, null) ?: "书籍下载"
        val count = prefs.getInt(KEY_COUNT, 1)
        showRecoveryNotification(applicationContext, title, count)
        return Result.success()
    }

    companion object {
        const val PREFS = "wanx_download_recovery"
        const val KEY_UNFINISHED = "unfinished"
        const val KEY_TITLE = "title"
        const val KEY_COUNT = "count"
        const val EXTRA_RECOVER_DOWNLOADS = "recover_downloads"
        private const val CHANNEL_ID = "wanx_downloads"
        private const val RECOVERY_ID = 9002
        private const val PERIODIC_NAME = "wanx-download-recovery"
        private const val ONETIME_NAME = "wanx-download-recovery-once"

        /**
         * "下载待恢复" reminder; tapping opens the app, where
         * startup recovery resumes from chapter cache. Shared by
         * the WorkManager backstop and the BOOT_COMPLETED receiver.
         */
        fun showRecoveryNotification(context: Context, title: String, count: Int) {
            val manager = context.getSystemService(
                Context.NOTIFICATION_SERVICE,
            ) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        CHANNEL_ID, "书籍下载", NotificationManager.IMPORTANCE_LOW,
                    ).apply { description = "整本下载进度与暂停/继续/取消" },
                )
            }
            val open = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                putExtra(EXTRA_RECOVER_DOWNLOADS, true)
            }
            val pending = PendingIntent.getActivity(
                context, RECOVERY_ID, open,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val text = if (count > 1) {
                "$title 等 $count 本未下载完，点开继续恢复"
            } else {
                "$title 未下载完，点开继续恢复"
            }
            val notification = Notification.Builder(context, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setContentTitle("下载待恢复")
                .setContentText(text)
                .setAutoCancel(true)
                .setContentIntent(pending)
                .build()
            try {
                manager.notify(RECOVERY_ID, notification)
            } catch (e: SecurityException) {
                // Notification permission not granted; recovery
                // still runs next time the user opens the app.
            }
        }

        /**
         * BOOT_COMPLETED entry: if Dart left unfinished downloads,
         * remind immediately and re-arm the WorkManager backstop
         * (periodic work does not survive every OEM reboot path).
         * Never downloads by itself.
         */
        fun onBootCompleted(context: Context) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            if (!prefs.getBoolean(KEY_UNFINISHED, false)) return
            val title = prefs.getString(KEY_TITLE, null) ?: "书籍下载"
            val count = prefs.getInt(KEY_COUNT, 1)
            showRecoveryNotification(context, title, count)
            schedule(context, true, title, count)
        }

        /** Called from Dart whenever the unfinished set changes. */
        fun schedule(context: Context, unfinished: Boolean, title: String?, count: Int) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putBoolean(KEY_UNFINISHED, unfinished)
                .putString(KEY_TITLE, title)
                .putInt(KEY_COUNT, count)
                .apply()
            val manager = WorkManager.getInstance(context)
            if (!unfinished) {
                manager.cancelUniqueWork(PERIODIC_NAME)
                manager.cancelUniqueWork(ONETIME_NAME)
                return
            }
            val constraints = Constraints.Builder()
                .setRequiredNetworkType(NetworkType.CONNECTED)
                .build()
            val periodic = PeriodicWorkRequestBuilder<DownloadRecoveryWorker>(
                6, TimeUnit.HOURS,
            ).setConstraints(constraints)
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 15, TimeUnit.MINUTES)
                .build()
            manager.enqueueUniquePeriodicWork(
                PERIODIC_NAME, ExistingPeriodicWorkPolicy.KEEP, periodic,
            )
            // One delayed check covers "killed shortly after starting"
            // without waiting for the periodic window.
            val once = OneTimeWorkRequestBuilder<DownloadRecoveryWorker>()
                .setConstraints(constraints)
                .setInitialDelay(30, TimeUnit.MINUTES)
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 15, TimeUnit.MINUTES)
                .build()
            manager.enqueueUniqueWork(ONETIME_NAME, ExistingWorkPolicy.REPLACE, once)
        }
    }
}
