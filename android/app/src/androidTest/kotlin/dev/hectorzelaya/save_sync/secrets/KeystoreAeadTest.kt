package dev.hectorzelaya.save_sync.secrets

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.security.KeyStore

/** The real Android Keystore, which Robolectric cannot give us. */
@RunWith(AndroidJUnit4::class)
class KeystoreAeadTest {
    private val alias = "save_sync_secrets_test"
    private lateinit var aead: KeystoreAead
    private lateinit var dir: File

    @Before fun setUp() {
        aead = KeystoreAead(alias)
        aead.deleteKey() // Deleting an absent key is fine. Other failures must fail the test.
        assertFalse(hasKey())
        dir = InstrumentationRegistry.getInstrumentation().targetContext.cacheDir.resolve("vault-test").also {
            it.deleteRecursively(); it.mkdirs()
        }
    }

    private fun hasKey(): Boolean =
        KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.containsAlias(alias)

    @After fun tearDown() {
        aead.deleteKey()
        dir.deleteRecursively()
    }

    private fun assertUnreadable(block: () -> Unit) {
        try { block(); fail("expected UnreadableException") } catch (_: UnreadableException) {}
    }

    @Test fun roundTripAndAssociatedData() {
        val blob = aead.encrypt("hunter2".toByteArray(), "id-1".toByteArray())
        assertArrayEquals("hunter2".toByteArray(), aead.decrypt(blob, "id-1".toByteArray()))
        assertUnreadable { aead.decrypt(blob, "id-2".toByteArray()) }
    }

    @Test fun everyEncryptionUsesANewIv() {
        val a = aead.encrypt("same".toByteArray(), ByteArray(0))
        val b = aead.encrypt("same".toByteArray(), ByteArray(0))
        assertFalse(a.copyOfRange(0, 12).contentEquals(b.copyOfRange(0, 12)))
    }

    @Test fun decryptWithoutAKeyIsUnreadableAndCreatesNone() {
        assertFalse(hasKey())
        assertUnreadable { aead.decrypt(ByteArray(40), ByteArray(0)) }
        // Decrypting must not create a key. Encrypting does.
        assertFalse(hasKey())
        aead.encrypt(ByteArray(1), ByteArray(0))
        assertTrue(hasKey())
    }

    @Test fun deletingTheKeyMakesEntriesUnreadableAndAWriteRecovers() {
        val vault = SecretVault(File(dir, "secrets.json"), aead)
        vault.write("remote-1", "pw-one")
        vault.write("remote-2", "pw-two")
        assertEquals("pw-one", vault.read("remote-1"))

        aead.deleteKey()
        assertUnreadable { vault.read("remote-1") }
        assertUnreadable { vault.read("remote-2") }
        assertNull(vault.read("never-stored"))

        vault.write("remote-1", "pw-new") // creates a new key
        assertEquals("pw-new", vault.read("remote-1"))
        assertUnreadable { vault.read("remote-2") }
    }

    @Test fun aVaultOnTheRealKeystoreSurvivesANewInstance() {
        val f = File(dir, "secrets.json")
        SecretVault(f, aead).write("a", "kept")
        assertEquals("kept", SecretVault(f, KeystoreAead(alias)).read("a"))
    }
}
