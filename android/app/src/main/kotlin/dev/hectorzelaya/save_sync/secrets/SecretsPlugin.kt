package dev.hectorzelaya.save_sync.secrets

import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.io.IOException
import java.security.GeneralSecurityException

/**
 * Channel `dev.hectorzelaya.save_sync/secrets`: `read(id)`, `write(id, password)`,
 * `delete(id)`. Calls run one at a time on a background task queue.
 *
 * Error codes: `unreadable` (the entry cannot be decrypted) and `failure`
 * (anything else). The error message is never the exception text, so no
 * password or ID can leave through it. See
 * `.kiro/specs/secret-store/design.md`, section 8.
 */
class SecretsPlugin : FlutterPlugin {
    private var channel: MethodChannel? = null
    private var vault: SecretVault? = null

    override fun onAttachedToEngine(b: FlutterPlugin.FlutterPluginBinding) {
        // noBackupFilesDir: Auto Backup must not copy ciphertext without the key.
        vault = SecretVault(File(b.applicationContext.noBackupFilesDir, "secrets.json"), KeystoreAead())
        val queue = b.binaryMessenger.makeBackgroundTaskQueue()
        channel = MethodChannel(b.binaryMessenger, CHANNEL, StandardMethodCodec.INSTANCE, queue)
            .also { it.setMethodCallHandler(::onCall) }
    }

    override fun onDetachedFromEngine(b: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        vault = null
    }

    // The task queue is serial, so calls never overlap.
    private fun onCall(call: MethodCall, result: MethodChannel.Result) {
        val v = vault ?: return result.error("failure", "Not attached.", null)
        try {
            val id = call.argument<String>("id") ?: return result.error("failure", "Missing id.", null)
            when (call.method) {
                "read" -> result.success(v.read(id))
                "write" -> {
                    val pw = call.argument<String>("password") ?: return result.error("failure", "Missing password.", null)
                    v.write(id, pw)
                    result.success(null)
                }
                "delete" -> {
                    v.delete(id)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: UnreadableException) {
            result.error("unreadable", "The saved password cannot be read.", null)
        } catch (e: GeneralSecurityException) {
            result.error("failure", "The key store failed.", null)
        } catch (e: IOException) {
            result.error("failure", "The file could not be used.", null)
        } catch (e: RuntimeException) {
            // KeyStore providers throw ProviderException and similar.
            result.error("failure", "The key store failed.", null)
        }
    }

    companion object {
        const val CHANNEL = "dev.hectorzelaya.save_sync/secrets"
    }
}
