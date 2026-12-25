#include "desktop.h"

#include <propsys.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>

#include <algorithm>
#include <functional>
#include <mutex>
#include <thread>
#include <utility>

#include "utils.h"

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;
using Microsoft::WRL::ComPtr;

namespace {

// The least the window can be made, in the app's pixels: what the bar over the
// pages has room in, which is half of a small screen.
constexpr int kLeastWidth = 580, kLeastHeight = 440;

// PKEY_Title, spelled out: the library it is in is not linked otherwise.
constexpr PROPERTYKEY kTitle = {
    {0xF29F85E0, 0x4FF9, 0x1068, {0xAB, 0x91, 0x08, 0x00, 0x2B, 0x27, 0xB3, 0xD9}}, 2};

std::wstring Wide(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int length = static_cast<int>(utf8.size());
  const int size = ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), length, nullptr, 0);
  std::wstring out(static_cast<size_t>(size), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), length, out.data(), size);
  return out;
}

const EncodableValue* Find(const EncodableMap& map, const char* key) {
  const auto at = map.find(EncodableValue(key));
  return at == map.end() || at->second.IsNull() ? nullptr : &at->second;
}

std::optional<int> Number(const EncodableMap& map, const char* key) {
  const auto* value = Find(map, key);
  if (value == nullptr) return std::nullopt;
  if (const auto* whole = std::get_if<int32_t>(value)) return *whole;
  if (const auto* large = std::get_if<int64_t>(value)) return static_cast<int>(*large);
  return std::nullopt;
}

bool Truth(const EncodableMap& map, const char* key) {
  const auto* value = Find(map, key);
  const auto* truth = value == nullptr ? nullptr : std::get_if<bool>(value);
  return truth != nullptr && *truth;
}

std::wstring Text(const EncodableMap& map, const char* key) {
  const auto* value = Find(map, key);
  const auto* text = value == nullptr ? nullptr : std::get_if<std::string>(value);
  return text == nullptr ? std::wstring() : Wide(*text);
}

std::vector<std::wstring> Texts(const EncodableMap& map, const char* key) {
  std::vector<std::wstring> out;
  const auto* value = Find(map, key);
  const auto* list = value == nullptr ? nullptr : std::get_if<EncodableList>(value);
  if (list == nullptr) return out;
  for (const auto& one : *list)
    if (const auto* text = std::get_if<std::string>(&one)) out.push_back(Wide(*text));
  return out;
}

double ScaleOf(HWND window) { return ::GetDpiForWindow(window) / 96.0; }

// Takes files that are let go over the window.
class FileDrop : public IDropTarget {
 public:
  using Over = std::function<void(bool)>;
  using Dropped = std::function<void(EncodableList files, POINT at)>;
  FileDrop(HWND view, Over over, Dropped dropped)
      : view_(view), over_(std::move(over)), dropped_(std::move(dropped)) {}

  IFACEMETHODIMP QueryInterface(REFIID id, void** out) override {
    if (id != IID_IUnknown && id != IID_IDropTarget) {
      *out = nullptr;
      return E_NOINTERFACE;
    }
    *out = static_cast<IDropTarget*>(this);
    AddRef();
    return S_OK;
  }
  IFACEMETHODIMP_(ULONG) AddRef() override { return ++count_; }
  IFACEMETHODIMP_(ULONG) Release() override {
    const ULONG left = --count_;
    if (left == 0) delete this;
    return left;
  }

