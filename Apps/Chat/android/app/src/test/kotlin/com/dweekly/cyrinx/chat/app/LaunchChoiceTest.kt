package com.dweekly.cyrinx.chat.app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LaunchChoiceTest {
    private fun replaces(name: String?, live: Boolean, ended: Boolean = false, arguments: Boolean = false) =
        LaunchChoice.replacesSession(name, arguments, live, ended)

    @Test
    fun choosingTheOtherModeReplacesTheSession() {
        assertTrue(replaces(LaunchChoice.SOUND_CHAT, live = false, arguments = true))
        assertTrue(replaces(LaunchChoice.DEMO, live = true))
        assertTrue(replaces(LaunchChoice.DEMO, live = true, ended = true))
    }

    @Test
    fun choosingSoundAgainKeepsARunningSession() {
        assertFalse(replaces(LaunchChoice.SOUND_CHAT, live = true, arguments = true))
    }

    @Test
    fun choosingTheDemonstrationAgainStartsItAfresh() {
        assertTrue(replaces(LaunchChoice.DEMO, live = false))
    }

    @Test
    fun choosingSoundAfterASessionEndedStartsANewOne() {
        assertTrue(replaces(LaunchChoice.SOUND_CHAT, live = true, ended = true, arguments = true))
    }

    @Test
    fun anotherAppsStartChangesNothing() {
        for (name in listOf(null, "com.dweekly.cyrinx.chat.app.MainActivity", "com.dweekly.cyrinx.chat.app.StartActivity")) {
            assertFalse(replaces(name, live = true, ended = true, arguments = true))
            assertFalse(replaces(name, live = false, arguments = true))
        }
    }

    @Test
    fun theBenchReplacesOnlyWithArguments() {
        assertTrue(replaces(LaunchChoice.LIVE_LAUNCH, live = true, arguments = true))
        assertFalse(replaces(LaunchChoice.LIVE_LAUNCH, live = true))
    }
}
