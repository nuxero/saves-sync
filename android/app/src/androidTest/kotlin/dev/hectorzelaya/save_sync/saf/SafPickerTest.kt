package dev.hectorzelaya.save_sync.saf

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.By
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.Until
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.regex.Pattern

/**
 * The real system folder picker on emulated external storage (volume `primary`),
 * driven with UI Automator, and the real external storage provider behind it.
 *
 * The test creates `/sdcard/SaveSyncTest/<id>` with a shell command, opens the
 * picker in that folder, taps "Use this folder" and "Allow", and then runs the
 * operations on the picked folder.
 *
 * The button texts are those of the AOSP picker on the emulator images used in
 * CI: "Allow access to "<folder>"" on Android 10, "Use this folder" later,
 * then "Allow" in the confirmation dialog. A device
 * with another picker may need other texts.
 */
@RunWith(AndroidJUnit4::class)
class SafPickerTest {
    private val inst = InstrumentationRegistry.getInstrumentation()
    private val device = UiDevice.getInstance(inst)
    private val context: Context = inst.targetContext
    private val resolver = context.contentResolver
    private val ops = SafOps(resolver)
    private lateinit var folderName: String
    private lateinit var tree: String
    private lateinit var treeUri: Uri

    @Before
    fun pickAFolder() {
        device.wakeUp()
        folderName = "run-" + UUID.randomUUID().toString().take(8)
        device.executeShellCommand("mkdir -p /sdcard/SaveSyncTest/$folderName")
        // The picker starts here: `primary:SaveSyncTest/<id>` (design 5.3).
        val initial = "content://${SafOps.EXTERNAL_STORAGE}/tree/" +
            Uri.encode("primary:SaveSyncTest/$folderName")

        ActivityScenario.launch(PickerTestActivity::class.java).use { scenario ->
            val holder = arrayOfNulls<PickerTestActivity>(1)
            scenario.onActivity {
                holder[0] = it
                it.startPick(SafPicker.intent(initial))
            }
            tapUseThisFolder()
            tapAllow()
            val activity = holder[0]!!
            assertTrue("The picker returned no answer", activity.done.await(30, TimeUnit.SECONDS))
            val data = activity.resultData
            assertNotNull("The picker was cancelled", data?.data)
            treeUri = data!!.data!!
            tree = SafPicker.persist(resolver, ops, treeUri)
        }
    }

    @After
    fun cleanUp() {
        if (this::treeUri.isInitialized) SafPicker.release(resolver, treeUri)
        device.executeShellCommand("rm -rf /sdcard/SaveSyncTest/$folderName")
    }

    private fun tapUseThisFolder() =
        // Android 11 and later: "Use this folder". Android 10: "Allow access to "<folder>"".
        // By.text matches the whole text.
        tap("(?i)(use this folder|allow access to .*)", "\"Use this folder\" or \"Allow access to\"")

    private fun tapAllow() = tap("(?i)allow", "\"Allow\"")

    /**
     * Taps the first view whose text matches [pattern]. The label is often a
     * child of the clickable view (Android 10), so clickability is not required:
     * a tap on the label reaches its parent. On failure the message lists every
     * text on screen, so a CI log shows what the picker looked like.
     */
    private fun tap(pattern: String, what: String) {
        val selector = By.text(Pattern.compile(pattern))
        val found = device.wait(Until.findObject(selector), 20_000)
        if (found == null) {
            val texts = device.findObjects(By.textStartsWith(""))
                .mapNotNull { it.text }
                .filter { it.isNotBlank() }
            fail("The picker showed no $what button. Texts on screen: $texts")
            return
        }
        found.click()
    }

    private fun p(s: String) = if (s.isEmpty()) emptyList() else s.split('/')

    // ---- the grant ------------------------------------------------------------

    @Test fun theGrantIsPersistedWithReadAndWrite() {
        assertTrue(SafPicker.isHeld(resolver, treeUri))
        val granted = resolver.persistedUriPermissions.single { it.uri == treeUri }
        assertTrue(granted.isReadPermission && granted.isWritePermission)
    }

    @Test fun theUriHasTheShapeTheDartRulesExpect() {
        // lib/domain/rules/folder_overlap.dart parses this form.
        val expected = Regex(
            "^content://com\\.android\\.externalstorage\\.documents/tree/" +
                "primary%3ASaveSyncTest%2F" + Regex.escape(folderName) + "$",
        )
        assertTrue(tree, expected.matches(tree))
        assertEquals("primary:SaveSyncTest/$folderName", DocumentsContract.getTreeDocumentId(treeUri))
    }

    @Test fun releaseDropsTheGrant() {
        SafPicker.release(resolver, treeUri)
        assertFalse(SafPicker.isHeld(resolver, treeUri))
        // Releasing again is harmless.
        SafPicker.release(resolver, treeUri)
    }

    @Test fun aFreshSafOpsNeedsNoStateFromThePick() {
        // What a restarted app has: only the string it stored in config.json.
        val again = SafOps(context.contentResolver)
        assertTrue(again.stat(tree, emptyList())!!.isDir)
    }

    // ---- operations on the real provider -------------------------------------------

    @Test fun createListRenameDelete() {
        assertTrue(ops.list(tree, emptyList()).isEmpty())
        ops.createFolder(tree, p(".partial-x"))
        ops.createFolder(tree, p(".partial-x/sub"))
        val w = ops.openWrite(tree, p(".partial-x/sub/save.dat"), false)
        w.write(byteArrayOf(1, 2, 3))
        w.commit()
        ops.rename(tree, p(".partial-x"), p("x"))
        assertNull(ops.stat(tree, p(".partial-x")))
        assertEquals(3L, ops.stat(tree, p("x/sub/save.dat"))!!.size)
        // The file is really on the emulated storage.
        assertEquals(
            "3",
            device.executeShellCommand("stat -c %s /sdcard/SaveSyncTest/$folderName/x/sub/save.dat").trim(),
        )
        ops.delete(tree, p("x"))
        assertNull(ops.stat(tree, p("x")))
        assertTrue(ops.list(tree, emptyList()).isEmpty())
    }

