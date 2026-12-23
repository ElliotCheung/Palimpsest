// The local assistant connection: `palimpsest.exe --mcp` (the helper, started by
// an assistant host) reaches a Palimpsest window (the server) through a named
// pipe that only the same Windows user can open, and only from this machine.
// One client at a time; one request at a time; a request the app does not
// answer within 30 s fails and is never replayed. The same transport as Folio's and Imprint's agent
// transport.
//
// Each window also serves a small read-only "window" pipe that says who it is
// (process, Windows session, start time, executable, installed or development
// build, whether it is responding, which helper holds its connection, and
// what the app reports: the open document). It is answered here, not by Dart, so
// it answers while the app is busy, and it exists exactly as long as the
// window does. Named pipes are visible across Windows sessions, so a helper
// started in session 0 finds a window on the desktop without listing
// processes or reading command lines.
#include <windows.h>
#include <sddl.h>
#include <shlobj.h>
#include <tlhelp32.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cwctype>
#include <deque>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#include <nlohmann/json.hpp>

namespace {
using json = nlohmann::json;
using steady = std::chrono::steady_clock;
constexpr DWORD requestLimit = 256 * 1024;
constexpr DWORD responseLimit = 16 * 1024 * 1024;
constexpr DWORD describeLimit = 64 * 1024;
// The app polls every 200 ms; a window that has not polled for this long is
// closing or stuck, and a request is answered "not delivered" at once
// instead of after the 30 s timeout.
constexpr auto unresponsiveAfter = std::chrono::seconds(10);

void check(bool ok, const char* message) {
  if (!ok) throw std::runtime_error(message);
}

struct Handle {
  HANDLE value = INVALID_HANDLE_VALUE;
  explicit Handle(HANDLE h = INVALID_HANDLE_VALUE) : value(h) {}
  ~Handle() {
    if (value != INVALID_HANDLE_VALUE && value != nullptr) CloseHandle(value);
  }
  Handle(const Handle&) = delete;
  Handle& operator=(const Handle&) = delete;
};

std::wstring readUserSid() {
  HANDLE raw = nullptr;
  check(OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw) != 0, "Cannot inspect user token");
  Handle token(raw);
  DWORD size = 0;
  GetTokenInformation(token.value, TokenUser, nullptr, 0, &size);
  std::vector<unsigned char> bytes(size);
  check(GetTokenInformation(token.value, TokenUser, bytes.data(), size, &size) != 0,
        "Cannot read user token");
  LPWSTR text = nullptr;
  check(ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER*>(bytes.data())->User.Sid, &text) != 0,
        "Cannot identify current user");
  std::wstring result(text);
  LocalFree(text);
  return result;
}

std::wstring userSid() {
  static const std::wstring value = readUserSid();
  return value;
}

std::wstring prefix() { return L"palimpsest-agent-" + userSid() + L"-"; }
std::wstring windowPrefix() { return L"palimpsest-window-" + userSid() + L"-"; }

std::wstring pipeName(DWORD pid) { return L"\\\\.\\pipe\\" + prefix() + std::to_wstring(pid); }
std::wstring windowPipeName(DWORD pid) {
  return L"\\\\.\\pipe\\" + windowPrefix() + std::to_wstring(pid);
}

std::string utf8(const std::wstring& text) {
  if (text.empty()) return {};
  const int size = WideCharToMultiByte(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                                       nullptr, 0, nullptr, nullptr);
  std::string out(size > 0 ? size : 0, '\0');
  if (size > 0)
    WideCharToMultiByte(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), out.data(), size,
                        nullptr, nullptr);
  return out;
}

std::wstring lower(std::wstring text) {
  for (auto& c : text) c = static_cast<wchar_t>(std::towlower(c));
  return text;
}

std::string iso(const FILETIME& time) {
  SYSTEMTIME utc{};
  if ((time.dwLowDateTime == 0 && time.dwHighDateTime == 0) || !FileTimeToSystemTime(&time, &utc))
    return {};
  char text[32] = {};
  sprintf_s(text, "%04u-%02u-%02uT%02u:%02u:%02uZ", utc.wYear, utc.wMonth, utc.wDay, utc.wHour,
            utc.wMinute, utc.wSecond);
  return text;
}

FILETIME now() {
  FILETIME time{};
  GetSystemTimeAsFileTime(&time);
  return time;
}

