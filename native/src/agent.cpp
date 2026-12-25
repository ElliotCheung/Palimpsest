// The nine calls of the assistant connection, on every system (agent.h).
#include "agent.h"

#include <stdexcept>
#include <utility>

namespace palimpsest::agent {

namespace {

constexpr uint32_t describeLimit = 64 * 1024;
// The app polls every 200 ms; a window that has not polled for this long is
// closing or stuck, and a request is answered "not delivered" at once
// instead of after the 30 s timeout.
constexpr auto unresponsiveAfter = std::chrono::seconds(10);

template <class F>
char* answer(F&& operation) {
  return reply(attempt(operation, "Unknown assistant connection error"));
}

json parse(const char* input) {
  check(input != nullptr && std::strlen(input) <= responseLimit, "Invalid assistant connection input");
  return json::parse(input);
}

// Only for `--instance`-less diagnostics: the one window, or a refusal.
long long discover() {
  const auto matches = processesServing("agent");
  check(matches.size() == 1,
        matches.empty()
            ? "Palimpsest is not open, or assistant connections are off in Palimpsest's Settings > Assistants."
            : "Several Palimpsest windows are open. Call palimpsest_windows and choose one.");
  return matches.front();
}

}  // namespace

void check(bool ok, const char* message) {
  if (!ok) throw std::runtime_error(message);
}

std::string iso(std::time_t time) {
  if (time <= 0) return {};
  std::tm utc{};
#ifdef _WIN32
  gmtime_s(&utc, &time);
#else
  gmtime_r(&time, &utc);
#endif
  char text[32] = {};
  std::strftime(text, sizeof(text), "%Y-%m-%dT%H:%M:%SZ", &utc);
  return text;
}

void Server::event(json value) {
  // A misbehaving local peer cannot grow an unbounded queue.
  if (events.size() >= 64) events.pop_front();
  events.push_back(std::move(value));
  ++arrived;
  arrival.notify_all();
}

bool Server::responsive() const {
  return std::chrono::steady_clock::now() - lastPoll < unresponsiveAfter;
}

unsigned long long Server::enter(long long pid) {
  holder = pid;
  holderSince = std::time(nullptr);
  lastRequest = 0;
  return ++clientSerial;
}

void Server::leave(unsigned long long client) {
  holder = 0;
  event({{"kind", "disconnected"}, {"client", client}});
}

std::optional<std::string> Server::ask(unsigned long long client, long long pid,
                                       const std::string& message) {
  std::unique_lock<std::mutex> lock(mutex);
  lastRequest = std::time(nullptr);
  // Closing or stuck: say so now, and do not hand the request to an app that
  // may wake up later.
  if (!responsive())
    return json{{"ok", false},
                {"notDelivered", true},
                {"error",
                 "This Palimpsest window is not responding (it may be closing or busy). "
                 "Nothing was sent to it."}}
        .dump();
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
  waiting = 0;
  if (!ready || stopping) return std::nullopt;
  return std::move(response);
}

std::string Server::describe() {
  json value = selfIdentity();
  value["app"] = "palimpsest";
  value["id"] = value["pid"];
  std::lock_guard<std::mutex> lock(mutex);
  value["responsive"] = responsive();
  value["holder"] = holder == 0 ? json(nullptr)
                                : json{{"helper", holder},
                                       {"since", iso(holderSince)},
                                       {"lastRequest", iso(lastRequest)}};
  value["window"] = description;
  return value.dump(-1, ' ', false, json::error_handler_t::replace);
}

void Server::begin() {
  stopping = false;
  std::lock_guard<std::mutex> lock(mutex);
  lastPoll = std::chrono::steady_clock::now();
}

void Server::halt() {
  {
    // Under the lock, so a waiter cannot miss it between its check and its
    // sleep.
    std::lock_guard<std::mutex> lock(mutex);
    stopping = true;
  }
  wake.notify_all();
  arrival.notify_all();
}

void Server::clear() {
  std::lock_guard<std::mutex> lock(mutex);
  waiting = 0;
  holder = 0;
  events.clear();
  response.clear();
  replied = false;
}

std::string readDescription(const std::function<bool(void* buffer, uint32_t bytes)>& read) {
  uint32_t size = 0;
  check(read(&size, sizeof(size)) && size != 0 && size <= describeLimit,
        "The window did not answer");
  std::string text(size, '\0');
  check(read(text.data(), size), "The window did not answer");
  return text;
}

}  // namespace palimpsest::agent

using namespace palimpsest::agent;

PALIMPSEST_API char* palimpsest_agent_start(const char*) {
  return answer([] {
    auto& s = server();
    std::lock_guard<std::mutex> control(s.control);
    if (!s.running()) {
      try {
        s.start();
      } catch (...) {
        s.stop();
        throw;
      }
    }
    return json{{"ok", true}, {"instance", selfIdentity()["pid"]}};
  });
}

