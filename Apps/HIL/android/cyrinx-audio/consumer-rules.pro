# Rules applied to every app that depends on cyrinx-audio, R8 full mode included.
# libcyrinx_audio.so binds its JNI functions by name
# (Java_com_dweekly_cyrinx_audio_CyrinxNative_*), so the class and its native methods must keep
# their names and signatures.
-keep class com.dweekly.cyrinx.audio.CyrinxNative {
    native <methods>;
}
-keepclasseswithmembernames,includedescriptorclasses class com.dweekly.cyrinx.audio.** {
    native <methods>;
}
