package dev.hectorzelaya.save_sync.secrets

import org.json.JSONException
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.Base64

/** An entry or the whole file cannot be decrypted or parsed. */
class UnreadableException(cause: Throwable? = null) : Exception("unreadable", cause)

/** Authenticated encryption with a key the caller never sees. */
interface AeadCipher {
    /** Returns `iv || ciphertext || tag`. [aad] is authenticated, not stored. */
    fun encrypt(plain: ByteArray, aad: ByteArray): ByteArray

    /** Throws [UnreadableException] when the key is gone or [blob] fails authentication. */
    fun decrypt(blob: ByteArray, aad: ByteArray): ByteArray
}

/**
 * Passwords in one JSON file: `{"v":1,"entries":{"<id>":"<base64(iv||ct||tag)>"}}`.
 * The ID is the associated data of its entry, so a ciphertext moved to another
 * ID does not decrypt. A bad entry affects only its own ID. Calls must not
 * overlap; the plugin runs them on one thread.
 *
 * See `.kiro/specs/secret-store/design.md`, section 8.
 */
class SecretVault(private val file: File, private val cipher: AeadCipher) {

    /** Null when nothing is stored for [id]. Throws [UnreadableException]. */
    fun read(id: String): String? {
        val entries = load() ?: return null
        if (!entries.has(id)) return null
        // An entry that exists but is empty or not a string is damaged, not absent.
        val b64 = entries.opt(id) as? String ?: throw UnreadableException()
        val blob = try {
            Base64.getDecoder().decode(b64)
        } catch (e: IllegalArgumentException) {
            throw UnreadableException(e)
        }
        val plain = cipher.decrypt(blob, aad(id))
        return String(plain, StandardCharsets.UTF_8)
    }

    /** Replaces the entry for [id]. A file that cannot be parsed is set aside. */
    fun write(id: String, password: String) {
        val entries = try {
            load() ?: JSONObject()
        } catch (e: UnreadableException) {
            setAside()
            JSONObject()
        }
        val blob = cipher.encrypt(password.toByteArray(StandardCharsets.UTF_8), aad(id))
        entries.put(id, Base64.getEncoder().encodeToString(blob))
        save(entries)
    }

    /** Does nothing when nothing is stored for [id]. */
    fun delete(id: String) {
        val entries = try {
            load()
        } catch (e: UnreadableException) {
            return // Nothing in an unparseable file can be reached.
        } ?: return
        if (!entries.has(id)) return
        entries.remove(id)
        save(entries)
    }

    private fun aad(id: String) = id.toByteArray(StandardCharsets.UTF_8)

    /** The `entries` object, or null when there is no file. */
    private fun load(): JSONObject? {
        if (!file.exists()) return null
        try {
            val root = JSONObject(file.readText(StandardCharsets.UTF_8))
            if (root.getInt("v") != VERSION) throw UnreadableException()
            return root.getJSONObject("entries")
        } catch (e: JSONException) {
            throw UnreadableException(e)
        }
    }

    private fun save(entries: JSONObject) {
        val root = JSONObject().put("v", VERSION).put("entries", entries)
        val tmp = File(file.parentFile, file.name + ".tmp")
        file.parentFile?.mkdirs()
        tmp.outputStream().use { out ->
            out.write(root.toString().toByteArray(StandardCharsets.UTF_8))
            out.flush()
            out.fd.sync()
        }
        try {
            Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } catch (e: IOException) {
            tmp.delete()
            throw e
        }
    }

    private fun setAside() {
        val aside = File(file.parentFile, file.name + ".unreadable")
        Files.move(file.toPath(), aside.toPath(), StandardCopyOption.REPLACE_EXISTING)
    }

    companion object {
        const val VERSION = 1
    }
}
