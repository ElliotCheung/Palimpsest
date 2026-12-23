// The local assistant connection on Linux and macOS: the twin of
// agent_pipe.cpp, with Unix sockets where Windows has named pipes. It
// exports the same nine calls and answers the same JSON, so nothing above
// it knows which one it is talking to.
//
// `palimpsest --mcp` (the helper, started by an assistant host) reaches a
// Palimpsest window (the server) through a socket in a folder that only
// this user can enter, and the server also checks who connected. One
// client at a time; one request at a time; a request the app does not
// answer within 30 s fails and is never replayed.
//
// Each window also serves a small read-only "window" socket that says who
// it is (process, start time, executable, installed or development build,
// whether it is responding, which helper holds its connection, and what
// the app reports: the open document). It is answered here, not by Dart,
// so it answers while the app is busy.
//
// Where a named pipe refuses a second client by itself, a socket would
// queue it. So the server greets every connection with one byte: 'O' (you
// hold the connection) or 'B' (another helper does), and closes after 'B'.
#include <dirent.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>
#ifdef __APPLE__
#include <libproc.h>
#include <mach-o/dyld.h>
#include <sys/param.h>
#include <sys/sysctl.h>
#include <sys/ucred.h>
#endif
#include <atomic>
#include <cerrno>
#include <chrono>
#include <climits>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <deque>
#include <fstream>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#include <nlohmann/json.hpp>

#define PALIMPSEST_AGENT_API extern "C" __attribute__((visibility("default")))

