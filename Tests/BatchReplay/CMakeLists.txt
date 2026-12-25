cmake_minimum_required(VERSION 3.22)
project(cyrinx_batch_replay LANGUAGES C)
set(core "${CMAKE_CURRENT_SOURCE_DIR}/../../Sources/CCyrinx")
# One library holds both JNI surfaces, the replay probe (jni.c) and the test binding
# (../BatchJNI/binding.c), so one DEX and one native library serve every Android lane.
add_library(replay SHARED jni.c ../BatchJNI/binding.c
    ${core}/cyrinx_batch.c ${core}/cyrinx_profiles.c ${core}/cyrinx_sha256.c ${core}/cyrinx_stream_tx.c
    ${core}/cyrinx_rs16.c ${core}/cyrinx_control.c ${core}/cyrinx_control_compact.c ${core}/cyrinx_control_rx.c
    ${core}/cyrinx_bulk.c ${core}/cyrinx_bulk_choice.c ${core}/cyrinx_bulk_combine.c ${core}/cyrinx_bulk_echo.c ${core}/cyrinx_fft.c ${core}/cyrinx_session.c ${core}/cyrinx_session_wire.c ${core}/cyrinx_measure.c ${core}/cyrinx_measure_sweep.c ${core}/cyrinx_measure_decay.c ${core}/cyrinx_measure_range.c ${core}/cyrinx_diag.c ${core}/cyrinx_diag_kinds.c ${core}/cyrinx_diag_bundle.c ${core}/cyrinx_diag_json.c
    ${core}/cyrinx_stream_rx.c ${core}/cyrinx_link.c
    ${core}/cyrinx_session_connection.c ${core}/cyrinx_session_transfer.c
    ${core}/kissfft/kiss_fft.c ${core}/kissfft/kiss_fftr.c)
target_compile_features(replay PRIVATE c_std_11)
target_compile_definitions(replay PRIVATE kiss_fft_scalar=double)
target_include_directories(replay PRIVATE ${core}/include ${core}/kissfft ${core} ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(replay PRIVATE m)
