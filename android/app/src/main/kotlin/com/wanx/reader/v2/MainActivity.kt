package com.wanx.reader.v2

import android.Manifest
import android.content.pm.PackageManager
import android.content.Intent
import android.os.Build
import android.os.StatFs
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : AudioServiceActivity() {

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // Ensure the latest intent is stored so plugins relying on Activity#getIntent can read it.
        setIntent(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            INSTALL_INFO_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getInstallInfo" -> {
                    try {
                        val packageInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            packageManager.getPackageInfo(
                                packageName,
                                PackageManager.PackageInfoFlags.of(0),
                            )
                        } else {
                            @Suppress("DEPRECATION")
                            packageManager.getPackageInfo(packageName, 0)
                        }
                        result.success(
                            hashMapOf(
                                "firstInstallTime" to packageInfo.firstInstallTime,
                                "lastUpdateTime" to packageInfo.lastUpdateTime,
                            ),
                        )
                    } catch (e: Exception) {
                        result.error("PACKAGE_INFO_ERROR", e.message, null)
                    }
                }

                "getFreeSpace" -> {
                    try {
                        val stat = StatFs(filesDir.absolutePath)
                        result.success(stat.availableBytes)
                    } catch (e: Exception) {
                        result.error("STORAGE_ERROR", e.message, null)
                    }
                }

                else -> result.notImplemented()
            }
        }

        val rhinoChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            RhinoJsChannel.CHANNEL
        )
        rhinoChannel.setMethodCallHandler(RhinoJsChannel(rhinoChannel))

        val downloadChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            DOWNLOAD_CHANNEL
        )
        DownloadForegroundService.actionChannel = downloadChannel
        downloadChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "requestNotificationPermission" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                        checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
                    ) {
                        requestPermissions(
                            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                            9101,
                        )
                    }
                    result.success(null)
                }
                "getPendingDownloadActions" -> {
                    result.success(PendingDownloadActions.list(this))
                }
                "clearPendingDownloadActions" -> {
                    val args = call.arguments as? Map<*, *>
                    val ids = (args?.get("ids") as? List<*>)
                        ?.filterIsInstance<String>() ?: emptyList()
                    PendingDownloadActions.clear(this, ids)
                    result.success(null)
                }
                "showDownload" -> {
                    val args = call.arguments as? Map<*, *>
                    // Dart is driving this task again: drop stale
                    // persisted actions from before this run.
                    (args?.get("key") as? String)?.let {
                        PendingDownloadActions.clearForKey(this, it)
                    }
                    val intent = Intent(this, DownloadForegroundService::class.java).apply {
                        action = DownloadForegroundService.ACTION_SHOW
                        putExtra(DownloadForegroundService.EXTRA_KEY, args?.get("key") as? String)
                        putExtra(DownloadForegroundService.EXTRA_TITLE, args?.get("title") as? String)
                        putExtra(DownloadForegroundService.EXTRA_TEXT, args?.get("text") as? String)
                        putExtra(DownloadForegroundService.EXTRA_DONE, (args?.get("done") as? Number)?.toInt() ?: 0)
                        putExtra(DownloadForegroundService.EXTRA_TOTAL, (args?.get("total") as? Number)?.toInt() ?: 0)
                        putExtra(DownloadForegroundService.EXTRA_STATE, args?.get("state") as? String)
                    }
                    startDownloadService(intent)
                    result.success(null)
                }
                "removeDownload" -> {
                    val args = call.arguments as? Map<*, *>
                    val intent = Intent(this, DownloadForegroundService::class.java).apply {
                        action = DownloadForegroundService.ACTION_REMOVE
                        putExtra(DownloadForegroundService.EXTRA_KEY, args?.get("key") as? String)
                    }
                    startDownloadService(intent)
                    result.success(null)
                }
                "showDownloadComplete" -> {
                    val args = call.arguments as? Map<*, *>
                    DownloadForegroundService.showComplete(
                        this,
                        args?.get("key") as? String ?: "",
                        args?.get("title") as? String ?: "下载完成",
                        args?.get("text") as? String ?: "",
                    )
                    result.success(null)
                }
                "scheduleDownloadRecovery" -> {
                    val args = call.arguments as? Map<*, *>
                    DownloadRecoveryWorker.schedule(
                        this,
                        args?.get("unfinished") as? Boolean ?: false,
                        args?.get("title") as? String,
                        (args?.get("count") as? Number)?.toInt() ?: 0,
                    )
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun startDownloadService(intent: Intent) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
        } catch (e: Exception) {
            // Foreground-service start restrictions: download itself
            // continues in Dart; notification is best-effort.
        }
    }

    companion object {
        private const val INSTALL_INFO_CHANNEL = "com.wanx.reader.v2/install_info"
        private const val DOWNLOAD_CHANNEL = "com.wanx.reader.v2/download_service"
    }
}