namespace {
using json = nlohmann::json;
using steady = std::chrono::steady_clock;
constexpr uint32_t requestLimit = 256 * 1024;
constexpr uint32_t responseLimit = 16 * 1024 * 1024;
constexpr uint32_t describeLimit = 64 * 1024;
// The app polls every 200 ms; a window that has not polled for this long is
// closing or stuck, and a request is answered "not delivered" at once
// instead of after the 30 s timeout.
constexpr auto unresponsiveAfter = std::chrono::seconds(10);

void check(bool ok, const char* message) {
  if (!ok) throw std::runtime_error(message);
}

struct Fd {
  int value = -1;
  explicit Fd(int fd = -1) : value(fd) {}
  ~Fd() {
    if (value >= 0) ::close(value);
  }
  Fd(const Fd&) = delete;
  Fd& operator=(const Fd&) = delete;
  int release() {
    const int out = value;
    value = -1;
    return out;
  }
};

// The folder the sockets live in: this user's own, mode 0700. Anything
// else found there (another owner, a link, a looser mode) is refused.
std::string runtimeDir() {
  std::string dir;
  if (const char* named = std::getenv("PALIMPSEST_RUNTIME_DIR"); named && *named) {
    dir = named;
  } else {
#ifdef __APPLE__
    char temp[PATH_MAX] = {};
    if (confstr(_CS_DARWIN_USER_TEMP_DIR, temp, sizeof(temp)) > 0 && temp[0]) {
      dir = temp;
      if (dir.back() != '/') dir += '/';
      dir += "palimpsest";
    }
#else
    if (const char* runtime = std::getenv("XDG_RUNTIME_DIR"); runtime && runtime[0] == '/')
      dir = std::string(runtime) + "/palimpsest";
#endif
    if (dir.empty()) dir = "/tmp/palimpsest-" + std::to_string(geteuid());
  }
  if (mkdir(dir.c_str(), 0700) != 0) check(errno == EEXIST, "Cannot make the assistant connection's folder");
  struct stat info {};
  check(lstat(dir.c_str(), &info) == 0 && S_ISDIR(info.st_mode) && info.st_uid == geteuid() &&
            (info.st_mode & 077) == 0,
        "The assistant connection's folder is not this user's own");
  return dir;
}

std::string socketPath(const char* kind, long pid) {
  return runtimeDir() + "/" + kind + "-" + std::to_string(pid) + ".sock";
}

std::string iso(std::time_t time) {
  if (time <= 0) return {};
  std::tm utc{};
  gmtime_r(&time, &utc);
  char text[32] = {};
  std::strftime(text, sizeof(text), "%Y-%m-%dT%H:%M:%SZ", &utc);
  return text;
}

// When process [pid] started, in seconds since 1970; 0 when it cannot be
// told.
double processStart(pid_t pid) {
#ifdef __APPLE__
  int query[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
  struct kinfo_proc info {};
  size_t size = sizeof(info);
  if (sysctl(query, 4, &info, &size, nullptr, 0) != 0 || size == 0) return 0;
  return static_cast<double>(info.kp_proc.p_starttime.tv_sec) +
         info.kp_proc.p_starttime.tv_usec / 1e6;
#else
  std::ifstream stat("/proc/" + std::to_string(pid) + "/stat");
  std::string line;
  if (!std::getline(stat, line)) return 0;
  // The name (field 2) may hold spaces and brackets: count from the last ')'.
  const auto close = line.rfind(')');
  if (close == std::string::npos) return 0;
  std::istringstream rest(line.substr(close + 1));
  std::string field;
  unsigned long long ticks = 0;
  // Field 3 is the first here; the start time is field 22.
  for (int index = 3; index <= 22; ++index) {
    if (!(rest >> field)) return 0;
    if (index == 22) ticks = std::strtoull(field.c_str(), nullptr, 10);
  }
  std::ifstream boot("/proc/stat");
  unsigned long long since = 0;
  while (std::getline(boot, line))
    if (line.rfind("btime ", 0) == 0) since = std::strtoull(line.c_str() + 6, nullptr, 10);
  const long perSecond = sysconf(_SC_CLK_TCK);
  if (since == 0 || perSecond <= 0) return 0;
  return static_cast<double>(since) + static_cast<double>(ticks) / perSecond;
#endif
}

// This process's program, as a window would name it: the helper is
// `palimpsest-mcp` beside `palimpsest` (the window hands `--mcp` over to
// it), and a helper has to recognise the windows of its own build.
std::string rawExePath();
std::string exePath() {
  auto path = rawExePath();
  const std::string helper = "-mcp";
  if (path.size() > helper.size() &&
      path.compare(path.size() - helper.size(), helper.size(), helper) == 0)
    path.resize(path.size() - helper.size());
  return path;
}

std::string rawExePath() {
#ifdef __APPLE__
  char raw[PATH_MAX * 2] = {};
  uint32_t size = sizeof(raw);
  if (_NSGetExecutablePath(raw, &size) != 0) return {};
  char real[PATH_MAX] = {};
  return realpath(raw, real) ? std::string(real) : std::string(raw);
#else
  char path[PATH_MAX] = {};
  const ssize_t length = readlink("/proc/self/exe", path, sizeof(path) - 1);
  return length > 0 ? std::string(path, static_cast<size_t>(length)) : std::string();
#endif
}

std::string processName(pid_t pid) {
#ifdef __APPLE__
  char name[2 * MAXCOMLEN + 1] = {};
  return proc_name(pid, name, sizeof(name)) > 0 ? std::string(name) : std::string();
#else
  std::ifstream comm("/proc/" + std::to_string(pid) + "/comm");
  std::string name;
  std::getline(comm, name);
  return name;
#endif
}

bool startsWith(const std::string& text, const std::string& prefix) {
  return !prefix.empty() && text.compare(0, prefix.size(), prefix) == 0;
}

// Installed: where a package or a person puts an app. Anything else (a
// build folder, an unpacked archive) is a development build.
std::string buildKind(const std::string& exe) {
  const char* home = std::getenv("HOME");
  const std::string own = home && *home ? std::string(home) : std::string();
  for (const char* root : {"/usr/", "/opt/", "/Applications/"})
    if (startsWith(exe, root)) return "installed";
  if (!own.empty() && (startsWith(exe, own + "/Applications/") || startsWith(exe, own + "/.local/")))
    return "installed";
  return "dev";
}

// This process: what a helper or a window says about itself. There is no
// Windows session here, so `session` is always 0.
json selfIdentity() {
  static const json value = [] {
    const auto exe = exePath();
    return json{{"pid", static_cast<long>(getpid())},
                {"session", 0},
                {"started", iso(static_cast<std::time_t>(processStart(getpid())))},
                {"exe", exe},
                {"build", buildKind(exe)}};
  }();
  return value;
}

// The process that started this helper (the assistant host): its pid and
// name only, never its command line.
json hostIdentity() {
  const pid_t parent = getppid();
  if (parent <= 1) return nullptr;
  // A parent pid can be reused after the parent exits: a process that
  // started after this helper cannot be its host.
  const double theirs = processStart(parent), mine = processStart(getpid());
  if (theirs > 0 && mine > 0 && theirs > mine + 1) return nullptr;
  const auto name = processName(parent);
  if (name.empty()) return json{{"pid", static_cast<long>(parent)}};
  return json{{"pid", static_cast<long>(parent)}, {"name", name}};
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

bool validUtf8(const std::string& text) {
  size_t i = 0;
  const auto* s = reinterpret_cast<const unsigned char*>(text.data());
  const size_t n = text.size();
  while (i < n) {
    const unsigned char c = s[i];
    size_t more = 0;
    uint32_t point = 0;
    if (c < 0x80) {
      ++i;
      continue;
    } else if (c >= 0xC2 && c <= 0xDF) {
      more = 1;
      point = c & 0x1F;
    } else if (c >= 0xE0 && c <= 0xEF) {
      more = 2;
      point = c & 0x0F;
    } else if (c >= 0xF0 && c <= 0xF4) {
      more = 3;
      point = c & 0x07;
    } else {
      return false;
    }
    if (i + more >= n) return false;
    for (size_t k = 1; k <= more; ++k) {
      if ((s[i + k] & 0xC0) != 0x80) return false;
      point = (point << 6) | (s[i + k] & 0x3F);
    }
    if ((more == 2 && point < 0x800) || (more == 3 && (point < 0x10000 || point > 0x10FFFF)) ||
        (point >= 0xD800 && point <= 0xDFFF))
      return false;
    i += more + 1;
  }
  return true;
}

enum class Io { done, ended, timedOut, stopped };

// Transfer of all [bytes], waiting at most [ms] for each piece (-1: as
// long as it takes), and for [stop] to become readable, when given.
Io transfer(int fd, void* buffer, size_t bytes, bool write, int ms, int stop = -1) {
  auto* next = static_cast<unsigned char*>(buffer);
  while (bytes) {
    struct pollfd waits[2] = {{fd, static_cast<short>(write ? POLLOUT : POLLIN), 0},
                              {stop, POLLIN, 0}};
    const int woke = poll(waits, stop >= 0 ? 2 : 1, ms);
    if (woke < 0) {
      if (errno == EINTR) continue;
      return Io::ended;
    }
    if (woke == 0) return Io::timedOut;
    if (stop >= 0 && waits[1].revents) return Io::stopped;
#ifdef MSG_NOSIGNAL
    const int flags = MSG_NOSIGNAL;
#else
    const int flags = 0;
#endif
    const ssize_t done = write ? send(fd, next, bytes, flags) : recv(fd, next, bytes, 0);
    if (done < 0 && (errno == EINTR || errno == EAGAIN)) continue;
    if (done <= 0) return Io::ended;
    next += done;
    bytes -= static_cast<size_t>(done);
  }
  return Io::done;
}

void quiet(int fd) {
  fcntl(fd, F_SETFD, FD_CLOEXEC);
#ifdef SO_NOSIGPIPE
  int on = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
#endif
}

// Who is at the other end: their user, and their process where the system
// says (0 when it does not).
bool peer(int fd, uid_t& user, long& process) {
  process = 0;
#ifdef __APPLE__
  gid_t group = 0;
  if (getpeereid(fd, &user, &group) != 0) return false;
  pid_t pid = 0;
  socklen_t size = sizeof(pid);
  if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0) process = pid;
  return true;
#else
  struct ucred credentials {};
  socklen_t size = sizeof(credentials);
  if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &size) != 0) return false;
  user = credentials.uid;
  process = credentials.pid;
  return true;
#endif
}

