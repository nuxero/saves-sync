package dev.hectorzelaya.save_sync.saf

import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract

/**
 * The system folder picker and its persisted grant (design 5.3). Kept apart from
 * the Flutter plugin so that the emulator tests can run the same code.
 */
object SafPicker {
    private const val READ_WRITE =
        Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION

    /** The intent for the system folder picker. [initial] is a tree URI to start in. */
    fun intent(initial: String?): Intent {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
            READ_WRITE or
                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                Intent.FLAG_GRANT_PREFIX_URI_PERMISSION,
        )
        initialUri(initial)?.let { intent.putExtra(DocumentsContract.EXTRA_INITIAL_URI, it) }
        return intent
    }

    private fun initialUri(initial: String?): Uri? = try {
        val u = Uri.parse(initial ?: return null)
        if (DocumentsContract.isTreeUri(u)) {
            DocumentsContract.buildDocumentUriUsingTree(u, DocumentsContract.getTreeDocumentId(u))
        } else {
            null
        }
    } catch (e: Exception) {
        null
    }

    /**
     * Takes the persistable grant for [uri], checks that Android kept it and that
     * the folder can be opened. Returns the tree URI string. On failure a
     * [SafException] is thrown, and the grant is released only when this call
     * acquired it: picking an already granted tree again does not create a
     * second grant, and an existing folder reference still needs that one.
     */
    fun persist(resolver: ContentResolver, ops: SafOps, uri: Uri): String {
        val heldBefore = isHeld(resolver, uri)
        try {
            resolver.takePersistableUriPermission(uri, READ_WRITE)
        } catch (e: SecurityException) {
            throw SafErrors.lost(SafCode.LOST_PERMISSION, e)
        }
        val held = resolver.persistedUriPermissions.any {
            it.uri == uri && it.isReadPermission && it.isWritePermission
        }
        if (!held) {
            release(resolver, uri)
            throw SafException(
                SafCode.LOST_PERMISSION,
                "Android did not keep access to this folder. Pick another folder.",
            )
        }
        val problem = ops.rootProblem(SafOps.Tree(uri))
        if (problem != null) {
            if (!heldBefore) release(resolver, uri)
            throw SafErrors.lost(problem)
        }
        return uri.toString()
    }

    /** Drops the persisted grant. Does nothing when it is not held. */
    fun release(resolver: ContentResolver, uri: Uri) {
        try {
            resolver.releasePersistableUriPermission(uri, READ_WRITE)
        } catch (_: Exception) {
        }
    }

    /** True while Android holds a persisted read and write grant for [uri]. */
    fun isHeld(resolver: ContentResolver, uri: Uri): Boolean =
        resolver.persistedUriPermissions.any {
            it.uri == uri && it.isReadPermission && it.isWritePermission
        }
}
