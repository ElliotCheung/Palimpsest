// The assistant connection, as far as it is the same on every system. How the
// two ends of it meet, and how each makes sure of the other, is the system's
// own: named pipes in agent_pipe.cpp (Windows), sockets in agent_socket.cpp
// (Linux and macOS). Both exchange the same JSON, so nothing above them knows
// which one it is talking to.
//
// The helper (`--mcp`, started by an assistant host) is the client, a window
// of Palimpsest the server. One client at a time; one request at a time; a
// request the app does not answer within 30 s fails and is never replayed.
//
// Each window also says who it is to any helper that asks, on a small channel
// of its own and read-only: process, start time, executable, installed or
// development build, whether it is responding, which helper holds its
// connection, and what the app reports (the open document). It is answered
// here, not by Dart, so it answers while the app is busy.
#pragma once

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <ctime>
#include <deque>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

#include "calls.h"

namespace palimpsest::agent {

using json = nlohmann::json;

constexpr uint32_t requestLimit = 256 * 1024;
constexpr uint32_t responseLimit = 16 * 1024 * 1024;

void check(bool ok, const char* message);

// Seconds since 1970 as 2026-01-31T12:00:00Z; nothing for 0, a time not known.
std::string iso(std::time_t time);

// How a transfer of bytes ended.
enum class Io { done, ended, timedOut, stopped };

// The window's side: each request a client sends becomes an event the app
// polls for, and waits for the app's reply.
struct Server {
  std::mutex control;  // held to start or to stop it
  std::mutex mutex;    // guards all that is not `stopping`
  std::atomic<bool> stopping{false};

  // What the app has not polled yet, how many events there ever were, and the
  // signal that one came.
  std::deque<json> events;
  unsigned long long arrived = 0;
  std::condition_variable arrival;

  // The request the app has to answer (0: none), and its answer.
  unsigned long long waiting = 0;
  std::string response;
  bool replied = false;
  std::condition_variable wake;

  json description = json::object();  // what the app says of its window
  std::chrono::steady_clock::time_point lastPoll;

  virtual bool running() const = 0;
  virtual void start() = 0;  // throws when it cannot; stop() then tidies up
  virtual void stop() = 0;

  // With `mutex` held: a client holds the connection from now on (the answer
  // is its number), or has let go of it.
  unsigned long long enter(long long pid);
  void leave(unsigned long long client);

  // Hands a client's request to the app and waits for the answer. None: the
  // app gave none in time, or the server is stopping.
  std::optional<std::string> ask(unsigned long long client, long long pid,
                                 const std::string& message);

  // What a helper that asks is told of this window.
  std::string describe();

  // The part of starting and stopping that is no system's own.
  void begin();
  void halt();
  void clear();

 private:
  void event(json value);
  bool responsive() const;

  unsigned long long serial = 0, clientSerial = 0;
  long long holder = 0;  // the process that holds the connection (0: none)
  std::time_t holderSince = 0, lastRequest = 0;
};

// What became of an attempt to connect to a window.
enum class Met {
  open,
  gone,      // it is not there any more, or takes no assistants
  busy,      // another helper holds its connection
  stranger,  // something else answered in its place
  refused,
};

// The helper's side: one connection to a window, opened on first use.
struct Client {
  std::mutex mutex;
  long long instance = 0;  // the window's process

  virtual bool open() const = 0;
  virtual bool ended() = 0;  // whether the window has closed its end of an open one
  virtual Met connect(long long pid) = 0;
  // Carries all `bytes`, waiting at most `ms`.
  virtual Io transfer(void* buffer, uint32_t bytes, bool write, int ms) = 0;
  virtual void close() = 0;
};

// Each system's own, in agent_pipe.cpp and agent_socket.cpp. Neither side is
// ever taken down: no threads are joined while the library is unloaded.
Server& server();
Client& client();

// This process: what a helper or a window says about itself.
json selfIdentity();

// The process that started this helper (the assistant host): its pid and
// name only, never its command line.
json hostIdentity();

// The processes of this user that serve a channel of a kind: `agent`, which
// carries requests, or `window`, which says who the window is.
std::vector<long long> processesServing(const char* kind);

// What window `pid` says about itself, as it stands there.
std::string readWindow(long long pid);

// Reads that: its size, and then all of it. `read` is true once it has filled
// the buffer.
std::string readDescription(const std::function<bool(void* buffer, uint32_t bytes)>& read);

}  // namespace palimpsest::agent
