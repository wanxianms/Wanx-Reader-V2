package com.wanx.reader.v2

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * After a reboot, remind about downloads that were unfinished when
 * the device went down and re-arm the WorkManager backstop. Only a
 * reminder: tapping it opens the app, where startup recovery
 * resumes from chapter cache. No download runs from here (and a
 * dataSync foreground service could not be started from boot
 * anyway under current Android restrictions).
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        when (intent?.action) {
            Intent.ACTION_BOOT_COMPLETED,
            "android.intent.action.QUICKBOOT_POWERON",
            "com.htc.intent.action.QUICKBOOT_POWERON",
            -> DownloadRecoveryWorker.onBootCompleted(context)
        }
    }
}
