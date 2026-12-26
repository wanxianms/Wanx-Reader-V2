package com.wanx.reader.v2

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/**
 * Notification actions (pause/resume/cancel) persisted in
 * SharedPreferences before being forwarded to Dart.
 *
 * A notification tap can start this process without a Flutter
 * engine (the user swiped the app away, or Android killed it):
 * forwarding through the MethodChannel then goes nowhere and the
 * tap used to be lost. Now every action is committed to prefs
 * first; Dart consumes and clears them on next launch
 * (DownloadNotification.consumePendingActions). Live delivery
 * clears its own persisted copy by id, and replay is idempotent.
 */
object PendingDownloadActions {

    private const val PREFS = "wanx_download_actions"
    private const val KEY_PENDING = "pending"

    /** Persist [action] for [key]; returns the action id. */
    @Synchronized
    fun add(context: Context, action: String, key: String): String {
        val now = System.currentTimeMillis()
        val id = "$now-${(Math.random() * 1_000_000).toInt()}"
        val array = readArray(context)
        array.put(
            JSONObject()
                .put("id", id)
                .put("action", action)
                .put("key", key)
                .put("at", now),
        )
        writeArray(context, array)
        return id
    }

    /** All persisted actions, oldest first, as channel-ready maps. */
    @Synchronized
    fun list(context: Context): List<Map<String, Any>> {
        val array = readArray(context)
        val result = mutableListOf<Map<String, Any>>()
        for (i in 0 until array.length()) {
            val obj = array.optJSONObject(i) ?: continue
            result.add(
                hashMapOf(
                    "id" to obj.optString("id"),
                    "action" to obj.optString("action"),
                    "key" to obj.optString("key"),
                    "at" to obj.optLong("at"),
                ),
            )
        }
        return result
    }

    /** Remove exactly the actions Dart has consumed. */
    @Synchronized
    fun clear(context: Context, ids: Collection<String>) {
        if (ids.isEmpty()) return
        val idSet = ids.toSet()
        val array = readArray(context)
        val kept = JSONArray()
        for (i in 0 until array.length()) {
            val obj = array.optJSONObject(i) ?: continue
            if (obj.optString("id") !in idSet) kept.put(obj)
        }
        writeArray(context, kept)
    }

    /**
     * A fresh download notification for [key] means Dart is alive
     * and driving this task again; a persisted action for it from
     * before this run is stale and must not replay later. Only
     * actions older than a minute are dropped here, so a tap that
     * was just persisted (and not yet handled by Dart) is never
     * cleared by a progress notification racing it.
     */
    @Synchronized
    fun clearForKey(context: Context, key: String) {
        val cutoff = System.currentTimeMillis() - 60_000
        val array = readArray(context)
        val kept = JSONArray()
        var changed = false
        for (i in 0 until array.length()) {
            val obj = array.optJSONObject(i) ?: continue
            if (obj.optString("key") == key && obj.optLong("at") < cutoff) {
                changed = true
            } else {
                kept.put(obj)
            }
        }
        if (changed) writeArray(context, kept)
    }

    private fun readArray(context: Context): JSONArray {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY_PENDING, null)
        if (raw.isNullOrEmpty()) return JSONArray()
        return try {
            JSONArray(raw)
        } catch (e: Exception) {
            JSONArray()
        }
    }

    private fun writeArray(context: Context, array: JSONArray) {
        // commit(), not apply(): the whole point is surviving an
        // immediate process death after the tap.
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString(KEY_PENDING, array.toString())
            .commit()
    }
}