  IFACEMETHODIMP DragEnter(IDataObject* data, DWORD, POINTL, DWORD* effect) override {
    FORMATETC files = Files();
    takes_ = data->QueryGetData(&files) == S_OK;
    *effect = Effect(*effect);
    if (takes_) over_(true);
    return S_OK;
  }
  IFACEMETHODIMP DragOver(DWORD, POINTL, DWORD* effect) override {
    *effect = Effect(*effect);
    return S_OK;
  }
  IFACEMETHODIMP DragLeave() override {
    if (takes_) over_(false);
    return S_OK;
  }
  IFACEMETHODIMP Drop(IDataObject* data, DWORD, POINTL where, DWORD* effect) override {
    *effect = Effect(*effect);
    if (!takes_) return S_OK;
    EncodableList names;
    FORMATETC files = Files();
    STGMEDIUM held{};
    if (SUCCEEDED(data->GetData(&files, &held))) {
      const auto drop = static_cast<HDROP>(held.hGlobal);
      const UINT count = ::DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
      for (UINT i = 0; i < count; i++) {
        std::wstring name(::DragQueryFileW(drop, i, nullptr, 0) + 1, L'\0');
        ::DragQueryFileW(drop, i, name.data(), static_cast<UINT>(name.size()));
        names.push_back(EncodableValue(Utf8FromUtf16(name.c_str())));
      }
      ::ReleaseStgMedium(&held);
    }
    POINT at{where.x, where.y};
    ::ScreenToClient(view_, &at);
    dropped_(std::move(names), at);
    return S_OK;
  }

 private:
  virtual ~FileDrop() = default;
  static FORMATETC Files() { return {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL}; }

  // One of those the source allows: a copy, as nothing happens to the file.
  DWORD Effect(DWORD allowed) const {
    if (!takes_) return DROPEFFECT_NONE;
    if (allowed & DROPEFFECT_COPY) return DROPEFFECT_COPY;
    return allowed & DROPEFFECT_LINK;
  }

  ULONG count_ = 1;
  HWND view_;
  Over over_;
  Dropped dropped_;
  bool takes_ = false;
};

// What opens |file| in a window of its own, from the taskbar.
ComPtr<IShellLinkW> OpenLink(const std::wstring& file) {
  wchar_t program[MAX_PATH * 4];
  const DWORD length = ::GetModuleFileNameW(nullptr, program, ARRAYSIZE(program));
  ComPtr<IShellLinkW> link;
  if (length == 0 || length == ARRAYSIZE(program) ||
      FAILED(::CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&link))))
    return nullptr;
  link->SetPath(program);
  link->SetArguments((L"\"" + file + L"\"").c_str());
  link->SetIconLocation(program, 0);
  link->SetDescription(file.substr(0, INFOTIPSIZE - 1).c_str());
  ComPtr<IPropertyStore> facts;
  if (FAILED(link.As(&facts))) return nullptr;
  std::wstring name = file.substr(file.find_last_of(L"\\/") + 1);
  PROPVARIANT title{};
  title.vt = VT_LPWSTR;
  title.pwszVal = name.data();
  if (FAILED(facts->SetValue(kTitle, title)) || FAILED(facts->Commit())) return nullptr;
  return link;
}

// Sets the list "Recent" on the app's button on the taskbar. Windows makes one
// by itself only for programs that are set up to open the kind of file, which
// the installer asks about.
void SetJumpList(const std::vector<std::wstring>& files) {
  ComPtr<ICustomDestinationList> list;
  if (FAILED(::CoCreateInstance(CLSID_DestinationList, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&list))))
    return;
  if (files.empty()) {
    list->DeleteList(nullptr);
    return;
  }
  UINT room = 0;
  ComPtr<IObjectArray> removed;
  if (FAILED(list->BeginList(&room, IID_PPV_ARGS(&removed)))) return;
  // What the person took off the list may not be put on it again now, or
  // Windows refuses all of it.
  std::vector<std::wstring> not_these;
  UINT count = 0;
  removed->GetCount(&count);
  for (UINT i = 0; i < count; i++) {
    ComPtr<IShellLinkW> one;
    wchar_t arguments[INFOTIPSIZE];
    if (SUCCEEDED(removed->GetAt(i, IID_PPV_ARGS(&one))) &&
        SUCCEEDED(one->GetArguments(arguments, ARRAYSIZE(arguments))))
      not_these.push_back(arguments);
  }
  ComPtr<IObjectCollection> links;
  if (FAILED(::CoCreateInstance(CLSID_EnumerableObjectCollection, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&links))))
    return;
  UINT put = 0;
  for (const auto& file : files) {
    if (put == room) break;
    if (std::find(not_these.begin(), not_these.end(), L"\"" + file + L"\"") != not_these.end())
      continue;
    if (const auto link = OpenLink(file); link && SUCCEEDED(links->AddObject(link.Get()))) put++;
  }
  ComPtr<IObjectArray> all;
  if (put > 0 && SUCCEEDED(links.As(&all))) list->AppendCategory(L"Recent", all.Get());
  list->CommitList();
}