FILETIME processStart(HANDLE process) {
  FILETIME created{}, exited{}, kernel{}, user{};
  if (!GetProcessTimes(process, &created, &exited, &kernel, &user)) return FILETIME{};
  return created;
}

std::wstring exePath() {
  std::wstring path(512, L'\0');
  while (true) {
    const DWORD length = GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size()));
    if (length == 0) return {};
    if (length < path.size()) {
      path.resize(length);
      return path;
    }
    if (path.size() >= 32768) return {};
    path.resize(path.size() * 2);
  }
}

bool under(const std::wstring& path, REFKNOWNFOLDERID folder) {
  PWSTR raw = nullptr;
  if (FAILED(SHGetKnownFolderPath(folder, KF_FLAG_DEFAULT, nullptr, &raw))) return false;
  std::wstring root = lower(raw);
  CoTaskMemFree(raw);
  if (root.empty()) return false;
  if (root.back() != L'\\') root += L'\\';
  return lower(path).rfind(root, 0) == 0;
}

// Installed: under %LOCALAPPDATA%\Programs (the per-user installer) or
// Program Files. Anything else (dist\Build-<stamp>, a build folder) is a
// development build.
std::string buildKind(const std::wstring& exe) {
  return under(exe, FOLDERID_UserProgramFiles) || under(exe, FOLDERID_ProgramFiles) ? "installed"
                                                                                    : "dev";
}

DWORD sessionOf(DWORD pid) {
  DWORD session = 0;
  return ProcessIdToSessionId(pid, &session) ? session : 0;
}

// This process: what a helper or a window says about itself.
json selfIdentity() {
  static const json value = [] {
    const auto exe = exePath();
    return json{{"pid", GetCurrentProcessId()},
                {"session", sessionOf(GetCurrentProcessId())},
                {"started", iso(processStart(GetCurrentProcess()))},
                {"exe", utf8(exe)},
                {"build", buildKind(exe)}};
  }();
  return value;
}

// The process that started this helper (the assistant host): its pid and
// executable name only, never its command line.
json hostIdentity() {
  Handle snapshot(CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0));
  if (snapshot.value == INVALID_HANDLE_VALUE) return nullptr;
  PROCESSENTRY32W entry{};
  entry.dwSize = sizeof(entry);
  DWORD parent = 0;
  std::vector<PROCESSENTRY32W> all;
  for (BOOL more = Process32FirstW(snapshot.value, &entry); more;
       more = Process32NextW(snapshot.value, &entry)) {
    all.push_back(entry);
    if (entry.th32ProcessID == GetCurrentProcessId()) parent = entry.th32ParentProcessID;
  }
  if (parent == 0) return nullptr;
  for (const auto& item : all) {
    if (item.th32ProcessID != parent) continue;
    // A parent pid can be reused after the parent exits: a process that
    // started after this helper cannot be its host.
    Handle process(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, parent));
    if (process.value != nullptr && process.value != INVALID_HANDLE_VALUE) {
      const auto theirs = processStart(process.value);
      const auto mine = processStart(GetCurrentProcess());
      if (CompareFileTime(&theirs, &mine) > 0) return nullptr;
    }
    return json{{"pid", parent}, {"name", utf8(item.szExeFile)}};
  }
  return json{{"pid", parent}};
}

template <class F> char* answer(F operation) {
  json result;
  try {
    result = operation();
  } catch (const std::exception& error) {
    result = {{"ok", false}, {"error", error.what()}};
  } catch (...) {
    result = {{"ok", false}, {"error", "Unknown assistant connection error"}};
  }
  const auto text = result.dump(-1, ' ', false, json::error_handler_t::replace);
  auto* out = static_cast<char*>(std::malloc(text.size() + 1));
  std::memcpy(out, text.c_str(), text.size() + 1);
  return out;
}

json parse(const char* input) {
  check(input != nullptr && std::strlen(input) <= responseLimit, "Invalid assistant connection input");
  return json::parse(input);
}

bool transfer(HANDLE pipe, void* buffer, DWORD bytes, bool write) {
  auto* next = static_cast<unsigned char*>(buffer);
  while (bytes) {
    DWORD done = 0;
    const bool ok = write ? WriteFile(pipe, next, bytes, &done, nullptr) != 0
                          : ReadFile(pipe, next, bytes, &done, nullptr) != 0;
    if (!ok || !done) return false;
    next += done;
    bytes -= done;
  }
  return true;
}

