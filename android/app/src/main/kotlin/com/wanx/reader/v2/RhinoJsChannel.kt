package com.wanx.reader.v2

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.mozilla.javascript.ClassShutter
import org.mozilla.javascript.Context
import org.mozilla.javascript.ContextFactory
import org.mozilla.javascript.Script
import org.mozilla.javascript.Scriptable
import org.mozilla.javascript.ScriptableObject
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.zip.GZIPInputStream
import org.json.JSONArray
import org.json.JSONObject

/**
 * Rhino JS engine channel (Legado/MD3-style behaviour, own code):
 * every eval runs synchronously on a dedicated thread in a fresh
 * scope, so no state leaks between sources and there is no WebView
 * readiness race. The Dart side sends the same wrapped script it
 * would send to the WebView engine (bridge objects java/source/
 * book/chapter/cache/cookie are implemented inside that wrapper,
 * state round-trips as JSON), and falls back to WebView when this
 * channel reports an error (e.g. syntax Rhino cannot parse).
 *
 * java.ajax stays two-pass for now: the wrapper throws a marker,
 * Dart fetches through its HTTP layer (headers/cookies/throttling)
 * and re-runs. A later phase can add a blocking native ajax bridge
 * on this thread; the channel contract does not need to change.
 */
class RhinoJsChannel(private val channel: MethodChannel) :
    MethodChannel.MethodCallHandler {

    private val executor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "wanx-rhino").apply { isDaemon = true }
    }
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "eval" -> {
                val args = call.arguments as? Map<*, *>
                val script = args?.get("script") as? String
                val jsLib = args?.get("jsLib") as? String ?: ""
                @Suppress("UNCHECKED_CAST")
                val ajaxHeaders = (args?.get("ajaxHeaders") as? Map<String, String>)
                    ?: emptyMap()
                val timeoutMs = (args?.get("timeoutMs") as? Number)?.toLong()
                    ?: DEFAULT_TIMEOUT_MS
                if (script == null) {
                    result.error("RHINO_BAD_ARGS", "script missing", null)
                    return
                }
                executor.execute {
                    try {
                        val value = eval(script, jsLib, ajaxHeaders, timeoutMs)
                        mainHandler.post { result.success(value) }
                    } catch (e: Throwable) {
                        mainHandler.post {
                            result.error(
                                "RHINO_ERROR",
                                e.message ?: e.javaClass.simpleName,
                                null,
                            )
                        }
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    /** Bridge object exposed to scripts for toast callbacks. */
    inner class ToastBridge {
        @Suppress("unused")
        fun toast(message: String) {
            mainHandler.post { channel.invokeMethod("toast", message) }
        }
    }

    /** Compiled jsLib cache keyed by content hash. */
    private val libCache = ConcurrentHashMap<String, Script>()

    @Volatile
    private var sharedScope: ScriptableObject? = null

    /** Sealed shared scope: standard objects, never mutated by evals. */
    private fun sharedScope(cx: Context): ScriptableObject {
        sharedScope?.let { return it }
        synchronized(this) {
            sharedScope?.let { return it }
            val scope = cx.initStandardObjects()
            cx.evaluateString(scope, PRELUDE, "wanx-prelude", 1, null)
            scope.sealObject()
            sharedScope = scope
            return scope
        }
    }

    private fun compiledLib(cx: Context, jsLib: String): Script? {
        if (jsLib.isEmpty()) return null
        val hash = MessageDigest.getInstance("SHA-256")
            .digest(jsLib.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        return libCache.getOrPut(hash) {
            cx.compileString(jsLib, "wanx-jslib", 1, null)
        }
    }

    /** Runs the cached compiled jsLib in the eval's child scope. */
    inner class LibBridge(
        private val cx: Context,
        private val scope: Scriptable,
        private val lib: Script?,
    ) {
        @Suppress("unused")
        fun evalLib(): Any? = lib?.exec(cx, scope)
    }

    /**
     * Blocking synchronous ajax on the Rhino thread (Legado
     * java.ajax semantics): returns the body string; connect uses
     * fetchFull for status/headers; fetchAll runs concurrently.
     * Headers/cookies are per-source, supplied by Dart per eval —
     * no singleton cookie/cache state here.
     */
    inner class AjaxBridge(private val baseHeaders: Map<String, String>) {
        @Suppress("unused")
        fun fetch(url: String, optionsJson: String): String =
            fetchFull(url, optionsJson).getString("body")

        @Suppress("unused")
        fun fetchFull(url: String, optionsJson: String): JSONObject {
            val options = try {
                if (optionsJson.isEmpty() || optionsJson == "null") JSONObject()
                else JSONObject(optionsJson)
            } catch (e: Exception) {
                JSONObject()
            }
            val conn = URL(url).openConnection() as HttpURLConnection
            conn.connectTimeout = 15_000
            conn.readTimeout = 20_000
            conn.instanceFollowRedirects = true
            conn.requestMethod =
                options.optString("method", "GET").uppercase()
            baseHeaders.forEach { (k, v) -> conn.setRequestProperty(k, v) }
            val headers = options.optJSONObject("headers")
            headers?.keys()?.forEach { k ->
                conn.setRequestProperty(k, headers.optString(k))
            }
            if (conn.getRequestProperty("User-Agent") == null) {
                conn.setRequestProperty(
                    "User-Agent",
                    "Mozilla/5.0 (Linux; Android) WanxReader",
                )
            }
            val body = options.optString("body", "")
            if (body.isNotEmpty() && conn.requestMethod != "GET") {
                conn.doOutput = true
                conn.outputStream.use {
                    it.write(body.toByteArray(Charsets.UTF_8))
                }
            }
            val code = conn.responseCode
            val stream = try {
                if (code >= 400) conn.errorStream else conn.inputStream
            } catch (e: Exception) {
                conn.errorStream
            }
            var bytes = ByteArray(0)
            if (stream != null) {
                val raw = stream.use { it.readBytes() }
                bytes = if (conn.contentEncoding?.contains("gzip") == true) {
                    GZIPInputStream(raw.inputStream()).use { it.readBytes() }
                } else {
                    raw
                }
            }
            val charset = options.optString("charset", "").ifEmpty {
                conn.contentType?.substringAfter("charset=", "")
                    ?.substringBefore(";")?.trim().orEmpty()
            }.ifEmpty { "UTF-8" }
            val text = try {
                String(bytes, charset(charset))
            } catch (e: Exception) {
                String(bytes, Charsets.UTF_8)
            }
            val respHeaders = JSONObject()
            conn.headerFields.forEach { (k, v) ->
                if (k != null) respHeaders.put(k, v.joinToString(","))
            }
            conn.disconnect()
            return JSONObject()
                .put("body", text)
                .put("code", code)
                .put("headers", respHeaders)
                .put("url", conn.url.toString())
        }

        @Suppress("unused")
        fun fetchAll(requestsJson: String): String {
            val requests = JSONArray(requestsJson)
            val pool = Executors.newFixedThreadPool(
                minOf(8, maxOf(1, requests.length())),
            )
            try {
                val futures = (0 until requests.length()).map { i ->
                    pool.submit<String> {
                        val req = requests.getJSONObject(i)
                        try {
                            fetch(
                                req.optString("url"),
                                req.opt("options")?.toString() ?: "null",
                            )
                        } catch (e: Exception) {
                            ""
                        }
                    }
                }
                val out = JSONArray()
                futures.forEach { out.put(it.get()) }
                return out.toString()
            } finally {
                pool.shutdown()
            }
        }
    }

    private fun eval(
        script: String,
        jsLib: String,
        ajaxHeaders: Map<String, String>,
        timeoutMs: Long,
    ): String {
        val factory = DeadlineContextFactory(
            System.currentTimeMillis() + timeoutMs,
        )
        val cx = factory.enterContext()
        try {
            // Interpreted mode: required on Android (no bytecode gen).
            cx.optimizationLevel = -1
            cx.languageVersion = Context.VERSION_ES6
            cx.maximumInterpreterStackDepth = 1000
            cx.setClassShutter(ClassShutter { className ->
                // Book-source scripts are user-imported: keep them
                // away from filesystem/process/reflection. The
                // wrapper provides its own Packages shim for the
                // crypto/string classes sources actually use.
                !className.startsWith("java.io.") &&
                    !className.startsWith("java.nio.file") &&
                    !className.startsWith("java.net.") &&
                    !className.startsWith("java.lang.reflect") &&
                    className != "java.lang.Runtime" &&
                    className != "java.lang.ProcessBuilder" &&
                    className != "java.lang.Class" &&
                    className != "java.lang.ClassLoader" &&
                    className != "java.lang.System"
            })
            // Child scope per eval off the sealed shared scope:
            // bindings injected here never leak into other sources.
            val shared = sharedScope(cx)
            val scope = cx.newObject(shared)
            scope.parentScope = shared
            scope.prototype = null
            ScriptableObject.putProperty(scope, "__wanxToastBridge", ToastBridge())
            ScriptableObject.putProperty(
                scope, "__wanxAjaxBridge", AjaxBridge(ajaxHeaders),
            )
            ScriptableObject.putProperty(
                scope, "__wanxLibBridge",
                LibBridge(cx, scope, compiledLib(cx, jsLib)),
            )
            // Mutable browser shims are per-eval (child scope), never
            // shared: storage/document state must not cross sources.
            cx.evaluateString(scope, PER_EVAL_PRELUDE, "wanx-per-eval", 1, null)
            val value = cx.evaluateString(scope, script, "wanx-source", 1, null)
            return Context.toString(value)
        } finally {
            Context.exit()
        }
    }

    /**
     * Enforces the eval deadline inside the interpreter: a script
     * in an infinite loop is aborted instead of wedging the thread
     * (and with it every later source, as the WebView queue did).
     */
    private class DeadlineContextFactory(
        private val deadlineMs: Long,
    ) : ContextFactory() {
        override fun makeContext(): Context {
            val cx = super.makeContext()
            cx.setInstructionObserverThreshold(10_000)
            return cx
        }

        override fun observeInstructionCount(cx: Context, instructionCount: Int) {
            if (System.currentTimeMillis() > deadlineMs) {
                throw Error("JS 执行超时（Rhino）")
            }
        }
    }

    companion object {
        const val CHANNEL = "com.wanx.reader.v2/rhino_js"
        private const val DEFAULT_TIMEOUT_MS = 20_000L

        // Browser-environment shims the shared wrapper expects.
        // Fresh scope per eval makes the wrapper's snapshot/restore
        // hygiene harmless; these only need to exist and not throw.
        private const val PER_EVAL_PRELUDE = """
function __wanxStorage() {
  var data = {};
  return {
    get length() { return Object.keys(data).length; },
    key: function(i) { return Object.keys(data)[i] || null; },
    getItem: function(k) { return Object.prototype.hasOwnProperty.call(data, k) ? data[k] : null; },
    setItem: function(k, v) { data[String(k)] = String(v); },
    removeItem: function(k) { delete data[k]; },
    clear: function() { data = {}; }
  };
}
var localStorage = __wanxStorage();
var sessionStorage = __wanxStorage();
var document = {
  body: { innerHTML: '', textContent: '' },
  documentElement: { innerHTML: '' },
  cookie: '',
  title: '',
  createElement: function() {
    return { innerHTML: '', textContent: '', style: {},
      setAttribute: function(){}, getAttribute: function(){ return null; },
      appendChild: function(c){ return c; } };
  },
  querySelector: function(){ return null; },
  querySelectorAll: function(){ return []; },
  getElementById: function(){ return null; },
  addEventListener: function(){},
  removeEventListener: function(){}
};
function __wanxEvalLib() { return __wanxLibBridge.evalLib(); }
function __wanxAjaxSync(url, optionsJson) {
  return String(__wanxAjaxBridge.fetch(String(url), String(optionsJson)));
}
function __wanxAjaxFullSync(url, optionsJson) {
  return String(__wanxAjaxBridge.fetchFull(String(url), String(optionsJson)));
}
function __wanxAjaxAllSync(requestsJson) {
  return String(__wanxAjaxBridge.fetchAll(String(requestsJson)));
}
window.flutter_inappwebview = {
  callHandler: function(name, msg) {
    if (name === 'wanxToast') __wanxToastBridge.toast(String(msg));
    return null;
  }
};
function alert(msg) { __wanxToastBridge.toast(String(msg)); }
"""

        private const val PRELUDE = """
var window = this;
var self = this;
var globalThis = this;
var navigator = { userAgent: 'Mozilla/5.0 (Linux; Android) WanxReader' };
var location = { href: '', protocol: 'https:', host: '', hostname: '', pathname: '/' };
var history = { length: 1, back: function(){}, forward: function(){}, go: function(){} };
var console = { log: function(){}, info: function(){}, warn: function(){}, error: function(){}, debug: function(){} };
function setTimeout(fn, ms) { return 0; }
function setInterval(fn, ms) { return 0; }
function clearTimeout(id) {}
function clearInterval(id) {}
function addEventListener(type, fn) {}
function removeEventListener(type, fn) {}
window.flutter_inappwebview = {
  callHandler: function(name, msg) {
    if (name === 'wanxToast') __wanxToastBridge.toast(String(msg));
    return null;
  }
};
if (typeof atob === 'undefined') {
  var atob = function(s) {
    var bytes = java.util.Base64.getDecoder().decode(String(s));
    var out = '';
    for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i] & 0xff);
    return out;
  };
  var btoa = function(s) {
    var str = String(s), bytes = [];
    for (var i = 0; i < str.length; i++) bytes.push(str.charCodeAt(i) & 0xff);
    return String(java.util.Base64.getEncoder().encodeToString(bytes));
  };
}
if (typeof Promise === 'undefined') {
  var Promise = function(executor) {
    var self = this;
    this._state = 'pending'; this._value = undefined; this._handlers = [];
    function settle(state, value) {
      if (self._state !== 'pending') return;
      self._state = state; self._value = value;
      self._handlers.forEach(function(h){ h(); });
    }
    try {
      executor(function(v){ settle('fulfilled', v); },
               function(e){ settle('rejected', e); });
    } catch (e) { settle('rejected', e); }
  };
  Promise.prototype.then = function(onFulfilled, onRejected) {
    var self = this;
    return new Promise(function(resolve, reject) {
      function run() {
        try {
          if (self._state === 'fulfilled') {
            resolve(onFulfilled ? onFulfilled(self._value) : self._value);
          } else if (onRejected) {
            resolve(onRejected(self._value));
          } else {
            reject(self._value);
          }
        } catch (e) { reject(e); }
      }
      if (self._state === 'pending') self._handlers.push(run); else run();
    });
  };
  Promise.prototype.catch = function(onRejected) { return this.then(null, onRejected); };
  Promise.resolve = function(v) { return new Promise(function(r){ r(v); }); };
  Promise.reject = function(e) { return new Promise(function(_, r){ r(e); }); };
  Promise.all = function(list) {
    return new Promise(function(resolve, reject) {
      var out = [], left = list.length;
      if (!left) { resolve(out); return; }
      list.forEach(function(p, i) {
        Promise.resolve(p).then(function(v) {
          out[i] = v; if (--left === 0) resolve(out);
        }, reject);
      });
    });
  };
}
if (typeof Proxy === 'undefined') {
  var Proxy = function(target, handler) { return target; };
}
"""
    }
}