// What the shell is still to be told of the files that were open.
struct Recent {
  std::mutex lock;
  bool telling = false, more = false;
  std::vector<std::wstring> opened, files;
};
// Never taken down: the thread may still be at it when the app ends.
Recent& TheRecent() {
  static auto* const recent = new Recent;
  return *recent;
}

// Tells the shell which files are the last ones. It looks at each of them and
// can take its time, as with a file on a network, so it is asked on a thread of
// its own and the window does not wait. One after another: the newest stays.
void TellRecent(std::wstring opened, std::vector<std::wstring> files) {
  Recent& recent = TheRecent();
  const std::lock_guard<std::mutex> hold(recent.lock);
  if (!opened.empty()) recent.opened.push_back(std::move(opened));
  recent.files = std::move(files);
  recent.more = true;
  if (recent.telling) return;
  recent.telling = true;
  std::thread([] {
    const bool ready = SUCCEEDED(::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED));
    Recent& recent = TheRecent();
    for (;;) {
      std::vector<std::wstring> opened, files;
      {
        const std::lock_guard<std::mutex> hold(recent.lock);
        recent.telling = recent.more;
        if (!recent.more) break;
        recent.more = false;
        opened.swap(recent.opened);
        files = recent.files;
      }
      if (!ready) continue;
      for (const auto& file : opened) ::SHAddToRecentDocs(SHARD_PATHW, file.c_str());
      SetJumpList(files);
    }
    if (ready) ::CoUninitialize();
  }).detach();
}

// Whether another window stands exactly at |place|.
bool Taken(HWND window, const RECT& place) {
  struct Search {
    HWND own;
    RECT place;
    bool found;
  } search{window, place, false};
  ::EnumWindows(
      [](HWND other, LPARAM param) -> BOOL {
        auto* s = reinterpret_cast<Search*>(param);
        WINDOWPLACEMENT now{sizeof(now)};
        if (other == s->own || !::IsWindowVisible(other) || !::GetWindowPlacement(other, &now) ||
            !::EqualRect(&now.rcNormalPosition, &s->place))
          return TRUE;
        s->found = true;
        return FALSE;
      },
      reinterpret_cast<LPARAM>(&search));
  return search.found;
}

}  // namespace

Desktop::Desktop(HWND window, HWND view, WindowChannel* channel, int show)
    : window_(window), view_(view), channel_(channel), show_(SW_SHOWNORMAL) {
  if (show == SW_SHOWMAXIMIZED || show == SW_SHOWMINIMIZED || show == SW_MINIMIZE ||
      show == SW_SHOWMINNOACTIVE)
    show_ = show;
  FitScreen();
}

void Desktop::TakeDrops() {
  drop_.Attach(new FileDrop(
      view_, [this](bool over) { Say("dropping", EncodableValue(over)); },
      [this](EncodableList files, POINT at) {
        const double scale = ScaleOf(window_);
        Say("drop", EncodableValue(EncodableMap{
                        {EncodableValue("files"), EncodableValue(std::move(files))},
                        {EncodableValue("x"), EncodableValue(at.x / scale)},
                        {EncodableValue("y"), EncodableValue(at.y / scale)},
                    }));
      }));
  ::RegisterDragDrop(view_, drop_.Get());
}