enum class Io { done, ended, timedOut, stopped };

// Overlapped transfer of all [bytes], waiting at most [ms] (and for [stop],
// when given).
Io overlapped(HANDLE pipe, void* buffer, DWORD bytes, bool write, DWORD ms,
              HANDLE stop = nullptr) {
  auto* next = static_cast<unsigned char*>(buffer);
  while (bytes) {
    Handle event(CreateEventW(nullptr, TRUE, FALSE, nullptr));
    if (event.value == nullptr) return Io::ended;
    OVERLAPPED operation{};
    operation.hEvent = event.value;
    DWORD done = 0;
    const bool started = write ? WriteFile(pipe, next, bytes, &done, &operation) != 0
                               : ReadFile(pipe, next, bytes, &done, &operation) != 0;
    if (!started) {
      if (GetLastError() != ERROR_IO_PENDING) return Io::ended;
      HANDLE waits[2] = {event.value, stop};
      const DWORD woke = WaitForMultipleObjects(stop ? 2 : 1, waits, FALSE, ms);
      if (woke != WAIT_OBJECT_0) {
        CancelIoEx(pipe, &operation);
        GetOverlappedResult(pipe, &operation, &done, TRUE);
        return woke == WAIT_OBJECT_0 + 1 ? Io::stopped : Io::timedOut;
      }
      if (!GetOverlappedResult(pipe, &operation, &done, FALSE)) return Io::ended;
    }
    if (done == 0) return Io::ended;
    next += done;
    bytes -= done;
  }
  return Io::done;
}

HANDLE securedPipe(const std::wstring& name, DWORD buffer, DWORD flags) {
  const auto descriptor = L"D:P(A;;GA;;;" + userSid() + L")";
  PSECURITY_DESCRIPTOR security = nullptr;
  check(ConvertStringSecurityDescriptorToSecurityDescriptorW(descriptor.c_str(), SDDL_REVISION_1,
                                                             &security, nullptr) != 0,
        "Cannot secure the assistant connection");
  SECURITY_ATTRIBUTES attributes{sizeof(SECURITY_ATTRIBUTES), security, FALSE};
  const HANDLE out = CreateNamedPipeW(
      name.c_str(), PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE | flags,
      PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, buffer,
      buffer, 0, &attributes);
  LocalFree(security);
  check(out != INVALID_HANDLE_VALUE, "Cannot open the local assistant connection");
  return out;
}

// The app side: a worker thread accepts one client at a time and turns each
// request into an event the app polls for, then waits for its reply. A
// second thread answers the window pipe.
struct Server {
  std::mutex control, mutex;
  std::condition_variable wake;
  std::thread worker, beacon;
  std::atomic<bool> stopping{false};
  HANDLE pipe = INVALID_HANDLE_VALUE;
  HANDLE windowPipe = INVALID_HANDLE_VALUE;
  HANDLE beaconStop = nullptr;
  std::deque<json> events;
  unsigned long long serial = 0, clientSerial = 0, waiting = 0;
  std::string response;
  bool replied = false;
  // What the window pipe reports (guarded by mutex).
  json description = json::object();
  DWORD holder = 0;
  FILETIME holderSince{}, lastRequest{};
  steady::time_point lastPoll = steady::now();

  // How many events have been queued, ever, and the signal that one was:
  // palimpsest_agent_wait sleeps on it, so the app need not ask again and again.
  unsigned long long arrived = 0;
  std::condition_variable arrival;

  void event(json value) {
    // A misbehaving local peer cannot grow an unbounded queue.
    if (events.size() >= 64) events.pop_front();
    events.push_back(std::move(value));
    ++arrived;
    arrival.notify_all();
  }

  bool responsive() const { return steady::now() - lastPoll < unresponsiveAfter; }

