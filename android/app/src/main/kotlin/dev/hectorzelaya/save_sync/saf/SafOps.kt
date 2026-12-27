package dev.hectorzelaya.save_sync.saf

import android.content.ContentResolver
import android.database.Cursor
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import java.io.Closeable
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.io.SyncFailedException

/** One file or folder of a tree. */
data class SafEntry(
    val docId: String,
    val name: String,
    val isDir: Boolean,
    /** Bytes, or null when the provider does not say. */
    val size: Long?,
)

/**
 * All document operations on one `ContentResolver`. No Flutter types and no
 * state besides what the caller keeps in handles, so it can be tested alone.
 *
 * A tree is named by its tree URI (`content://<authority>/tree/<id>`). A path
 * inside the tree is a list of names, resolved on every call because document
 * IDs can change (rename, volumes that are re-plugged).
 */
class SafOps(private val resolver: ContentResolver) {

    /** A parsed tree URI. */
    class Tree(val uri: Uri) {
        val authority: String = uri.authority ?: ""
        val rootId: String = DocumentsContract.getTreeDocumentId(uri)
        val volume: String = rootId.substringBefore(':')
        val isExternalStorage: Boolean = authority.substringAfterLast('@') == EXTERNAL_STORAGE
    }

    fun tree(root: String): Tree {
        val uri = try {
            Uri.parse(root)
        } catch (e: Exception) {
            throw SafException(SafCode.OTHER, "This folder location is not valid. Pick the folder again.", e)
        }
        if (uri.scheme != "content" || !DocumentsContract.isTreeUri(uri)) {
            throw SafException(SafCode.OTHER, "This folder location is not valid. Pick the folder again.")
        }
        return Tree(uri)
    }

    // ---- errors ---------------------------------------------------------

    private inline fun <T> guard(tree: Tree, action: String, block: () -> T): T = try {
        block()
    } catch (e: SafException) {
        throw e
    } catch (e: Throwable) {
        throw SafErrors.classify(e, action) { rootProblem(tree) }
    }

    /** Null when the root folder can be queried; else the lost-access code. */
    fun rootProblem(tree: Tree): String? = try {
        val e = queryDoc(tree, tree.rootId)
        if (e == null || !e.isDir) SafCode.LOST_UNAVAILABLE else null
    } catch (e: SecurityException) {
        SafCode.LOST_PERMISSION
    } catch (e: Throwable) {
        SafCode.LOST_UNAVAILABLE
    }

    /** Throws lost-access when the root cannot be used. Cheap: one query. */
    private fun requireRoot(tree: Tree): SafEntry {
        val e = try {
            queryDoc(tree, tree.rootId)
        } catch (e: SecurityException) {
            throw SafErrors.lost(SafCode.LOST_PERMISSION, e)
        } catch (e: SafException) {
            throw e
        } catch (e: Throwable) {
            throw SafErrors.lost(SafCode.LOST_UNAVAILABLE, e)
        }
        if (e == null || !e.isDir) throw SafErrors.lost(SafCode.LOST_UNAVAILABLE)
        return e
    }

    // ---- queries ---------------------------------------------------------

    private fun docUri(tree: Tree, docId: String): Uri =
        DocumentsContract.buildDocumentUriUsingTree(tree.uri, docId)

    private fun toEntry(c: Cursor): SafEntry {
        val sizeIdx = c.getColumnIndexOrThrow(Document.COLUMN_SIZE)
        val size = if (c.isNull(sizeIdx)) null else c.getLong(sizeIdx).takeIf { it >= 0 }
        val mime = c.getString(c.getColumnIndexOrThrow(Document.COLUMN_MIME_TYPE))
        return SafEntry(
            docId = c.getString(c.getColumnIndexOrThrow(Document.COLUMN_DOCUMENT_ID)),
            name = c.getString(c.getColumnIndexOrThrow(Document.COLUMN_DISPLAY_NAME)) ?: "",
            isDir = mime == Document.MIME_TYPE_DIR,
            size = size,
        )
    }

    /**
     * The document, or null when the provider says it does not exist. A null
     * cursor is a provider failure (the provider crashed or returned nothing),
     * not an answer, so it throws.
     */
    private fun queryDoc(tree: Tree, docId: String): SafEntry? {
        val cursor = try {
            resolver.query(docUri(tree, docId), DOC_COLUMNS, null, null, null)
        } catch (e: java.io.FileNotFoundException) {
            return null
        } catch (e: IllegalArgumentException) {
            // The external storage provider reports a missing document as
            // "Failed to determine if <id> is child of <tree>", caused by a
            // FileNotFoundException.
            if (causedByNotFound(e)) return null
            throw e
        } ?: throw IllegalStateException("The provider did not answer.")
        cursor.use { c -> if (c.moveToFirst()) return toEntry(c) }
        return null
    }

