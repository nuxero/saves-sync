package dev.hectorzelaya.save_sync.secrets

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File
import java.nio.charset.StandardCharsets
import java.security.SecureRandom
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** A software AES-GCM in place of the Keystore, which Robolectric does not have. */
class SoftAead(private var key: ByteArray? = ByteArray(32).also { SecureRandom().nextBytes(it) }) : AeadCipher {
    fun dropKey() { key = null }
    fun newKey() { key = ByteArray(32).also { SecureRandom().nextBytes(it) } }

    override fun encrypt(plain: ByteArray, aad: ByteArray): ByteArray {
        val iv = ByteArray(12).also { SecureRandom().nextBytes(it) }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key!!, "AES"), GCMParameterSpec(128, iv))
        c.updateAAD(aad)
        return iv + c.doFinal(plain)
    }

    override fun decrypt(blob: ByteArray, aad: ByteArray): ByteArray {
        val k = key ?: throw UnreadableException()
        if (blob.size < 28) throw UnreadableException()
        try {
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, SecretKeySpec(k, "AES"), GCMParameterSpec(128, blob, 0, 12))
            c.updateAAD(aad)
            return c.doFinal(blob, 12, blob.size - 12)
        } catch (e: AEADBadTagException) {
            throw UnreadableException(e)
        }
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SecretVaultTest {
    private lateinit var dir: File
    private lateinit var file: File
    private lateinit var cipher: SoftAead
    private lateinit var vault: SecretVault

    @Before fun setUp() {
        dir = java.nio.file.Files.createTempDirectory("vault").toFile()
        file = File(dir, "secrets.json")
        cipher = SoftAead()
        vault = SecretVault(file, cipher)
    }

    @After fun tearDown() { dir.deleteRecursively() }

    private fun entries(): JSONObject = JSONObject(file.readText()).getJSONObject("entries")

    private fun assertUnreadable(block: () -> Unit) {
        try { block(); fail("expected UnreadableException") } catch (_: UnreadableException) {}
    }

    @Test fun missingReadsAsNull() {
        assertNull(vault.read("a"))
        vault.write("a", "x")
        assertNull(vault.read("b"))
    }

    @Test fun roundTripAndOverwrite() {
        vault.write("a", "one")
        assertEquals("one", vault.read("a"))
        vault.write("a", "two")
        assertEquals("two", vault.read("a"))
    }

    @Test fun unusualPasswordsComeBackExactly() {
        for ((i, pw) in listOf("", "  a b  ", "line1\nline2\r\n", "pässwörd-日本語", "p\uD83D\uDD12q", "x".repeat(4096)).withIndex()) {
            vault.write("id$i", pw)
            assertEquals(pw, vault.read("id$i"))
        }
    }

    @Test fun idsStayApart() {
        vault.write("a", "pa"); vault.write("b", "pb")
        vault.delete("a")
        assertNull(vault.read("a"))
        assertEquals("pb", vault.read("b"))
    }

    @Test fun deleteOfUnknownIdAndMissingFileDoNothing() {
        vault.delete("never")
        assertFalse(file.exists())
        vault.write("a", "x")
        vault.delete("never")
        assertEquals("x", vault.read("a"))
    }

    @Test fun aNewVaultOnTheSameFileReadsTheSameValues() {
        vault.write("a", "kept")
        assertEquals("kept", SecretVault(file, cipher).read("a"))
    }

    @Test fun fileHoldsNeitherPasswordNorTmpFile() {
        vault.write("a", "pw-SENTINEL-9x")
        assertFalse(file.readText().contains("pw-SENTINEL-9x"))
        assertFalse(File(dir, "secrets.json.tmp").exists())
    }

    @Test fun everyWriteUsesANewIv() {
        vault.write("a", "same"); val first = entries().getString("a")
        vault.write("a", "same"); val second = entries().getString("a")
        assertTrue(first != second)
    }

    @Test fun anEntryMovedToAnotherIdDoesNotDecrypt() {
        vault.write("a", "secret-of-a"); vault.write("b", "secret-of-b")
        val root = JSONObject(file.readText())
        root.getJSONObject("entries").put("b", root.getJSONObject("entries").getString("a"))
        file.writeText(root.toString())
        assertUnreadable { vault.read("b") }
        assertEquals("secret-of-a", vault.read("a"))
    }

    @Test fun oneTamperedEntryDoesNotAffectTheOthers() {
        vault.write("a", "pa"); vault.write("b", "pb")
        val root = JSONObject(file.readText())
        val raw = java.util.Base64.getDecoder().decode(root.getJSONObject("entries").getString("a"))
        raw[raw.size - 1] = (raw[raw.size - 1].toInt() xor 1).toByte()
        root.getJSONObject("entries").put("a", java.util.Base64.getEncoder().encodeToString(raw))
        file.writeText(root.toString())
        assertUnreadable { vault.read("a") }
        assertEquals("pb", vault.read("b"))
        // A write for the bad ID replaces it.
        vault.write("a", "again")
        assertEquals("again", vault.read("a"))
    }

    @Test fun anEmptyOrNonStringEntryIsUnreadableNotMissing() {
        vault.write("a", "pa")
        for (bad in listOf("", 5, true)) {
            val root = JSONObject(file.readText())
            root.getJSONObject("entries").put("a", bad)
            file.writeText(root.toString())
            assertUnreadable { vault.read("a") }
        }
        assertNull(vault.read("other"))
    }

    @Test fun badBase64IsUnreadable() {
        vault.write("a", "pa")
        val root = JSONObject(file.readText())
        root.getJSONObject("entries").put("a", "%%% not base64 %%%")
        file.writeText(root.toString())
        assertUnreadable { vault.read("a") }
    }

    @Test fun aMissingKeyMakesEntriesUnreadableAndANewKeyRecovers() {
        vault.write("a", "pa")
        cipher.dropKey()
        assertUnreadable { vault.read("a") }
        cipher.newKey()
        // The old entry is unreadable under the new key, a new write works.
        assertUnreadable { vault.read("a") }
        vault.write("a", "fresh")
        assertEquals("fresh", vault.read("a"))
    }

    @Test fun anUnparseableFileIsUnreadableAndSetAsideByTheNextWrite() {
        file.writeText("{ not json")
        assertUnreadable { vault.read("a") }
        vault.delete("a") // does nothing, does not throw
        assertEquals("{ not json", file.readText())
        vault.write("a", "pa")
        assertEquals("pa", vault.read("a"))
        assertEquals("{ not json", File(dir, "secrets.json.unreadable").readText())
    }

    @Test fun aNewerFormatVersionIsUnreadableAndNotRewrittenByRead() {
        vault.write("a", "pa")
        val root = JSONObject(file.readText()).put("v", 2)
        file.writeText(root.toString())
        assertUnreadable { vault.read("a") }
        assertTrue(file.readText().contains("\"v\":2"))
    }

    @Test fun errorTextsCarryNoPasswordOrId() {
        vault.write("remote-id-LEAK", "pw-SENTINEL")
        cipher.dropKey()
        try { vault.read("remote-id-LEAK"); fail() } catch (e: UnreadableException) {
            val text = e.toString() + e.message
            assertFalse(text.contains("pw-SENTINEL"))
            assertFalse(text.contains("remote-id-LEAK"))
        }
    }

    @Test fun writesAreCompleteFiles() {
        for (i in 0 until 20) vault.write("id$i", "pw$i")
        val root = JSONObject(file.readText(StandardCharsets.UTF_8))
        assertEquals(20, root.getJSONObject("entries").length())
    }
}
