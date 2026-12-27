package dev.hectorzelaya.save_sync.saf

import android.database.Cursor
import android.database.MatrixCursor
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import android.provider.DocumentsProvider
import java.io.File
import java.io.FileNotFoundException

/**
 * A documents provider for tests. It exists in debug builds only (see
 * `src/debug/AndroidManifest.xml`), is not announced to the system picker and
 * can only be called by this app.
 *
 * A tree `content://dev.hectorzelaya.save_sync.testdocs/tree/<name>` is the
 * folder `<cache>/testdocs/<name>`. Document IDs are `<name>` for the tree root
 * and `<name>/<relative path>` below it, like the external storage provider.
 * [Behavior] switches let a test in this process make it act like an awkward
 * provider. A tree whose name starts with `revoked-` or `unplugged-` always
 * fails like a lost grant or a removed drive; Dart tests use those names.
 */
class TestDocumentsProvider : DocumentsProvider() {

    object Behavior {
        /** A taken name gets " (1)" instead of an error, like some providers. */
        @Volatile var autoRenameOnConflict = false

        /** Every new item gets " (1)" even when the name is free (a lost race). */
        @Volatile var suffixAllNewNames = false

        /** `renameDocument` throws UnsupportedOperationException. */
        @Volatile var renameSupported = true

        /** `deleteDocument` refuses a folder that is not empty. */
        @Volatile var deleteNonEmptyFolders = true

        /** A tree name whose queries throw SecurityException (a revoked grant). */
        @Volatile var revokedTree: String? = null

        /** A tree name whose queries throw FileNotFoundException (drive unplugged). */
        @Volatile var unpluggedTree: String? = null

        /**
         * A missing document is reported like the external storage provider
         * does: IllegalArgumentException caused by FileNotFoundException.
         */
        @Volatile var missingAsIllegalArgument = true

        /** The roots query needs a permission the app does not have. */
        @Volatile var rootsDenied = false

        /** Free bytes reported for every tree, or null for "not reported". */
        @Volatile var availableBytes: Long? = 123_456_789L

        /** Opening a document for writing fails (FileNotFoundException), after any create. */
        @Volatile var refuseWrites = false

        fun reset() {
            autoRenameOnConflict = false
            suffixAllNewNames = false
            renameSupported = true
            deleteNonEmptyFolders = true
            revokedTree = null
            unpluggedTree = null
            availableBytes = 123_456_789L
            missingAsIllegalArgument = true
            rootsDenied = false
            refuseWrites = false
        }
    }

    private val base: File get() = File(context!!.cacheDir, "testdocs").apply { mkdirs() }

    override fun onCreate(): Boolean = true

    private fun fileFor(docId: String): File {
        val tree = docId.substringBefore('/')
        checkTree(tree)
        val f = File(base, docId)
        if (!f.canonicalPath.startsWith(base.canonicalPath + File.separator)) {
            throw SecurityException("Outside the test folder")
        }
        return f
    }

    private fun checkTree(tree: String) {
        if (tree == Behavior.revokedTree || tree.startsWith(REVOKED_PREFIX)) {
            throw SecurityException("Permission Denial: revoked")
        }
        if (tree == Behavior.unpluggedTree || tree.startsWith(UNPLUGGED_PREFIX)) {
            throw FileNotFoundException("Volume not mounted")
        }
    }

    private fun idFor(f: File): String = f.relativeTo(base).path

    private fun row(c: MatrixCursor, f: File) {
        val isDir = f.isDirectory
        var flags = Document.FLAG_SUPPORTS_DELETE or Document.FLAG_SUPPORTS_MOVE
        if (Behavior.renameSupported) flags = flags or Document.FLAG_SUPPORTS_RENAME
        flags = flags or if (isDir) Document.FLAG_DIR_SUPPORTS_CREATE else Document.FLAG_SUPPORTS_WRITE
        c.newRow()
            .add(Document.COLUMN_DOCUMENT_ID, idFor(f))
            .add(Document.COLUMN_DISPLAY_NAME, f.name)
            .add(Document.COLUMN_MIME_TYPE, if (isDir) Document.MIME_TYPE_DIR else "application/octet-stream")
            .add(Document.COLUMN_SIZE, if (isDir) null else f.length())
            .add(Document.COLUMN_LAST_MODIFIED, f.lastModified())
            .add(Document.COLUMN_FLAGS, flags)
    }

