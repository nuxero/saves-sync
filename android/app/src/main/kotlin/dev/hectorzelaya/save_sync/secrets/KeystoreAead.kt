package dev.hectorzelaya.save_sync.secrets

import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import java.security.UnrecoverableKeyException
import java.security.KeyStore
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * AES-256-GCM with a key that lives in the Android Keystore and cannot be
 * exported. The key does not need the lock screen (a sync can run unattended).
 * StrongBox is used when the device has it.
 */
class KeystoreAead(private val alias: String = DEFAULT_ALIAS) : AeadCipher {

    override fun encrypt(plain: ByteArray, aad: ByteArray): ByteArray {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, existingKey() ?: createKey())
        cipher.updateAAD(aad)
        // The Keystore picks the IV (randomized encryption is required).
        return cipher.iv + cipher.doFinal(plain)
    }

    override fun decrypt(blob: ByteArray, aad: ByteArray): ByteArray {
        if (blob.size < IV_BYTES + TAG_BYTES) throw UnreadableException()
        val key = try {
            existingKey()
        } catch (e: UnrecoverableKeyException) {
            // A key that cannot be recovered is lost for good, unless Android
            // says the failure is transient (keystore2 busy or restarting). The
            // entry is still there then, so the caller must be able to retry.
            if (isTransient(e)) throw e
            throw UnreadableException(e)
        } ?: throw UnreadableException()
        try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(TAG_BYTES * 8, blob, 0, IV_BYTES))
            cipher.updateAAD(aad)
            return cipher.doFinal(blob, IV_BYTES, blob.size - IV_BYTES)
        } catch (e: AEADBadTagException) {
            throw UnreadableException(e)
        } catch (e: KeyPermanentlyInvalidatedException) {
            throw UnreadableException(e)
        } catch (e: java.security.InvalidKeyException) {
            throw UnreadableException(e)
        } catch (e: javax.crypto.BadPaddingException) {
            throw UnreadableException(e)
        }
    }

    /** True when Android reports the keystore failure as one that can go away. */
    private fun isTransient(e: Throwable): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return false
        val cause = e.cause
        return cause is android.security.KeyStoreException && cause.isTransientFailure
    }

    /** Deletes the key. For tests, and for nothing else. */
    fun deleteKey() {
        keyStore().deleteEntry(alias)
    }

    private fun keyStore(): KeyStore = KeyStore.getInstance(PROVIDER).apply { load(null) }

    private fun existingKey(): SecretKey? = keyStore().getKey(alias, null) as SecretKey?

    private fun createKey(): SecretKey {
        fun spec(strongBox: Boolean) = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .setUserAuthenticationRequired(false)
            .setIsStrongBoxBacked(strongBox)
            .build()

        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, PROVIDER)
        return try {
            generator.init(spec(strongBox = true))
            generator.generateKey()
        } catch (e: StrongBoxUnavailableException) {
            generator.init(spec(strongBox = false))
            generator.generateKey()
        }
    }

    companion object {
        const val DEFAULT_ALIAS = "save_sync_secrets_v1"
        private const val PROVIDER = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val IV_BYTES = 12
        private const val TAG_BYTES = 16
    }
}
