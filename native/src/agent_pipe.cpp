// How a helper and a window meet on Windows (agent.h): through named pipes
// that only the same Windows user can open, and only from this machine.
//
// A pipe exists exactly as long as its window does. Named pipes are visible
// across Windows sessions, so a helper started in session 0 finds a window on
// the desktop without listing processes or reading command lines.
#include <windows.h>
#include <sddl.h>
#include <shlobj.h>
#include <tlhelp32.h>

#include "agent.h"

#include <cwctype>
#include <thread>

namespace palimpsest::agent {
namespace {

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

// The names of the pipes of a kind ("agent" or "window"), up to the process
// that serves them.
std::wstring prefix(const char* kind) {
  return L"palimpsest-" + std::wstring(kind, kind + std::strlen(kind)) + L"-" + userSid() + L"-";
}
std::wstring pipeName(const char* kind, DWORD pid) {
  return L"\\\\.\\pipe\\" + prefix(kind) + std::to_wstring(pid);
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

// Seconds since 1970; 0 for a time that is not known.
std::time_t seconds(const FILETIME& time) {
  const auto ticks = (static_cast<unsigned long long>(time.dwHighDateTime) << 32) | time.dwLowDateTime;
  return ticks == 0 ? 0 : static_cast<std::time_t>(ticks / 10000000) - 11644473600;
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

// A worker thread accepts one client at a time and serves it; a second thread
// answers the window pipe.
struct PipeServer : Server {
  std::thread worker, beacon;
  HANDLE pipe = INVALID_HANDLE_VALUE;
  HANDLE windowPipe = INVALID_HANDLE_VALUE;
  HANDLE beaconStop = nullptr;

  bool running() const override { return pipe != INVALID_HANDLE_VALUE; }

  void start() override {
    const DWORD pid = GetCurrentProcessId();
    pipe = securedPipe(pipeName("agent", pid), 65536, 0);
    windowPipe = securedPipe(pipeName("window", pid), 8192, FILE_FLAG_OVERLAPPED);
    beaconStop = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    check(beaconStop != nullptr, "Cannot open the local assistant connection");
    begin();
    worker = std::thread([this] { run(); });
    beacon = std::thread([this] { serveWindow(); });
  }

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
        client = enter(pid);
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
        auto result = ask(client, pid, message);
        if (!result) break;
        size = static_cast<DWORD>(result->size());
        if (size > responseLimit || !transfer(pipe, &size, sizeof(size), true) ||
            !transfer(pipe, result->data(), size, true))
          break;
      }
      DisconnectNamedPipe(pipe);
      std::lock_guard<std::mutex> lock(mutex);
      leave(client);
    }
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
        auto text = describe();
        DWORD size = static_cast<DWORD>(text.size());
        if (overlapped(windowPipe, &size, sizeof(size), true, 2000, beaconStop) == Io::done &&
            overlapped(windowPipe, text.data(), size, true, 2000, beaconStop) == Io::done) {
          char unused = 0;
          // Returns when the reader closes its end.
          overlapped(windowPipe, &unused, 1, false, 2000, beaconStop);
        }
      }
      DisconnectNamedPipe(windowPipe);
    }
  }

  void stop() override {
    halt();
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
    clear();
  }
};

struct PipeClient : Client {
  HANDLE pipe = INVALID_HANDLE_VALUE;

  bool open() const override { return pipe != INVALID_HANDLE_VALUE; }

  bool ended() override {
    DWORD available = 0;
    return !PeekNamedPipe(pipe, nullptr, 0, nullptr, &available, nullptr);
  }

  Met connect(long long pid) override {
    pipe = CreateFileW(pipeName("agent", static_cast<DWORD>(pid)).c_str(),
                       GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING,
                       FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
                       nullptr);
    if (pipe == INVALID_HANDLE_VALUE) {
      const DWORD error = GetLastError();
      return error == ERROR_PIPE_BUSY        ? Met::busy
             : error == ERROR_FILE_NOT_FOUND ? Met::gone
                                             : Met::refused;
    }
    ULONG owner = 0;
    return GetNamedPipeServerProcessId(pipe, &owner) != 0 && owner == static_cast<DWORD>(pid)
               ? Met::open
               : Met::stranger;
  }

  Io transfer(void* buffer, uint32_t bytes, bool write, int ms) override {
    return overlapped(pipe, buffer, bytes, write, static_cast<DWORD>(ms));
  }

  void close() override {
    if (pipe != INVALID_HANDLE_VALUE) CloseHandle(pipe);
    pipe = INVALID_HANDLE_VALUE;
  }
};
}  // namespace

Server& server() {
  static auto* value = new PipeServer();
  return *value;
}

Client& client() {
  static auto* value = new PipeClient();
  return *value;
}

json selfIdentity() {
  static const json value = [] {
    const auto exe = exePath();
    return json{{"pid", GetCurrentProcessId()},
                {"session", sessionOf(GetCurrentProcessId())},
                {"started", iso(seconds(processStart(GetCurrentProcess())))},
                {"exe", utf8(exe)},
                {"build", buildKind(exe)}};
  }();
  return value;
}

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

std::vector<long long> processesServing(const char* kind) {
  const auto start = prefix(kind);
  WIN32_FIND_DATAW item{};
  HANDLE search = FindFirstFileW(L"\\\\.\\pipe\\*", &item);
  std::vector<long long> matches;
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

std::string readWindow(long long pid) {
  const auto name = pipeName("window", static_cast<DWORD>(pid));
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
  check(GetNamedPipeServerProcessId(pipe.value, &owner) != 0 && owner == static_cast<DWORD>(pid),
        "The window pipe's owner is not that window");
  return readDescription([&](void* buffer, uint32_t bytes) {
    return overlapped(pipe.value, buffer, bytes, false, 3000) == Io::done;
  });
}

}  // namespace palimpsest::agent
