// The Windows file dialogs, owned by this process's window.
//
//   palimpsest_pick({"kind":"open"|"openMany"|"save"|"folder", "title":"...",
//                "filters":[["PDF","*.pdf"],...], "folder":"initial folder",
//                "name":"suggested file name", "extension":"pdf"})
//     -> {"ok":true,"paths":[...]}   (empty when cancelled)
//
// Blocks until the dialog closes; call it off the UI thread.
#include <windows.h>
#include <shobjidl.h>
#include <wrl/client.h>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#include <nlohmann/json.hpp>

using Microsoft::WRL::ComPtr;
using json = nlohmann::json;

namespace {

void check(HRESULT result, const char* operation) {
  if (FAILED(result))
    throw std::runtime_error(std::string(operation) + " failed (HRESULT " +
                             std::to_string(static_cast<long>(result)) + ")");
}

std::string toUtf8(const std::wstring& wide) {
  if (wide.empty()) return {};
  const int size = WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                                       nullptr, 0, nullptr, nullptr);
  std::string out(static_cast<size_t>(size), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), out.data(), size,
                      nullptr, nullptr);
  return out;
}

std::wstring toWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int size =
      MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  std::wstring out(static_cast<size_t>(size), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), out.data(), size);
  return out;
}

// The app's main window, to own (and be disabled under) the dialog.
HWND ownWindow() {
  struct Search {
    DWORD process;
    HWND found;
  } search{GetCurrentProcessId(), nullptr};
  EnumWindows(
      [](HWND window, LPARAM param) -> BOOL {
        auto* s = reinterpret_cast<Search*>(param);
        DWORD process = 0;
        GetWindowThreadProcessId(window, &process);
        if (process != s->process || !IsWindowVisible(window) ||
            GetWindow(window, GW_OWNER) != nullptr)
          return TRUE;
        s->found = window;
        return FALSE;
      },
      reinterpret_cast<LPARAM>(&search));
  return search.found;
}

json pick(const json& request) {
  const auto kind = request.value("kind", std::string("open"));
  const bool save = kind == "save";
  ComPtr<IFileDialog> dialog;
  if (save) {
    check(CoCreateInstance(CLSID_FileSaveDialog, nullptr, CLSCTX_INPROC_SERVER,
                           IID_PPV_ARGS(&dialog)),
          "File dialog");
  } else {
    check(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER,
                           IID_PPV_ARGS(&dialog)),
          "File dialog");
  }
  FILEOPENDIALOGOPTIONS options = 0;
  check(dialog->GetOptions(&options), "File dialog options");
  options |= FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST;
  if (kind == "folder") options |= FOS_PICKFOLDERS;
  if (kind == "openMany") options |= FOS_ALLOWMULTISELECT;
  if (kind == "open" || kind == "openMany") options |= FOS_FILEMUSTEXIST;
  if (save) options |= FOS_OVERWRITEPROMPT;
  check(dialog->SetOptions(options), "File dialog options");
  if (request.contains("title"))
    dialog->SetTitle(toWide(request.at("title").get<std::string>()).c_str());
  // Filters: the strings must outlive SetFileTypes' use of them.
  std::vector<std::wstring> names, specs;
  if (request.contains("filters") && kind != "folder") {
    for (const auto& f : request.at("filters")) {
      names.push_back(toWide(f.at(0).get<std::string>()));
      specs.push_back(toWide(f.at(1).get<std::string>()));
    }
    std::vector<COMDLG_FILTERSPEC> filters;
    for (size_t i = 0; i < names.size(); i++)
      filters.push_back({names[i].c_str(), specs[i].c_str()});
    if (!filters.empty()) dialog->SetFileTypes(static_cast<UINT>(filters.size()), filters.data());
  }
  if (request.contains("folder")) {
    ComPtr<IShellItem> folder;
    if (SUCCEEDED(SHCreateItemFromParsingName(
            toWide(request.at("folder").get<std::string>()).c_str(), nullptr,
            IID_PPV_ARGS(&folder))))
      dialog->SetFolder(folder.Get());
  }
  if (save) {
    if (request.contains("name"))
      dialog->SetFileName(toWide(request.at("name").get<std::string>()).c_str());
    if (request.contains("extension"))
      dialog->SetDefaultExtension(toWide(request.at("extension").get<std::string>()).c_str());
  }
  json paths = json::array();
  const HRESULT shown = dialog->Show(ownWindow());
  if (shown == HRESULT_FROM_WIN32(ERROR_CANCELLED)) return {{"ok", true}, {"paths", paths}};
  check(shown, "File dialog");
  auto add = [&](IShellItem* item) {
    PWSTR path = nullptr;
    if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &path))) {
      paths.push_back(toUtf8(path));
      CoTaskMemFree(path);
    }
  };
  if (save) {
    ComPtr<IShellItem> item;
    check(dialog->GetResult(&item), "File dialog result");
    add(item.Get());
  } else {
    ComPtr<IFileOpenDialog> open;
    check(dialog.As(&open), "File dialog results");
    ComPtr<IShellItemArray> items;
    check(open->GetResults(&items), "File dialog results");
    DWORD count = 0;
    items->GetCount(&count);
    for (DWORD i = 0; i < count; i++) {
      ComPtr<IShellItem> item;
      if (SUCCEEDED(items->GetItemAt(i, &item))) add(item.Get());
    }
  }
  return {{"ok", true}, {"paths", paths}};
}

char* text(const json& value) {
  const auto dumped = value.dump(-1, ' ', false, json::error_handler_t::replace);
  auto result = static_cast<char*>(std::malloc(dumped.size() + 1));
  std::memcpy(result, dumped.c_str(), dumped.size() + 1);
  return result;
}

}  // namespace

extern "C" __declspec(dllexport) char* palimpsest_pick(const char* request) {
  // The dialog needs a single-threaded apartment; the caller's thread may
  // already be in another one, so it gets a thread of its own.
  const std::string copy(request);
  json response;
  std::thread worker([&] {
    try {
      check(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE),
            "COM initialization");
      struct Uninit {
        ~Uninit() { CoUninitialize(); }
      } uninit;
      response = pick(json::parse(copy));
    } catch (const std::exception& error) {
      response = {{"ok", false}, {"error", error.what()}};
    } catch (...) {
      response = {{"ok", false}, {"error", "The file dialog could not be shown"}};
    }
  });
  worker.join();
  return text(response);
}
