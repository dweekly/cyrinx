# The canonical C core plus the JNI binding, built by the NDK for the cyrinx-audio library.
# The sources are the same files the host builds; nothing here is a copy.
cmake_minimum_required(VERSION 3.22)
project(cyrinx_audio LANGUAGES C)
get_filename_component(core "${CMAKE_CURRENT_SOURCE_DIR}/../../../../../../../Sources/CCyrinx" ABSOLUTE)
if(NOT EXISTS "${core}/include/cyrinx/cyrinx_stream_rx.h")
    message(FATAL_ERROR "C core not found at ${core}")
endif()
add_library(cyrinx_audio SHARED cyrinx_audio_jni.c cyrinx_link_jni.c
    ${core}/cyrinx_batch.c ${core}/cyrinx_profiles.c ${core}/cyrinx_sha256.c
    ${core}/cyrinx_bulk.c ${core}/cyrinx_bulk_choice.c ${core}/cyrinx_bulk_combine.c ${core}/cyrinx_bulk_echo.c ${core}/cyrinx_fft.c ${core}/cyrinx_stream_rx.c ${core}/cyrinx_stream_tx.c
    ${core}/cyrinx_link.c ${core}/cyrinx_session.c ${core}/cyrinx_session_wire.c
    ${core}/cyrinx_session_connection.c ${core}/cyrinx_session_transfer.c
    ${core}/cyrinx_control.c ${core}/cyrinx_control_compact.c ${core}/cyrinx_control_rx.c ${core}/cyrinx_rs16.c
    ${core}/kissfft/kiss_fft.c ${core}/kissfft/kiss_fftr.c)
target_compile_features(cyrinx_audio PRIVATE c_std_11)
target_compile_definitions(cyrinx_audio PRIVATE kiss_fft_scalar=double)
# Optimized in every build type, after the build type's own flags: an unoptimized decoder is
# far slower than real time, and the bench installs debug builds.
target_compile_options(cyrinx_audio PRIVATE -O2 -Wall -Werror=implicit-function-declaration)
target_include_directories(cyrinx_audio PRIVATE ${core}/include ${core} ${core}/kissfft)
target_link_libraries(cyrinx_audio PRIVATE m)

# The unit tests run on a computer and load the same library, built there with its own compiler and the
# jni.h of its Java (build.gradle.kts, task hostNative).
if(NOT ANDROID)
    file(GLOB jni_headers "${CYRINX_JAVA_HOME}/include" "${CYRINX_JAVA_HOME}/include/linux"
        "${CYRINX_JAVA_HOME}/include/darwin")
    if(NOT jni_headers)
        message(FATAL_ERROR "No Java headers in CYRINX_JAVA_HOME (${CYRINX_JAVA_HOME})")
    endif()
    target_include_directories(cyrinx_audio SYSTEM PRIVATE ${jni_headers})
endif()

# Debug builds only (build.gradle.kts): count allocator calls made from this library, per thread,
# for the gate evidence. alloc_probe.c describes what is and is not counted.
option(CYRINX_ALLOC_PROBE "Wrap the allocator to count calls per thread" OFF)
if(CYRINX_ALLOC_PROBE)
    target_sources(cyrinx_audio PRIVATE alloc_probe.c)
    target_link_libraries(cyrinx_audio PRIVATE log)
    target_link_options(cyrinx_audio PRIVATE
        -Wl,--wrap=malloc,--wrap=calloc,--wrap=realloc,--wrap=free,--wrap=posix_memalign
        -Wl,--wrap=cyrinx_stream_rx_destroy,--wrap=cyrinx_stream_tx_destroy)
endif()
