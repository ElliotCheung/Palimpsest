// The file dialogs on Linux: the desktop's own, asked for through zenity
// (GNOME and most others) or kdialog (KDE), whichever is installed. The
// request and the answer are those of shell_win.cpp.
//
// Blocks until the dialog closes; call it off the UI thread. The helper is
// started directly, never through a shell, so no name or title is ever read
// as a command.
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <vector>

#include "calls.h"

extern char** environ;

namespace {
using json = nlohmann::json;

struct Ran {
  int code = -1;
  std::string out;
  bool started = false;
};

// Runs [arguments] (the first is the program, found on PATH) and returns
// what it printed and how it ended.
Ran run(const std::vector<std::string>& arguments) {
  Ran result;
  int ends[2] = {-1, -1};
  if (pipe(ends) != 0) return result;
  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  posix_spawn_file_actions_adddup2(&actions, ends[1], STDOUT_FILENO);
  posix_spawn_file_actions_addclose(&actions, ends[0]);
  posix_spawn_file_actions_addclose(&actions, ends[1]);
  std::vector<char*> argv;
  for (const auto& argument : arguments) argv.push_back(const_cast<char*>(argument.c_str()));
  argv.push_back(nullptr);
  pid_t child = 0;
  const int failed = posix_spawnp(&child, argv[0], &actions, nullptr, argv.data(), environ);
  posix_spawn_file_actions_destroy(&actions);
  close(ends[1]);
  if (failed != 0) {
    close(ends[0]);
    return result;
  }
  result.started = true;
  char buffer[4096];
  while (true) {
    const ssize_t got = read(ends[0], buffer, sizeof(buffer));
    if (got < 0 && errno == EINTR) continue;
    if (got <= 0) break;
    result.out.append(buffer, static_cast<size_t>(got));
  }
  close(ends[0]);
  int status = 0;
  while (waitpid(child, &status, 0) < 0 && errno == EINTR) {
  }
  // 127: the program could not be run at all (posix_spawnp reports a
  // missing program this way on some systems).
  result.code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
  if (result.code == 127) result.started = false;
  return result;
}

std::vector<std::string> lines(const std::string& text) {
  std::vector<std::string> out;
  size_t from = 0;
  while (from <= text.size()) {
    const auto end = text.find('\n', from);
    const auto line = text.substr(from, end == std::string::npos ? std::string::npos : end - from);
    if (!line.empty()) out.push_back(line);
    if (end == std::string::npos) break;
    from = end + 1;
  }
  return out;
}

// "*.pdf;*.PDF" as the helpers want it: "*.pdf *.PDF".
std::string spaced(std::string patterns) {
  for (auto& c : patterns)
    if (c == ';') c = ' ';
  return patterns;
}

std::string startAt(const json& request, bool withName) {
  std::string start = request.value("folder", std::string());
  if (!start.empty() && start.back() != '/') start += '/';
  if (withName) start += request.value("name", std::string());
  return start;
}

std::vector<std::string> zenity(const json& request, bool save) {
  std::vector<std::string> a{"zenity", "--file-selection"};
  if (request.contains("title")) a.push_back("--title=" + request.at("title").get<std::string>());
  if (save) {
    a.push_back("--save");
    a.push_back("--confirm-overwrite");
  }
  const auto start = startAt(request, save);
  if (!start.empty()) a.push_back("--filename=" + start);
  if (request.contains("filters"))
    for (const auto& f : request.at("filters"))
      a.push_back("--file-filter=" + f.at(0).get<std::string>() + " | " +
                  spaced(f.at(1).get<std::string>()));
  return a;
}

std::vector<std::string> kdialog(const json& request, bool save) {
  std::vector<std::string> a{"kdialog"};
  if (request.contains("title")) {
    a.push_back("--title");
    a.push_back(request.at("title").get<std::string>());
  }
  a.push_back(save ? "--getsavefilename" : "--getopenfilename");
  auto start = startAt(request, save);
  if (start.empty()) start = ".";
  a.push_back(start);
  if (request.contains("filters")) {
    std::string all;
    for (const auto& f : request.at("filters")) {
      if (!all.empty()) all += "\n";
      all += f.at(0).get<std::string>() + " (" + spaced(f.at(1).get<std::string>()) + ")";
    }
    if (!all.empty()) a.push_back(all);
  }
  return a;
}

json pick(const json& request) {
  const bool save = request.value("kind", "") == "save";
  const char* desktop = std::getenv("XDG_CURRENT_DESKTOP");
  const bool kde = desktop != nullptr && std::strstr(desktop, "KDE") != nullptr;
  Ran ran;
  for (const bool useKdialog : {kde, !kde}) {
    ran = run(useKdialog ? kdialog(request, save) : zenity(request, save));
    if (ran.started) break;
  }
  if (!ran.started)
    throw std::runtime_error(
        "No file dialog was found. Install zenity (or kdialog on KDE), or drop the file onto the "
        "window.");
  json paths = json::array();
  // Both end with 1 when the person cancels.
  if (ran.code == 1) return {{"ok", true}, {"paths", paths}};
  if (ran.code != 0) throw std::runtime_error("The file dialog ended with an error");
  for (auto path : lines(ran.out)) {
    if (save && request.contains("extension")) {
      const auto slash = path.find_last_of('/');
      const auto dot = path.find_last_of('.');
      if (dot == std::string::npos || (slash != std::string::npos && dot < slash))
        path += "." + request.at("extension").get<std::string>();
    }
    paths.push_back(path);
  }
  return {{"ok", true}, {"paths", paths}};
}
}  // namespace

PALIMPSEST_API char* palimpsest_pick(const char* request) {
  return palimpsest::reply(palimpsest::attempt([&] { return pick(json::parse(request)); },
                                               "The file dialog could not be shown"));
}
