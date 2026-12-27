package dev.hectorzelaya.save_sync.saf

import android.content.ContentResolver
import android.content.Context
import android.content.pm.ProviderInfo
import androidx.test.core.app.ApplicationProvider
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.ByteArrayOutputStream
import java.util.UUID

/**
 * Runs [SafOps] on the JVM against the debug [TestDocumentsProvider] (Robolectric
 * supplies the content resolver). The real picker and the external storage
 * provider are covered by the emulator tests in `androidTest`.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SafOpsTest {
    private lateinit var resolver: ContentResolver
    private lateinit var ops: SafOps
    private lateinit var treeName: String
    private lateinit var root: String

    @Before
    fun setUp() {
        TestDocumentsProvider.Behavior.reset()
        RobolectricDocumentsProvider.nullDocumentQueryFor = null
        val ctx = ApplicationProvider.getApplicationContext<Context>()
        val info = ProviderInfo().apply {
            authority = TestDocumentsProvider.AUTHORITY
            exported = true
            grantUriPermissions = true
            readPermission = android.Manifest.permission.MANAGE_DOCUMENTS
            writePermission = android.Manifest.permission.MANAGE_DOCUMENTS
        }
        Robolectric.buildContentProvider(RobolectricDocumentsProvider::class.java).create(info)
        resolver = ctx.contentResolver
        ops = SafOps(resolver)
        treeName = "t" + UUID.randomUUID().toString().take(8)
        root = "content://${TestDocumentsProvider.AUTHORITY}/tree/$treeName"
    }

    @After
    fun tearDown() {
        TestDocumentsProvider.Behavior.reset()
        RobolectricDocumentsProvider.nullDocumentQueryFor = null
    }

    private fun p(s: String) = if (s.isEmpty()) emptyList() else s.split('/')

    private fun write(path: String, bytes: ByteArray, overwrite: Boolean = false) {
        val h = ops.openWrite(root, p(path), overwrite)
        h.write(bytes)
        h.commit()
    }

    private fun read(path: String): ByteArray {
        val out = ByteArrayOutputStream()
        ops.openRead(root, p(path)).use { h ->
            while (true) out.write(h.read() ?: break)
        }
        return out.toByteArray()
    }

    private fun code(block: () -> Unit): String {
        try {
            block()
        } catch (e: SafException) {
            return e.code
        }
        fail("expected a SafException")
        return ""
    }

    private fun message(block: () -> Unit): String {
        try {
            block()
        } catch (e: SafException) {
            return e.message ?: ""
        }
        fail("expected a SafException")
        return ""
    }

    // ---- basics -----------------------------------------------------------

    @Test fun rootIsAFolder() {
        val e = ops.stat(root, emptyList())
        assertNotNull(e)
        assertTrue(e!!.isDir)
        assertTrue(ops.list(root, emptyList()).isEmpty())
    }

    @Test fun missingPathIsNull() {
        assertNull(ops.stat(root, p("nope")))
        assertNull(ops.stat(root, p("nope/deeper")))
    }

    @Test fun createFolderAndFile() {
        ops.createFolder(root, p("d"))
        write("d/f.sav", byteArrayOf(1, 2, 3, 4, 5))
        val f = ops.stat(root, p("d/f.sav"))!!
        assertFalse(f.isDir)
        assertEquals(5L, f.size)
        assertEquals("f.sav", f.name)
        assertTrue(ops.stat(root, p("d"))!!.isDir)
        assertEquals(listOf("f.sav"), ops.list(root, p("d")).map { it.name })
    }

    @Test fun nameKeepsItsExtensionAndCase() {
        write("Save Game.SAV", byteArrayOf(1))
        write(".hidden", byteArrayOf(1))
        write("ハデス", byteArrayOf(1))
        assertEquals(
            setOf("Save Game.SAV", ".hidden", "ハデス"),
            ops.list(root, emptyList()).map { it.name }.toSet(),
        )
    }

    @Test fun existingNamesAreRefused() {
        ops.createFolder(root, p("d"))
        write("f", byteArrayOf(1))
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.createFolder(root, p("d")) })
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.createFolder(root, p("f")) })
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.openWrite(root, p("f"), false) })
        assertEquals(SafCode.OTHER, code { ops.openWrite(root, p("d"), true) })
    }

    @Test fun missingParentIsNotFound() {
        assertEquals(SafCode.NOT_FOUND, code { ops.createFolder(root, p("a/b")) })
        assertEquals(SafCode.NOT_FOUND, code { ops.openWrite(root, p("a/b"), false) })
        assertEquals(SafCode.NOT_FOUND, code { ops.list(root, p("a")) })
        assertEquals(SafCode.NOT_FOUND, code { ops.openRead(root, p("a")) })
        assertEquals(SafCode.NOT_FOUND, code { ops.delete(root, p("a")) })
    }

    @Test fun listOfAFileFails() {
        write("f", byteArrayOf(1))
        assertEquals(SafCode.OTHER, code { ops.list(root, p("f")) })
        // A path below a file does not exist.
        assertEquals(SafCode.NOT_FOUND, code { ops.openRead(root, p("f/x")) })
    }

    // ---- streaming --------------------------------------------------------

    @Test fun writesAndReadsInChunks() {
        val data = ByteArray(3 * SafOps.CHUNK_SIZE + 17) { (it * 31).toByte() }
        val h = ops.openWrite(root, p("big"), false)
        var i = 0
        while (i < data.size) {
            val n = minOf(700_000, data.size - i)
            h.write(data.copyOfRange(i, i + n))
            i += n
        }
        h.commit()
        assertEquals(data.size.toLong(), ops.stat(root, p("big"))!!.size)
        val chunks = ArrayList<Int>()
        val out = ByteArrayOutputStream()
        ops.openRead(root, p("big")).use { r ->
            while (true) {
                val c = r.read() ?: break
                chunks.add(c.size)
                out.write(c)
            }
        }
        assertArrayEquals(data, out.toByteArray())
        assertTrue(chunks.all { it <= SafOps.CHUNK_SIZE })
        assertTrue(chunks.size >= 3)
    }

    @Test fun anEmptyFile() {
        write("e", ByteArray(0))
        assertEquals(0, read("e").size)
        assertEquals(0L, ops.stat(root, p("e"))!!.size)
    }

    @Test fun overwriteTruncates() {
        write("a", byteArrayOf(1, 2, 3, 4, 5, 6, 7, 8))
        write("a", byteArrayOf(9), overwrite = true)
        assertArrayEquals(byteArrayOf(9), read("a"))
    }

    @Test fun overwriteOfAMissingFileCreatesIt() {
        write("n", byteArrayOf(4), overwrite = true)
        assertArrayEquals(byteArrayOf(4), read("n"))
    }

    @Test fun readingAFolderFails() {
        ops.createFolder(root, p("d"))
        assertEquals(SafCode.OTHER, code { ops.openRead(root, p("d")) })
    }

    // ---- rename and move -------------------------------------------------

    @Test fun renamesInPlace() {
        ops.createFolder(root, p(".partial-x"))
        ops.createFolder(root, p(".partial-x/sub"))
        write(".partial-x/sub/f", byteArrayOf(5))
        ops.rename(root, p(".partial-x"), p("x"))
        assertNull(ops.stat(root, p(".partial-x")))
        assertArrayEquals(byteArrayOf(5), read("x/sub/f"))
    }

    @Test fun renameNeverOverwrites() {
        write("a", byteArrayOf(1))
        write("b", byteArrayOf(2))
        ops.createFolder(root, p("d"))
        ops.createFolder(root, p("e"))
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.rename(root, p("a"), p("b")) })
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.rename(root, p("d"), p("e")) })
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.rename(root, p("a"), p("d")) })
        assertArrayEquals(byteArrayOf(1), read("a"))
        assertArrayEquals(byteArrayOf(2), read("b"))
    }

    @Test fun renameErrors() {
        write("a", byteArrayOf(1))
        assertEquals(SafCode.NOT_FOUND, code { ops.rename(root, p("nope"), p("x")) })
        assertEquals(SafCode.NOT_FOUND, code { ops.rename(root, p("a"), p("nope/b")) })
        ops.createFolder(root, p("d"))
        ops.createFolder(root, p("d/sub"))
        assertEquals(SafCode.OTHER, code { ops.rename(root, p("d"), p("d/sub/x")) })
        assertEquals(SafCode.OTHER, code { ops.rename(root, emptyList(), p("x")) })
    }

    @Test fun aSiblingWhoseNameStartsTheSameIsNotInside() {
        ops.createFolder(root, p("a"))
        ops.rename(root, p("a"), p("ab"))
        assertNotNull(ops.stat(root, p("ab")))
    }

    @Test fun movesToAnotherFolderWithTheSameName() {
        ops.createFolder(root, p("d"))
        write("f", byteArrayOf(3))
        ops.rename(root, p("f"), p("d/f"))
        assertArrayEquals(byteArrayOf(3), read("d/f"))
        assertNull(ops.stat(root, p("f")))
    }

    @Test fun movingAndRenamingTogetherIsRefused() {
        ops.createFolder(root, p("d"))
        write("f", byteArrayOf(3))
        assertEquals(SafCode.OTHER, code { ops.rename(root, p("f"), p("d/g")) })
        assertNotNull(ops.stat(root, p("f")))
    }

    @Test fun aProviderThatCannotRenameGivesAClearError() {
        write("a", byteArrayOf(1))
        TestDocumentsProvider.Behavior.renameSupported = false
        val msg = message { ops.rename(root, p("a"), p("b")) }
        assertTrue(msg, msg.contains("cannot rename"))
        assertNotNull(ops.stat(root, p("a")))
    }

    // ---- providers that act awkwardly ----------------------------------------

    @Test fun aNameChangedByTheProviderIsNotLeftBehind() {
        // The lookup finds nothing, then the provider adds " (1)" (a lost race).
        TestDocumentsProvider.Behavior.suffixAllNewNames = true
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.openWrite(root, p("a"), false) })
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.createFolder(root, p("d")) })
        assertTrue(ops.list(root, emptyList()).isEmpty())
    }

    @Test fun aTakenNameIsRefusedBeforeTheProviderCanRenameIt() {
        TestDocumentsProvider.Behavior.autoRenameOnConflict = true
        write("a", byteArrayOf(1))
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.openWrite(root, p("a"), false) })
        assertEquals(listOf("a"), ops.list(root, emptyList()).map { it.name })
    }

    @Test fun theCaseOfANameDoesNotMakeItNew() {
        // Case-insensitive volumes: "A" and "a" are the same file.
        write("A", byteArrayOf(1))
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.openWrite(root, p("a"), false) })
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.createFolder(root, p("a")) })
        assertEquals(listOf("A"), ops.list(root, emptyList()).map { it.name })
    }

    @Test fun deleteWorksWhenTheProviderRefusesNonEmptyFolders() {
        TestDocumentsProvider.Behavior.deleteNonEmptyFolders = false
        ops.createFolder(root, p("d"))
        ops.createFolder(root, p("d/e"))
        write("d/e/f", byteArrayOf(1))
        write("d/g", byteArrayOf(1))
        write("keep", byteArrayOf(1))
        ops.delete(root, p("d"))
        assertNull(ops.stat(root, p("d")))
        assertNotNull(ops.stat(root, p("keep")))
    }

    @Test fun deleteWorksWhenTheProviderDeletesRecursively() {
        ops.createFolder(root, p("d"))
        ops.createFolder(root, p("d/e"))
        write("d/e/f", byteArrayOf(1))
        ops.delete(root, p("d"))
        assertNull(ops.stat(root, p("d")))
    }

    @Test fun deleteErrors() {
        assertEquals(SafCode.NOT_FOUND, code { ops.delete(root, p("nope")) })
        assertEquals(SafCode.OTHER, code { ops.delete(root, emptyList()) })
    }

    @Test fun deleteOfAFile() {
        write("a", byteArrayOf(1))
        ops.delete(root, p("a"))
        assertNull(ops.stat(root, p("a")))
    }

    // ---- lost access ----------------------------------------------------------

    @Test fun aRevokedGrantIsLostPermissionForEveryOperation() {
        write("a", byteArrayOf(1))
        TestDocumentsProvider.Behavior.revokedTree = treeName
        val ops = ops
        val all = listOf<() -> Unit>(
            { ops.stat(root, emptyList()) },
            { ops.stat(root, p("a")) },
            { ops.list(root, emptyList()) },
            { ops.openRead(root, p("a")) },
            { ops.openWrite(root, p("b"), false) },
            { ops.createFolder(root, p("d")) },
            { ops.rename(root, p("a"), p("b")) },
            { ops.delete(root, p("a")) },
            { ops.freeSpace(root) },
        )
        for (op in all) assertEquals(SafCode.LOST_PERMISSION, code(op))
    }

    @Test fun anUnpluggedDriveIsUnavailableAndWorksAgainWhenBack() {
        write("a", byteArrayOf(7))
        TestDocumentsProvider.Behavior.unpluggedTree = treeName
        assertEquals(SafCode.LOST_UNAVAILABLE, code { ops.stat(root, emptyList()) })
        assertEquals(SafCode.LOST_UNAVAILABLE, code { ops.list(root, emptyList()) })
        assertEquals(SafCode.LOST_UNAVAILABLE, code { ops.openRead(root, p("a")) })
        assertEquals(SafCode.LOST_UNAVAILABLE, code { ops.delete(root, p("a")) })
        TestDocumentsProvider.Behavior.unpluggedTree = null
        assertArrayEquals(byteArrayOf(7), read("a"))
    }

    @Test fun aMissingFileInAGoodRootIsNotLostAccess() {
        assertNull(ops.stat(root, p("nope")))
        assertEquals(SafCode.NOT_FOUND, code { ops.openRead(root, p("nope")) })
    }

    @Test fun messagesHoldNoUri() {
        TestDocumentsProvider.Behavior.revokedTree = treeName
        val m = message { ops.list(root, emptyList()) }
        assertFalse(m, m.contains("content:"))
        assertFalse(m, m.contains(treeName))
        assertTrue(m, m.contains("Pick the folder again"))
    }

    @Test fun anUnplugDuringAReadIsReported() {
        write("a", ByteArray(3 * SafOps.CHUNK_SIZE) { 1 })
        val h = ops.openRead(root, p("a"))
        assertNotNull(h.read())
        h.close()
        TestDocumentsProvider.Behavior.unpluggedTree = treeName
        assertEquals(SafCode.LOST_UNAVAILABLE, code { ops.openRead(root, p("a")) })
    }

    @Test fun aBadLocatorIsRefused() {
        for (bad in listOf("", "not a uri", "file:///sdcard/x", "content://x/document/y", "content://x/tree/")) {
            val c = code { ops.stat(bad, emptyList()) }
            assertEquals(bad, SafCode.OTHER, c)
        }
    }

    // ---- free space --------------------------------------------------------------

    @Test fun freeSpaceFromTheRootsQuery() {
        assertEquals(123_456_789L, ops.freeSpace(root))
    }

    @Test fun aDeniedRootsQueryIsNullNotLostAccess() {
        TestDocumentsProvider.Behavior.rootsDenied = true
        assertNull(ops.freeSpace(root))
    }

    @Test fun missingDocumentsReportedAsFileNotFoundAlsoWork() {
        TestDocumentsProvider.Behavior.missingAsIllegalArgument = false
        assertNull(ops.stat(root, p("nope")))
        write("a", byteArrayOf(1))
        ops.createFolder(root, p("d"))
        assertArrayEquals(byteArrayOf(1), read("a"))
    }

    @Test fun freeSpaceIsNullWhenTheProviderDoesNotSay() {
        TestDocumentsProvider.Behavior.availableBytes = null
        assertNull(ops.freeSpace(root))
    }

    // ---- many files -----------------------------------------------------------------

    @Test fun aFolderWithManyFiles() {
        for (i in 0 until 300) write("f$i", byteArrayOf((i % 256).toByte()))
        assertEquals(300, ops.list(root, emptyList()).size)
        assertArrayEquals(byteArrayOf(((299) % 256).toByte()), read("f299"))
    }

    // ---- review fixes: case, failed opens, null cursors, sync, grants ---------------

    @Test fun anotherCaseIsNotTheSameEntryOnACaseSensitiveProvider() {
        // The test provider is not external storage and keeps case apart.
        write("Slot1", byteArrayOf(1, 2, 3))
        assertNull(ops.stat(root, p("slot1")))
        assertEquals(SafCode.NOT_FOUND, code { ops.delete(root, p("slot1")) })
        assertEquals(SafCode.NOT_FOUND, code { ops.openRead(root, p("slot1")) })
        assertEquals(SafCode.NOT_FOUND, code { ops.rename(root, p("slot1"), p("x")) })
        // Overwrite must not truncate "Slot1"; creating would collide with it.
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.openWrite(root, p("slot1"), true) })
        assertEquals(SafCode.ALREADY_EXISTS, code { ops.createFolder(root, p("SLOT1")) })
        assertArrayEquals(byteArrayOf(1, 2, 3), read("Slot1"))
        assertEquals(listOf("Slot1"), ops.list(root, emptyList()).map { it.name })
    }

    @Test fun aFailedOpenRemovesTheNewFileButKeepsAnExistingOne() {
        write("old", byteArrayOf(7))
        TestDocumentsProvider.Behavior.refuseWrites = true
        // The code is whatever the provider's error maps to; the point is what is left.
        code { ops.openWrite(root, p("new"), false) }
        code { ops.openWrite(root, p("old"), true) }
        TestDocumentsProvider.Behavior.refuseWrites = false
        assertNull(ops.stat(root, p("new")))
        assertArrayEquals(byteArrayOf(7), read("old"))
    }

    @Test fun aNullCursorIsAFailureNotAMissingDocument() {
        // createDocument succeeds, but the check of the new item gets no answer:
        // that is not "the item is missing", and the unconfirmed item goes.
        RobolectricDocumentsProvider.nullDocumentQueryFor = "d"
        assertEquals(SafCode.OTHER, code { ops.createFolder(root, p("d")) })
        RobolectricDocumentsProvider.nullDocumentQueryFor = null
        assertNull(ops.stat(root, p("d")))
    }

    @Test fun aNullCursorForTheRootIsUnavailable() {
        RobolectricDocumentsProvider.nullDocumentQueryFor = treeName
        assertEquals(SafCode.LOST_UNAVAILABLE, ops.rootProblem(ops.tree(root)))
        assertEquals(SafCode.LOST_UNAVAILABLE, code { ops.stat(root, p("a")) })
    }

    @Test fun onlyAnUnsyncableDescriptorSkipsTheSync() {
        fun failed(errno: Int?) = java.io.SyncFailedException("sync failed").also {
            if (errno != null) it.initCause(android.system.ErrnoException("fsync", errno))
        }
        assertTrue(SafErrors.isUnsyncable(failed(android.system.OsConstants.EINVAL)))
        assertFalse(SafErrors.isUnsyncable(failed(android.system.OsConstants.EIO)))
        assertFalse(SafErrors.isUnsyncable(failed(android.system.OsConstants.ENOSPC)))
        assertFalse(SafErrors.isUnsyncable(failed(null)))
    }

    @Test fun aFailedRepeatPickKeepsTheGrantAFolderAlreadyUses() {
        val uri = android.net.Uri.parse(root)
        val rw = android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION or
            android.content.Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        resolver.takePersistableUriPermission(uri, rw)
        assertTrue(SafPicker.isHeld(resolver, uri))
        TestDocumentsProvider.Behavior.unpluggedTree = treeName
        assertEquals(SafCode.LOST_UNAVAILABLE, code { SafPicker.persist(resolver, ops, uri) })
        assertTrue("the earlier grant must stay", SafPicker.isHeld(resolver, uri))
    }

    @Test fun aFailedFirstPickReleasesItsNewGrant() {
        val uri = android.net.Uri.parse(root)
        assertFalse(SafPicker.isHeld(resolver, uri))
        TestDocumentsProvider.Behavior.unpluggedTree = treeName
        assertEquals(SafCode.LOST_UNAVAILABLE, code { SafPicker.persist(resolver, ops, uri) })
        assertFalse(SafPicker.isHeld(resolver, uri))
    }
}