    private fun causedByNotFound(e: Throwable): Boolean {
        var c: Throwable? = e
        while (c != null) {
            if (c is java.io.FileNotFoundException) return true
            c = c.cause
        }
        return e.message?.contains("Missing file") == true
    }

    private fun children(tree: Tree, parentId: String): List<SafEntry> {
        val uri = DocumentsContract.buildChildDocumentsUriUsingTree(tree.uri, parentId)
        val cursor = resolver.query(uri, DOC_COLUMNS, null, null, null)
            ?: throw IllegalStateException("The provider did not answer.")
        val out = ArrayList<SafEntry>()
        cursor.use { c -> while (c.moveToNext()) out.add(toEntry(c)) }
        return out
    }

    /**
     * Finds [name] in the folder [parentId]. On the external storage provider the
     * child ID is the parent ID plus the name, so one query is enough and the
     * cost does not grow with the folder size. The answer is checked against the
     * name; when it does not fit, the folder is listed instead. Other providers
     * are always listed.
     *
     * The external storage provider sits on a file system that ignores case, so
     * a name that differs only in case is the same entry there. Other providers
     * may be case-sensitive, and a case-insensitive match there would let
     * delete or overwrite act on a different entry, so only the exact name
     * counts (design 5.4). Use [taken] to ask whether a new name would collide.
     */
    private fun child(tree: Tree, parentId: String, name: String): SafEntry? {
        if (tree.isExternalStorage) {
            val id = if (parentId.endsWith(":")) parentId + name else "$parentId/$name"
            val e = try {
                queryDoc(tree, id) ?: return null
            } catch (ex: SecurityException) {
                throw ex
            } catch (ex: Exception) {
                null // the ID guess did not work; list the folder instead
            }
            if (e != null && e.name.equals(name, ignoreCase = true)) return e
            val all = children(tree, parentId)
            return all.firstOrNull { it.name == name }
                ?: all.filter { it.name.equals(name, ignoreCase = true) }.singleOrNull()
        }
        return children(tree, parentId).firstOrNull { it.name == name }
    }

    /**
     * True when creating [name] in [parentId] could collide with an existing
     * entry: one with the same name in any case. Providers may silently rename
     * a new document whose name is taken in another case (`name (1)`), so the
     * check is case-insensitive on every provider. It never selects an entry to
     * act on.
     */
    private fun taken(tree: Tree, parentId: String, name: String): Boolean {
        if (child(tree, parentId, name) != null) return true
        if (tree.isExternalStorage) return false
        return children(tree, parentId).any { it.name.equals(name, ignoreCase = true) }
    }

    /**
     * The entry at [segs], or null when a part is missing or is not a folder.
     * A missing part is checked against the root again: the root can disappear
     * between the first query and the lookup of a child, and that is lost
     * access, not a missing item.
     */
    private fun resolve(tree: Tree, segs: List<String>): SafEntry? {
        var cur = requireRoot(tree)
        for (name in segs) {
            if (!cur.isDir) return null
            cur = child(tree, cur.docId, name) ?: run {
                requireRoot(tree)
                return null
            }
        }
        return cur
    }

    private fun need(tree: Tree, segs: List<String>, what: String = "The item"): SafEntry =
        resolve(tree, segs) ?: throw SafException(SafCode.NOT_FOUND, "$what was not found.")

    private fun needFolder(tree: Tree, segs: List<String>): SafEntry {
        val e = need(tree, segs, "The folder")
        if (!e.isDir) throw SafException(SafCode.OTHER, "\"${segs.lastOrNull() ?: ""}\" is not a folder.")
        return e
    }

    // ---- public operations ------------------------------------------------

    fun stat(root: String, segs: List<String>): SafEntry? {
        val tree = tree(root)
        return guard(tree, "read") { resolve(tree, segs) }
    }

    fun list(root: String, segs: List<String>): List<SafEntry> {
        val tree = tree(root)
        return guard(tree, "list") {
            val folder = needFolder(tree, segs)
            children(tree, folder.docId)
        }
    }

    fun createFolder(root: String, segs: List<String>) {
        val tree = tree(root)
        if (segs.isEmpty()) throw SafException(SafCode.ALREADY_EXISTS, "The folder already exists.")
        guard(tree, "create the folder") {
            val parent = needFolder(tree, segs.dropLast(1))
            val name = segs.last()
            if (taken(tree, parent.docId, name)) {
                throw SafException(SafCode.ALREADY_EXISTS, "\"${segs.joinToString("/")}\" already exists.")
            }
            createDoc(tree, parent, Document.MIME_TYPE_DIR, name)
        }
    }

