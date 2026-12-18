package com.follow.clash.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NetworkSelectionTest {
    private val updates = mutableListOf<Triple<String, Boolean, Boolean>>()
    private val selection = NetworkSelection<String> { dns, dnsChanged, moved ->
        updates += Triple(dns, dnsChanged, moved)
    }

    @Test
    fun `a renewed network and stale loss cannot drop live flows`() {
        assertTrue(selection.select("wifi"))
        selection.update("192.0.2.53")
        assertFalse(selection.select("wifi"))
        assertFalse(selection.lost("mobile"))
        selection.update("192.0.2.53")
        selection.update("192.0.2.54")
        assertEquals(
            listOf(Triple("192.0.2.53", true, false), Triple("192.0.2.54", true, false)),
            updates,
        )
    }

    @Test
    fun `only an actual handover resets even across a gap or unchanged dns`() {
        selection.select("wifi")
        selection.update("dns")
        selection.lost("wifi")
        selection.update("")
        selection.select("wifi")
        selection.update("dns")
        selection.select("mobile")
        assertFalse(selection.lost("wifi"))
        selection.update("dns")
        selection.select("wifi")
        selection.update("new")
        assertEquals(listOf(false, false, false, true, true), updates.map { it.third })
        assertEquals(Triple("dns", false, true), updates[3])
        assertEquals(Triple("new", true, true), updates.last())
    }
}