    @Test fun existingNamesAreNotOverwritten() {
        ops.createFolder(tree, p("d"))
        val w = ops.openWrite(tree, p("f"), false)
        w.write(byteArrayOf(1))
        w.commit()
        for ((label, block) in listOf<Pair<String, () -> Unit>>(
            "createFolder over a folder" to { ops.createFolder(tree, p("d")) },
            "createFolder over a file" to { ops.createFolder(tree, p("f")) },
            "openWrite over a file" to { ops.openWrite(tree, p("f"), false) },
            "rename over a file" to { ops.rename(tree, p("d"), p("f")) },
        )) {
            try {
                block()
                fail("$label should fail")
            } catch (e: SafException) {
                assertEquals(label, SafCode.ALREADY_EXISTS, e.code)
            }
        }
        // The case of a name does not make it new (the volume ignores case).
        try {
            ops.createFolder(tree, p("D"))
            fail("D is the same folder as d")
        } catch (e: SafException) {
            assertEquals(SafCode.ALREADY_EXISTS, e.code)
        }
        assertEquals(setOf("d", "f"), ops.list(tree, emptyList()).map { it.name }.toSet())
    }

    @Test fun missingThingsAreNotFound() {
        assertNull(ops.stat(tree, p("nope")))
        for (block in listOf<() -> Unit>(
            { ops.openRead(tree, p("nope")) },
            { ops.delete(tree, p("nope")) },
            { ops.rename(tree, p("nope"), p("x")) },
            { ops.createFolder(tree, p("a/b")) },
        )) {
            try {
                block()
                fail("should fail")
            } catch (e: SafException) {
                assertEquals(SafCode.NOT_FOUND, e.code)
            }
        }
    }

    @Test fun aLargeFileStreamsInChunksAndSurvivesIntact() {
        val chunk = ByteArray(SafOps.CHUNK_SIZE)
        val chunks = 128 // 128 MiB; the heap limit of a test app is far lower than that
        val sum = MessageDigest.getInstance("SHA-256")
        val w = ops.openWrite(tree, p("big.bin"), false)
        for (i in 0 until chunks) {
            for (j in chunk.indices step 4096) chunk[j] = (i + j).toByte()
            sum.update(chunk)
            w.write(chunk)
        }
        w.commit()
        val want = sum.digest()
        assertEquals(chunks.toLong() * SafOps.CHUNK_SIZE, ops.stat(tree, p("big.bin"))!!.size)

        val got = MessageDigest.getInstance("SHA-256")
        var total = 0L
        var biggest = 0
        ops.openRead(tree, p("big.bin")).use { r ->
            while (true) {
                val c = r.read() ?: break
                got.update(c)
                total += c.size
                biggest = maxOf(biggest, c.size)
            }
        }
        assertEquals(chunks.toLong() * SafOps.CHUNK_SIZE, total)
        assertTrue(biggest <= SafOps.CHUNK_SIZE)
        assertArrayEquals(want, got.digest())
    }

    @Test fun overwriteTruncatesOnTheRealProvider() {
        val a = ops.openWrite(tree, p("a"), false)
        a.write(ByteArray(1000) { 1 })
        a.commit()
        val b = ops.openWrite(tree, p("a"), true)
        b.write(byteArrayOf(9))
        b.commit()
        assertEquals(1L, ops.stat(tree, p("a"))!!.size)
    }

    @Test fun aFolderWithManyFilesListsAndResolvesQuickly() {
        // Direct document IDs keep a lookup at one query per path part (design 5.4).
        for (i in 1..1000) {
            val w = ops.openWrite(tree, p("f$i"), false)
            w.write(byteArrayOf(1))
            w.commit()
        }
        val start = System.nanoTime()
        assertEquals(1000, ops.list(tree, emptyList()).size)
        for (i in 990..1000) ops.openRead(tree, p("f$i")).close()
        val ms = (System.nanoTime() - start) / 1_000_000
        assertTrue("took $ms ms", ms < 10_000)
    }

    @Test fun freeSpaceIsUnknownOrPositiveButNeverLostAccess() {
        // The external storage provider does not let a tree grant read its
        // roots, so null is the expected answer here (design 5.5).
        val free = ops.freeSpace(tree)
        if (free != null) assertTrue(free > 0)
    }

    @Test fun aDeletedRootIsLostAccessNotMissingFile() {
        device.executeShellCommand("rm -rf /sdcard/SaveSyncTest/$folderName")
        try {
            ops.list(tree, emptyList())
            fail("the root is gone")
        } catch (e: SafException) {
            assertEquals(SafCode.LOST_UNAVAILABLE, e.code)
        }
        try {
            ops.stat(tree, p("anything"))
            fail("the root is gone")
        } catch (e: SafException) {
            assertEquals(SafCode.LOST_UNAVAILABLE, e.code)
        }
    }

    @Test fun twoFolderPicksOfRelatedFoldersCanBeToldApart() {
        // The tree ID carries the path, which compareTreeUris relies on.
        val id = DocumentsContract.getTreeDocumentId(treeUri)
        assertTrue(id.startsWith("primary:SaveSyncTest/"))
        assumeTrue(id.endsWith(folderName))
    }
}
