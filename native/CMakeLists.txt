cmake_minimum_required(VERSION 3.22)
if(APPLE)
  # The oldest macOS the app starts on (app/macos/Runner.xcodeproj). Left out,
  # the library would be made for the build machine's own macOS and later.
  set(CMAKE_OSX_DEPLOYMENT_TARGET "12.0" CACHE STRING "Oldest macOS to run on")
  # The file dialogs on macOS are Objective-C++ (src/shell_mac.mm).
  project(palimpsest_native LANGUAGES CXX OBJCXX)
else()
  project(palimpsest_native LANGUAGES CXX)
endif()

# MuPDF comes prebuilt, in third_party/mupdf: its headers and the library to
# link. tool/fetch_mupdf.ps1 (Windows) and tool/fetch_mupdf.sh (Linux, macOS)
# fill it; tool/dev_mupdf.sh prints the two values for a PyMuPDF that pip
# installed.
set(PALIMPSEST_MUPDF_INCLUDE "" CACHE PATH "Folder that holds mupdf/fitz.h")
set(PALIMPSEST_MUPDF_LIBRARY "" CACHE FILEPATH "mupdfcpp64.lib, libmupdf.so.<version> or libmupdf.dylib")
if(NOT PALIMPSEST_MUPDF_INCLUDE OR NOT PALIMPSEST_MUPDF_LIBRARY)
  message(FATAL_ERROR "Set PALIMPSEST_MUPDF_INCLUDE and PALIMPSEST_MUPDF_LIBRARY (see tool/fetch_mupdf.ps1 and tool/fetch_mupdf.sh).")
endif()

set(SOURCES
  src/agent.cpp
  src/along.cpp
  src/api.cpp
  src/comments.cpp
  src/content.cpp
  src/contents.cpp
  src/dark.cpp
  src/document.cpp
  src/edit.cpp
  src/flow.cpp
  src/fonts.cpp
  src/forms.cpp
  src/lay.cpp
  src/links.cpp
  src/para.cpp
  src/tables.cpp
  src/view.cpp)
# How a helper and a window meet, and the file dialogs, are each system's own.
if(WIN32)
  list(APPEND SOURCES src/agent_pipe.cpp src/shell_win.cpp)
elseif(APPLE)
  list(APPEND SOURCES src/agent_socket.cpp src/shell_mac.mm)
else()
  list(APPEND SOURCES src/agent_socket.cpp src/shell_linux.cpp)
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
  target_compile_options(palimpsest_native PRIVATE -Wall -Wextra -Wno-unused-parameter)
  if(CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
    target_compile_options(palimpsest_native PRIVATE -Wno-clobbered)
  endif()
  find_package(Threads REQUIRED)
  target_link_libraries(palimpsest_native PRIVATE Threads::Threads)
  # MuPDF's library sits beside this one, in the app and in the build
  # folder (tool/build.sh copies it there), and is looked for nowhere else:
  # no build machine's folder is left in the library.
  set_property(TARGET palimpsest_native PROPERTY BUILD_WITH_INSTALL_RPATH ON)
  if(APPLE)
    target_link_libraries(palimpsest_native PRIVATE "-framework AppKit")
    set_property(TARGET palimpsest_native PROPERTY INSTALL_RPATH "@loader_path")
    set_property(TARGET palimpsest_native PROPERTY OBJCXX_STANDARD 20)
  else()
    set_property(TARGET palimpsest_native PROPERTY INSTALL_RPATH "$ORIGIN")
  endif()
endif()
