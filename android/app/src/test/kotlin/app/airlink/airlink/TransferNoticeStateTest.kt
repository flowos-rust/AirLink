package app.airlink.airlink

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TransferNoticeStateTest {
    private fun state(done: Any?, total: Any?) = TransferNoticeState.fromMap(
        mapOf(
            "id" to "outgoing", "title" to "Sending files", "text" to "photo.jpg",
            "done" to done, "total" to total, "actionLabel" to "Pause"
        )
    )

    @Test
    fun `channel values are clamped`() {
        assertEquals(1000L, state(2000L, 1000L)?.done)
        assertEquals(0L, state(-5L, 1000L)?.done)
        assertEquals(0L, state(500L, -1L)?.total)
        assertEquals(0L, state("many", 1000L)?.done)
    }

    @Test
    fun `unknown totals stay indeterminate`() {
        val unknown = state(500L, 0L)
        assertTrue(unknown?.indeterminate == true)
        assertEquals(0, unknown?.permille())
    }

    @Test
    fun `large transfers do not overflow progress`() {
        val half = 5L * 1024 * 1024 * 1024
        assertEquals(500, state(half, half * 2)?.permille())
        assertEquals(1000, state(half * 2, half * 2)?.permille())
        assertEquals(1, state(1L, 1000L)?.permille())
    }

    @Test
    fun `unusable states are refused and strings capped`() {
        assertNull(TransferNoticeState.fromMap(null))
        assertNull(TransferNoticeState.fromMap(mapOf("title" to "Sending")))
        assertNull(TransferNoticeState.fromMap(mapOf("id" to "x", "title" to "  ")))
        val long = TransferNoticeState.fromMap(
            mapOf("id" to "x", "title" to "t".repeat(500), "text" to "n".repeat(500))
        )
        assertEquals(120, long?.title?.length)
        assertEquals(240, long?.text?.length)
        assertNull(long?.actionLabel)
    }
}
