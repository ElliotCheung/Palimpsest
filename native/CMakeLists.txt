cmake_minimum_required(VERSION 3.22)
project(palimpsest_native LANGUAGES CXX)

# MuPDF comes prebuilt: its headers and the library to link.
#   Windows: third_party/mupdf, filled by tool/fetch_mupdf.ps1
#   Linux (development and tests): tool/dev_mupdf.sh prints the two values
set(PALIMPSEST_MUPDF_INCLUDE "" CACHE PATH "Folder that holds mupdf/fitz.h")
set(PALIMPSEST_MUPDF_LIBRARY "" CACHE FILEPATH "mupdfcpp64.lib, or libmupdf.so")
if(NOT PALIMPSEST_MUPDF_INCLUDE OR NOT PALIMPSEST_MUPDF_LIBRARY)
  message(FATAL_ERROR "Set PALIMPSEST_MUPDF_INCLUDE and PALIMPSEST_MUPDF_LIBRARY (see tool/fetch_mupdf.ps1).")
endif()

set(SOURCES
  src/api.cpp
  src/content.cpp
  src/document.cpp
  src/edit.cpp
  src/fonts.cpp
  src/forms.cpp
  src/para.cpp
  src/view.cpp)
if(WIN32)
  list(APPEND SOURCES src/agent_pipe.cpp src/shell_win.cpp)
endif()

add_library(palimpsest_native SHARED ${SOURCES})
set_property(TARGET palimpsest_native PROPERTY CXX_STANDARD 20)
set_property(TARGET palimpsest_native PROPERTY CXX_STANDARD_REQUIRED ON)
set_property(TARGET palimpsest_native PROPERTY CXX_VISIBILITY_PRESET hidden)
target_include_directories(palimpsest_native PRIVATE
  "${PALIMPSEST_MUPDF_INCLUDE}"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/json/include")
target_link_libraries(palimpsest_native PRIVATE "${PALIMPSEST_MUPDF_LIBRARY}")
if(WIN32)
  # MuPDF's DLL uses the shared C runtime, and its errors travel by longjmp:
  # this DLL has to use the same runtime.
  set_property(TARGET palimpsest_native PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>DLL")
  target_link_libraries(palimpsest_native PRIVATE advapi32 shell32 ole32)
  # FZ_DLL_CLIENT: MuPDF's constants (fz_identity and the like) live in its
  # DLL, and the Visual C++ linker only finds them when they are imported.
  target_compile_definitions(palimpsest_native PRIVATE NOMINMAX WIN32_LEAN_AND_MEAN _CRT_SECURE_NO_WARNINGS FZ_DLL_CLIENT)
endif()
if(MSVC)
  # /Zc:preprocessor: the standard preprocessor, which knows __VA_OPT__.
  target_compile_options(palimpsest_native PRIVATE /W4 /utf-8 /EHsc /permissive- /Zc:preprocessor /wd4611 /wd4324)
else()
  target_compile_options(palimpsest_native PRIVATE -Wall -Wextra -Wno-unused-parameter -Wno-clobbered)
  set_property(TARGET palimpsest_native PROPERTY BUILD_RPATH_USE_ORIGIN ON)
endif()
