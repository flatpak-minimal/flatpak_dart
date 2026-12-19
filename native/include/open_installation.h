// open_installation.h — opens the installation a Dart client names.

#pragma once

#include <flatpak/flatpak.h>

// Opens `user`, `system`, or the installation at an absolute path. Returns null and sets the error
// when it cannot be opened.
//
// libflatpak sends writes to any installation that is not the user's own to the system helper,
// unless the caller is root. The helper only knows the configured system installations, by id, and
// an arbitrary path has none. So a path is opened as the caller's own directory, which libflatpak
// writes to directly, unless it is one of the configured system installations.
FlatpakInstallation* open_installation(const char* name, GError** error);