sockaddr_un address(const std::string& path) {
  sockaddr_un out{};
  out.sun_family = AF_UNIX;
  check(path.size() < sizeof(out.sun_path), "The assistant connection's folder name is too long");
  std::memcpy(out.sun_path, path.c_str(), path.size() + 1);
  return out;
}

int listenOn(const std::string& path) {
  Fd fd(socket(AF_UNIX, SOCK_STREAM, 0));
  check(fd.value >= 0, "Cannot open the local assistant connection");
  quiet(fd.value);
  // This process's own name: nothing else can be listening on it.
  unlink(path.c_str());
  const auto where = address(path);
  check(bind(fd.value, reinterpret_cast<const sockaddr*>(&where), sizeof(where)) == 0 &&
            chmod(path.c_str(), 0600) == 0 && listen(fd.value, 8) == 0,
        "Cannot open the local assistant connection");
  return fd.release();
}

// A connection from this user, or -1.
int acceptOwn(int listener, long& process) {
  Fd fd(accept(listener, nullptr, nullptr));
  if (fd.value < 0) return -1;
  quiet(fd.value);
  uid_t user = 0;
  if (!peer(fd.value, user, process) || user != geteuid()) return -1;
  return fd.release();
}

// The app side: one thread accepts, and greets a second client with "busy";
// one serves the client that holds the connection, turning each request
// into an event the app polls for, then waiting for its reply; one answers
// the window socket.
struct Server {
  std::mutex control, mutex;
  std::condition_variable wake;
  std::thread acceptor, serving, beacon;
  std::atomic<bool> stopping{false};
  int listener = -1, windowListener = -1, stopRead = -1, stopWrite = -1;
  // The client that holds the connection (guarded by mutex).
  int clientFd = -1;
  std::deque<json> events;
  unsigned long long serial = 0, clientSerial = 0, waiting = 0;
  std::string response;
  bool replied = false;
  // What the window socket reports (guarded by mutex).
  json description = json::object();
  long holder = 0;
  std::time_t holderSince = 0, lastRequest = 0;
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

