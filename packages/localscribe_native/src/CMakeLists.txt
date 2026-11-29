cmake_minimum_required(VERSION 3.14)
project(localscribe_native LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

# whisper.cpp and its bundled ggml are linked statically into our one .so.
set(BUILD_SHARED_LIBS      OFF CACHE BOOL "" FORCE)
set(WHISPER_BUILD_TESTS    OFF CACHE BOOL "" FORCE)
set(WHISPER_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(WHISPER_BUILD_SERVER   OFF CACHE BOOL "" FORCE)
set(GGML_NATIVE            OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP            OFF CACHE BOOL "" FORCE)
set(GGML_BACKEND_DL        OFF CACHE BOOL "" FORCE)

if (ANDROID_ABI STREQUAL "arm64-v8a")
    # FP16 vector arithmetic (ARMv8.2, ~2018+ phones). The Dart side checks
    # /proc/cpuinfo for "asimdhp" before using this library.
    set(GGML_CPU_ARM_ARCH "armv8.2-a+fp16" CACHE STRING "" FORCE)
endif()

# Desktop test tool for the speaker recognition engine:
#   cmake -S src -B build -DLOCALSCRIBE_BUILD_DIARIZE_CLI=ON
option(LOCALSCRIBE_BUILD_DIARIZE_CLI "Build the desktop diarize_cli test tool" OFF)
if (LOCALSCRIBE_BUILD_DIARIZE_CLI AND NOT ANDROID)
    # The bundled ggml leaves its llamafile matmul kernels off. On x86 desktop
    # they make the networks 1.3-1.5x faster. They are NOT turned on for the
    # Android library: that would also change the whisper.cpp matmul path, and
    # needs a phone to validate (the code has NEON paths).
    set(GGML_LLAMAFILE ON CACHE BOOL "" FORCE)
endif()

# ggml's llamafile matmul kernels (NEON on arm64) are off in the bundled ggml.
# On this branch they are on for Android so the speaker networks (and whisper)
# can be measured on a phone; -DLOCALSCRIBE_ANDROID_LLAMAFILE=OFF turns them off.
option(LOCALSCRIBE_ANDROID_LLAMAFILE "Android: build ggml with its llamafile matmul kernels" OFF)
if (ANDROID)
    set(GGML_LLAMAFILE ${LOCALSCRIBE_ANDROID_LLAMAFILE} CACHE BOOL "" FORCE)
endif()

set(WHISPER_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../third_party/whisper.cpp)
add_subdirectory(${WHISPER_DIR} ${CMAKE_CURRENT_BINARY_DIR}/whisper.cpp EXCLUDE_FROM_ALL)

# On-device speaker recognition engine (ggml): the networks, the fbank, the
# clustering and the pipeline. Linked into the Android library, and into the
# desktop test tool (below).
set(DIARIZE_SOURCES
    diarize/ahc.cpp
    diarize/conv3x3.cpp
    diarize/emb_model.cpp
    diarize/fbank.cpp
    diarize/gguf_weights.cpp
    diarize/pipeline.cpp
    diarize/seg_model.cpp)

if (ANDROID)
    add_library(localscribe_native SHARED localscribe_native.cpp ${DIARIZE_SOURCES})
    # lets the LSTM kernel vectorise its dot products without -ffast-math
    set_source_files_properties(${DIARIZE_SOURCES} PROPERTIES COMPILE_OPTIONS "-fopenmp-simd")

    target_link_libraries(localscribe_native PRIVATE whisper mediandk log)
    target_compile_options(localscribe_native PRIVATE -O3 -fvisibility=hidden)
    target_link_options(localscribe_native PRIVATE
        -Wl,--exclude-libs,ALL
        -Wl,--gc-sections
        -Wl,-z,max-page-size=16384)
endif()

if (LOCALSCRIBE_BUILD_DIARIZE_CLI)
    add_library(localscribe_diarize STATIC ${DIARIZE_SOURCES})
    target_include_directories(localscribe_diarize PUBLIC diarize)
    # ggml carries the include directories of ggml.h, ggml-cpu.h and gguf.h.
    target_link_libraries(localscribe_diarize PUBLIC ggml)
    # lets the LSTM kernel vectorise its dot products without -ffast-math
    target_compile_options(localscribe_diarize PRIVATE -O3 -fopenmp-simd)
    if (NOT ANDROID AND CMAKE_SYSTEM_PROCESSOR MATCHES "AMD64|x86_64|x86")
        # desktop test builds: same instruction set as ggml's own x86 CPU variant
        target_compile_options(localscribe_diarize PRIVATE -mavx2 -mfma)
    endif()

    add_executable(diarize_cli diarize/diarize_cli.cpp)
    target_link_libraries(diarize_cli PRIVATE localscribe_diarize)
endif()