  void run() {
    while (!stopping) {
      const bool connected =
          ConnectNamedPipe(pipe, nullptr) != 0 || GetLastError() == ERROR_PIPE_CONNECTED;
      if (!connected) {
        if (stopping) break;
        DisconnectNamedPipe(pipe);
        continue;
      }
      unsigned long long client;
      ULONG pid = 0;
      GetNamedPipeClientProcessId(pipe, &pid);
      {
        std::lock_guard<std::mutex> lock(mutex);
        client = ++clientSerial;
        holder = pid;
        holderSince = now();
        lastRequest = FILETIME{};
      }
      while (!stopping) {
        DWORD size = 0;
        if (!transfer(pipe, &size, sizeof(size), false) || size == 0 || size > requestLimit) break;
        std::string message(size, '\0');
        if (!transfer(pipe, message.data(), size, false)) break;
        // Malformed bytes end the connection rather than being "repaired"
        // into a different, apparently valid request.
        if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, message.data(),
                                 static_cast<int>(size), nullptr, 0))
          break;
        std::string result;
        {
          std::unique_lock<std::mutex> lock(mutex);
          lastRequest = now();
          if (!responsive()) {
            // Closing or stuck: say so now, and do not hand the request to
            // an app that may wake up later.
            result = json{{"ok", false},
                          {"notDelivered", true},
                          {"error",
                           "This Palimpsest window is not responding (it may be closing or busy). "
                           "Nothing was sent to it."}}
                         .dump();
          } else {
            waiting = ++serial;
            replied = false;
            response.clear();
            event({{"kind", "request"},
                   {"client", client},
                   {"pid", pid},
                   {"id", waiting},
                   {"message", message}});
            const bool ready =
                wake.wait_for(lock, std::chrono::seconds(30), [&] { return stopping || replied; });
            if (!ready || stopping) {
              waiting = 0;
              break;
            }
            result = std::move(response);
            waiting = 0;
          }
        }
        size = static_cast<DWORD>(result.size());
        if (size > responseLimit || !transfer(pipe, &size, sizeof(size), true) ||
            !transfer(pipe, result.data(), size, true))
          break;
      }
      DisconnectNamedPipe(pipe);
      {
        std::lock_guard<std::mutex> lock(mutex);
        holder = 0;
        event({{"kind", "disconnected"}, {"client", client}});
      }
    }
  }

  std::string describe() {
    json value = selfIdentity();
    value["app"] = "palimpsest";
    value["id"] = GetCurrentProcessId();
    std::lock_guard<std::mutex> lock(mutex);
    value["responsive"] = responsive();
    value["holder"] = holder == 0 ? json(nullptr)
                                  : json{{"helper", holder},
                                         {"since", iso(holderSince)},
                                         {"lastRequest", iso(lastRequest)}};
    value["window"] = description;
    return value.dump(-1, ' ', false, json::error_handler_t::replace);
  }

  // One reader at a time: connect, write the description, wait (briefly)
  // for the reader to close, disconnect.
  void serveWindow() {
    while (!stopping) {
      Handle event(CreateEventW(nullptr, TRUE, FALSE, nullptr));
      if (event.value == nullptr) return;
      OVERLAPPED operation{};
      operation.hEvent = event.value;
      DWORD done = 0;
      bool connected = ConnectNamedPipe(windowPipe, &operation) != 0;
      if (!connected) {
        const DWORD error = GetLastError();
        if (error == ERROR_PIPE_CONNECTED) {
          connected = true;
        } else if (error == ERROR_IO_PENDING) {
          HANDLE waits[2] = {event.value, beaconStop};
          if (WaitForMultipleObjects(2, waits, FALSE, INFINITE) != WAIT_OBJECT_0) {
            CancelIoEx(windowPipe, &operation);
            GetOverlappedResult(windowPipe, &operation, &done, TRUE);
            return;
          }
          connected = GetOverlappedResult(windowPipe, &operation, &done, FALSE) != 0;
        }
      }
      if (connected) {
        const auto text = describe();
        DWORD size = static_cast<DWORD>(text.size());
        if (overlapped(windowPipe, &size, sizeof(size), true, 2000, beaconStop) == Io::done &&
            overlapped(windowPipe, const_cast<char*>(text.data()), size, true, 2000,
                       beaconStop) == Io::done) {
          char unused = 0;
          // Returns when the reader closes its end.
          overlapped(windowPipe, &unused, 1, false, 2000, beaconStop);
        }
      }
      DisconnectNamedPipe(windowPipe);
    }
  }

  void stop() {
    {
      // Under the lock, so a waiter cannot miss it between its check and
      // its sleep.
      std::lock_guard<std::mutex> lock(mutex);
      stopping = true;
    }
    wake.notify_all();
    arrival.notify_all();
    if (beaconStop != nullptr) SetEvent(beaconStop);
    if (beacon.joinable()) beacon.join();
    if (worker.joinable()) {
      // Wakes a blocking ConnectNamedPipe/ReadFile/WriteFile.
      do {
        CancelSynchronousIo(worker.native_handle());
      } while (WaitForSingleObject(worker.native_handle(), 20) == WAIT_TIMEOUT);
      worker.join();
    }
    for (HANDLE* h : {&pipe, &windowPipe}) {
      if (*h != INVALID_HANDLE_VALUE) {
        CloseHandle(*h);
        *h = INVALID_HANDLE_VALUE;
      }
    }
    if (beaconStop != nullptr) {
      CloseHandle(beaconStop);
      beaconStop = nullptr;
    }
    std::lock_guard<std::mutex> lock(mutex);
    waiting = 0;
    holder = 0;
    events.clear();
    response.clear();
    replied = false;
  }
};

