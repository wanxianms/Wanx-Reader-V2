package com.wanx.reader.v2

import android.os.Handler
import android.os.Looper
import androidx.annotation.Keep
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import org.mozilla.javascript.BaseFunction
import org.mozilla.javascript.ClassShutter
import org.mozilla.javascript.Context
import org.mozilla.javascript.ContextFactory
import org.mozilla.javascript.Script
import org.mozilla.javascript.Scriptable
import org.mozilla.javascript.ScriptableObject
import org.mozilla.javascript.Undefined
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.nio.charset.Charset
import java.nio.charset.CodingErrorAction
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.ArrayDeque
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Future
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.ThreadFactory
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.GZIPInputStream
import java.util.zip.InflaterInputStream

/**
 * Rhino JS engine channel (Legado-style behaviour, own code).
 *
 * Scope layout per eval (nothing writable is shared between evals):
 *
 *   child scope     wrapper script runs here; window/self/globalThis
 *                   point at the child itself, so every assignment the
 *                   wrapper makes on window.* lands on a per-eval
 *                   object, never on a scope shared with other evals.
 *     parentScope = libScope
 *   libScope        per-eval jsLib execution scope (parentScope null,
 *                   prototype = per-eval standard scope). The compiled
 *                   jsLib (cached by content hash) execs here, and the
 *                   Legado bindings (java/source/result/cache/baseUrl/
 *                   cookie/book/chapter/src/nextChapterUrl/...) are
 *                   injected here as live getter/setters delegating to
 *                   the wrapper scope object, so bare references inside
 *                   jsLib functions resolve to this eval's bindings.
 *                   Implicit globals also land here (it is the top
 *                   scope), instead of throwing on the sealed
 *                   standard scope. Discarded after the eval: no cross-source
 *                   state, and concurrent evals of different sources
 *                   each get their own libScope + bindings.
 *   standard scope  fresh standard objects + pure polyfills per eval
 *                   (never cached/shared), reached through
 *                   libScope's prototype chain, so prototype
 *                   pollution (Object.prototype, String.prototype
 *                   wrappers, ...) dies with the eval.
 *
 * Channel protocol (Dart side):
 *
 *   eval (args map):
 *     script: String (required)        wrapped script, as before
 *     jsLib: String                    resolved jsLib source, as before
 *     ajaxHeaders: Map<String,String>  source headers for sync ajax.
 *                                      A Cookie entry is treated as
 *                                      scoped (see cookieScopeHost) and
 *                                      is never sent to other hosts.
 *     timeoutMs: Number                total budget incl. queue wait
 *                                      (default 20000, cap 120000)
 *     evalId: String (optional)        unique id enabling `cancel`;
 *                                      duplicates while live are
 *                                      rejected (RHINO_DUPLICATE_EVAL_ID)
 *     sourceKey: String (optional)     bookSourceUrl; evals with the
 *                                      same key never run concurrently
 *                                      (bounded queue, RHINO_BUSY when
 *                                      full). Without it each eval is
 *                                      its own key (legacy behaviour).
 *     deadlineEpochMs: Number (opt.)   absolute wall-clock deadline;
 *                                      effective deadline is the min of
 *                                      this and now+timeoutMs
 *     cookies: Map<String,String> (opt.) host -> "a=b; c=d" snapshot of
 *                                      this source's cookie jars; the
 *                                      native jar filters by request
 *                                      host/domain/path/secure
 *     cookieScopeHost: String (opt.)   host the legacy ajaxHeaders
 *                                      Cookie belongs to (defaults to
 *                                      the host of sourceKey/baseUrl,
 *                                      else bound to the first ajax host)
 *     baseUrl: String (opt.)           seeds location.* shims
 *     ajaxMinIntervalMs: Number (opt.) per-host minimum ajax start
 *                                      interval (default 300, mirroring
 *                                      SourceHttp.minInterval; Dart
 *                                      should pass its concurrentRate-
 *                                      derived interval)
 *   cancel (args {evalId: String}) -> Boolean
 *                                      true if a live eval was
 *                                      cancelled (queued: removed and
 *                                      replied RHINO_CANCELLED; running:
 *                                      JS aborted at the next instruction
 *                                      check, blocking ajax disconnected)
 *   Reverse calls (native -> Dart):
 *     toast: String                    as before
 *     cookies: {evalId, sourceKey, url, host, setCookies: List<String>}
 *                                      raw Set-Cookie headers from every
 *                                      ajax response (incl. redirect
 *                                      hops); Dart merges them into the
 *                                      per-source jar. The native
 *                                      per-eval jar also applies them to
 *                                      later ajax calls in the same eval.
 *   Eval errors: RHINO_CANCELLED / RHINO_TIMEOUT / RHINO_BUSY /
 *   RHINO_DUPLICATE_EVAL_ID / RHINO_BAD_ARGS / RHINO_ERROR /
 *   RHINO_BRIDGE_MISSING (bridge self-check failed; message carries
 *   the stage, register or prelude, the scope, child or lib, and the
 *   missing names). Dart must
 *   not fall back to WebView for RHINO_CANCELLED/RHINO_TIMEOUT.
 *
 * JS bridge surface used by the wrapper (unchanged names):
 *   __wanxEvalLib(scope?)   exec compiled jsLib in libScope; pass the
 *                           wrapper scope object (__scope) so bindings
 *                           stay live (result updates both ways).
 *                           Without it, bindings delegate to window
 *                           (result is then a snapshot).
 *   __wanxAjaxSync(url, optionsJson) -> body String; throws on
 *                           network failure / cancel / timeout (error
 *                           message contains RHINO_CANCELLED or
 *                           RHINO_TIMEOUT for those two; the wrapper
 *                           must not two-pass-retry those).
 *   __wanxAjaxFullSync(url, optionsJson) -> JSON String
 *                           {body, code, message, headers, url,
 *                            setCookies} with the real status code.
 *   __wanxAjaxAllSync(requestsJson) -> JSON String, array aligned with
 *                           the requests: {ok:true, body, code,
 *                           message, headers, url, setCookies} or
 *                           {ok:false, error, url}. Failures are never
 *                           disguised as empty bodies. (Changed from
 *                           the old array-of-body-strings: the Dart
 *                           wrapper must adapt.)
 *   optionsJson fields: method, headers (object), body (string),
 *                           charset (response decode override),
 *                           bodyCharset (request body encoding,
 *                           default UTF-8).
 */