    override fun queryRoots(projection: Array<out String>?): Cursor {
        if (Behavior.rootsDenied) throw SecurityException("Permission Denial: reading roots")
        val c = MatrixCursor(projection ?: arrayOf(Root.COLUMN_ROOT_ID, Root.COLUMN_AVAILABLE_BYTES))
        // One root per tree that exists. The root ID is the tree name, like a volume.
        for (d in base.listFiles().orEmpty().filter { it.isDirectory }) {
            val r = c.newRow()
            r.add(Root.COLUMN_ROOT_ID, d.name)
            r.add(Root.COLUMN_DOCUMENT_ID, d.name)
            r.add(Root.COLUMN_TITLE, d.name)
            r.add(Root.COLUMN_FLAGS, Root.FLAG_SUPPORTS_CREATE)
            r.add(Root.COLUMN_AVAILABLE_BYTES, Behavior.availableBytes)
        }
        return c
    }

    override fun queryDocument(documentId: String, projection: Array<out String>?): Cursor {
        val f = fileFor(documentId)
        if (!documentId.contains('/')) f.mkdirs() // a tree starts as an empty folder
        if (!f.exists()) {
            val missing = FileNotFoundException("Missing file for $documentId")
            if (Behavior.missingAsIllegalArgument) {
                throw IllegalArgumentException("Failed to determine if $documentId is child", missing)
            }
            throw missing
        }
        return MatrixCursor(projection ?: DEFAULT_COLUMNS).also { row(it, f) }
    }

    override fun queryChildDocuments(
        parentDocumentId: String,
        projection: Array<out String>?,
        sortOrder: String?,
    ): Cursor {
        val dir = fileFor(parentDocumentId)
        if (!dir.isDirectory) throw FileNotFoundException("Not a folder: $parentDocumentId")
        val c = MatrixCursor(projection ?: DEFAULT_COLUMNS)
        for (f in dir.listFiles().orEmpty()) row(c, f)
        return c
    }

    override fun openDocument(documentId: String, mode: String, signal: CancellationSignal?): ParcelFileDescriptor {
        val f = fileFor(documentId)
        if (!f.exists() && mode.contains('r') && !mode.contains('w')) throw FileNotFoundException(documentId)
        if (Behavior.refuseWrites && mode.contains('w')) throw FileNotFoundException("Refused: $documentId")
        return ParcelFileDescriptor.open(f, ParcelFileDescriptor.parseMode(mode))
    }

    override fun createDocument(parentDocumentId: String, mimeType: String, displayName: String): String {
        val dir = fileFor(parentDocumentId)
        var target = File(dir, if (Behavior.suffixAllNewNames) "$displayName (1)" else displayName)
        if (target.exists()) {
            if (!Behavior.autoRenameOnConflict) throw IllegalStateException("Exists: $displayName")
            var n = 1
            while (target.exists()) target = File(dir, "$displayName ($n)").also { n++ }
        }
        if (mimeType == Document.MIME_TYPE_DIR) target.mkdir() else target.createNewFile()
        return idFor(target)
    }

    override fun deleteDocument(documentId: String) {
        val f = fileFor(documentId)
        if (f.isDirectory && !Behavior.deleteNonEmptyFolders && f.list().orEmpty().isNotEmpty()) {
            throw IllegalStateException("Folder is not empty")
        }
        if (!f.deleteRecursively()) throw IllegalStateException("Could not delete $documentId")
    }

    override fun renameDocument(documentId: String, displayName: String): String? {
        if (!Behavior.renameSupported) throw UnsupportedOperationException("Rename is not supported")
        val f = fileFor(documentId)
        val target = File(f.parentFile, displayName)
        if (target.exists()) throw IllegalStateException("Exists: $displayName")
        if (!f.renameTo(target)) throw IllegalStateException("Could not rename")
        return idFor(target)
    }

    override fun moveDocument(sourceDocumentId: String, sourceParentDocumentId: String, targetParentDocumentId: String): String {
        val f = fileFor(sourceDocumentId)
        val target = File(fileFor(targetParentDocumentId), f.name)
        if (target.exists()) throw IllegalStateException("Exists: ${f.name}")
        if (!f.renameTo(target)) throw IllegalStateException("Could not move")
        return idFor(target)
    }

    override fun isChildDocument(parentDocumentId: String, documentId: String): Boolean =
        documentId == parentDocumentId || documentId.startsWith("$parentDocumentId/")

    companion object {
        /** Trees named like this always fail, so Dart tests can reach those errors. */
        const val REVOKED_PREFIX = "revoked-"
        const val UNPLUGGED_PREFIX = "unplugged-"
        const val AUTHORITY = "dev.hectorzelaya.save_sync.testdocs"
        private val DEFAULT_COLUMNS = arrayOf(
            Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE,
            Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED, Document.COLUMN_FLAGS,
        )
    }
}