  void accepting() {
    while (!stopping) {
      struct pollfd waits[2] = {{listener, POLLIN, 0}, {stopRead, POLLIN, 0}};
      if (poll(waits, 2, -1) < 0) {
        if (errno == EINTR) continue;
        return;
      }
      if (waits[1].revents || stopping) return;
      long pid = 0;
      const int fd = acceptOwn(listener, pid);
      if (fd < 0) continue;
      unsigned long long client = 0;
      {
        std::lock_guard<std::mutex> lock(mutex);
        if (clientFd < 0) {
          clientFd = fd;
          client = ++clientSerial;
          holder = pid;
          holderSince = std::time(nullptr);
          lastRequest = 0;
        }
      }
      char greeting = client ? 'O' : 'B';
      const bool greeted = transfer(fd, &greeting, 1, true, 2000, stopRead) == Io::done;
      if (!client) {
        ::close(fd);
        continue;
      }
      // The one before has let go of the connection, so it is ending.
      if (serving.joinable()) serving.join();
      serving = std::thread([this, fd, client, pid, greeted] {
        if (greeted) serve(fd, client, pid);
        ::close(fd);
        std::lock_guard<std::mutex> lock(mutex);
        clientFd = -1;
        holder = 0;
        event({{"kind", "disconnected"}, {"client", client}});
      });
    }
  }

