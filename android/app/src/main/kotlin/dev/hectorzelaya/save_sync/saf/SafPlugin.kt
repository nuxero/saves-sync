package dev.hectorzelaya.save_sync.saf

import android.app.Activity
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugin.common.StandardMethodCodec
import java.io.Closeable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

/**
 * Channel `dev.hectorzelaya.save_sync/folder_access`: folder access on Android
 * through the Storage Access Framework. Calls run one at a time on a background
 * thread. See `.kiro/specs/folder-access/design.md`, sections 4 and 5.
 */
class SafPlugin : FlutterPlugin, ActivityAware, PluginRegistry.ActivityResultListener {
    private var channel: MethodChannel? = null
    private var activity: Activity? = null
    private var binding: ActivityPluginBinding? = null
    private lateinit var resolver: ContentResolver
    private lateinit var ops: SafOps
    private val handles = ConcurrentHashMap<Long, Closeable>()
    private val nextHandle = AtomicLong(1)
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    /** The open pick and the request code of its chooser. */
    private val pick = PickSlot<MethodChannel.Result>()

    override fun onAttachedToEngine(b: FlutterPlugin.FlutterPluginBinding) {
        resolver = b.applicationContext.contentResolver
        ops = SafOps(resolver)
        val messenger: BinaryMessenger = b.binaryMessenger
        val queue = messenger.makeBackgroundTaskQueue()
        channel = MethodChannel(messenger, CHANNEL, StandardMethodCodec.INSTANCE, queue)
            .also { it.setMethodCallHandler(::onCall) }
    }

    override fun onDetachedFromEngine(b: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        handles.values.forEach { try { it.close() } catch (_: Exception) {} }
        handles.clear()
        worker.shutdown()
    }

    override fun onAttachedToActivity(b: ActivityPluginBinding) {
        activity = b.activity
        binding = b
        b.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(b: ActivityPluginBinding) = onAttachedToActivity(b)

    override fun onDetachedFromActivity() {
        binding?.removeActivityResultListener(this)
        binding = null
        activity = null
    }

    // ---- dispatch ---------------------------------------------------------

    private fun onCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "pickFolder" -> pickFolder(call.argument<String>("initial"), result)
                "cancelPick" -> {
                    cancelPick()
                    result.success(null)
                }
                "releaseFolder" -> {
                    releaseFolder(call.argument<String>("root")!!)
                    result.success(null)
                }
                "stat" -> {
                    val e = ops.stat(root(call), segments(call))
                    result.success(e?.let { mapOf("dir" to it.isDir, "size" to it.size) })
                }
                "list" -> result.success(
                    ops.list(root(call), segments(call)).map {
                        mapOf("name" to it.name, "dir" to it.isDir, "size" to it.size)
                    },
                )
                "openRead" -> result.success(register(ops.openRead(root(call), segments(call))))
                "read" -> result.success((handle(call) as SafOps.ReadHandle).read())
                "closeRead" -> {
                    close(call)
                    result.success(null)
                }
                "openWrite" -> result.success(
                    register(ops.openWrite(root(call), segments(call), call.argument<Boolean>("overwrite") == true)),
                )
                "write" -> {
                    (handle(call) as SafOps.WriteHandle).write(call.argument<ByteArray>("bytes")!!)
                    result.success(null)
                }
                "closeWrite" -> {
                    val h = handle(call) as SafOps.WriteHandle
                    handles.remove(call.argument<Number>("handle")!!.toLong())
                    try {
                        if (call.argument<Boolean>("commit") == true) h.commit() else h.close()
                    } finally {
                        h.close()
                    }
                    result.success(null)
                }
                "createFolder" -> {
                    ops.createFolder(root(call), segments(call))
                    result.success(null)
                }
                "rename" -> {
                    ops.rename(root(call), call.argument<List<String>>("from")!!, call.argument<List<String>>("to")!!)
                    result.success(null)
                }
                "delete" -> {
                    ops.delete(root(call), segments(call))
                    result.success(null)
                }
                "freeSpace" -> result.success(ops.freeSpace(root(call)))
                else -> result.notImplemented()
            }
        } catch (e: SafException) {
            result.error(e.code, e.message, null)
        } catch (e: Throwable) {
            result.error(SafCode.OTHER, "Could not complete the operation.", null)
        }
    }

    private fun root(c: MethodCall) = c.argument<String>("root")!!
    private fun segments(c: MethodCall) = c.argument<List<String>>("segments")!!

    private fun register(h: Closeable): Long {
        val id = nextHandle.getAndIncrement()
        handles[id] = h
        return id
    }

    private fun handle(c: MethodCall): Closeable {
        val id = c.argument<Number>("handle")!!.toLong()
        return handles[id] ?: throw SafException(SafCode.OTHER, "The file is no longer open.")
    }

    private fun close(c: MethodCall) {
        handles.remove(c.argument<Number>("handle")!!.toLong())?.close()
    }

    // ---- picking ----------------------------------------------------------

    private fun pickFolder(initial: String?, result: MethodChannel.Result) {
        val act = activity
        if (act == null) {
            result.error(SafCode.OTHER, "The folder chooser is not available right now.", null)
            return
        }
        val code = pick.begin(result)
        if (code == null) {
            result.error(SafCode.OTHER, "A folder chooser is already open.", null)
            return
        }
        val intent = SafPicker.intent(initial)
        main.post {
            try {
                act.startActivityForResult(intent, code)
            } catch (e: Exception) {
                finishPick(code) {
                    throw SafException(SafCode.OTHER, "No folder chooser is available on this device.", e)
                }
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (!PickSlot.owns(requestCode)) return false
        val uri = data?.data
        finishPickAsync(requestCode) {
            if (resultCode != Activity.RESULT_OK || uri == null) return@finishPickAsync null
            SafPicker.persist(resolver, ops, uri)
        }
        return true
    }

    private fun releaseFolder(root: String) {
        SafPicker.release(resolver, Uri.parse(root))
    }

    private fun finishPickAsync(requestCode: Int, body: () -> String?) {
        worker.execute { finishPick(requestCode, body) }
    }

    /**
     * The Dart side gave up waiting (its timeout). The pick is answered with
     * null now. A result that arrives later, even while a newer pick is open,
     * does not match the open pick's request code, so it is dropped and its
     * grant is never taken (see [finishPick]). A pick whose result is already
     * being processed is not affected: its caller still gets the URI.
     */
    private fun cancelPick() {
        val r = pick.cancel() ?: return
        main.post { r.success(null) }
    }

    /**
     * Runs [body] only when [requestCode] belongs to the open pick, so an
     * abandoned chooser never persists a grant or answers a newer pick.
     */
    private fun finishPick(requestCode: Int, body: () -> String?) {
        val r = pick.take(requestCode) ?: return
        try {
            val v = body()
            main.post { r.success(v) }
        } catch (e: SafException) {
            main.post { r.error(e.code, e.message, null) }
        } catch (e: Throwable) {
            main.post { r.error(SafCode.OTHER, "Could not use the chosen folder.", null) }
        }
    }

    companion object {
        const val CHANNEL = "dev.hectorzelaya.save_sync/folder_access"
    }
}