// Process lifetime: no joining threads from a DLL loader-lock destructor.
Server& server() {
  static auto* value = new Server();
  return *value;
}

// The `--mcp` side: one connection to a window, opened on first use.
struct Client {
  std::mutex mutex;
  HANDLE pipe = INVALID_HANDLE_VALUE;
  DWORD instance = 0;
  void close() {
    if (pipe != INVALID_HANDLE_VALUE) CloseHandle(pipe);
    pipe = INVALID_HANDLE_VALUE;
  }
};

Client& client() {
  static auto* value = new Client();
  return *value;
}

constexpr const char* notOpen =
    "Palimpsest is not open, or assistant connections are off in Palimpsest's Settings > Assistants.";

// Process ids of the pipes whose names start with [start].
std::vector<DWORD> pipesStarting(const std::wstring& start) {
  WIN32_FIND_DATAW item{};
  HANDLE search = FindFirstFileW(L"\\\\.\\pipe\\*", &item);
  std::vector<DWORD> matches;
  if (search == INVALID_HANDLE_VALUE) return matches;
  do {
    const std::wstring name(item.cFileName);
    if (name.compare(0, start.size(), start) != 0) continue;
    const auto tail = name.substr(start.size());
    if (tail.empty() || tail.size() > 10 ||
        tail.find_first_not_of(L"0123456789") != std::wstring::npos)
      continue;
    try {
      matches.push_back(std::stoul(tail));
    } catch (...) {
    }
  } while (FindNextFileW(search, &item));
  FindClose(search);
  return matches;
}

// Only for `--instance`-less diagnostics: the one window, or a refusal.
DWORD discover() {
  const auto matches = pipesStarting(prefix());
  check(matches.size() == 1,
        matches.empty() ? notOpen
                        : "Several Palimpsest windows are open. Call palimpsest_windows and choose one.");
  return matches.front();
}

// What window [pid] says about itself.
json readWindow(DWORD pid) {
  const auto name = windowPipeName(pid);
  HANDLE raw = INVALID_HANDLE_VALUE;
  for (int attempt = 0; attempt < 3 && raw == INVALID_HANDLE_VALUE; ++attempt) {
    raw = CreateFileW(name.c_str(), GENERIC_READ, 0, nullptr, OPEN_EXISTING,
                      FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
                      nullptr);
    if (raw == INVALID_HANDLE_VALUE) {
      check(GetLastError() == ERROR_PIPE_BUSY, "The window closed");
      WaitNamedPipeW(name.c_str(), 1000);
    }
  }
  check(raw != INVALID_HANDLE_VALUE, "The window did not answer");
  Handle pipe(raw);
  ULONG owner = 0;
  check(GetNamedPipeServerProcessId(pipe.value, &owner) != 0 && owner == pid,
        "The window pipe's owner is not that window");
  DWORD size = 0;
  check(overlapped(pipe.value, &size, sizeof(size), false, 3000) == Io::done && size != 0 &&
            size <= describeLimit,
        "The window did not answer");
  std::string text(size, '\0');
  check(overlapped(pipe.value, text.data(), size, false, 3000) == Io::done,
        "The window did not answer");
  auto value = json::parse(text);
  check(value.is_object() && value.value("id", DWORD{0}) == pid, "The window answered wrongly");
  return value;
}

json failedExchange(Client& c, const char* reason, const char* delivered, const std::string& error) {
  c.close();
  return json{{"ok", true},
              {"failed", {{"reason", reason}, {"delivered", delivered}, {"error", error}}}};
}
}  // namespace

