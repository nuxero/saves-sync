package dev.hectorzelaya.save_sync.saf

/**
 * The one open folder pick and the request code its chooser was launched with.
 *
 * Each pick gets its own request code, so a result is delivered only to the
 * pick that launched its chooser. That matters after [cancel]: the abandoned
 * chooser stays on screen, and when it closes its result can be queued while a
 * new pick already holds the slot. Matching by code drops that result instead
 * of handing the first chooser's folder to the second caller.
 *
 * Thread-safe: picks start on the channel thread, results arrive on the main
 * thread and finish on a worker, cancels come from the channel.
 *
 * [R] is the reply handle (a `MethodChannel.Result` in the plugin).
 */
class PickSlot<R : Any> {
    private class Open<R>(val requestCode: Int, val reply: R)

    private var open: Open<R>? = null
    private var counter = 0

    /** Takes the slot for [reply] and returns its request code, or null when a pick is open. */
    @Synchronized
    fun begin(reply: R): Int? {
        if (open != null) return null
        counter = (counter + 1) % CODES
        val code = FIRST_CODE + counter
        open = Open(code, reply)
        return code
    }

    /** Empties the slot and returns the reply to answer, or null when no pick is open. */
    @Synchronized
    fun cancel(): R? = open?.reply.also { open = null }

    /**
     * Empties the slot and returns its reply only when [requestCode] is the code
     * of the open pick. A result for an abandoned chooser returns null.
     */
    @Synchronized
    fun take(requestCode: Int): R? {
        val o = open ?: return null
        if (o.requestCode != requestCode) return null
        open = null
        return o.reply
    }

    companion object {
        /**
         * Request codes [FIRST_CODE] to [FIRST_CODE] + [CODES] - 1. Below 0xFFFF,
         * which a FragmentActivity would require. The range repeats only after
         * 256 picks, far more than can be abandoned at once.
         */
        const val FIRST_CODE = 0x7300
        const val CODES = 256

        fun owns(requestCode: Int) = requestCode in FIRST_CODE until FIRST_CODE + CODES
    }
}
