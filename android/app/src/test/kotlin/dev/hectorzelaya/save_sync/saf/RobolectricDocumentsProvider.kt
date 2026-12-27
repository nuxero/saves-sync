package dev.hectorzelaya.save_sync.saf

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.pm.ProviderInfo
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor

/**
 * Robolectric calls the old five-argument `query`, which `DocumentsProvider`
 * rejects. This wrapper forwards every call to a real [TestDocumentsProvider]
 * through the methods Android itself uses.
 */
class RobolectricDocumentsProvider : ContentProvider() {
    private val inner = TestDocumentsProvider()

    companion object {
        /** A document query for an item with this name returns a null cursor. */
        @Volatile var nullDocumentQueryFor: String? = null
    }

    override fun onCreate(): Boolean = true

    override fun attachInfo(context: Context, info: ProviderInfo) {
        super.attachInfo(context, info)
        inner.attachInfo(context, info)
    }

    override fun query(
        uri: Uri, projection: Array<out String>?, selection: String?,
        selectionArgs: Array<out String>?, sortOrder: String?,
    ): Cursor? = query(uri, projection, Bundle.EMPTY, null)

    override fun query(
        uri: Uri, projection: Array<out String>?, queryArgs: Bundle?, cancellationSignal: CancellationSignal?,
    ): Cursor? {
        // A provider that crashed or answered nothing: the resolver returns null.
        val name = nullDocumentQueryFor
        if (name != null && uri.pathSegments.size == 4 && uri.pathSegments[2] == "document" &&
            uri.pathSegments[3].substringAfterLast('/') == name
        ) {
            return null
        }
        return inner.query(uri, projection, queryArgs, cancellationSignal)
    }

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle? = inner.call(method, arg, extras)

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor? = inner.openFile(uri, mode)

    override fun getType(uri: Uri): String? = inner.getType(uri)

    override fun insert(uri: Uri, values: ContentValues?): Uri? = throw UnsupportedOperationException()

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException()

    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException()
}
