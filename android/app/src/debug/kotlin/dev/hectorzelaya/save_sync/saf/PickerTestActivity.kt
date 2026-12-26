package dev.hectorzelaya.save_sync.saf

import android.app.Activity
import android.content.Intent
import java.util.concurrent.CountDownLatch

/**
 * Hosts the system folder picker for the emulator tests, without Flutter. Debug
 * builds only.
 */
class PickerTestActivity : Activity() {
    @Volatile var resultCode: Int = RESULT_CANCELED
    @Volatile var resultData: Intent? = null
    val done = CountDownLatch(1)

    fun startPick(intent: Intent) = startActivityForResult(intent, 1)

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        this.resultCode = resultCode
        this.resultData = data
        done.countDown()
    }
}
