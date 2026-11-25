cmake_minimum_required(VERSION 3.20)
project(NativeLiteTorrentProbe LANGUAGES C CXX)
if(NOT APPLE OR NOT CMAKE_SYSTEM_NAME STREQUAL "iOS" OR NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64")
    message(FATAL_ERROR "This probe must link a generic iOS arm64 executable")
endif()

add_subdirectory("${LIBTORRENT_SOURCE}" libtorrent)
add_executable(native-lite-torrent-probe main.cpp LocalTorrent.cpp)
target_link_libraries(native-lite-torrent-probe PRIVATE torrent-rasterbar)
