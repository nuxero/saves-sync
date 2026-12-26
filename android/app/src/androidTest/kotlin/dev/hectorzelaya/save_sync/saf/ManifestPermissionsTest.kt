package dev.hectorzelaya.save_sync.saf

import android.content.pm.PackageManager
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/** R9.4: the app asks for no storage permission and no "all files access". */
@RunWith(AndroidJUnit4::class)
class ManifestPermissionsTest {
    @Test fun noStoragePermissionIsRequested() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val info = ctx.packageManager.getPackageInfo(ctx.packageName, PackageManager.GET_PERMISSIONS)
        // Android adds `<package>.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION` itself.
        val asked = info.requestedPermissions.orEmpty()
            .filterNot { it.endsWith(".DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION") }
            .toSet()
        val forbidden = setOf(
            "android.permission.MANAGE_EXTERNAL_STORAGE",
            "android.permission.READ_EXTERNAL_STORAGE",
            "android.permission.WRITE_EXTERNAL_STORAGE",
            "android.permission.READ_MEDIA_IMAGES",
            "android.permission.READ_MEDIA_VIDEO",
            "android.permission.READ_MEDIA_AUDIO",
            "android.permission.MANAGE_DOCUMENTS",
        )
        assertEquals(emptySet<String>(), asked.intersect(forbidden))
        // Debug builds add INTERNET for the Flutter tools. Nothing else is expected.
        assertTrue(asked.toString(), (asked - "android.permission.INTERNET").isEmpty())
    }

    @Test fun theTestProviderIsOnlyInDebugBuilds() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val provider = ctx.packageManager.resolveContentProvider(
            TestDocumentsProvider.AUTHORITY, 0,
        )
        // This test runs against the debug build, where the provider exists. The
        // release build is checked by test/android_manifest_test.dart.
        assertTrue(provider != null)
        assertEquals("android.permission.MANAGE_DOCUMENTS", provider!!.readPermission)
    }
}
