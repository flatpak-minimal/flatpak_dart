// open_installation.cpp — opens the installation a Dart client names.

#include "open_installation.h"

#include <unistd.h>

#include <filesystem>
#include <system_error>

// The path with symlinks resolved, as far as it exists.
static std::filesystem::path resolved_path(const char* path) {
    std::error_code err;
    auto resolved = std::filesystem::weakly_canonical(path, err);
    return err ? std::filesystem::path(path) : resolved;
}

static FlatpakInstallation* system_installation_at(const char* path) {
    g_autoptr(GPtrArray) installs = flatpak_get_system_installations(nullptr, nullptr);
    if (!installs) {
        return nullptr;
    }
    const auto wanted = resolved_path(path);
    for (guint i = 0; i < installs->len; i++) {
        auto* inst = static_cast<FlatpakInstallation*>(installs->pdata[i]);
        g_autoptr(GFile) dir = flatpak_installation_get_path(inst);
        g_autofree char* dir_path = g_file_get_path(dir);
        if (!dir_path) {
            continue;
        }
        if (resolved_path(dir_path) == wanted) {
            return static_cast<FlatpakInstallation*>(g_object_ref(inst));
        }
    }
    return nullptr;
}

FlatpakInstallation* open_installation(const char* name, GError** error) {
    if (g_strcmp0(name, "user") == 0) {
        return flatpak_installation_new_user(nullptr, error);
    }
    if (g_strcmp0(name, "system") == 0) {
        return flatpak_installation_new_system(nullptr, error);
    }
    if (auto* inst = system_installation_at(name)) {
        return inst;
    }
    // Root writes directly either way, so for root a path stays what it was.
    const bool is_user = geteuid() != 0;
    g_autoptr(GFile) path = g_file_new_for_path(name);
    return flatpak_installation_new_for_path(path, is_user, nullptr, error);
}
