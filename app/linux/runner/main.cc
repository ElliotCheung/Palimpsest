#include <stdio.h>
#include <unistd.h>

#include "my_application.h"

int main(int argc, char** argv) {
  g_autoptr(MyApplication) app = my_application_new();
  const int status = g_application_run(G_APPLICATION(app), argc, argv);
  // Out at once. Flutter's drawing thread can still be at work, and what the
  // way out of main() takes down is what it draws with: now and then that ended
  // in a crash after the window was closed. Nothing is left to write here. A
  // save is waited for before the app agrees to close, and the settings, the
  // bookmarks and the window's place are written when they change.
  fflush(nullptr);
  _exit(status);
}
