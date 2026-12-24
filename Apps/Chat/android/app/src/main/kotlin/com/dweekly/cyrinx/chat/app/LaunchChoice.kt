package com.dweekly.cyrinx.chat.app

/** The names [MainActivity] is started under, and what a further start does to a session already there. */
object LaunchChoice {
    /** "Chat by sound" in [StartActivity]. Not exported: other apps cannot start it. */
    const val SOUND_CHAT = "com.dweekly.cyrinx.chat.app.SoundChat"

    /** "Try a demo without sound" in [StartActivity]. Not exported: other apps cannot end a session with it. */
    const val DEMO = "com.dweekly.cyrinx.chat.app.Demo"

    /** Bench automation from the adb shell, in debuggable builds only. */
    const val LIVE_LAUNCH = "com.dweekly.cyrinx.chat.app.LiveLaunch"

    /**
     * Whether a start under [name] replaces the session on screen, which is by sound ([live]) or a
     * demonstration, and may have [ended]. A choice the session already meets keeps it, so choosing
     * sound again does not lose the conversation. Any other start, such as another app's, changes nothing.
     */
    fun replacesSession(name: String?, hasChatArguments: Boolean, live: Boolean, ended: Boolean): Boolean =
        when (name) {
            SOUND_CHAT -> !live || ended
            DEMO -> live
            LIVE_LAUNCH -> hasChatArguments
            else -> false
        }
}