  void serve(int fd, unsigned long long client, long pid) {
    while (!stopping) {
      uint32_t size = 0;
      if (transfer(fd, &size, sizeof(size), false, -1, stopRead) != Io::done || size == 0 ||
          size > requestLimit)
        return;
      std::string message(size, '\0');
      if (transfer(fd, message.data(), size, false, 35000, stopRead) != Io::done) return;
      // Malformed bytes end the connection rather than being "repaired"
      // into a different, apparently valid request.
      if (!validUtf8(message)) return;
      std::string result;
      {
        std::unique_lock<std::mutex> lock(mutex);
        lastRequest = std::time(nullptr);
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
            return;
          }
          result = std::move(response);
          waiting = 0;
        }
      }
      if (result.size() > responseLimit) return;
      size = static_cast<uint32_t>(result.size());
      if (transfer(fd, &size, sizeof(size), true, 35000, stopRead) != Io::done ||
          transfer(fd, result.data(), size, true, 35000, stopRead) != Io::done)
        return;
    }
  }

  std::string describe() {
    json value = selfIdentity();
    value["app"] = "palimpsest";
    value["id"] = static_cast<long>(getpid());
    std::lock_guard<std::mutex> lock(mutex);
    value["responsive"] = responsive();
    value["holder"] = holder == 0 ? json(nullptr)
                                  : json{{"helper", holder},
                                         {"since", iso(holderSince)},
                                         {"lastRequest", iso(lastRequest)}};
    value["window"] = description;
    return value.dump(-1, ' ', false, json::error_handler_t::replace);
  }

  // One reader at a time: accept, write the description, wait (briefly)
  // for the reader to close.
  void serveWindow() {
    while (!stopping) {
      struct pollfd waits[2] = {{windowListener, POLLIN, 0}, {stopRead, POLLIN, 0}};
      if (poll(waits, 2, -1) < 0) {
        if (errno == EINTR) continue;
        return;
      }
      if (waits[1].revents || stopping) return;
      long pid = 0;
      Fd reader(acceptOwn(windowListener, pid));
      if (reader.value < 0) continue;
      auto text = describe();
      uint32_t size = static_cast<uint32_t>(text.size());
      if (transfer(reader.value, &size, sizeof(size), true, 2000, stopRead) == Io::done &&
          transfer(reader.value, text.data(), size, true, 2000, stopRead) == Io::done) {
        char unused = 0;
        // Returns when the reader closes its end.
        transfer(reader.value, &unused, 1, false, 2000, stopRead);
      }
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
    if (stopWrite >= 0) {
      char byte = 1;
      // Readable from now on: every poll above wakes, and stays awake.
      (void)!write(stopWrite, &byte, 1);
    }
    if (beacon.joinable()) beacon.join();
    if (acceptor.joinable()) acceptor.join();
    if (serving.joinable()) serving.join();
    const long pid = getpid();
    for (int* fd : {&listener, &windowListener, &stopRead, &stopWrite}) {
      if (*fd >= 0) ::close(*fd);
      *fd = -1;
    }
    try {
      unlink(socketPath("agent", pid).c_str());
      unlink(socketPath("window", pid).c_str());
    } catch (...) {
    }
    std::lock_guard<std::mutex> lock(mutex);
    waiting = 0;
    holder = 0;
    clientFd = -1;
    events.clear();
    response.clear();
    replied = false;
  }
};

// Process lifetime: no joining threads from a library destructor.
Server& server() {
  static auto* value = new Server();
  return *value;
}

// The `--mcp` side: one connection to a window, opened on first use.
struct Client {
  std::mutex mutex;
  int fd = -1;
  long instance = 0;
  void close() {
    if (fd >= 0) ::close(fd);
    fd = -1;
  }
};

Client& client() {
  static auto* value = new Client();
  return *value;
}

constexpr const char* notOpen =
    "Palimpsest is not open, or assistant connections are off in Palimpsest's Settings > Assistants.";

bool alive(long pid) { return kill(static_cast<pid_t>(pid), 0) == 0 || errno == EPERM; }

// Process ids of the sockets of [kind] whose process is still there. What a
// window that crashed left behind is removed on the way.
std::vector<long> socketsOf(const char* kind) {
  std::vector<long> matches;
  const auto dir = runtimeDir();
  DIR* list = opendir(dir.c_str());
  if (list == nullptr) return matches;
  const std::string start = std::string(kind) + "-", end = ".sock";
  while (const dirent* item = readdir(list)) {
    const std::string name(item->d_name);
    if (name.size() <= start.size() + end.size() || name.compare(0, start.size(), start) != 0 ||
        name.compare(name.size() - end.size(), end.size(), end) != 0)
      continue;
    const auto digits = name.substr(start.size(), name.size() - start.size() - end.size());
    if (digits.size() > 10 || digits.find_first_not_of("0123456789") != std::string::npos) continue;
    const long pid = std::strtol(digits.c_str(), nullptr, 10);
    if (pid <= 0) continue;
    if (alive(pid)) {
      matches.push_back(pid);
    } else {
      unlink((dir + "/" + name).c_str());
    }
  }
  closedir(list);
  return matches;
}

