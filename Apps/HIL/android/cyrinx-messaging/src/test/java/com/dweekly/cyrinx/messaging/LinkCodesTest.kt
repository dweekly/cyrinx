package com.dweekly.cyrinx.messaging

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class LinkCodesTest {
    /** Every number of [LinkCodes] equals the `#define` or enumerator of the same name in the C headers. */
    @Test
    fun codesEqualTheHeaders() {
        val include = File("../../../../Sources/CCyrinx/include/cyrinx")
        val defines = Regex("#define CYRINX_LINK_(\\w+)[\\s\\\\]+(\\d+)u\\b")
        val enumerators = Regex("CYRINX_SESSION_(LIFECYCLE_\\w+)\\s*=\\s*(\\d+)")
        val header = defines.findAll(File(include, "cyrinx_link.h").readText()) +
            enumerators.findAll(File(include, "cyrinx_session.h").readText())
        val inC = header.associate { it.groupValues[1] to it.groupValues[2].toInt() }
        val mirrored = LinkCodes::class.java.declaredFields.filter { it.type == Int::class.javaPrimitiveType }
        assertTrue(mirrored.size >= 25)
        for (field in mirrored) {
            field.isAccessible = true
            assertEquals(field.name, inC[field.name], field.getInt(null))
        }
        assertEquals(inC["MAX_MESSAGE_BYTES"], SoundMessenger.LARGEST_MESSAGE)
    }
}
