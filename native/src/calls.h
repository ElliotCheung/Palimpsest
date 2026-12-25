// What the calls of the C interface have in common (api.cpp lists them): how
// they are exported, and how they hand over an answer.
#pragma once

#include <cstdlib>
#include <cstring>
#include <exception>
#include <string>

#include <nlohmann/json.hpp>

#ifdef _WIN32
#define PALIMPSEST_API extern "C" __declspec(dllexport)
#else
#define PALIMPSEST_API extern "C" __attribute__((visibility("default")))
#endif

namespace palimpsest {

// An answer as the caller takes it: palimpsest_free gives it back.
inline char* reply(const nlohmann::json& value) {
  const std::string text = value.dump(-1, ' ', false, nlohmann::json::error_handler_t::replace);
  char* out = static_cast<char*>(std::malloc(text.size() + 1));
  if (out) std::memcpy(out, text.c_str(), text.size() + 1);
  return out;
}

// What `operation` answers, or what went wrong; `otherwise` when that is not said.
template <class F>
nlohmann::json attempt(F&& operation, const char* otherwise) {
  try {
    return operation();
  } catch (const std::exception& error) {
    return {{"ok", false}, {"error", error.what()}};
  } catch (...) {
    return {{"ok", false}, {"error", otherwise}};
  }
}

}  // namespace palimpsest