// Only for `--instance`-less diagnostics: the one window, or a refusal.
long discover() {
  const auto matches = socketsOf("agent");
  check(matches.size() == 1,
        matches.empty() ? notOpen
                        : "Several Palimpsest windows are open. Call palimpsest_windows and choose one.");
  return matches.front();
}

// A connection to window [pid]'s socket of [kind], checked to be this
// user's and, where the system says, that process's. -1 with [error] set
// to ENOENT, ECONNREFUSED or EPERM otherwise.
int connectTo(const char* kind, long pid, int& error) {
  error = 0;
  Fd fd(socket(AF_UNIX, SOCK_STREAM, 0));
  if (fd.value < 0) {
    error = errno;
    return -1;
  }
  quiet(fd.value);
  const auto where = address(socketPath(kind, pid));
  if (connect(fd.value, reinterpret_cast<const sockaddr*>(&where), sizeof(where)) != 0) {
    error = errno;
    return -1;
  }
  uid_t user = 0;
  long owner = 0;
  if (!peer(fd.value, user, owner) || user != geteuid() || (owner != 0 && owner != pid)) {
    error = EPERM;
    return -1;
  }
  return fd.release();
}

// What window [pid] says about itself.
json readWindow(long pid) {
  int error = 0;
  Fd reader(connectTo("window", pid, error));
  check(reader.value >= 0, error == EPERM ? "The window socket's owner is not that window"
                                          : "The window closed");
  uint32_t size = 0;
  check(transfer(reader.value, &size, sizeof(size), false, 3000) == Io::done && size != 0 &&
            size <= describeLimit,
        "The window did not answer");
  std::string text(size, '\0');
  check(transfer(reader.value, text.data(), size, false, 3000) == Io::done,
        "The window did not answer");
  auto value = json::parse(text);
  check(value.is_object() && value.value("id", 0L) == pid, "The window answered wrongly");
  return value;
}

json failedExchange(Client& c, const char* reason, const char* delivered, const std::string& error) {
  c.close();
  return json{{"ok", true},
              {"failed", {{"reason", reason}, {"delivered", delivered}, {"error", error}}}};
}

// True when the window has closed its end of [fd].
bool hungUp(int fd) {
  struct pollfd wait {
    fd, POLLIN, 0
  };
  if (poll(&wait, 1, 0) <= 0) return false;
  if (wait.revents & (POLLERR | POLLNVAL)) return true;
  char byte = 0;
  // Nothing is ever sent unasked, so readable means closed.
  return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) <= 0;
}
}  // namespace

PALIMPSEST_AGENT_API char* palimpsest_agent_start(const char*) {
  return answer([] {
    auto& s = server();
    std::lock_guard<std::mutex> control(s.control);
    const long pid = getpid();
    if (s.listener < 0) {
      try {
        s.stopping = false;
        int ends[2] = {-1, -1};
        check(pipe(ends) == 0, "Cannot open the local assistant connection");
        s.stopRead = ends[0];
        s.stopWrite = ends[1];
        fcntl(s.stopRead, F_SETFD, FD_CLOEXEC);
        fcntl(s.stopWrite, F_SETFD, FD_CLOEXEC);
        s.listener = listenOn(socketPath("agent", pid));
        s.windowListener = listenOn(socketPath("window", pid));
        {
          std::lock_guard<std::mutex> lock(s.mutex);
          s.lastPoll = steady::now();
        }
        s.acceptor = std::thread([&s] { s.accepting(); });
        s.beacon = std::thread([&s] { s.serveWindow(); });
      } catch (...) {
        s.stop();
        throw;
      }
    }
    return json{{"ok", true}, {"instance", pid}};
  });
}

