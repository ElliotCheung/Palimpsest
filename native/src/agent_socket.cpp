// How a helper and a window meet on Linux and macOS (agent.h): through Unix
// sockets in a folder that only this user can enter, and the server also
// checks who connected.
//
// Where a named pipe refuses a second client by itself, a socket would
// queue it. So the server greets every connection with one byte: 'O' (you
// hold the connection) or 'B' (another helper does), and closes after 'B'.
#include "agent.h"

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
#include <cerrno>
#include <climits>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <thread>

namespace palimpsest::agent {
namespace {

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

// One thread accepts, and greets a second client with "busy"; one serves the
// client that holds the connection; one answers the window socket.
struct SocketServer : Server {
  std::thread acceptor, serving, beacon;
  int listener = -1, windowListener = -1, stopRead = -1, stopWrite = -1;
  // The client that holds the connection (guarded by mutex).
  int clientFd = -1;

  bool running() const override { return listener >= 0; }

  void start() override {
    const long pid = getpid();
    int ends[2] = {-1, -1};
    check(pipe(ends) == 0, "Cannot open the local assistant connection");
    stopRead = ends[0];
    stopWrite = ends[1];
    fcntl(stopRead, F_SETFD, FD_CLOEXEC);
    fcntl(stopWrite, F_SETFD, FD_CLOEXEC);
    listener = listenOn(socketPath("agent", pid));
    windowListener = listenOn(socketPath("window", pid));
    begin();
    acceptor = std::thread([this] { accepting(); });
    beacon = std::thread([this] { serveWindow(); });
  }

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
          client = enter(pid);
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
        leave(client);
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
      auto result = ask(client, pid, message);
      if (!result || result->size() > responseLimit) return;
      size = static_cast<uint32_t>(result->size());
      if (transfer(fd, &size, sizeof(size), true, 35000, stopRead) != Io::done ||
          transfer(fd, result->data(), size, true, 35000, stopRead) != Io::done)
        return;
    }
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

  void stop() override {
    halt();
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
    clear();
  }
};

bool alive(long pid) { return kill(static_cast<pid_t>(pid), 0) == 0 || errno == EPERM; }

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

struct SocketClient : Client {
  int fd = -1;

  bool open() const override { return fd >= 0; }

  bool ended() override {
    struct pollfd wait {
      fd, POLLIN, 0
    };
    if (poll(&wait, 1, 0) <= 0) return false;
    if (wait.revents & (POLLERR | POLLNVAL)) return true;
    char byte = 0;
    // Nothing is ever sent unasked, so readable means closed.
    return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) <= 0;
  }

  Met connect(long long pid) override {
    int error = 0;
    fd = connectTo("agent", static_cast<long>(pid), error);
    if (fd < 0)
      return error == ENOENT || error == ECONNREFUSED ? Met::gone
             : error == EPERM                         ? Met::stranger
                                                      : Met::refused;
    char greeting = 0;
    if (transfer(&greeting, 1, false, 3000) != Io::done) return Met::refused;
    return greeting == 'O' ? Met::open : greeting == 'B' ? Met::busy : Met::refused;
  }

  Io transfer(void* buffer, uint32_t bytes, bool write, int ms) override {
    return agent::transfer(fd, buffer, bytes, write, ms);
  }

  void close() override {
    if (fd >= 0) ::close(fd);
    fd = -1;
  }
};

}  // namespace

Server& server() {
  static auto* value = new SocketServer();
  return *value;
}

Client& client() {
  static auto* value = new SocketClient();
  return *value;
}

// There is no Windows session here, so `session` is always 0.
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

// Those whose process is still there. What a window that crashed left behind
// is removed on the way.
std::vector<long long> processesServing(const char* kind) {
  std::vector<long long> matches;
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

std::string readWindow(long long pid) {
  int error = 0;
  Fd reader(connectTo("window", static_cast<long>(pid), error));
  check(reader.value >= 0, error == EPERM ? "The window socket's owner is not that window"
                                          : "The window closed");
  return readDescription([&](void* buffer, uint32_t bytes) {
    return transfer(reader.value, buffer, bytes, false, 3000) == Io::done;
  });
}

}  // namespace palimpsest::agent
