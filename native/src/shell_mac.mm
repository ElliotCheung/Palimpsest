// The file dialogs on macOS: the system's open and save panels, let down from
// the head of the window they are for. The same request and answer as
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

// The window a panel belongs to: the one in use, or the first there is.
NSWindow* ownWindow() {
  NSWindow* own = NSApp.mainWindow;
  if (own == nil)
    for (NSWindow* window in NSApp.orderedWindows)
      if (window.isVisible && window.canBecomeMainWindow) {
        own = window;
        break;
      }
  return own.attachedSheet == nil && !own.isMiniaturized ? own : nil;
}

// Shows the panel, and gives the answer to [done] once it closes. On the main
// thread.
void pick(const json& request, void (^done)(json)) {
  const auto kind = request.value("kind", std::string("open"));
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
  void (^closed)(NSModalResponse) = ^(NSModalResponse how) {
    json paths = json::array();
    if (how == NSModalResponseOK) {
      if (save) {
        if (panel.URL.path != nil) paths.push_back(std::string(panel.URL.path.UTF8String));
      } else {
        for (NSURL* url in ((NSOpenPanel*)panel).URLs)
          if (url.path != nil) paths.push_back(std::string(url.path.UTF8String));
      }
    }
    done({{"ok", true}, {"paths", paths}});
  };
  [NSApp activateIgnoringOtherApps:YES];
  if (NSWindow* own = ownWindow()) {
    panel.appearance = own.appearance;
    [panel beginSheetModalForWindow:own completionHandler:closed];
  } else {
    closed([panel runModal]);
  }
}
}  // namespace

extern "C" __attribute__((visibility("default"))) char* palimpsest_pick(const char* request) {
  const std::string copy(request);
  __block json response;
  const auto closed = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_main_queue(), ^{
    @autoreleasepool {
      try {
        pick(json::parse(copy), ^(json answer) {
          response = answer;
          dispatch_semaphore_signal(closed);
        });
      } catch (const std::exception& error) {
        response = {{"ok", false}, {"error", error.what()}};
        dispatch_semaphore_signal(closed);
      } catch (...) {
        response = {{"ok", false}, {"error", "The file dialog could not be shown"}};
        dispatch_semaphore_signal(closed);
      }
    }
  });
  dispatch_semaphore_wait(closed, DISPATCH_TIME_FOREVER);
  dispatch_release(closed);
  const auto dumped = response.dump(-1, ' ', false, json::error_handler_t::replace);
  auto* result = static_cast<char*>(std::malloc(dumped.size() + 1));
  std::memcpy(result, dumped.c_str(), dumped.size() + 1);
  return result;
}