    fun rename(root: String, from: List<String>, to: List<String>) {
        val tree = tree(root)
        if (from.isEmpty() || to.isEmpty()) {
            throw SafException(SafCode.OTHER, "Cannot rename the folder itself.")
        }
        guard(tree, "rename") {
            val src = need(tree, from)
            val dstParentPath = to.dropLast(1)
            val dstParent = needFolder(tree, dstParentPath)
            if (to.size > from.size && to.subList(0, from.size) == from) {
                throw SafException(SafCode.OTHER, "Cannot move \"${from.joinToString("/")}\" into itself.")
            }
            if (taken(tree, dstParent.docId, to.last())) {
                throw SafException(SafCode.ALREADY_EXISTS, "\"${to.joinToString("/")}\" already exists.")
            }
            val srcUri = docUri(tree, src.docId)
            if (from.dropLast(1) == dstParentPath) {
                val result = DocumentsContract.renameDocument(resolver, srcUri, to.last())
                    ?: throw SafException(SafCode.OTHER, SafMessages.NO_RENAME)
                val renamed = queryDoc(tree, DocumentsContract.getDocumentId(result))
                if (renamed != null && renamed.name != to.last()) {
                    // The provider changed the name (for example added a number).
                    DocumentsContract.renameDocument(resolver, result, from.last())
                    throw SafException(SafCode.ALREADY_EXISTS, "\"${to.joinToString("/")}\" already exists.")
                }
            } else if (from.last() == to.last()) {
                val srcParent = needFolder(tree, from.dropLast(1))
                DocumentsContract.moveDocument(
                    resolver, srcUri, docUri(tree, srcParent.docId), docUri(tree, dstParent.docId),
                ) ?: throw SafException(SafCode.OTHER, "This storage location cannot move items.")
            } else {
                throw SafException(
                    SafCode.OTHER,
                    "Moving and renaming in one step is not supported on this storage.",
                )
            }
        }
    }

    fun delete(root: String, segs: List<String>) {
        val tree = tree(root)
        if (segs.isEmpty()) throw SafException(SafCode.OTHER, "Cannot delete the folder itself.")
        guard(tree, "delete") { deleteEntry(tree, need(tree, segs)) }
    }

    private fun deleteEntry(tree: Tree, e: SafEntry) {
        val uri = docUri(tree, e.docId)
        if (e.isDir) {
            // Many providers (including external storage) delete a folder with its
            // contents. Others refuse a folder that is not empty.
            val done = try {
                DocumentsContract.deleteDocument(resolver, uri) && queryDoc(tree, e.docId) == null
            } catch (ex: SecurityException) {
                throw ex
            } catch (ex: Exception) {
                false
            }
            if (done) return
            for (c in children(tree, e.docId)) deleteEntry(tree, c)
        }
        if (!DocumentsContract.deleteDocument(resolver, uri) && queryDoc(tree, e.docId) != null) {
            throw SafException(SafCode.OTHER, "Could not delete \"${e.name}\".")
        }
    }

    /** Free bytes of the volume, or null when the provider does not say. */
    fun freeSpace(root: String): Long? {
        val tree = tree(root)
        return guard(tree, "read the free space") {
            requireRoot(tree)
            val rootsUri = DocumentsContract.buildRootsUri(tree.authority)
            // A tree grant does not cover the roots of the external storage
            // provider (SecurityException). That is not lost access: the
            // folder works, the provider just does not say how much is free.
            val cursor = try {
                resolver.query(
                    rootsUri,
                    arrayOf(Root.COLUMN_ROOT_ID, Root.COLUMN_AVAILABLE_BYTES),
                    null, null, null,
                )
            } catch (e: SecurityException) {
                null
            } ?: return@guard null
            cursor.use { c ->
                while (c.moveToNext()) {
                    if (c.getString(0) == tree.volume) {
                        return@guard if (c.isNull(1)) null else c.getLong(1).takeIf { it >= 0 }
                    }
                }
            }
            null
        }
    }

    // ---- streams ----------------------------------------------------------

