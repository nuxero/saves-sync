package dev.hectorzelaya.save_sync.saf

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PickSlotTest {
    @Test fun aResultGoesToThePickThatLaunchedIt() {
        val slot = PickSlot<String>()
        val a = slot.begin("A")!!
        assertEquals("A", slot.take(a))
        assertNull("a second result for the same pick", slot.take(a))
    }

    @Test fun onlyOnePickAtATime() {
        val slot = PickSlot<String>()
        assertNotNull(slot.begin("A"))
        assertNull(slot.begin("B"))
    }

    @Test fun anAbandonedChoosersResultDoesNotAnswerTheNextPick() {
        // The review's sequence: A times out and is cancelled, B starts, then
        // A's queued result is processed.
        val slot = PickSlot<String>()
        val a = slot.begin("A")!!
        assertEquals("A", slot.cancel())
        val b = slot.begin("B")!!
        assertNotEquals(a, b)
        assertNull("A's result must be dropped", slot.take(a))
        assertEquals("B is still open for its own result", "B", slot.take(b))
    }

    @Test fun aLateResultWithNoOpenPickIsDropped() {
        val slot = PickSlot<String>()
        val a = slot.begin("A")!!
        slot.cancel()
        assertNull(slot.take(a))
        assertNull(slot.cancel())
    }

    @Test fun codesStayInTheOwnedRangeAndWrap() {
        val slot = PickSlot<String>()
        val seen = HashSet<Int>()
        repeat(PickSlot.CODES * 2) {
            val c = slot.begin("x")!!
            assertTrue(c.toString(), PickSlot.owns(c))
            assertTrue(c < 0xFFFF)
            seen.add(c)
            slot.cancel()
        }
        assertEquals(PickSlot.CODES, seen.size)
        assertTrue(!PickSlot.owns(PickSlot.FIRST_CODE - 1))
        assertTrue(!PickSlot.owns(PickSlot.FIRST_CODE + PickSlot.CODES))
    }
}