@Keep
class RhinoJsChannel(private val channel: MethodChannel) :
    MethodChannel.MethodCallHandler {

    private val mainHandler = Handler(Looper.getMainLooper())

    private fun daemonFactory(name: String) = ThreadFactory { r ->
        Thread(r, name).apply { isDaemon = true }
    }

    /** Eval workers; the dispatcher only submits when a slot is free. */
    private val executor = ThreadPoolExecutor(
        MAX_CONCURRENT_EVALS, MAX_CONCURRENT_EVALS,
        0L, TimeUnit.MILLISECONDS,
        LinkedBlockingQueue(MAX_CONCURRENT_EVALS * 2),
        daemonFactory("wanx-rhino"),
        ThreadPoolExecutor.AbortPolicy(),
    )

    /** Shared bounded pool for ajaxAll fan-out across evals. */
    private val ajaxExecutor = ThreadPoolExecutor(
        MAX_AJAX_THREADS, MAX_AJAX_THREADS,
        60L, TimeUnit.SECONDS,
        LinkedBlockingQueue(MAX_AJAX_QUEUE),
        daemonFactory("wanx-rhino-ajax"),
        ThreadPoolExecutor.AbortPolicy(),
    ).apply { allowCoreThreadTimeOut(true) }

    /** Deadline watchdog / force-reply grace timers. */
    private val scheduler = ScheduledThreadPoolExecutor(
        1, daemonFactory("wanx-rhino-watchdog"),
    ).apply { removeOnCancelPolicy = true }

    // ---- Dispatcher state (guarded by lock) -----------------------
    private val lock = Any()
    private val pending = ArrayDeque<EvalJob>()
    private val runningKeys = HashSet<String>()
    private var activeCount = 0
    private val jobsById = ConcurrentHashMap<String, EvalJob>()

    /** Per-host ajax start gates (rate limiting). */
    private val hostGates = ConcurrentHashMap<String, HostGate>()

    private class HostGate {
        var nextStartMs: Long = 0L
    }

    /** Abort carrying the channel error code to reply with. */
    class EvalAbort(val code: String, message: String) :
        Exception(message)

    private class AjaxException(message: String) : Exception(message)

    inner class EvalJob(
        val evalId: String,
        val sourceKey: String?,
        val queueKey: String,
        val script: String,
        val jsLib: String,
        val baseHeaders: Map<String, String>,
        val legacyCookie: String,
        val cookieScopeHost: String?,
        val cookieSeed: Map<String, String>,
        val baseUrl: String?,
        val minIntervalMs: Long,
        val deadlineMs: Long,
        private val result: MethodChannel.Result,
    ) {
        val replied = AtomicBoolean(false)
        val cancelled = AtomicBoolean(false)
        @Volatile var cancelReason: String? = null
        @Volatile var workerThread: Thread? = null
        @Volatile var watchdog: ScheduledFuture<*>? = null
        val forceReplyScheduled = AtomicBoolean(false)
        val connections: MutableSet<HttpURLConnection> =
            ConcurrentHashMap.newKeySet()

        fun replySuccess(value: String) {
            if (replied.compareAndSet(false, true)) {
                mainHandler.post { result.success(value) }
            }
        }

        fun replyError(code: String, message: String) {
            if (replied.compareAndSet(false, true)) {
                mainHandler.post { result.error(code, message, null) }
            }
        }

        fun abortError(): EvalAbort =
            if (cancelReason == "timeout") {
                EvalAbort("RHINO_TIMEOUT", TIMEOUT_MESSAGE)
            } else {
                EvalAbort("RHINO_CANCELLED", CANCELLED_MESSAGE)
            }

        /** Throws when cancelled or past the deadline. */
        fun checkAbort() {
            if (cancelled.get()) throw abortError()
            if (System.currentTimeMillis() > deadlineMs) {
                throw EvalAbort("RHINO_TIMEOUT", TIMEOUT_MESSAGE)
            }
        }

        fun remainingMs(): Long =
            deadlineMs - System.currentTimeMillis()

        fun disconnectAll() {
            connections.forEach { conn ->
                try {
                    conn.disconnect()
                } catch (e: Exception) {
                    // Best effort: the read timeout still bounds it.
                }
            }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "eval" -> onEval(call, result)
            "cancel" -> {
                val args = call.arguments as? Map<*, *>
                val evalId = (args?.get("evalId") as? String)
                    ?: (call.arguments as? String)
                val job = evalId?.let { jobsById[it] }
                result.success(job != null && cancelJob(job, "cancelled"))
            }
            else -> result.notImplemented()
        }
    }

    private fun onEval(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments as? Map<*, *>
        val script = args?.get("script") as? String
        if (args == null || script == null) {
            result.error("RHINO_BAD_ARGS", "script missing", null)
            return
        }
        val now = System.currentTimeMillis()
        val timeoutMs = ((args["timeoutMs"] as? Number)?.toLong()
            ?: DEFAULT_TIMEOUT_MS).coerceIn(1L, MAX_TIMEOUT_MS)
        var deadlineMs = now + timeoutMs
        (args["deadlineEpochMs"] as? Number)?.toLong()?.let {
            if (it < deadlineMs) deadlineMs = it
        }
        if (deadlineMs <= now) {
            result.error("RHINO_TIMEOUT", TIMEOUT_MESSAGE, null)
            return
        }
        val evalId = (args["evalId"] as? String)?.takeIf { it.isNotEmpty() }
            ?: UUID.randomUUID().toString()
        val sourceKey = (args["sourceKey"] as? String)
            ?.takeIf { it.isNotEmpty() }
        val baseUrl = (args["baseUrl"] as? String)?.takeIf { it.isNotEmpty() }
        val rawHeaders = stringMap(args["ajaxHeaders"])
        var legacyCookie = ""
        val baseHeaders = LinkedHashMap<String, String>()
        rawHeaders.forEach { (k, v) ->
            if (k.equals("Cookie", ignoreCase = true)) {
                legacyCookie = v
            } else {
                baseHeaders[k] = v
            }
        }
        val cookieScopeHost = (args["cookieScopeHost"] as? String)
            ?.takeIf { it.isNotEmpty() }
            ?: hostOf(sourceKey) ?: hostOf(baseUrl)
        val job = EvalJob(
            evalId = evalId,
            sourceKey = sourceKey,
            queueKey = sourceKey ?: "eval:$evalId",
            script = script,
            jsLib = args["jsLib"] as? String ?: "",
            baseHeaders = baseHeaders,
            legacyCookie = legacyCookie,
            cookieScopeHost = cookieScopeHost,
            cookieSeed = stringMap(args["cookies"]),
            baseUrl = baseUrl,
            minIntervalMs = ((args["ajaxMinIntervalMs"] as? Number)
                ?.toLong() ?: DEFAULT_MIN_INTERVAL_MS)
                .coerceIn(0L, MAX_MIN_INTERVAL_MS),
            deadlineMs = deadlineMs,
            result = result,
        )
        if (jobsById.putIfAbsent(evalId, job) != null) {
            result.error(
                "RHINO_DUPLICATE_EVAL_ID",
                "evalId already live: $evalId",
                null,
            )
            return
        }
        synchronized(lock) {
            if (pending.size >= MAX_PENDING_EVALS) {
                jobsById.remove(evalId, job)
                result.error(
                    "RHINO_BUSY",
                    "Rhino eval queue full ($MAX_PENDING_EVALS)",
                    null,
                )
                return
            }
            pending.addLast(job)
        }
        // Deadline counts queue wait too: a queued job past its
        // deadline is removed and replied, never run late.
        job.watchdog = scheduler.schedule(
            { cancelJob(job, "timeout") },
            (deadlineMs - System.currentTimeMillis()).coerceAtLeast(0L),
            TimeUnit.MILLISECONDS,
        )
        synchronized(lock) { pumpLocked() }
    }

    /**
     * Starts queued jobs while a worker slot is free, skipping jobs
     * whose source is already running (same source serial, different
     * sources parallel, no head-of-line blocking). Caller holds lock.
     */
    private fun pumpLocked() {
        while (activeCount < MAX_CONCURRENT_EVALS) {
            val job = pending.firstOrNull { it.queueKey !in runningKeys }
                ?: return
            pending.remove(job)
            runningKeys.add(job.queueKey)
            activeCount++
            try {
                executor.execute { runJob(job) }
            } catch (e: RejectedExecutionException) {
                runningKeys.remove(job.queueKey)
                activeCount--
                jobsById.remove(job.evalId, job)
                job.watchdog?.cancel(false)
                job.replyError("RHINO_BUSY", "Rhino eval pool busy")
            }
        }
    }

    private fun runJob(job: EvalJob) {
        job.workerThread = Thread.currentThread()
        Thread.interrupted() // clear any stale interrupt from a prior job
        try {
            job.checkAbort()
            val value = eval(job)
            // A cancel/timeout that landed while the script was
            // finishing (or was caught inside JS) still wins: the
            // wrapper result (and its store writes) is discarded.
            if (job.cancelled.get()) throw job.abortError()
            job.replySuccess(value)
        } catch (e: EvalAbort) {
            job.replyError(e.code, e.message ?: e.code)
        } catch (e: Throwable) {
            if (job.cancelled.get()) {
                val abort = job.abortError()
                job.replyError(abort.code, abort.message ?: abort.code)
            } else if (job.remainingMs() <= 0) {
                job.replyError("RHINO_TIMEOUT", TIMEOUT_MESSAGE)
            } else {
                job.replyError(
                    "RHINO_ERROR",
                    e.message ?: e.javaClass.simpleName,
                )
            }
        } finally {
            job.watchdog?.cancel(false)
            jobsById.remove(job.evalId, job)
            job.workerThread = null
            Thread.interrupted()
            synchronized(lock) {
                activeCount--
                runningKeys.remove(job.queueKey)
                pumpLocked()
            }
        }
    }

    /**
     * Cancels a queued or running job. Queued jobs are removed and
     * replied immediately. Running jobs get the flag set, blocking
     * ajax connections disconnected and the worker interrupted; the
     * worker replies when it unwinds, with a force-reply after a
     * grace period so a wedged thread cannot hold the Dart future
     * (its source slot is still held until the thread actually exits,
     * preserving same-source serialisation).
     */
    private fun cancelJob(job: EvalJob, reason: String): Boolean {
        if (job.replied.get()) return false
        if (job.cancelled.compareAndSet(false, true)) {
            job.cancelReason = reason
        }
        job.disconnectAll()
        job.workerThread?.interrupt()
        val wasQueued = synchronized(lock) { pending.remove(job) }
        if (wasQueued) {
            job.watchdog?.cancel(false)
            jobsById.remove(job.evalId, job)
            val abort = job.abortError()
            job.replyError(abort.code, abort.message ?: abort.code)
            synchronized(lock) { pumpLocked() }
        } else if (job.forceReplyScheduled.compareAndSet(false, true)) {
            scheduler.schedule(
                {
                    val abort = job.abortError()
                    job.replyError(abort.code, abort.message ?: abort.code)
                },
                FORCE_REPLY_GRACE_MS,
                TimeUnit.MILLISECONDS,
            )
        }
        return true
    }

    /** Bridge object exposed to scripts for toast callbacks. */
    @Keep
    inner class ToastBridge {
        @Keep
        @Suppress("unused")
        fun toast(message: String) {
            mainHandler.post { channel.invokeMethod("toast", message) }
        }
    }

    /** Compiled jsLib cache keyed by content hash, LRU-bounded. */
    private val libCacheLock = Any()
    private val libCache =
        object : LinkedHashMap<String, Script>(16, 0.75f, true) {
            override fun removeEldestEntry(
                eldest: MutableMap.MutableEntry<String, Script>?,
            ): Boolean = size > MAX_CACHED_LIBS
        }

    /**
     * Fresh standard-object scope for one eval: standard objects +
     * pure polyfills only, built anew every eval and never cached.
     * A globally shared scope would let one source pollute
     * Object.prototype / String.prototype for every later source;
     * here such mutations (including wrapper-injected helpers like
     * String.prototype.getBytes) only affect this eval and are
     * discarded with it. No window/self/globalThis and no mutable
     * browser shims live here.
     */
    private fun standardScope(cx: Context): ScriptableObject {
        val scope = cx.initStandardObjects()
        cx.evaluateString(scope, SHARED_PRELUDE, "wanx-prelude", 1, null)
        scope.sealObject()
        return scope
    }

    private fun compiledLib(cx: Context, jsLib: String): Script? {
        if (jsLib.isEmpty()) return null
        val hash = MessageDigest.getInstance("SHA-256")
            .digest(jsLib.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        synchronized(libCacheLock) { libCache[hash]?.let { return it } }
        // Compile outside the lock; a duplicate compile race is harmless.
        val compiled = cx.compileString(jsLib, "wanx-jslib", 1, null)
        synchronized(libCacheLock) {
            libCache[hash]?.let { return it }
            libCache[hash] = compiled
        }
        return compiled
    }

    /** Live binding getter delegating to the wrapper scope object. */
    private class BindingGetter(
        private val source: Scriptable,
        private val name: String,
    ) : BaseFunction() {
        override fun call(
            cx: Context?,
            scope: Scriptable?,
            thisObj: Scriptable?,
            args: Array<out Any?>?,
        ): Any {
            val value = ScriptableObject.getProperty(source, name)
            return if (value == Scriptable.NOT_FOUND) {
                Undefined.instance
            } else {
                value
            }
        }
    }

    private class BindingSetter(
        private val source: Scriptable,
        private val name: String,
    ) : BaseFunction() {
        override fun call(
            cx: Context?,
            scope: Scriptable?,
            thisObj: Scriptable?,
            args: Array<out Any?>?,
        ): Any {
            val value = args?.firstOrNull() ?: Undefined.instance
            ScriptableObject.putProperty(source, name, value)
            return value
        }
    }

    /**
     * JS-visible bridge function backed directly by a Kotlin lambda.
     * Registering bridges this way involves no JS->Java reflection
     * by method name, so R8 renaming of the bridge classes/methods,
     * class-visibility rules or the class shutter cannot hide
     * evalLib/fetch/toast from scripts (the failure mode where JS
     * reported "cannot find function evalLib in object ...").
     * @Keep on the bridge classes plus the proguard keep rules are
     * defence in depth, not the only line of defence.
     */
    private class BridgeFunction(
        private val handler: (Array<out Any?>) -> Any,
    ) : BaseFunction() {
        override fun call(
            cx: Context?,
            scope: Scriptable?,
            thisObj: Scriptable?,
            args: Array<out Any?>?,
        ): Any = handler(args ?: emptyArray<Any?>())
    }

    /**
     * Bridge object whose methods are read-only [BridgeFunction]s.
     * Every bridge also carries a side-effect-free ping() returning
     * "ok", so the bridge self-check can prove the JS->Kotlin call
     * path really works (not just typeof) without executing jsLib,
     * firing a network request or showing a toast.
     */
    private class BridgeObject(
        private val bridgeName: String,
        methods: Map<String, (Array<out Any?>) -> Any>,
    ) : ScriptableObject() {
        init {
            defineProperty(
                "ping", BridgeFunction { "ok" },
                ScriptableObject.READONLY or
                    ScriptableObject.PERMANENT,
            )
            for ((name, handler) in methods) {
                defineProperty(
                    name, BridgeFunction(handler),
                    ScriptableObject.READONLY or
                        ScriptableObject.PERMANENT,
                )
            }
        }

        override fun getClassName(): String = bridgeName
    }

    /** Defines [name] on [scope] as read-only + permanent. */
    private fun defineReadOnly(scope: Scriptable, name: String, value: Any) {
        val obj = scope as? ScriptableObject
        if (obj != null) {
            obj.defineProperty(
                name, value,
                ScriptableObject.READONLY or ScriptableObject.PERMANENT,
            )
        } else {
            ScriptableObject.putProperty(scope, name, value)
        }
    }

    /** Marks an existing own property read-only + permanent. */
    private fun makeReadOnly(scope: Scriptable, name: String) {
        val obj = scope as? ScriptableObject ?: return
        if (!obj.has(name, obj)) return
        try {
            obj.setAttributes(
                name,
                ScriptableObject.READONLY or ScriptableObject.PERMANENT,
            )
        } catch (e: Exception) {
            // Already permanent/read-only: nothing more to lock down.
        }
    }

    private fun strArg(args: Array<out Any?>, index: Int): String =
        args.getOrNull(index)?.let { Context.toString(it) } ?: ""

    /**
     * Bridge self-check: run from JS in one scope (child or lib)
     * right after registration (stage=register) and again after the
     * per-eval prelude (stage=prelude). It really calls each
     * bridge's ping() and checks the "ok" return value, and really
     * calls evalLib itself with the per-eval probe token (see
     * [LibBridge.evalLib]): ping alone proved a sibling method was
     * reachable, not the exact entry point whose absence was the
     * original failure. The probe neither executes jsLib nor
     * injects bindings, so it cannot disturb the real first
     * evalLib call that follows.
     * A failure aborts the eval with RHINO_BRIDGE_MISSING naming
     * the stage, scope and missing entries, instead of surfacing
     * later as an opaque script error inside a book source.
     */
    private fun verifyBridges(
        cx: Context,
        scope: Scriptable,
        scopeName: String,
        stage: String,
        checkScript: String,
    ) {
        val bad = Context.toString(
            cx.evaluateString(
                scope, checkScript,
                "wanx-bridge-check-$stage-$scopeName", 1, null,
            ),
        )
        if (bad.isNotEmpty()) {
            throw EvalAbort(
                "RHINO_BRIDGE_MISSING",
                "RHINO_BRIDGE_MISSING stage=$stage scope=$scopeName" +
                    " missing=$bad（Rhino 桥接自检失败）",
            )
        }
    }

    /**
     * Runs the cached compiled jsLib in this eval's libScope, after
     * injecting the Legado bindings into libScope as live
     * getter/setters. Bindings are per-eval (libScope is created per
     * eval), so concurrent evals never overwrite each other's
     * java/source/result/... and nothing is written to the
     * per-eval standard scope.
     */
    @Keep
    inner class LibBridge(
        private val cx: Context,
        private val childScope: Scriptable,
        private val libScope: Scriptable,
        private val lib: Script?,
        private val probeToken: Any,
    ) {
        @Keep
        @Suppress("unused")
        fun evalLib(scope: Any?): Any? {
            // Self-check probe: identity against the per-eval token
            // object registered read-only as __wanxBridgeProbe.
            // Returns before any binding injection / jsLib exec, so
            // probing never counts as jsLib initialization. A user
            // script passing the token only skips its own jsLib.
            if (scope === probeToken) return "ok"
            return runLib(scope as? Scriptable ?: childScope)
        }

        // jsLib initialization state for THIS eval. The wrapper
        // calls __wanxEvalLib once, but rule scripts / chained
        // rules can call it again in the same eval; re-executing
        // top-level jsLib would repeat its side effects (ajax,
        // counters) and throw on let/const redeclaration.
        // Legado semantics: jsLib execs once into its scope and
        // its functions read live bindings at call time, so later
        // calls only re-inject bindings from the new scope.
        private var libInitialized = false
        private var libResult: Any? = null
        private var libFailure: Throwable? = null

        private fun runLib(bindingSource: Scriptable): Any? {
            injectBindings(bindingSource)
            if (libInitialized) return libResult
            libFailure?.let { throw it }
            return try {
                val result = lib?.exec(cx, libScope)
                libResult = result
                libInitialized = true
                result
            } catch (t: Throwable) {
                // Do not re-exec a half-initialized jsLib on the
                // next call (duplicate side effects / redeclaration
                // noise); surface the original failure instead.
                // Cancellation/timeout Errors are not cached: the
                // eval is being aborted anyway.
                if (t !is Error) libFailure = t
                throw t
            }
        }

        private fun injectBindings(source: Scriptable) {
            val target = libScope as? ScriptableObject ?: return
            for (name in BINDING_NAMES) {
                if (ScriptableObject.getProperty(source, name) ==
                    Scriptable.NOT_FOUND
                ) {
                    continue
                }
                try {
                    // defineProperty on an existing accessor slot would
                    // reset it to a data property, so only define the
                    // slot once; re-injection just swaps getter/setter.
                    if (!target.has(name, target)) {
                        target.defineProperty(name, Undefined.instance, 0)
                    }
                    target.setGetterOrSetter(
                        name, 0, BindingGetter(source, name), false,
                    )
                    target.setGetterOrSetter(
                        name, 0, BindingSetter(source, name), true,
                    )
                } catch (e: Exception) {
                    // Fall back to a plain snapshot copy for this name.
                    try {
                        ScriptableObject.putProperty(
                            libScope, name,
                            ScriptableObject.getProperty(source, name),
                        )
                    } catch (ignored: Exception) {
                        // Binding stays absent; script error surfaces.
                    }
                }
            }
        }
    }

    private fun eval(job: EvalJob): String {
        val factory = DeadlineContextFactory(job)
        val cx = factory.enterContext()
        try {
            // Interpreted mode: required on Android (no bytecode gen).
            cx.optimizationLevel = -1
            cx.languageVersion = Context.VERSION_ES6
            cx.maximumInterpreterStackDepth = 1000
            // Book-source scripts are user-imported: whitelist-only
            // class access (see isVisibleClass). Filesystem, network,
            // process, reflection, android.*, kotlin.* and Rhino
            // internals are all invisible to scripts.
            cx.setClassShutter(ClassShutter { className ->
                isVisibleClass(className)
            })
            val standard = standardScope(cx)
            // libScope: top scope for this eval (implicit globals land
            // here), standard objects reached via the per-eval
            // standard prototype. child: wrapper scope on top of it.
            val libScope = cx.newObject(standard)
            libScope.prototype = standard
            libScope.parentScope = null
            val child = cx.newObject(libScope)
            child.parentScope = libScope
            child.prototype = null
            // window/self/globalThis are the child scope itself, on
            // both scopes: wrapper assignments on window.* and jsLib
            // reads of window.* hit the same per-eval object.
            for (scope in listOf(child, libScope)) {
                ScriptableObject.putProperty(scope, "window", child)
                ScriptableObject.putProperty(scope, "self", child)
                ScriptableObject.putProperty(scope, "globalThis", child)
            }
            // The same bridge objects are registered read-only/
            // permanent on both the child scope and libScope
            // (wrapper/jsLib code cannot overwrite them), wrapping
            // Kotlin lambdas via BridgeObject, so no reflection by
            // method name is involved and jsLib functions resolving
            // bare bridge names in libScope hit the same objects.
            // Self-checked in both scopes immediately after.
            val toastBridge = ToastBridge()
            val ajaxBridge = AjaxBridge(job)
            val bridgeProbe = BridgeObject("__wanxBridgeProbe", emptyMap())
            bridgeProbe.parentScope = child
            val libBridge = LibBridge(
                cx, child, libScope, compiledLib(cx, job.jsLib),
                bridgeProbe,
            )
            fun bridge(
                name: String,
                methods: Map<String, (Array<out Any?>) -> Any>,
            ): BridgeObject {
                val obj = BridgeObject(name, methods)
                obj.parentScope = child
                obj.prototype = try {
                    ScriptableObject.getObjectPrototype(child)
                } catch (e: Exception) {
                    null
                }
                return obj
            }
            val toastBridgeObj = bridge(
                "__wanxToastBridge",
                mapOf(
                    "toast" to { args: Array<out Any?> ->
                        toastBridge.toast(strArg(args, 0))
                        Undefined.instance
                    },
                ),
            )
            val ajaxBridgeObj = bridge(
                "__wanxAjaxBridge",
                mapOf(
                    "fetch" to { args: Array<out Any?> ->
                        ajaxBridge.fetch(strArg(args, 0), strArg(args, 1))
                    },
                    // JSON text, exactly what String(JSONObject)
                    // produced when this was a reflected method.
                    "fetchFull" to { args: Array<out Any?> ->
                        ajaxBridge
                            .fetchFull(strArg(args, 0), strArg(args, 1))
                            .toString()
                    },
                    "fetchAll" to { args: Array<out Any?> ->
                        ajaxBridge.fetchAll(strArg(args, 0))
                    },
                ),
            )
            val libBridgeObj = bridge(
                "__wanxLibBridge",
                mapOf(
                    "evalLib" to { args: Array<out Any?> ->
                        libBridge.evalLib(args.firstOrNull())
                            ?: Undefined.instance
                    },
                ),
            )
            for (scope in listOf(child, libScope)) {
                defineReadOnly(scope, "__wanxToastBridge", toastBridgeObj)
                defineReadOnly(scope, "__wanxAjaxBridge", ajaxBridgeObj)
                defineReadOnly(scope, "__wanxLibBridge", libBridgeObj)
                defineReadOnly(scope, "__wanxBridgeProbe", bridgeProbe)
            }
            verifyBridges(cx, child, "child", "register", BRIDGE_CHECK_REGISTER)
            verifyBridges(cx, libScope, "lib", "register", BRIDGE_CHECK_REGISTER)
            // Mutable browser shims are per-eval (child scope), never
            // shared: storage/document state must not cross sources.
            cx.evaluateString(child, PER_EVAL_PRELUDE, "wanx-per-eval", 1, null)
            // Mirror the shim objects (same references) into libScope
            // so bare document/localStorage/navigator/... and
            // this.document resolve inside jsLib functions too. The
            // shim functions keep the child as their parent scope, so
            // bridge references inside them still resolve.
            for (name in MIRRORED_SHIMS) {
                val value = ScriptableObject.getProperty(child, name)
                if (value != Scriptable.NOT_FOUND) {
                    ScriptableObject.putProperty(libScope, name, value)
                }
            }
            // Prelude bridge entry points are mirrored (same function
            // objects) into libScope and locked read-only/permanent
            // on both scopes, whichever scope the declarations
            // landed on, so wrapper or jsLib assignments cannot
            // clobber them and jsLib code can call them bare; then
            // the whole bridge surface is ping-checked again in
            // both scopes.
            for (name in BRIDGE_ENTRY_POINTS) {
                val value = ScriptableObject.getProperty(child, name)
                if (value == Scriptable.NOT_FOUND) continue
                for (scope in listOf(child, libScope)) {
                    val obj = scope as? ScriptableObject
                    if (obj != null && obj.has(name, obj)) {
                        makeReadOnly(scope, name)
                    } else {
                        defineReadOnly(scope, name, value)
                    }
                }
            }
            verifyBridges(cx, child, "child", "prelude", BRIDGE_CHECK_PRELUDE)
            verifyBridges(cx, libScope, "lib", "prelude", BRIDGE_CHECK_PRELUDE)
            seedLocation(child, job.baseUrl)
            val value = cx.evaluateString(child, job.script, "wanx-source", 1, null)
            return Context.toString(value)
        } finally {
            Context.exit()
        }
    }

    /** Seeds location.* from the eval baseUrl when Dart provides it. */
    private fun seedLocation(child: Scriptable, baseUrl: String?) {
        if (baseUrl.isNullOrEmpty()) return
        try {
            val url = URL(baseUrl)
            val location = ScriptableObject.getProperty(child, "location")
                as? Scriptable ?: return
            ScriptableObject.putProperty(location, "href", baseUrl)
            ScriptableObject.putProperty(location, "protocol", url.protocol + ":")
            ScriptableObject.putProperty(
                location, "host",
                if (url.port >= 0) "${url.host}:${url.port}" else url.host,
            )
            ScriptableObject.putProperty(location, "hostname", url.host)
            ScriptableObject.putProperty(
                location, "pathname", url.path.ifEmpty { "/" },
            )
        } catch (e: Exception) {
            // Unparseable baseUrl: leave the default shim in place.
        }
    }

    /**
     * Enforces cancellation/deadline inside the interpreter: a script
     * in an infinite loop is aborted (the thrown Error is not
     * catchable from JS) instead of wedging the thread.
     */
    private class DeadlineContextFactory(
        private val job: EvalJob,
    ) : ContextFactory() {
        override fun makeContext(): Context {
            val cx = super.makeContext()
            cx.setInstructionObserverThreshold(10_000)
            return cx
        }

        override fun observeInstructionCount(cx: Context, instructionCount: Int) {
            if (job.cancelled.get()) {
                throw Error(job.abortError().message)
            }
            if (System.currentTimeMillis() > job.deadlineMs) {
                if (job.cancelled.compareAndSet(false, true)) {
                    job.cancelReason = "timeout"
                }
                throw Error(TIMEOUT_MESSAGE)
            }
        }
    }

    // ---- Synchronous ajax -----------------------------------------

    /**
     * Blocking synchronous ajax on the Rhino thread (Legado java.ajax
     * semantics). Governed by the eval job: deadline/cancel disconnect
     * in-flight connections, per-host start-interval rate limiting,
     * per-eval cookie jar filtered by request domain (redirects are
     * followed manually so cookies/Authorization never leak
     * cross-host and Set-Cookie is captured on every hop), real status
     * codes, and charset-aware decoding (options > Content-Type >
     * meta > heuristic, GBK family via GB18030).
     */
    @Keep
    inner class AjaxBridge(private val job: EvalJob) {
        private val jar = CookieJar(job)

        /**
         * java.ajax body: an HTTP 404 is a hard failure here (the
         * 404 page body must not be handed to the source as a
         * successful result). fetchFull/fetchAll keep returning the
         * real code/body so connect/ajaxAll callers can inspect it.
         */
        @Keep
        @Suppress("unused")
        fun fetch(url: String, optionsJson: String): String {
            val result = fetchFullInternal(url, parseOptions(optionsJson))
            if (result.optInt("code") == 404) {
                throw AjaxException(
                    "java.ajax 请求失败 HTTP 404" +
                        "(${result.optString("url", url)})",
                )
            }
            return result.getString("body")
        }

        @Keep
        @Suppress("unused")
        fun fetchFull(url: String, optionsJson: String): JSONObject =
            fetchFullInternal(url, parseOptions(optionsJson))

        /**
         * Concurrent fan-out on the shared bounded ajax pool. Returns
         * a JSON array aligned with the requests; each entry is
         * {ok:true, body, code, message, headers, url, setCookies} or
         * {ok:false, error, url} — failures are never empty bodies.
         */
        @Keep
        @Suppress("unused")
        fun fetchAll(requestsJson: String): String {
            val requests = JSONArray(requestsJson)
            val count = requests.length()
            val futures = ArrayList<Future<JSONObject>?>(count)
            for (i in 0 until count) {
                val req = requests.optJSONObject(i) ?: JSONObject()
                val url = req.optString("url")
                if (i >= MAX_AJAX_ALL_REQUESTS) {
                    futures.add(null)
                    continue
                }
                val options = parseOptions(req.opt("options")?.toString())
                try {
                    futures.add(ajaxExecutor.submit(Callable {
                        try {
                            fetchFullInternal(url, options).put("ok", true)
                        } catch (e: EvalAbort) {
                            throw e
                        } catch (e: Exception) {
                            JSONObject()
                                .put("ok", false)
                                .put("url", url)
                                .put("error", e.message ?: e.javaClass.simpleName)
                        }
                    }))
                } catch (e: RejectedExecutionException) {
                    futures.add(null)
                }
            }
            val out = JSONArray()
            try {
                for (i in 0 until count) {
                    val req = requests.optJSONObject(i) ?: JSONObject()
                    val future = futures[i]
                    if (future == null) {
                        out.put(
                            JSONObject()
                                .put("ok", false)
                                .put("url", req.optString("url"))
                                .put(
                                    "error",
                                    if (i >= MAX_AJAX_ALL_REQUESTS) {
                                        "ajaxAll 请求数超过上限 " +
                                            MAX_AJAX_ALL_REQUESTS
                                    } else {
                                        "RHINO_BUSY: ajax 队列已满"
                                    },
                                ),
                        )
                        continue
                    }
                    val remaining = job.remainingMs()
                    if (remaining <= 0) {
                        throw EvalAbort("RHINO_TIMEOUT", TIMEOUT_MESSAGE)
                    }
                    try {
                        out.put(future.get(remaining, TimeUnit.MILLISECONDS))
                    } catch (e: TimeoutException) {
                        throw EvalAbort("RHINO_TIMEOUT", TIMEOUT_MESSAGE)
                    } catch (e: InterruptedException) {
                        job.checkAbort()
                        throw AjaxException("java.ajaxAll 被中断")
                    } catch (e: Exception) {
                        val cause = e.cause
                        if (cause is EvalAbort) throw cause
                        out.put(
                            JSONObject()
                                .put("ok", false)
                                .put("url", req.optString("url"))
                                .put(
                                    "error",
                                    cause?.message
                                        ?: e.message
                                        ?: e.javaClass.simpleName,
                                ),
                        )
                    }
                }
            } catch (e: EvalAbort) {
                // Stop the fan-out: disconnect in-flight IO and cancel
                // queued work so no zombie requests outlive the eval.
                job.disconnectAll()
                futures.forEach { it?.cancel(true) }
                throw e
            }
            return out.toString()
        }

        private fun parseOptions(optionsJson: String?): JSONObject {
            if (optionsJson.isNullOrEmpty() || optionsJson == "null") {
                return JSONObject()
            }
            return try {
                JSONObject(optionsJson)
            } catch (e: Exception) {
                JSONObject()
            }
        }

        private fun fetchFullInternal(
            startUrl: String,
            options: JSONObject,
        ): JSONObject {
            var url = startUrl
            var method = options.optString("method", "GET")
                .uppercase().ifEmpty { "GET" }
            var bodyText: String? = when (val raw = options.opt("body")) {
                null, JSONObject.NULL -> null
                is String -> raw
                else -> raw.toString()
            }
            val optionHeaders = LinkedHashMap<String, String>()
            var explicitCookie: String? = null
            options.optJSONObject("headers")?.let { headers ->
                headers.keys().forEach { k ->
                    val v = headers.optString(k)
                    if (k.equals("Cookie", ignoreCase = true)) {
                        explicitCookie = v
                    } else {
                        optionHeaders[k] = v
                    }
                }
            }
            val originalHost = hostOf(startUrl)
            var dropAuth = false
            var redirectCount = 0
            while (true) {
                job.checkAbort()
                val parsed = try {
                    URL(url)
                } catch (e: Exception) {
                    throw AjaxException("java.ajax URL 无效($url): ${e.message}")
                }
                if (parsed.protocol != "http" && parsed.protocol != "https") {
                    throw AjaxException("java.ajax 不支持的协议($url)")
                }
                rateLimit(parsed.host)
                job.checkAbort()
                val conn = parsed.openConnection() as HttpURLConnection
                val remaining = job.remainingMs()
                if (remaining <= 0) {
                    throw EvalAbort("RHINO_TIMEOUT", TIMEOUT_MESSAGE)
                }
                conn.connectTimeout =
                    minOf(CONNECT_TIMEOUT_MS, remaining).toInt()
                        .coerceAtLeast(1)
                conn.readTimeout =
                    minOf(READ_TIMEOUT_MS, remaining).toInt()
                        .coerceAtLeast(1)
                conn.instanceFollowRedirects = false
                conn.requestMethod = method
                applyHeaders(conn, optionHeaders, dropAuth)
                // Cookies: jar filtered for this exact request URL;
                // an explicit options Cookie applies only to the
                // original host and wins per cookie name.
                val cookieMap = jar.cookiesFor(parsed)
                if (!explicitCookie.isNullOrEmpty() &&
                    parsed.host.equals(originalHost, ignoreCase = true)
                ) {
                    parseCookiePairs(explicitCookie!!)
                        .forEach { (k, v) -> cookieMap[k] = v }
                }
                if (cookieMap.isNotEmpty()) {
                    conn.setRequestProperty(
                        "Cookie",
                        cookieMap.entries.joinToString("; ") {
                            "${it.key}=${it.value}"
                        },
                    )
                }
                if (conn.getRequestProperty("User-Agent") == null) {
                    conn.setRequestProperty(
                        "User-Agent",
                        "Mozilla/5.0 (Linux; Android) WanxReader",
                    )
                }
                if (conn.getRequestProperty("Accept-Encoding") == null) {
                    conn.setRequestProperty("Accept-Encoding", "gzip")
                }
                job.connections.add(conn)
                try {
                    if (bodyText != null && method != "GET" &&
                        method != "HEAD" &&
                        (bodyText!!.isNotEmpty() || options.has("body"))
                    ) {
                        val bodyCharset = options.optString("bodyCharset", "")
                            .ifEmpty { "UTF-8" }
                        val bytes = try {
                            bodyText!!.toByteArray(charset(bodyCharset))
                        } catch (e: Exception) {
                            bodyText!!.toByteArray(Charsets.UTF_8)
                        }
                        conn.doOutput = true
                        conn.setFixedLengthStreamingMode(bytes.size)
                        conn.outputStream.use { it.write(bytes) }
                    }
                    val code = conn.responseCode
                    if (code < 0) {
                        throw AjaxException(
                            "java.ajax 无效响应($url)",
                        )
                    }
                    val setCookies = headerValues(conn, "Set-Cookie")
                    if (setCookies.isNotEmpty()) {
                        jar.store(parsed, setCookies)
                        reportCookies(url, parsed.host, setCookies)
                    }
                    val location = conn.getHeaderField("Location")
                    if (code in REDIRECT_CODES && !location.isNullOrEmpty()) {
                        if (++redirectCount > MAX_REDIRECTS) {
                            throw AjaxException(
                                "java.ajax 重定向次数过多($startUrl)",
                            )
                        }
                        val next = try {
                            URL(parsed, location)
                        } catch (e: Exception) {
                            throw AjaxException(
                                "java.ajax 重定向地址无效($location)",
                            )
                        }
                        if (!next.host.equals(parsed.host, ignoreCase = true)) {
                            // Never forward credentials cross-host; the
                            // cookie header is recomputed from the jar
                            // for the new host on the next hop.
                            dropAuth = true
                        }
                        if (code == 301 || code == 302 || code == 303) {
                            if (method != "HEAD") {
                                method = "GET"
                                bodyText = null
                            }
                        }
                        url = next.toString()
                        continue
                    }
                    val bytes = readBody(conn, code)
                    reportHttpStatus(url, code, bytes.size)
                    val text = decodeBody(
                        bytes,
                        options.optString("charset", ""),
                        conn.contentType,
                    )
                    val respHeaders = JSONObject()
                    conn.headerFields.forEach { (k, v) ->
                        if (k != null) respHeaders.put(k, v.joinToString(","))
                    }
                    return JSONObject()
                        .put("body", text)
                        .put("code", code)
                        .put("message", conn.responseMessage ?: "")
                        .put("headers", respHeaders)
                        .put("url", url)
                        .put("setCookies", JSONArray(setCookies))
                } catch (e: EvalAbort) {
                    throw e
                } catch (e: AjaxException) {
                    throw e
                } catch (e: Exception) {
                    // Cancel/deadline disconnect surfaces here as an IO
                    // error; report it as the abort it is.
                    if (job.cancelled.get()) throw job.abortError()
                    if (job.remainingMs() <= 0) {
                        throw EvalAbort("RHINO_TIMEOUT", TIMEOUT_MESSAGE)
                    }
                    throw AjaxException(
                        "java.ajax 请求失败($url): " +
                            (e.message ?: e.javaClass.simpleName),
                    )
                } finally {
                    job.connections.remove(conn)
                    try {
                        conn.disconnect()
                    } catch (e: Exception) {
                        // Already closed by cancel/disconnectAll.
                    }
                }
            }
        }

        private fun applyHeaders(
            conn: HttpURLConnection,
            optionHeaders: Map<String, String>,
            dropAuth: Boolean,
        ) {
            fun put(name: String, value: String) {
                if (name.equals("Host", ignoreCase = true) ||
                    name.equals("Content-Length", ignoreCase = true) ||
                    name.equals("Cookie", ignoreCase = true)
                ) {
                    return
                }
                if (dropAuth &&
                    name.equals("Authorization", ignoreCase = true)
                ) {
                    return
                }
                conn.setRequestProperty(name, value)
            }
            job.baseHeaders.forEach { (k, v) -> put(k, v) }
            optionHeaders.forEach { (k, v) -> put(k, v) }
        }

        private fun headerValues(
            conn: HttpURLConnection,
            name: String,
        ): List<String> {
            val out = ArrayList<String>()
            conn.headerFields.forEach { (k, v) ->
                if (k != null && k.equals(name, ignoreCase = true)) {
                    out.addAll(v)
                }
            }
            return out
        }

        private fun readBody(conn: HttpURLConnection, code: Int): ByteArray {
            val stream = try {
                if (code >= 400) conn.errorStream else conn.inputStream
            } catch (e: Exception) {
                conn.errorStream
            } ?: return ByteArray(0)
            val encoding = conn.contentEncoding?.lowercase() ?: ""
            val decoded: InputStream = when {
                encoding.contains("gzip") -> GZIPInputStream(stream)
                encoding.contains("deflate") -> InflaterInputStream(stream)
                else -> stream
            }
            decoded.use { input ->
                val out = ByteArrayOutputStream()
                val buffer = ByteArray(16 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    if (out.size() + read > MAX_BODY_BYTES) {
                        throw AjaxException(
                            "java.ajax 响应体超过上限 " +
                                "${MAX_BODY_BYTES / 1024 / 1024}MB",
                        )
                    }
                    out.write(buffer, 0, read)
                }
                return out.toByteArray()
            }
        }

        /** Per-host minimum start interval, abort-aware while waiting. */
        private fun rateLimit(host: String) {
            val interval = job.minIntervalMs
            if (interval <= 0 || host.isEmpty()) return
            val gate = hostGates.computeIfAbsent(host) { HostGate() }
            val reservedStartMs: Long
            synchronized(gate) {
                val now = System.currentTimeMillis()
                val start = maxOf(now, gate.nextStartMs)
                if (start > job.deadlineMs) {
                    throw EvalAbort("RHINO_TIMEOUT", TIMEOUT_MESSAGE)
                }
                gate.nextStartMs = start + interval
                reservedStartMs = start
            }
            pruneHostGates()
            while (true) {
                val left = reservedStartMs - System.currentTimeMillis()
                if (left <= 0) break
                job.checkAbort()
                try {
                    Thread.sleep(minOf(left, 25L))
                } catch (e: InterruptedException) {
                    job.checkAbort()
                    throw AjaxException("java.ajax 限速等待被中断")
                }
            }
        }

        private fun pruneHostGates() {
            if (hostGates.size <= MAX_HOST_GATES) return
            val cutoff = System.currentTimeMillis() - 60_000L
            hostGates.entries.removeIf { it.value.nextStartMs < cutoff }
        }

        /** Real status of a completed sync-ajax response, for
         * Dart-side diagnostics (categories/list). Observational
         * only; the script result is unchanged. */
        private fun reportHttpStatus(url: String, code: Int, length: Int) {
            val payload = HashMap<String, Any?>()
            payload["evalId"] = job.evalId
            payload["status"] = code
            payload["url"] = url
            payload["length"] = length
            mainHandler.post {
                channel.invokeMethod("httpStatus", payload)
            }
        }

        private fun reportCookies(
            url: String,
            host: String,
            setCookies: List<String>,
        ) {
            val payload = HashMap<String, Any?>()
            payload["evalId"] = job.evalId
            payload["sourceKey"] = job.sourceKey
            payload["url"] = url
            payload["host"] = host
            payload["setCookies"] = ArrayList(setCookies)
            mainHandler.post { channel.invokeMethod("cookies", payload) }
        }
    }

    /**
     * Per-eval cookie jar seeded from Dart's per-source snapshot.
     * Cookies are matched by domain/host-only, path, secure and
     * expiry, so a cookie for one host is never sent to another;
     * Set-Cookie responses update the jar for later ajax calls in the
     * same eval (and are reported to Dart for persistence).
     * All methods are synchronized: ajaxAll fans out across threads.
     */
    private class CookieJar(private val job: EvalJob) {
        private data class Cookie(
            val name: String,
            val value: String,
            val domain: String,
            val hostOnly: Boolean,
            val path: String,
            val secure: Boolean,
            val expiresAtMs: Long,
            val seq: Long,
        )

        private val cookies = ArrayList<Cookie>()
        private var nextSeq = 0L
        private var legacyBoundHost: String? = null

        init {
            job.cookieSeed.forEach { (host, header) ->
                seedHost(host.lowercase(), header)
            }
            if (job.legacyCookie.isNotEmpty() &&
                job.cookieScopeHost != null
            ) {
                seedHost(job.cookieScopeHost.lowercase(), job.legacyCookie)
                legacyBoundHost = job.cookieScopeHost.lowercase()
            }
        }

        private fun seedHost(host: String, header: String) {
            if (host.isEmpty()) return
            parseCookiePairs(header).forEach { (name, value) ->
                put(
                    Cookie(
                        name, value, host, hostOnly = true, path = "/",
                        secure = false, expiresAtMs = Long.MAX_VALUE,
                        seq = nextSeq++,
                    ),
                )
            }
        }

        private fun put(cookie: Cookie) {
            cookies.removeAll {
                it.name == cookie.name && it.domain == cookie.domain &&
                    it.path == cookie.path
            }
            if (cookie.value.isNotEmpty() &&
                cookie.expiresAtMs > System.currentTimeMillis()
            ) {
                cookies.add(cookie)
            }
        }

        /** Cookie name->value map applicable to [url], send order. */
        @Synchronized
        fun cookiesFor(url: URL): LinkedHashMap<String, String> {
            val host = url.host.lowercase()
            // Legacy unscoped Cookie (old Dart): bind it to the first
            // ajax host of this eval and never send it elsewhere.
            if (job.legacyCookie.isNotEmpty() && legacyBoundHost == null) {
                legacyBoundHost = host
                seedHost(host, job.legacyCookie)
            }
            val now = System.currentTimeMillis()
            cookies.removeAll { it.expiresAtMs <= now }
            val requestPath = url.path.ifEmpty { "/" }
            val matched = cookies.filter { cookie ->
                val domainOk = if (cookie.hostOnly) {
                    host == cookie.domain
                } else {
                    host == cookie.domain ||
                        host.endsWith("." + cookie.domain)
                }
                domainOk &&
                    pathMatches(requestPath, cookie.path) &&
                    (!cookie.secure || url.protocol == "https")
            }.sortedWith(
                compareByDescending<Cookie> { it.path.length }
                    .thenBy { it.seq },
            )
            val out = LinkedHashMap<String, String>()
            matched.forEach { out[it.name] = it.value }
            return out
        }

        /** Stores Set-Cookie headers received from [url]. */
        @Synchronized
        fun store(url: URL, setCookies: List<String>) {
            val host = url.host.lowercase()
            for (header in setCookies) {
                val parts = header.split(';')
                val first = parts.firstOrNull() ?: continue
                val eq = first.indexOf('=')
                if (eq <= 0) continue
                val name = first.substring(0, eq).trim()
                val value = first.substring(eq + 1).trim()
                if (name.isEmpty()) continue
                var domain = host
                var hostOnly = true
                var path: String? = null
                var secure = false
                var expiresAtMs = Long.MAX_VALUE
                var delete = value.isEmpty()
                var reject = false
                for (attr in parts.drop(1)) {
                    val kv = attr.split('=', limit = 2)
                    val attrName = kv[0].trim().lowercase()
                    val attrValue = kv.getOrNull(1)?.trim() ?: ""
                    when (attrName) {
                        "domain" -> {
                            val d = attrValue.lowercase()
                                .removePrefix(".").removeSuffix(".")
                            when {
                                // Public suffix (com, co.uk,
                                // github.io, ...): the whole cookie
                                // is dropped, never stored, so one
                                // site cannot plant cookies for every
                                // site under the suffix.
                                d.isNotEmpty() && isPublicSuffix(d) ->
                                    reject = true
                                // Legit parent domain (or the host
                                // itself): accept as a domain cookie.
                                d.isNotEmpty() &&
                                    (host == d || host.endsWith(".$d")) -> {
                                    domain = d
                                    hostOnly = false
                                }
                                // Unrelated domain: reject.
                                else -> delete = true
                            }
                        }
                        "path" -> if (attrValue.startsWith("/")) {
                            path = attrValue
                        }
                        "secure" -> secure = true
                        "max-age" -> {
                            val seconds = attrValue.toLongOrNull()
                            if (seconds != null) {
                                if (seconds <= 0) {
                                    delete = true
                                } else {
                                    expiresAtMs = System.currentTimeMillis() +
                                        seconds * 1000L
                                }
                            }
                        }
                        "expires" -> {
                            parseHttpDate(attrValue)?.let {
                                expiresAtMs = it
                                if (it <= System.currentTimeMillis()) {
                                    delete = true
                                }
                            }
                        }
                    }
                }
                if (reject) continue
                put(
                    Cookie(
                        name = name,
                        value = if (delete) "" else value,
                        domain = domain,
                        hostOnly = hostOnly,
                        path = path ?: defaultPath(url.path),
                        secure = secure,
                        expiresAtMs = if (delete) 0L else expiresAtMs,
                        seq = nextSeq++,
                    ),
                )
            }
        }

        private fun pathMatches(requestPath: String, cookiePath: String): Boolean =
            requestPath == cookiePath ||
                (cookiePath.endsWith("/") &&
                    requestPath.startsWith(cookiePath)) ||
                requestPath.startsWith("$cookiePath/")

        private fun defaultPath(requestPath: String): String {
            if (!requestPath.startsWith("/")) return "/"
            val lastSlash = requestPath.lastIndexOf('/')
            return if (lastSlash <= 0) "/" else requestPath.substring(0, lastSlash)
        }

        private fun parseHttpDate(value: String): Long? {
            val formats = listOf(
                "EEE, dd MMM yyyy HH:mm:ss zzz",
                "EEE, dd-MMM-yyyy HH:mm:ss zzz",
                "EEE MMM dd HH:mm:ss yyyy",
            )
            for (pattern in formats) {
                try {
                    val format = SimpleDateFormat(pattern, Locale.US)
                    format.timeZone = TimeZone.getTimeZone("GMT")
                    format.isLenient = false
                    return format.parse(value)?.time
                } catch (e: Exception) {
                    // Try the next known cookie date format.
                }
            }
            return null
        }
    }

    companion object {
        const val CHANNEL = "com.wanx.reader.v2/rhino_js"

        private const val DEFAULT_TIMEOUT_MS = 20_000L
        private const val MAX_TIMEOUT_MS = 120_000L
        private const val FORCE_REPLY_GRACE_MS = 5_000L
        private const val MAX_CONCURRENT_EVALS = 4
        private const val MAX_PENDING_EVALS = 32
        private const val MAX_AJAX_THREADS = 8
        private const val MAX_AJAX_QUEUE = 64
        private const val MAX_AJAX_ALL_REQUESTS = 64
        private const val MAX_CACHED_LIBS = 32
        private const val MAX_HOST_GATES = 1024
        private const val DEFAULT_MIN_INTERVAL_MS = 300L
        private const val MAX_MIN_INTERVAL_MS = 60_000L
        private const val CONNECT_TIMEOUT_MS = 8_000L
        private const val READ_TIMEOUT_MS = 10_000L
        private const val MAX_REDIRECTS = 10
        private const val MAX_BODY_BYTES = 32 * 1024 * 1024
        private val REDIRECT_CODES = setOf(301, 302, 303, 307, 308)

        private const val CANCELLED_MESSAGE = "RHINO_CANCELLED: JS 执行已取消"
        private const val TIMEOUT_MESSAGE =
            "RHINO_TIMEOUT: JS 执行超时（Rhino）"

        /** Legado bindings injected into the jsLib scope per eval. */
        private val BINDING_NAMES = listOf(
            "java", "source", "result", "cache", "baseUrl", "cookie",
            "book", "chapter", "src", "nextChapterUrl", "key", "page",
            "infoMap", "org", "Packages",
        )

        /** Per-eval shim objects mirrored from child into libScope. */
        private val MIRRORED_SHIMS = listOf(
            "document", "localStorage", "sessionStorage", "navigator",
            "location", "history", "console", "setTimeout",
            "setInterval", "clearTimeout", "clearInterval",
            "addEventListener", "removeEventListener", "alert",
            "flutter_inappwebview",
        )

        /** Prelude functions delegating to the native bridges. */
        private val BRIDGE_ENTRY_POINTS = listOf(
            "__wanxEvalLib", "__wanxAjaxSync", "__wanxAjaxFullSync",
            "__wanxAjaxAllSync",
        )

        // Bridge self-check scripts (see verifyBridges): really call
        // evalLib with the probe token and each other bridge's
        // ping() (never fetch/toast themselves, so no jsLib
        // execution, network or toast side effects) and
        // verify the "ok" return; return a comma list of
        // "name=typeof/ping:..." for every broken entry point, empty
        // string when the surface is intact. Run in both scopes.
        private const val BRIDGE_CHECK_REGISTER = """
(function () {
  var bad = [];
  function check(label, bridge, method) {
    var ok = false, actual = 'undefined';
    try {
      if (bridge) {
        actual = typeof bridge[method];
        ok = typeof bridge[method] === 'function' &&
          typeof bridge.ping === 'function' &&
          bridge.ping() === 'ok';
        if (!ok) {
          actual += '/ping:' + (typeof bridge.ping === 'function'
            ? String(bridge.ping()) : typeof bridge.ping);
        }
      }
    } catch (e) {
      ok = false;
      actual = 'error:' + (e && e.message ? e.message : e);
    }
    if (!ok) bad.push(label + '=' + actual);
  }
  (function () {
    var ok = false, actual = 'undefined';
    try {
      actual = typeof __wanxLibBridge.evalLib;
      ok = actual === 'function' &&
        __wanxLibBridge.evalLib(__wanxBridgeProbe) === 'ok';
      if (!ok) actual += '/probe:' +
        String(__wanxLibBridge.evalLib(__wanxBridgeProbe));
    } catch (e) {
      ok = false;
      actual = 'error:' + (e && e.message ? e.message : e);
    }
    if (!ok) bad.push('__wanxLibBridge.evalLib=' + actual);
  })();
  check('__wanxAjaxBridge.fetch',
    typeof __wanxAjaxBridge !== 'undefined' ? __wanxAjaxBridge : null,
    'fetch');
  check('__wanxAjaxBridge.fetchFull',
    typeof __wanxAjaxBridge !== 'undefined' ? __wanxAjaxBridge : null,
    'fetchFull');
  check('__wanxAjaxBridge.fetchAll',
    typeof __wanxAjaxBridge !== 'undefined' ? __wanxAjaxBridge : null,
    'fetchAll');
  check('__wanxToastBridge.toast',
    typeof __wanxToastBridge !== 'undefined' ? __wanxToastBridge : null,
    'toast');
  return bad.join(',');
})()
"""

        private const val BRIDGE_CHECK_PRELUDE = """
(function () {
  var bad = [];
  function check(label, bridge, method) {
    var ok = false, actual = 'undefined';
    try {
      if (bridge) {
        actual = typeof bridge[method];
        ok = typeof bridge[method] === 'function' &&
          typeof bridge.ping === 'function' &&
          bridge.ping() === 'ok';
        if (!ok) {
          actual += '/ping:' + (typeof bridge.ping === 'function'
            ? String(bridge.ping()) : typeof bridge.ping);
        }
      }
    } catch (e) {
      ok = false;
      actual = 'error:' + (e && e.message ? e.message : e);
    }
    if (!ok) bad.push(label + '=' + actual);
  }
  (function () {
    var ok = false, actual = 'undefined';
    try {
      actual = typeof __wanxLibBridge.evalLib;
      ok = actual === 'function' &&
        __wanxLibBridge.evalLib(__wanxBridgeProbe) === 'ok';
      if (!ok) actual += '/probe:' +
        String(__wanxLibBridge.evalLib(__wanxBridgeProbe));
    } catch (e) {
      ok = false;
      actual = 'error:' + (e && e.message ? e.message : e);
    }
    if (!ok) bad.push('__wanxLibBridge.evalLib=' + actual);
  })();
  check('__wanxAjaxBridge.fetch',
    typeof __wanxAjaxBridge !== 'undefined' ? __wanxAjaxBridge : null,
    'fetch');
  check('__wanxAjaxBridge.fetchFull',
    typeof __wanxAjaxBridge !== 'undefined' ? __wanxAjaxBridge : null,
    'fetchFull');
  check('__wanxAjaxBridge.fetchAll',
    typeof __wanxAjaxBridge !== 'undefined' ? __wanxAjaxBridge : null,
    'fetchAll');
  check('__wanxToastBridge.toast',
    typeof __wanxToastBridge !== 'undefined' ? __wanxToastBridge : null,
    'toast');
  function need(label, ok, actual) { if (!ok) bad.push(label + '=' + actual); }
  (function () {
    var ok = false, actual = typeof __wanxEvalLib;
    try {
      ok = actual === 'function' &&
        __wanxEvalLib(__wanxBridgeProbe) === 'ok';
      if (!ok && actual === 'function') {
        actual += '/probe:' + String(__wanxEvalLib(__wanxBridgeProbe));
      }
    } catch (e) {
      ok = false;
      actual = 'error:' + (e && e.message ? e.message : e);
    }
    need('__wanxEvalLib', ok, actual);
  })();
  need('__wanxAjaxSync', typeof __wanxAjaxSync === 'function',
    typeof __wanxAjaxSync);
  need('__wanxAjaxFullSync', typeof __wanxAjaxFullSync === 'function',
    typeof __wanxAjaxFullSync);
  need('__wanxAjaxAllSync', typeof __wanxAjaxAllSync === 'function',
    typeof __wanxAjaxAllSync);
  return bad.join(',');
})()
"""

        /**
         * ClassShutter whitelist: the only Java classes scripts may
         * reach (via Packages/java.*). Explicit class list, NOT
         * package prefixes: whole-package grants leaked
         * java.lang.ProcessHandle / StackWalker /
         * java.lang.management.*, java.util.concurrent.*
         * (thread pools), java.util.prefs, Scanner, Timer and
         * ResourceBundle class-loading. Everything not listed —
         * android.*, org.mozilla.*, kotlin.*, sun.*, jdk.*,
         * java.io/net/sql/awt, reflection — is invisible.
         * Nested classes of a listed class stay visible
         * (Base64$Decoder, Character$UnicodeBlock, ...).
         * java.util.Base64 stays reachable for atob/btoa.
         */
        private fun isVisibleClass(className: String): Boolean {
            val base = className.substringBefore('$')
            if (base in VISIBLE_CLASSES) return true
            return VISIBLE_PACKAGES.any { className.startsWith(it) }
        }

        /** Subpackages whose whole surface is value-type only. */
        private val VISIBLE_PACKAGES = listOf(
            "java.math.", "java.text.", "java.nio.charset.",
            "java.util.regex.", "javax.crypto.",
        )

        private val VISIBLE_CLASSES = setOf(
            // java.lang value types / math / text building.
            "java.lang.Object", "java.lang.String",
            "java.lang.StringBuilder", "java.lang.StringBuffer",
            "java.lang.Character", "java.lang.Boolean",
            "java.lang.Byte", "java.lang.Short",
            "java.lang.Integer", "java.lang.Long",
            "java.lang.Float", "java.lang.Double",
            "java.lang.Number", "java.lang.Math",
            "java.lang.StrictMath", "java.lang.Enum",
            "java.lang.Comparable", "java.lang.Iterable",
            "java.lang.CharSequence", "java.lang.Appendable",
            "java.lang.Readable", "java.lang.AutoCloseable",
            "java.lang.Cloneable", "java.lang.Void",
            // Exception types scripts may catch / instanceof.
            "java.lang.Throwable", "java.lang.Exception",
            "java.lang.RuntimeException",
            "java.lang.IllegalArgumentException",
            "java.lang.IllegalStateException",
            "java.lang.NullPointerException",
            "java.lang.NumberFormatException",
            "java.lang.IndexOutOfBoundsException",
            "java.lang.ArrayIndexOutOfBoundsException",
            "java.lang.StringIndexOutOfBoundsException",
            "java.lang.ArithmeticException",
            "java.lang.ClassCastException",
            "java.lang.UnsupportedOperationException",
            "java.lang.InterruptedException",
            // java.util collections / value types (no concurrent,
            // prefs, jar/zip, logging, spi, Scanner, Timer).
            "java.util.ArrayList", "java.util.LinkedList",
            "java.util.HashMap", "java.util.LinkedHashMap",
            "java.util.TreeMap", "java.util.HashSet",
            "java.util.LinkedHashSet", "java.util.TreeSet",
            "java.util.Hashtable", "java.util.Vector",
            "java.util.Stack", "java.util.ArrayDeque",
            "java.util.PriorityQueue", "java.util.BitSet",
            "java.util.Collections", "java.util.Arrays",
            "java.util.Objects", "java.util.Optional",
            "java.util.Comparator", "java.util.Iterator",
            "java.util.List", "java.util.Map", "java.util.Set",
            "java.util.Collection", "java.util.Queue",
            "java.util.Deque", "java.util.ListIterator",
            "java.util.Map.Entry", "java.util.AbstractMap",
            "java.util.AbstractList", "java.util.AbstractSet",
            "java.util.AbstractCollection",
            "java.util.Base64", "java.util.UUID",
            "java.util.Date", "java.util.Calendar",
            "java.util.GregorianCalendar", "java.util.TimeZone",
            "java.util.Locale", "java.util.Currency",
            "java.util.Random", "java.util.StringTokenizer",
            "java.util.StringJoiner",
            "java.util.HexFormat",
            // Buffers / digests used by crypto helpers. Exact
            // classes only: no MessageDigestSpi, no
            // ByteBufferAs* internal views, no MappedByteBuffer.
            "java.nio.Buffer", "java.nio.ByteBuffer",
            "java.nio.CharBuffer", "java.nio.IntBuffer",
            "java.nio.LongBuffer", "java.nio.FloatBuffer",
            "java.nio.DoubleBuffer", "java.nio.ShortBuffer",
            "java.security.MessageDigest",
            "java.security.SecureRandom",
        )

        /**
         * True when [domain] (already lowercased, dot-trimmed) is a
         * public suffix a site must not set cookies for: a dotless
         * TLD (com, cn, ...), a known second-level public suffix
         * (co.uk, com.cn, ...) or a known private suffix
         * (github.io, appspot.com, ...). Exact match only, so a
         * registrable domain under a suffix (example.co.uk,
         * foo.github.io) is still a legitimate cookie domain. This
         * is a small built-in table, not the full PSL.
         */
        private fun isPublicSuffix(domain: String): Boolean =
            !domain.contains('.') || domain in PUBLIC_SUFFIXES

        private val PUBLIC_SUFFIXES = setOf(
            // Second-level public suffixes (common ccTLD patterns).
            "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "net.uk",
            "sch.uk", "nhs.uk", "police.uk",
            "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn",
            "ac.cn", "mil.cn",
            "com.tw", "org.tw", "net.tw", "edu.tw", "gov.tw",
            "idv.tw", "game.tw", "ebiz.tw", "club.tw",
            "com.hk", "org.hk", "net.hk", "edu.hk", "gov.hk",
            "idv.hk",
            "com.sg", "org.sg", "net.sg", "edu.sg", "gov.sg",
            "per.sg",
            "com.au", "net.au", "org.au", "edu.au", "gov.au",
            "asn.au", "id.au",
            "co.jp", "or.jp", "ne.jp", "ac.jp", "go.jp", "ad.jp",
            "ed.jp", "gr.jp", "lg.jp",
            "co.kr", "or.kr", "ne.kr", "ac.kr", "go.kr", "re.kr",
            "pe.kr", "es.kr", "sc.kr", "ms.kr", "hs.kr",
            "com.br", "net.br", "org.br", "gov.br", "edu.br",
            "com.mx", "org.mx", "gob.mx", "edu.mx",
            "com.ar", "net.ar", "org.ar", "gob.ar", "int.ar",
            "tur.ar",
            "com.co", "net.co", "org.co", "gov.co", "edu.co",
            "mil.co", "nom.co",
            "co.in", "com.in", "net.in", "org.in", "firm.in",
            "gen.in", "ind.in", "gov.in", "ac.in", "edu.in",
            "res.in",
            "co.nz", "org.nz", "net.nz", "ac.nz", "govt.nz",
            "school.nz", "geek.nz", "gen.nz", "kiwi.nz", "maori.nz",
            "co.za", "org.za", "net.za", "gov.za", "ac.za",
            "edu.za", "mil.za", "nom.za", "web.za",
            "com.tr", "org.tr", "net.tr", "gov.tr", "edu.tr",
            "mil.tr", "biz.tr", "info.tr", "name.tr", "gen.tr",
            "com.pl", "net.pl", "org.pl", "gov.pl", "edu.pl",
            "biz.pl", "info.pl",
            "com.ua", "net.ua", "org.ua", "gov.ua", "edu.ua",
            "in.ua",
            "co.il", "org.il", "net.il", "ac.il", "gov.il",
            "muni.il", "k12.il",
            "com.eg", "org.eg", "net.eg", "gov.eg", "edu.eg",
            "eun.eg", "sci.eg",
            "com.sa", "org.sa", "net.sa", "gov.sa", "edu.sa",
            "med.sa", "pub.sa", "sch.sa",
            "com.pk", "org.pk", "net.pk", "gov.pk", "edu.pk",
            "fam.pk", "biz.pk", "web.pk",
            "com.bd", "org.bd", "net.bd", "gov.bd", "ac.bd",
            "edu.bd", "info.bd", "tv.bd",
            "com.np", "org.np", "net.np", "gov.np", "edu.np",
            "info.np", "name.np",
            "com.lk", "org.lk", "net.lk", "gov.lk", "ac.lk",
            "edu.lk", "sch.lk", "soc.lk", "web.lk",
            "com.my", "org.my", "net.my", "gov.my", "edu.my",
            "mil.my", "name.my",
            "com.ph", "org.ph", "net.ph", "gov.ph", "edu.ph",
            "mil.ph", "i.ph",
            "com.vn", "org.vn", "net.vn", "gov.vn", "edu.vn",
            "info.vn", "pro.vn", "biz.vn", "health.vn", "name.vn",
            "co.th", "or.th", "net.th", "ac.th", "go.th", "in.th",
            "mi.th",
            "co.id", "or.id", "net.id", "ac.id", "go.id", "sch.id",
            "mil.id", "web.id", "my.id", "biz.id", "desa.id",
            "com.ng", "org.ng", "net.ng", "gov.ng", "edu.ng",
            "sch.ng", "name.ng", "mobi.ng",
            "com.gh", "org.gh", "net.gh", "gov.gh", "edu.gh",
            "mil.gh",
            "co.ke", "or.ke", "ne.ke", "ac.ke", "go.ke", "sc.ke",
            "me.ke", "info.ke", "mobi.ke",
            "com.pe", "org.pe", "net.pe", "gob.pe", "edu.pe",
            "mil.pe", "nom.pe",
            "com.ve", "org.ve", "net.ve", "gob.ve", "edu.ve",
            "co.ve", "info.ve", "web.ve",
            "co.cl", "gob.cl", "gov.cl", "mil.cl",
            "com.ru", "net.ru", "org.ru", "pp.ru", "ac.ru",
            "com.by", "gov.by", "mil.by",
            "com.kz", "org.kz", "net.kz", "edu.kz", "gov.kz",
            "mil.kz",
            "com.uz", "org.uz", "net.uz", "gov.uz",
            "com.mm", "org.mm", "net.mm", "gov.mm", "edu.mm",
            "com.kh", "org.kh", "net.kh", "gov.kh", "edu.kh",
            "mil.kh", "per.kh",
            "com.la", "org.la", "net.la", "gov.la", "edu.la",
            "c.la", "info.la",
            "com.mo", "org.mo", "net.mo", "gov.mo", "edu.mo",
            "com.bn", "org.bn", "net.bn", "gov.bn", "edu.bn",
            "co.ao", "org.ao", "net.ao", "gov.ao", "edu.ao",
            "co.mz", "org.mz", "net.mz", "gov.mz", "ac.mz",
            "com.et", "org.et", "net.et", "gov.et", "edu.et",
            "mil.et", "name.et", "info.et", "biz.et",
            "com.tn", "org.tn", "net.tn", "gov.tn", "edu.tn",
            "com.dz", "org.dz", "net.dz", "gov.dz", "edu.dz",
            "art.dz", "soc.dz",
            "co.ma", "org.ma", "net.ma", "gov.ma", "ac.ma",
            "press.ma",
            "com.qa", "org.qa", "net.qa", "gov.qa", "edu.qa",
            "mil.qa", "sch.qa",
            "com.kw", "org.kw", "net.kw", "gov.kw", "edu.kw",
            "com.om", "org.om", "net.om", "gov.om", "edu.om",
            "med.om", "museum.om", "pro.om", "ac.om",
            "com.bh", "org.bh", "net.bh", "gov.bh", "edu.bh",
            "biz.bh", "cc.bh", "me.bh",
            "com.jo", "org.jo", "net.jo", "gov.jo", "edu.jo",
            "mil.jo", "sch.jo", "per.jo",
            "com.lb", "org.lb", "net.lb", "gov.lb", "edu.lb",
            "com.sy", "org.sy", "net.sy", "gov.sy", "edu.sy",
            "com.iq", "org.iq", "net.iq", "gov.iq", "edu.iq",
            "mil.iq",
            "co.ir", "org.ir", "net.ir", "ac.ir", "gov.ir",
            "id.ir", "sch.ir",
            "com.af", "org.af", "net.af", "gov.af", "edu.af",
            "com.bt", "org.bt", "net.bt", "gov.bt", "edu.bt",
            "com.mv", "org.mv", "net.mv", "gov.mv", "edu.mv",
            "aero.mv", "biz.mv", "info.mv", "museum.mv", "name.mv",
            "pro.mv",
            "co.ug", "or.ug", "ne.ug", "ac.ug", "sc.ug", "go.ug",
            "co.tz", "org.tz", "net.tz", "ac.tz", "go.tz", "me.tz",
            "mobi.tz", "ne.tz", "or.tz",
            "com.zm", "org.zm", "net.zm", "gov.zm", "ac.zm",
            "co.zw", "org.zw", "net.zw", "ac.zw", "gov.zw",
            "co.bw", "org.bw", "net.bw", "gov.bw", "ac.bw",
            "com.na", "org.na", "net.na", "gov.na", "ac.na",
            "co.mu", "org.mu", "net.mu", "gov.mu", "ac.mu",
            "com.fj", "org.fj", "net.fj", "gov.fj", "ac.fj",
            "school.fj",
            "com.pg", "org.pg", "net.pg", "gov.pg", "ac.pg",
            "mil.pg",
            "com.sb", "org.sb", "net.sb", "gov.sb", "edu.sb",
            "com.vu", "org.vu", "net.vu", "gov.vu", "edu.vu",
            "com.to", "org.to", "net.to", "gov.to", "edu.to",
            "mil.to",
            "com.ws", "org.ws", "net.ws", "gov.ws", "edu.ws",
            // Private suffixes (hosting platforms): cookies must not
            // be shared across tenants.
            "github.io", "gitlab.io", "bitbucket.io", "git.io",
            "githubusercontent.com", "herokuapp.com",
            "appspot.com", "firebaseapp.com", "web.app",
            "netlify.app", "vercel.app", "pages.dev", "workers.dev",
            "r2.dev", "s3.amazonaws.com", "cloudfront.net",
            "azurewebsites.net", "cloudapp.net", "blogspot.com",
            "wordpress.com", "tumblr.com", "readthedocs.io",
            "surge.sh", "glitch.me", "repl.co", "replit.dev",
            "deno.dev", "fly.dev", "onrender.com", "railway.app",
            "streamlit.app", "hf.space", "gradio.live",
            "ngrok.io", "ngrok-free.app", "trycloudflare.com",
            "pythonanywhere.com", "eu.pythonanywhere.com",
            "myshopify.com", "wixsite.com", "webflow.io",
            "neocities.org", "itch.io", "sourceforge.io",
            "codeberg.page", "codesandbox.io", "stackblitz.io",
        )

        private fun stringMap(value: Any?): Map<String, String> {
            val map = value as? Map<*, *> ?: return emptyMap()
            val out = LinkedHashMap<String, String>()
            map.forEach { (k, v) ->
                if (k != null && v != null) out[k.toString()] = v.toString()
            }
            return out
        }

        private fun hostOf(url: String?): String? {
            if (url.isNullOrEmpty()) return null
            return try {
                URL(url).host.takeIf { it.isNotEmpty() }?.lowercase()
            } catch (e: Exception) {
                null
            }
        }

        private fun parseCookiePairs(
            header: String,
        ): List<Pair<String, String>> {
            val out = ArrayList<Pair<String, String>>()
            for (part in header.split(';')) {
                val eq = part.indexOf('=')
                if (eq <= 0) continue
                val name = part.substring(0, eq).trim()
                val value = part.substring(eq + 1).trim()
                if (name.isNotEmpty() && value.isNotEmpty()) {
                    out.add(name to value)
                }
            }
            return out
        }

        // ---- Response decoding ------------------------------------
        // Precedence mirrors SourceHttp._decode: BOM, explicit
        // options charset, Content-Type charset, <meta charset>,
        // then strict-UTF-8 / GB18030 heuristic. The GB family
        // (gbk/gb2312/gb18030) always decodes as GB18030, a superset.

        private fun isGbCharset(name: String): Boolean =
            name.contains("gbk") || name.contains("gb2312") ||
                name.contains("gb18030") || name.contains("gb_2312")

        private fun normalizeCharset(name: String): String {
            val cs = name.lowercase().trim().trim('"', '\'')
            return when {
                isGbCharset(cs) -> "GB18030"
                cs == "utf8" -> "UTF-8"
                else -> cs
            }
        }

        private fun decodeWith(bytes: ByteArray, charsetName: String): String? =
            try {
                String(bytes, Charset.forName(normalizeCharset(charsetName)))
            } catch (e: Exception) {
                null
            }

        private fun decodeUtf8Strict(bytes: ByteArray): String? = try {
            Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes)).toString()
        } catch (e: Exception) {
            null
        }

        private fun cjkScore(s: String): Int {
            var score = 0
            for (c in s) {
                when {
                    c in '\u4e00'..'\u9fff' -> score += 2
                    c == '\ufffd' -> score -= 10
                    c in '\ue000'..'\uf8ff' -> score -= 3
                }
            }
            return score
        }

        private fun decodeBody(
            bytes: ByteArray,
            optionsCharset: String,
            contentType: String?,
        ): String {
            if (bytes.size >= 3 && bytes[0] == 0xEF.toByte() &&
                bytes[1] == 0xBB.toByte() && bytes[2] == 0xBF.toByte()
            ) {
                return String(bytes, 3, bytes.size - 3, Charsets.UTF_8)
            }
            if (bytes.size >= 2 && bytes[0] == 0xFF.toByte() &&
                bytes[1] == 0xFE.toByte()
            ) {
                return decodeWith(bytes, "UTF-16LE")
                    ?: String(bytes, Charsets.UTF_8)
            }
            if (bytes.size >= 2 && bytes[0] == 0xFE.toByte() &&
                bytes[1] == 0xFF.toByte()
            ) {
                return decodeWith(bytes, "UTF-16BE")
                    ?: String(bytes, Charsets.UTF_8)
            }
            val explicit = optionsCharset.trim()
            val explicitIsUtf8 = explicit.isEmpty() ||
                normalizeCharset(explicit) == "UTF-8"
            if (!explicitIsUtf8) {
                decodeWith(bytes, explicit)?.let { return it }
            }
            var headerCharset = ""
            if (!contentType.isNullOrEmpty()) {
                val match = Regex(
                    "charset=[\"']?([\\w-]+)",
                    RegexOption.IGNORE_CASE,
                ).find(contentType)
                if (match != null) headerCharset = match.groupValues[1]
            }
            // Meta charset: first 4KB is ASCII-safe to scan as latin1.
            var metaCharset: String? = null
            val head = String(
                bytes, 0, minOf(bytes.size, 4096),
                Charsets.ISO_8859_1,
            )
            Regex("charset=[\"']?([\\w-]+)", RegexOption.IGNORE_CASE)
                .find(head)?.let { metaCharset = it.groupValues[1] }
            val meta = metaCharset
            if (meta != null && isGbCharset(meta.lowercase()) &&
                !isGbCharset(headerCharset.lowercase())
            ) {
                // Meta says GBK but header/default says utf-8: trust
                // strict UTF-8 only when it actually parses.
                decodeUtf8Strict(bytes)?.let { return it }
                decodeWith(bytes, "GB18030")?.let { return it }
            }
            if (isGbCharset(headerCharset.lowercase()) ||
                (meta != null && isGbCharset(meta.lowercase()))
            ) {
                decodeWith(bytes, "GB18030")?.let { return it }
            }
            if (headerCharset.isNotEmpty() &&
                normalizeCharset(headerCharset) != "UTF-8"
            ) {
                decodeWith(bytes, headerCharset)?.let { return it }
            }
            if (meta != null && normalizeCharset(meta) != "UTF-8") {
                decodeWith(bytes, meta)?.let { return it }
            }
            decodeUtf8Strict(bytes)?.let { return it }
            // Not valid UTF-8: GBK page without a usable charset.
            val asGb = decodeWith(bytes, "GB18030")
            val asUtf8 = String(bytes, Charsets.UTF_8)
            return if (asGb != null && cjkScore(asGb) >= cjkScore(asUtf8)) {
                asGb
            } else {
                asUtf8
            }
        }

        // Browser-environment shims, defined fresh in the child scope
        // of every eval (window === child, so window.* assignments
        // here and in the wrapper never touch the standard scope).
        // These only need to exist and not throw; storage/document
        // state must not cross sources.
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
function __wanxEvalLib(scope) {
  return __wanxLibBridge.evalLib(scope || null);
}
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

        // Pure polyfills only: no window/self/globalThis, no mutable
        // browser state. Executed fresh in every eval's standard
        // scope (then sealed), reached through the libScope
        // prototype chain; never shared between evals.
        private const val SHARED_PRELUDE = """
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