extern "C" __declspec(dllexport) char* palimpsest_agent_start(const char*) {
  return answer([] {
    auto& s = server();
    std::lock_guard<std::mutex> control(s.control);
    if (s.pipe == INVALID_HANDLE_VALUE) {
      s.pipe = securedPipe(pipeName(GetCurrentProcessId()), 65536, 0);
      try {
        s.windowPipe =
            securedPipe(windowPipeName(GetCurrentProcessId()), 8192, FILE_FLAG_OVERLAPPED);
        s.beaconStop = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        check(s.beaconStop != nullptr, "Cannot open the local assistant connection");
        s.stopping = false;
        {
          std::lock_guard<std::mutex> lock(s.mutex);
          s.lastPoll = steady::now();
        }
        s.worker = std::thread([&s] { s.run(); });
        s.beacon = std::thread([&s] { s.serveWindow(); });
      } catch (...) {
        s.stop();
        throw;
      }
    }
    return json{{"ok", true}, {"instance", GetCurrentProcessId()}};
  });
}

extern "C" __declspec(dllexport) char* palimpsest_agent_stop(const char*) {
  return answer([] {
    auto& s = server();
    std::lock_guard<std::mutex> control(s.control);
    s.stop();
    return json{{"ok", true}};
  });
}

// What the window pipe reports from the app: `{window: {...}}`.
extern "C" __declspec(dllexport) char* palimpsest_agent_describe(const char* input) {
  return answer([&] {
    const auto value = parse(input);
    const auto& window = value.at("window");
    check(window.is_object() && window.dump().size() <= describeLimit / 2,
          "Invalid window description");
    auto& s = server();
    std::lock_guard<std::mutex> lock(s.mutex);
    s.description = window;
    return json{{"ok", true}};
  });
}

extern "C" __declspec(dllexport) char* palimpsest_agent_poll(const char*) {
  return answer([] {
    auto& s = server();
    std::lock_guard<std::mutex> lock(s.mutex);
    s.lastPoll = steady::now();
    json result = json::array();
    while (!s.events.empty()) {
      auto event = std::move(s.events.front());
      s.events.pop_front();
      // A request that already timed out is not dispatched late.
      if (event.value("kind", "") == "request" &&
          (s.waiting == 0 || event.at("id").get<unsigned long long>() != s.waiting))
        continue;
      result.push_back(std::move(event));
    }
    return json{{"ok", true}, {"events", result}};
  });
}

// Sleeps until an event has been queued since the caller last looked
// (`seen`, the count it was given before), the connection is stopped, or
// `ms` have passed. It takes nothing from the queue and is not the window
// answering (palimpsest_agent_poll is both): the app calls it on a thread of its
// own and polls when it returns with a new count.
extern "C" __declspec(dllexport) char* palimpsest_agent_wait(const char* input) {
  return answer([&] {
    const auto value = parse(input);
    const auto seen = value.value("seen", 0ULL);
    auto ms = value.value("ms", 500);
    if (ms < 1) ms = 1;
    if (ms > 5000) ms = 5000;
    auto& s = server();
    std::unique_lock<std::mutex> lock(s.mutex);
    s.arrival.wait_for(lock, std::chrono::milliseconds(ms),
                       [&] { return s.stopping || s.arrived != seen; });
    return json{{"ok", true}, {"arrived", s.arrived}, {"stopped", s.stopping.load()}};
  });
}

extern "C" __declspec(dllexport) char* palimpsest_agent_reply(const char* input) {
  return answer([&] {
    const auto value = parse(input);
    const auto response = value.at("response").dump(-1, ' ', false, json::error_handler_t::replace);
    check(response.size() <= responseLimit, "Reply is too large");
    auto& s = server();
    std::lock_guard<std::mutex> lock(s.mutex);
    check(s.waiting != 0 && value.at("id").get<unsigned long long>() == s.waiting && !s.replied &&
              !s.stopping,
          "The request expired or the assistant disconnected; the reply was not sent");
    s.response = response;
    s.replied = true;
    s.wake.notify_all();
    return json{{"ok", true}};
  });
}

// The helper: every open Palimpsest window of this user, in any Windows session,
// and who this helper is. Windows that close while being asked are left out.
extern "C" __declspec(dllexport) char* palimpsest_agent_windows(const char*) {
  return answer([] {
    json windows = json::array();
    for (const DWORD pid : pipesStarting(windowPrefix())) {
      try {
        windows.push_back(readWindow(pid));
      } catch (...) {
      }
    }
    auto self = selfIdentity();
    self["host"] = hostIdentity();
    return json{{"ok", true}, {"windows", windows}, {"self", self}};
  });
}

