#ifndef RUNNER_DESKTOP_H_
#define RUNNER_DESKTOP_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <ole2.h>
#include <windows.h>
#include <wrl/client.h>

#include <optional>
#include <string>
#include <vector>

using WindowChannel = flutter::MethodChannel<flutter::EncodableValue>;

// What is round the pages and belongs to Windows: the title, the place on the
// screen, the full screen, files dropped on the window, the list of recent
// files on the taskbar, and the end of the session. lib/desktop.dart is the
// other end of the channel.
class Desktop {
 public:
  // |window| is the window itself and |view| what Flutter draws in it. |show|
  // is how whoever started the app asked for the window to be shown.
  Desktop(HWND window, HWND view, WindowChannel* channel, int show);
  ~Desktop();
  Desktop(const Desktop&) = delete;
  Desktop& operator=(const Desktop&) = delete;

  // Has the window take files that are dropped on it. OLE lets waiting messages
  // through while it sets this up, and with them the first calls from the app:
  // it comes last, when those can be answered.
  void TakeDrops();

  // Answers a call from the app. False for one that is not about these.
  bool Handle(const std::string& method, const flutter::EncodableValue* said);

  // A message to the window, before Flutter and the window see it.
  std::optional<LRESULT> Message(UINT message, WPARAM wparam, LPARAM lparam);

  // How the window is to be shown the first time.
  int Show() const { return show_; }

 private:
  void SetTitle(const flutter::EncodableMap& said);
  void SetPlace(const flutter::EncodableMap& said);
  void SayPlace();
  void FitScreen();
  void SetFullScreen(bool full);
  void SetRecent(const flutter::EncodableMap& said);
  static void Reveal(const std::wstring& file);
  void Say(const char* method, flutter::EncodableValue value);

  HWND window_, view_;
  WindowChannel* channel_;
  int show_;
  Microsoft::WRL::ComPtr<IDropTarget> drop_;

  // The open file has changes that are not saved: what to say of it when
  // Windows is about to shut down, or nothing.
  std::wstring unsaved_;

  // Being moved or sized by hand, which ends with one message.
  bool held_ = false;

  // What the full screen goes back to.
  bool full_ = false;
  LONG_PTR style_ = 0;
  WINDOWPLACEMENT before_{};
};

#endif  // RUNNER_DESKTOP_H_