PALIMPSEST_AGENT_API char* palimpsest_agent_stop(const char*) {
  return answer([] {
    auto& s = server();
    std::lock_guard<std::mutex> control(s.control);
    s.stop();
    return json{{"ok", true}};
  });
}

// What the window socket reports from the app: `{window: {...}}`.
PALIMPSEST_AGENT_API char* palimpsest_agent_describe(const char* input) {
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

PALIMPSEST_AGENT_API char* palimpsest_agent_poll(const char*) {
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
PALIMPSEST_AGENT_API char* palimpsest_agent_wait(const char* input) {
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

PALIMPSEST_AGENT_API char* palimpsest_agent_reply(const char* input) {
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

// The helper: every open Palimpsest window of this user, and who this
// helper is. Windows that close while being asked are left out.
PALIMPSEST_AGENT_API char* palimpsest_agent_windows(const char*) {
  return answer([] {
    json windows = json::array();
    for (const long pid : socketsOf("window")) {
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
PALIMPSEST_AGENT_API char* palimpsest_agent_exchange(const char* input) {
  return answer([&] {
    const auto value = parse(input);
    const auto message = value.at("message").dump();
    check(message.size() <= requestLimit, "Request is too large");
    auto& c = client();
    std::lock_guard<std::mutex> lock(c.mutex);
    const auto requested = value.value("instance", 0L);
    if (c.fd >= 0 && requested != 0 && c.instance != requested) c.close();
    // A window that closed (or restarted) leaves a dead connection: find
    // out before sending anything.
    if (c.fd >= 0 && hungUp(c.fd))
      return failedExchange(c, "gone", "no", "The Palimpsest window this connection used has closed.");
    bool fresh = false;
    if (c.fd < 0) {
      const long instance = requested == 0 ? discover() : requested;
      int error = 0;
      c.fd = connectTo("agent", instance, error);
      if (c.fd < 0) {
        if (error == ENOENT || error == ECONNREFUSED)
          return failedExchange(c, "gone", "no",
                                "That Palimpsest window is not open any more, or its assistant "
                                "connections were turned off.");
        if (error == EPERM)
          return failedExchange(c, "refused", "no",
                                "The connection's owner is not the Palimpsest window.");
        return failedExchange(c, "refused", "no", "Cannot connect to the Palimpsest window.");
      }
      char greeting = 0;
      const auto greeted = transfer(c.fd, &greeting, 1, false, 3000);
      if (greeted == Io::done && greeting == 'B')
        return failedExchange(
            c, "busy", "no",
            "Another assistant holds this Palimpsest window's connection (one at a time). "
            "palimpsest_windows shows which helper. Ask the person to click Disconnect under "
            "Settings > Assistants in Palimpsest. Do not end other processes yourself.");
      if (greeted != Io::done || greeting != 'O')
        return failedExchange(c, "refused", "no", "Cannot connect to the Palimpsest window.");
      c.instance = instance;
      fresh = true;
    }
    // The window acts on a request only once it has read all of it, so a
    // request that could not be written was not delivered.
    uint32_t size = static_cast<uint32_t>(message.size());
    std::string outgoing = message;
    if (transfer(c.fd, &size, sizeof(size), true, 35000) != Io::done ||
        transfer(c.fd, outgoing.data(), size, true, 35000) != Io::done)
      return failedExchange(c, "gone", "no", "The connection to Palimpsest ended before the request was sent.");
    const auto read = transfer(c.fd, &size, sizeof(size), false, 35000);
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
    if (transfer(c.fd, response.data(), size, false, 35000) != Io::done)
      return failedExchange(c, "ended", "unknown",
                            "The connection to Palimpsest ended while it answered. Check the document "
                            "before retrying; no request was retried.");
    return json{{"ok", true},
                {"response", json::parse(response)},
                {"instance", c.instance},
                {"fresh", fresh}};
  });
}

PALIMPSEST_AGENT_API char* palimpsest_agent_disconnect(const char*) {
  return answer([] {
    auto& c = client();
    std::lock_guard<std::mutex> lock(c.mutex);
    c.close();
    return json{{"ok", true}};
  });
}
