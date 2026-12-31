# libba_beam.so: the pinned Erlang runtime linked into one library for an app.
# Run scripts/platforms/Android/prepare-runtime.py --target arm64 (or x86_64) first.
cmake_minimum_required(VERSION 3.22)
project(ba_beam C CXX)

if(ANDROID_ABI STREQUAL "arm64-v8a")
  set(target arm64)
elseif(ANDROID_ABI STREQUAL "armeabi-v7a")
  set(target arm32)
elseif(ANDROID_ABI STREQUAL "x86_64")
  set(target x86_64)
else()
  message(FATAL_ERROR "No Erlang runtime for ${ANDROID_ABI}")
endif()
get_filename_component(root "${CMAKE_CURRENT_SOURCE_DIR}/../../../../.." ABSOLUTE)
set(otp "${root}/builds/intermediates/Android/otp-${target}/erts-17.1.1/lib")

add_library(ba_beam SHARED ba_beam_android.c ../iOS/ba_beam.c)
target_include_directories(ba_beam PRIVATE ../iOS)
target_compile_options(ba_beam PRIVATE -Wall -Wextra -Werror)
# ba_beam.c's driver and NIF tables come before libbeam.a, which has empty ones.
target_link_libraries(ba_beam PRIVATE
  "${otp}/libbeam.a" "${otp}/crypto.a" "${otp}/asn1rt_nif.a" "${otp}/libcrypto.a"
  "${otp}/internal/liberts_internal_r.a" "${otp}/internal/libethread.a"
  "${otp}/libepcre.a" "${otp}/libryu.a" "${otp}/libzstd.a" z m dl log)
# libbeam's JIT is C++.
set_target_properties(ba_beam PROPERTIES LINKER_LANGUAGE CXX)
# Only the JNI entry is public.
target_link_options(ba_beam PRIVATE -Wl,--exclude-libs,ALL)

# libba_audio_engine.so: the native audio engine, for apps that play sound
# (AudioEngine.kt). A library of its own, so that the runtime works without it.
# Run scripts/platforms/prepare-engine-deps.py --platform Android-arm64 (or Android-x86_64) first.
option(BA_AUDIO_ENGINE "Build the audio engine" OFF)
if(BA_AUDIO_ENGINE)
  set(engine "${root}/src/Audio/native/audio_engine")
  set(deps "${root}/builds/intermediates/engine-deps/Android-${target}")
  set(ei "${root}/builds/intermediates/Android/otp-${target}/lib/erl_interface-5.8.2")
  file(GLOB sources CONFIGURE_DEPENDS "${engine}/*/*.cpp")
  add_library(ba_audio_engine SHARED ${sources} "${engine}/adapters/Android/adapter.cpp")
  target_compile_features(ba_audio_engine PRIVATE cxx_std_17)
  target_compile_options(ba_audio_engine PRIVATE -Wall -Wextra -O2 -fvisibility=hidden)
  target_include_directories(ba_audio_engine PRIVATE "${deps}/include" "${ei}/include")
  target_link_libraries(ba_audio_engine PRIVATE "${deps}/lib/libFLAC.a" "${deps}/lib/libsrtp2.a"
    "${deps}/lib/libsamplerate.a" "${deps}/lib/libjuice.a" "${deps}/lib/libcpptrace.a" "${ei}/lib/libei.a" aaudio dl log m)
  target_link_options(ba_audio_engine PRIVATE -Wl,--exclude-libs,ALL -Wl,--no-undefined)
endif()
