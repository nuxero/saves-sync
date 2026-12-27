package dev.hectorzelaya.save_sync.saf

import android.os.RemoteException
import android.system.ErrnoException
import android.system.OsConstants
import java.io.FileNotFoundException
import java.io.IOException

/** Error codes of the channel. The Dart side maps them to StorageException. */
object SafCode {
    const val NOT_FOUND = "not_found"
    const val ALREADY_EXISTS = "already_exists"
    const val LOST_PERMISSION = "access_lost_permission"
    const val LOST_UNAVAILABLE = "access_lost_unavailable"
    const val OTHER = "other"
}

/**
 * An error with a code and a plain-language message. The message holds no URI
 * and no absolute path.
 */
class SafException(val code: String, message: String, cause: Throwable? = null) :
    Exception(message, cause)

object SafMessages {
    const val PERMISSION = "Save Sync lost access to this folder. Pick the folder again."
    const val UNAVAILABLE =
        "The folder or drive is not available. Connect the drive, or pick the folder again."
    const val FULL = "The drive is full. Free some space and try again."
    const val NO_RENAME = "This storage location cannot rename items. Choose another folder."
}

object SafErrors {
    fun lost(code: String, cause: Throwable? = null) = SafException(
        code,
        if (code == SafCode.LOST_PERMISSION) SafMessages.PERMISSION else SafMessages.UNAVAILABLE,
        cause,
    )

    /** True for an I/O error caused by a full drive. */
    fun isNoSpace(t: Throwable): Boolean {
        var c: Throwable? = t
        while (c != null) {
            if (c is ErrnoException && c.errno == OsConstants.ENOSPC) return true
            if (c is IOException && c.message?.contains("ENOSPC") == true) return true
            c = c.cause
        }
        return false
    }

    /**
     * True when a failed `FileDescriptor.sync()` only means that the descriptor
     * does not support syncing (EINVAL, for example a pipe from the provider).
     * Android puts the `ErrnoException` of `fsync` as the cause.
     */
    fun isUnsyncable(t: Throwable): Boolean {
        var c: Throwable? = t
        while (c != null) {
            if (c is ErrnoException) return c.errno == OsConstants.EINVAL
            c = c.cause
        }
        return false
    }

    /**
     * Turns [t] into a [SafException]. [rootProblem] checks the root folder and
     * returns a lost-access code, or null when the root is fine. It runs only
     * for errors that could mean either "this item is missing" or "the root is
     * gone".
     */
    fun classify(t: Throwable, action: String, rootProblem: () -> String?): SafException {
        if (t is SafException) return t
        if (t is SecurityException) return lost(SafCode.LOST_PERMISSION, t)
        if (isNoSpace(t)) return SafException(SafCode.OTHER, SafMessages.FULL, t)
        if (t is UnsupportedOperationException) {
            return SafException(SafCode.OTHER, "This storage location cannot $action.", t)
        }
        val ambiguous = t is FileNotFoundException ||
            t is IllegalArgumentException ||
            t is IllegalStateException ||
            t is RemoteException ||
            t is NullPointerException ||
            t is IOException
        if (ambiguous) {
            val problem = try {
                rootProblem()
            } catch (e: Throwable) {
                SafCode.LOST_UNAVAILABLE
            }
            if (problem != null) return lost(problem, t)
            if (t is FileNotFoundException) {
                return SafException(SafCode.NOT_FOUND, "The item was not found.", t)
            }
        }
        return SafException(SafCode.OTHER, "Could not $action.", t)
    }
}