Desktop::~Desktop() {
  ::RevokeDragDrop(view_);
  ::ShutdownBlockReasonDestroy(window_);
}

void Desktop::Say(const char* method, EncodableValue value) {
  channel_->InvokeMethod(method, std::make_unique<EncodableValue>(std::move(value)));
}

bool Desktop::Handle(const std::string& method, const EncodableValue* said) {
  static const EncodableMap nothing;
  const auto* given = said == nullptr ? nullptr : std::get_if<EncodableMap>(said);
  const EncodableMap& map = given == nullptr ? nothing : *given;
  if (method == "title") {
    SetTitle(map);
  } else if (method == "place") {
    SetPlace(map);
  } else if (method == "fullScreen") {
    const auto* full = said == nullptr ? nullptr : std::get_if<bool>(said);
    SetFullScreen(full != nullptr && *full);
  } else if (method == "recent") {
    SetRecent(map);
  } else if (method == "reveal") {
    if (const auto* file = said == nullptr ? nullptr : std::get_if<std::string>(said))
      Reveal(Wide(*file));
  } else {
    return false;
  }
  return true;
}

std::optional<LRESULT> Desktop::Message(UINT message, WPARAM wparam, LPARAM lparam) {
  switch (message) {
    case WM_GETMINMAXINFO: {
      const double scale = ScaleOf(window_);
      auto* limits = reinterpret_cast<MINMAXINFO*>(lparam);
      limits->ptMinTrackSize = {static_cast<LONG>(kLeastWidth * scale),
                                static_cast<LONG>(kLeastHeight * scale)};
      return 0;
    }
    case WM_ENTERSIZEMOVE:
      held_ = true;
      break;
    case WM_EXITSIZEMOVE:
      held_ = false;
      SayPlace();
      break;
    case WM_SIZE:
      // Maximized, or back: that is one step, and not a move by hand.
      if (!held_ && (wparam == SIZE_MAXIMIZED || wparam == SIZE_RESTORED)) SayPlace();
      break;
    // By the keys, as to another screen.
    case WM_MOVE:
      if (!held_) SayPlace();
      break;
    // Windows shuts down, or the person signs out, and there are changes that
    // are not saved. Windows shows why it waits, and the person decides.
    case WM_QUERYENDSESSION:
      if (unsaved_.empty()) break;
      ::ShutdownBlockReasonCreate(window_, unsaved_.c_str());
      return FALSE;
    case WM_ENDSESSION:
      if (wparam == FALSE) ::ShutdownBlockReasonDestroy(window_);
      break;
  }
  return std::nullopt;
}

void Desktop::SetTitle(const EncodableMap& said) {
  ::SetWindowTextW(window_, Text(said, "title").c_str());
  const std::wstring file = Text(said, "path");
  unsaved_ = Truth(said, "changed")
                 ? file.substr(file.find_last_of(L"\\/") + 1) + L" has changes that are not saved."
                 : std::wstring();
  if (unsaved_.empty()) ::ShutdownBlockReasonDestroy(window_);
}

// The first time, or on another screen: no larger than what is free there, and
// in the middle of it.
void Desktop::FitScreen() {
  MONITORINFO screen{sizeof(screen)};
  RECT now;
  if (!::GetMonitorInfoW(::MonitorFromWindow(window_, MONITOR_DEFAULTTONEAREST), &screen) ||
      !::GetWindowRect(window_, &now))
    return;
  const RECT& free = screen.rcWork;
  const LONG wide = free.right - free.left, high = free.bottom - free.top;
  const LONG width = std::min<LONG>(now.right - now.left, wide * 19 / 20);
  const LONG height = std::min<LONG>(now.bottom - now.top, high * 19 / 20);
  ::SetWindowPos(window_, nullptr, free.left + (wide - width) / 2, free.top + (high - height) / 2,
                 width, height, SWP_NOZORDER | SWP_NOACTIVATE);
}

