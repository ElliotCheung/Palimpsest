// The file dialogs on macOS: the system's open and save panels, shown by
// this process on its main thread. The same request and answer as
// shell_win.cpp:
//
//   palimpsest_pick({"kind":"open"|"openMany"|"save"|"folder", "title":"...",
//                "filters":[["PDF","*.pdf"],...], "folder":"initial folder",
//                "name":"suggested file name", "extension":"pdf"})
//     -> {"ok":true,"paths":[...]}   (empty when cancelled)
//
// Blocks until the panel closes; call it off the UI thread (it hands the
// panel to the main thread and waits, so calling it on the main thread
// itself would never return).
#import <AppKit/AppKit.h>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <nlohmann/json.hpp>

namespace {
using json = nlohmann::json;

NSString* text(const std::string& utf8) {
  return [[NSString alloc] initWithBytes:utf8.data() length:utf8.size() encoding:NSUTF8StringEncoding]
             ?: @"";
}

// "*.pdf;*.PDF" as the panel wants it: the extensions, or nil for "any".
NSArray<NSString*>* extensions(const json& request) {
  NSMutableArray<NSString*>* out = [NSMutableArray array];
  if (!request.contains("filters")) return nil;
  for (const auto& filter : request.at("filters")) {
    const auto patterns = filter.at(1).get<std::string>();
    size_t from = 0;
    while (from <= patterns.size()) {
      const auto end = patterns.find(';', from);
      auto one = patterns.substr(from, end == std::string::npos ? std::string::npos : end - from);
      const auto dot = one.find_last_of('.');
      if (dot != std::string::npos) one = one.substr(dot + 1);
      if (one.empty() || one == "*") return nil;
      [out addObject:text(one)];
      if (end == std::string::npos) break;
      from = end + 1;
    }
  }
  return out.count ? out : nil;
}

json pick(const json& request) {
  const auto kind = request.value("kind", std::string("open"));
  json paths = json::array();
  const bool save = kind == "save";
  NSSavePanel* panel = save ? [NSSavePanel savePanel] : [NSOpenPanel openPanel];
  if (request.contains("title")) {
    panel.title = text(request.at("title").get<std::string>());
    panel.message = panel.title;
  }
  if (request.contains("folder"))
    panel.directoryURL = [NSURL fileURLWithPath:text(request.at("folder").get<std::string>())
                                    isDirectory:YES];
  if (save) {
    if (request.contains("name"))
      panel.nameFieldStringValue = text(request.at("name").get<std::string>());
    panel.canCreateDirectories = YES;
  } else {
    NSOpenPanel* open = (NSOpenPanel*)panel;
    open.canChooseDirectories = kind == "folder";
    open.canChooseFiles = kind != "folder";
    open.allowsMultipleSelection = kind == "openMany";
  }
  if (kind != "folder") {
    NSArray<NSString*>* allowed = extensions(request);
    if (allowed == nil && save && request.contains("extension"))
      allowed = @[ text(request.at("extension").get<std::string>()) ];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (allowed != nil) panel.allowedFileTypes = allowed;
#pragma clang diagnostic pop
  }
  [NSApp activateIgnoringOtherApps:YES];
  if ([panel runModal] != NSModalResponseOK) return {{"ok", true}, {"paths", paths}};
  if (save) {
    if (panel.URL.path != nil) paths.push_back(std::string(panel.URL.path.UTF8String));
  } else {
    for (NSURL* url in ((NSOpenPanel*)panel).URLs)
      if (url.path != nil) paths.push_back(std::string(url.path.UTF8String));
  }
  return {{"ok", true}, {"paths", paths}};
}
}  // namespace

extern "C" __attribute__((visibility("default"))) char* palimpsest_pick(const char* request) {
  const std::string copy(request);
  __block json response;
  void (^show)(void) = ^{
    @autoreleasepool {
      try {
        response = pick(json::parse(copy));
      } catch (const std::exception& error) {
        response = {{"ok", false}, {"error", error.what()}};
      } catch (...) {
        response = {{"ok", false}, {"error", "The file dialog could not be shown"}};
      }
    }
  };
  if ([NSThread isMainThread]) {
    show();
  } else {
    dispatch_sync(dispatch_get_main_queue(), show);
  }
  const auto dumped = response.dump(-1, ' ', false, json::error_handler_t::replace);
  auto* result = static_cast<char*>(std::malloc(dumped.size() + 1));
  std::memcpy(result, dumped.c_str(), dumped.size() + 1);
  return result;
}