PALIMPSEST_API char* palimpsest_agent_stop(const char*) {
  return answer([] {
    auto& s = server();
    std::lock_guard<std::mutex> control(s.control);
    s.stop();
    return json{{"ok", true}};
  });
}

// What a helper that asks is told from the app: `{window: {...}}`.
PALIMPSEST_API char* palimpsest_agent_describe(const char* input) {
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

PALIMPSEST_API char* palimpsest_agent_poll(const char*) {
  return answer([] {
    auto& s = server();
    std::lock_guard<std::mutex> lock(s.mutex);
    s.lastPoll = std::chrono::steady_clock::now();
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
PALIMPSEST_API char* palimpsest_agent_wait(const char* input) {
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

PALIMPSEST_API char* palimpsest_agent_reply(const char* input) {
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

// The helper: every open Palimpsest window of this user, and who this helper
// is. Windows that close while being asked are left out.
PALIMPSEST_API char* palimpsest_agent_windows(const char*) {
  return answer([] {
    json windows = json::array();
    for (const long long pid : processesServing("window")) {
      try {
        const auto value = json::parse(readWindow(pid));
        check(value.is_object() && value.value("id", 0LL) == pid, "The window answered wrongly");
        windows.push_back(value);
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
PALIMPSEST_API char* palimpsest_agent_exchange(const char* input) {
  return answer([&]() -> json {
    const auto value = parse(input);
    auto message = value.at("message").dump();
    check(message.size() <= requestLimit, "Request is too large");
    auto& c = client();
    std::lock_guard<std::mutex> lock(c.mutex);
    const auto failed = [&c](const char* reason, const char* delivered, const char* error) {
      c.close();
      return json{{"ok", true},
                  {"failed", {{"reason", reason}, {"delivered", delivered}, {"error", error}}}};
    };
    const auto requested = value.value("instance", 0LL);
    if (c.open() && requested != 0 && c.instance != requested) c.close();
    // A window that closed (or restarted) leaves a dead connection: find out
    // before sending anything.
    if (c.open() && c.ended())
      return failed("gone", "no", "The Palimpsest window this connection used has closed.");
    const bool fresh = !c.open();
    if (fresh) {
      const long long instance = requested == 0 ? discover() : requested;
      switch (c.connect(instance)) {
        case Met::open:
          break;
        case Met::gone:
          return failed("gone", "no",
                        "That Palimpsest window is not open any more, or its assistant "
                        "connections were turned off.");
        case Met::busy:
          return failed("busy", "no",
                        "Another assistant holds this Palimpsest window's connection (one at a time). "
                        "palimpsest_windows shows which helper. Ask the person to click Disconnect under "
                        "Settings > Assistants in Palimpsest. Do not end other processes yourself.");
        case Met::stranger:
          return failed("refused", "no", "The connection's owner is not the Palimpsest window.");
        case Met::refused:
          return failed("refused", "no", "Cannot connect to the Palimpsest window.");
      }
      c.instance = instance;
    }
    // The window acts on a request only once it has read all of it, so a
    // request that could not be written was not delivered.
    uint32_t size = static_cast<uint32_t>(message.size());
    if (c.transfer(&size, sizeof(size), true, 35000) != Io::done ||
        c.transfer(message.data(), size, true, 35000) != Io::done)
      return failed("gone", "no", "The connection to Palimpsest ended before the request was sent.");
    const auto read = c.transfer(&size, sizeof(size), false, 35000);
    if (read == Io::timedOut)
      return failed("timeout", "unknown",
                    "Palimpsest did not answer in time. The document may have changed; read it "
                    "again. No request was retried.");
    if (read != Io::done)
      return failed("ended", "unknown",
                    "The connection to Palimpsest ended while it handled the request. Check "
                    "the document before retrying; no request was retried.");
    if (size == 0 || size > responseLimit)
      return failed("ended", "unknown", "Palimpsest sent an invalid reply.");
    std::string response(size, '\0');
    if (c.transfer(response.data(), size, false, 35000) != Io::done)
      return failed("ended", "unknown",
                    "The connection to Palimpsest ended while it answered. Check the document "
                    "before retrying; no request was retried.");
    return {{"ok", true},
            {"response", json::parse(response)},
            {"instance", c.instance},
            {"fresh", fresh}};
  });
}

PALIMPSEST_API char* palimpsest_agent_disconnect(const char*) {
  return answer([] {
    auto& c = client();
    std::lock_guard<std::mutex> lock(c.mutex);
    c.close();
    return json{{"ok", true}};
  });
}
