# 音效控制台的 Native 实现：解码 -> AudioSuite 10 段 EQ -> 重封装 WAV。
# 只在本机 SDK（API 26 / 鸿蒙 7）上验证过；库名取自该 SDK 的 sysroot。
cmake_minimum_required(VERSION 3.16)
project(audioeffect)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

add_library(audioeffect SHARED
  napi_init.cpp
  eq_pipeline.cpp
  snippet_pipeline.cpp
)

target_include_directories(audioeffect PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}
  ${OHOS_SDK_NATIVE}/sysroot/usr/include
)

# 注意：OHOS_ARCH 在 hvigor 里是 "arm64-v8a" / "x86_64"，但 sysroot 的库目录名是
# "aarch64-linux-ohos" / "x86_64-linux-ohos"。这里按架构选目录 —— 写死 aarch64 的话，
# x86_64（模拟器）那一份会链到 ARM 的 stub，报架构不匹配（安装时报 00801017）。
if(OHOS_ARCH STREQUAL "x86_64")
  set(OHOS_SYSROOT_LIB "${OHOS_SDK_NATIVE}/sysroot/usr/lib/x86_64-linux-ohos")
else()
  set(OHOS_SYSROOT_LIB "${OHOS_SDK_NATIVE}/sysroot/usr/lib/aarch64-linux-ohos")
endif()
target_link_directories(audioeffect PUBLIC
  ${OHOS_SYSROOT_LIB}
)

target_link_libraries(audioeffect PUBLIC
  ace_napi.z
  ohaudiosuite
  native_media_avsource
  native_media_adec
  native_media_acodec
  native_media_avdemuxer
  native_media_codecbase
  native_media_core
)