void Desktop::SetPlace(const EncodableMap& said) {
  const auto left = Number(said, "left"), top = Number(said, "top");
  const auto width = Number(said, "width"), height = Number(said, "height");
  if (!left || !top || !width || !height) return;
  RECT place{*left, *top, *left + *width, *top + *height};
  // A second window opens a step beside the first, and not over it.
  const int step = ::GetSystemMetrics(SM_CYCAPTION) + ::GetSystemMetrics(SM_CYSIZEFRAME);
  for (int i = 0; i < 12 && Taken(window_, place); i++) ::OffsetRect(&place, step, step);
  // Off every screen, as when one was unplugged: it stays where it is.
  if (::MonitorFromRect(&place, MONITOR_DEFAULTTONULL) == nullptr) return;
  WINDOWPLACEMENT placement{sizeof(placement)};
  if (!::GetWindowPlacement(window_, &placement)) return;
  placement.flags = 0;
  placement.showCmd = SW_HIDE;
  placement.rcNormalPosition = place;
  ::SetWindowPlacement(window_, &placement);
  if (Truth(said, "maximized") && show_ == SW_SHOWNORMAL) show_ = SW_SHOWMAXIMIZED;
}

void Desktop::SayPlace() {
  if (full_ || !::IsWindowVisible(window_)) return;
  WINDOWPLACEMENT now{sizeof(now)};
  if (!::GetWindowPlacement(window_, &now) || now.showCmd == SW_SHOWMINIMIZED) return;
  const RECT& place = now.rcNormalPosition;
  Say("placed",
      EncodableValue(EncodableMap{
          {EncodableValue("left"), EncodableValue(static_cast<int32_t>(place.left))},
          {EncodableValue("top"), EncodableValue(static_cast<int32_t>(place.top))},
          {EncodableValue("width"), EncodableValue(static_cast<int32_t>(place.right - place.left))},
          {EncodableValue("height"),
           EncodableValue(static_cast<int32_t>(place.bottom - place.top))},
          {EncodableValue("maximized"), EncodableValue(now.showCmd == SW_SHOWMAXIMIZED)},
      }));
}

void Desktop::SetFullScreen(bool full) {
  if (full == full_) return;
  if (full) {
    MONITORINFO screen{sizeof(screen)};
    before_ = {sizeof(before_)};
    if (!::GetWindowPlacement(window_, &before_) ||
        !::GetMonitorInfoW(::MonitorFromWindow(window_, MONITOR_DEFAULTTONEAREST), &screen))
      return;
    full_ = true;
    style_ = ::GetWindowLongPtrW(window_, GWL_STYLE);
    ::SetWindowLongPtrW(window_, GWL_STYLE,
                        style_ & ~static_cast<LONG_PTR>(WS_OVERLAPPEDWINDOW));
    const RECT& all = screen.rcMonitor;
    ::SetWindowPos(window_, HWND_TOP, all.left, all.top, all.right - all.left,
                   all.bottom - all.top, SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
  } else {
    ::SetWindowLongPtrW(window_, GWL_STYLE, style_);
    ::SetWindowPlacement(window_, &before_);
    ::SetWindowPos(window_, nullptr, 0, 0, 0, 0,
                   SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
    full_ = false;
  }
  Say("fullScreen", EncodableValue(full_));
}

void Desktop::SetRecent(const EncodableMap& said) {
  TellRecent(Text(said, "opened"), Texts(said, "files"));
}

void Desktop::Reveal(const std::wstring& file) {
  PIDLIST_ABSOLUTE item = ::ILCreateFromPathW(file.c_str());
  if (item == nullptr) return;
  ::SHOpenFolderAndSelectItems(item, 0, nullptr, 0);
  ::ILFree(item);
}