    private fun createDoc(tree: Tree, parent: SafEntry, mime: String, name: String): Uri {
        val uri = DocumentsContract.createDocument(resolver, docUri(tree, parent.docId), mime, name)
            ?: throw SafException(SafCode.OTHER, "Could not create \"$name\".")
        // Providers may add a number when the name is taken (case-insensitive
        // volumes, races). Never leave such an item behind. When the check
        // itself fails, the name cannot be confirmed, so the item goes too.
        val made = try {
            queryDoc(tree, DocumentsContract.getDocumentId(uri))
        } catch (e: Throwable) {
            try {
                DocumentsContract.deleteDocument(resolver, uri)
            } catch (_: Exception) {
            }
            throw e
        }
        if (made != null && made.name != name) {
            try {
                DocumentsContract.deleteDocument(resolver, uri)
            } catch (_: Exception) {
            }
            throw SafException(SafCode.ALREADY_EXISTS, "\"$name\" already exists.")
        }
        return uri
    }

    class ReadHandle internal constructor(
        private val ops: SafOps,
        private val tree: Tree,
        private val input: InputStream,
    ) : Closeable {
        private val buffer = ByteArray(CHUNK_SIZE)

        /** The next chunk (at most [CHUNK_SIZE] bytes), or null at the end. */
        fun read(): ByteArray? = ops.guard(tree, "read the file") {
            val n = input.read(buffer)
            when {
                n < 0 -> null
                n == buffer.size -> buffer.copyOf()
                else -> buffer.copyOf(n)
            }
        }

        override fun close() {
            try {
                input.close()
            } catch (_: Exception) {
            }
        }
    }

    class WriteHandle internal constructor(
        private val ops: SafOps,
        private val tree: Tree,
        private val output: OutputStream,
    ) : Closeable {
        fun write(bytes: ByteArray) = ops.guard(tree, "write the file") { output.write(bytes) }

        /** Flushes and syncs to the drive, then closes. */
        fun commit() = ops.guard(tree, "write the file") {
            output.flush()
            try {
                (output as? FileOutputStream)?.fd?.sync()
            } catch (e: SyncFailedException) {
                // Some providers hand out a descriptor that cannot be synced (a
                // pipe: EINVAL). Any other sync failure means the data may not
                // be on the drive, and the caller must not count it as written.
                if (!SafErrors.isUnsyncable(e)) throw e
            }
            output.close()
        }

        override fun close() {
            try {
                output.close()
            } catch (_: Exception) {
            }
        }
    }

    fun openRead(root: String, segs: List<String>): ReadHandle {
        val tree = tree(root)
        return guard(tree, "read the file") {
            val e = need(tree, segs, "The file")
            if (e.isDir) throw SafException(SafCode.OTHER, "\"${segs.joinToString("/")}\" is a folder.")
            val input = resolver.openInputStream(docUri(tree, e.docId))
                ?: throw SafException(SafCode.OTHER, "Could not open the file.")
            ReadHandle(this, tree, input)
        }
    }

    fun openWrite(root: String, segs: List<String>, overwrite: Boolean): WriteHandle {
        val tree = tree(root)
        if (segs.isEmpty()) throw SafException(SafCode.OTHER, "Cannot write to the folder itself.")
        return guard(tree, "write the file") {
            val parent = needFolder(tree, segs.dropLast(1))
            val name = segs.last()
            val existing = child(tree, parent.docId, name)
            val path = segs.joinToString("/")
            val uri: Uri = when {
                existing == null && taken(tree, parent.docId, name) ->
                    // Only another case of the name exists. Creating would collide,
                    // and overwriting would replace a different entry.
                    throw SafException(SafCode.ALREADY_EXISTS, "\"$path\" already exists.")
                existing == null -> createDoc(tree, parent, MIME_FILE, name)
                existing.isDir -> throw SafException(SafCode.OTHER, "\"$path\" is a folder.")
                !overwrite -> throw SafException(SafCode.ALREADY_EXISTS, "\"$path\" already exists.")
                else -> docUri(tree, existing.docId)
            }
            val created = existing == null
            val out = try {
                // "wt" truncates. "w" alone does not on every provider.
                resolver.openOutputStream(uri, "wt")
                    ?: throw SafException(SafCode.OTHER, "Could not open the file for writing.")
            } catch (e: Throwable) {
                // Do not leave behind an empty document that this call created.
                // An existing document (overwrite) is left as it is.
                if (created) {
                    try {
                        DocumentsContract.deleteDocument(resolver, uri)
                    } catch (_: Exception) {
                    }
                }
                throw e
            }
            WriteHandle(this, tree, out)
        }
    }

    companion object {
        const val EXTERNAL_STORAGE = "com.android.externalstorage.documents"
        const val CHUNK_SIZE = 1024 * 1024

        /** No extension is added to a name with this type. */
        const val MIME_FILE = "application/octet-stream"

        private val DOC_COLUMNS = arrayOf(
            Document.COLUMN_DOCUMENT_ID,
            Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE,
            Document.COLUMN_SIZE,
        )
    }
}