// One request to window `instance` (0: the only one). Always ok unless the
// input is invalid: `{response, fresh}` or `{failed: {reason, delivered,
// error}}`. reason is gone (the window closed), busy (another helper holds
// it), refused, timeout or ended; delivered is "no" when the window cannot
// have received the request, "unknown" otherwise.
extern "C" __declspec(dllexport) char* palimpsest_agent_exchange(const char* input) {
  return answer([&] {
    const auto value = parse(input);
    const auto message = value.at("message").dump();
    check(message.size() <= requestLimit, "Request is too large");
    auto& c = client();
    std::lock_guard<std::mutex> lock(c.mutex);
    const auto requested = value.value("instance", DWORD{0});
    if (c.pipe != INVALID_HANDLE_VALUE && requested != 0 && c.instance != requested) c.close();
    if (c.pipe != INVALID_HANDLE_VALUE) {
      // A window that closed (or restarted) leaves a broken pipe: find out
      // before sending anything.
      DWORD available = 0;
      if (!PeekNamedPipe(c.pipe, nullptr, 0, nullptr, &available, nullptr))
        return failedExchange(c, "gone", "no", "The Palimpsest window this connection used has closed.");
    }
    bool fresh = false;
    if (c.pipe == INVALID_HANDLE_VALUE) {
      const DWORD instance = requested == 0 ? discover() : requested;
      c.pipe = CreateFileW(pipeName(instance).c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                           OPEN_EXISTING,
                           FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
                           nullptr);
      if (c.pipe == INVALID_HANDLE_VALUE) {
        const DWORD error = GetLastError();
        if (error == ERROR_PIPE_BUSY)
          return failedExchange(
              c, "busy", "no",
              "Another assistant holds this Palimpsest window's connection (one at a time). "
              "palimpsest_windows shows which helper. Ask the person to click Disconnect under "
              "Settings > Assistants in Palimpsest. Do not end other processes yourself.");
        if (error == ERROR_FILE_NOT_FOUND)
          return failedExchange(c, "gone", "no",
                                "That Palimpsest window is not open any more, or its assistant "
                                "connections were turned off.");
        return failedExchange(c, "refused", "no", "Cannot connect to the Palimpsest window.");
      }
      ULONG owner = 0;
      if (GetNamedPipeServerProcessId(c.pipe, &owner) == 0 || owner != instance)
        return failedExchange(c, "refused", "no", "The connection's owner is not the Palimpsest window.");
      c.instance = instance;
      fresh = true;
    }
    // The window acts on a request only once it has read all of it, so a
    // request that could not be written was not delivered.
    DWORD size = static_cast<DWORD>(message.size());
    if (overlapped(c.pipe, &size, sizeof(size), true, 35000) != Io::done ||
        overlapped(c.pipe, const_cast<char*>(message.data()), size, true, 35000) != Io::done)
      return failedExchange(c, "gone", "no", "The connection to Palimpsest ended before the request was sent.");
    const auto read = overlapped(c.pipe, &size, sizeof(size), false, 35000);
    if (read == Io::timedOut)
      return failedExchange(c, "timeout", "unknown",
                            "Palimpsest did not answer in time. The document may have changed; read it "
                            "again. No request was retried.");
    if (read != Io::done)
      return failedExchange(c, "ended", "unknown",
                            "The connection to Palimpsest ended while it handled the request. Check "
                            "the document before retrying; no request was retried.");
    if (size == 0 || size > responseLimit)
      return failedExchange(c, "ended", "unknown", "Palimpsest sent an invalid reply.");
    std::string response(size, '\0');
    if (overlapped(c.pipe, response.data(), size, false, 35000) != Io::done)
      return failedExchange(c, "ended", "unknown",
                            "The connection to Palimpsest ended while it answered. Check the document "
                            "before retrying; no request was retried.");
    return json{{"ok", true},
                {"response", json::parse(response)},
                {"instance", c.instance},
                {"fresh", fresh}};
  });
}

extern "C" __declspec(dllexport) char* palimpsest_agent_disconnect(const char*) {
  return answer([] {
    auto& c = client();
    std::lock_guard<std::mutex> lock(c.mutex);
    c.close();
    return json{{"ok", true}};
  });
}
