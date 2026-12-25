#pragma once
// macOS port of SettingsDialog: the Profile Settings window (endpoint facets,
// connection, conformance-rule grid, profile picker + New wizard + Delete) and
// the separate Plug-in Settings window (the switches that do NOT follow a
// profile). Same contracts as the Windows namespace.
#include <string>
#include "MllpConfig.h"

class SegmentDB;

namespace SettingsMac {

// Returns true if the user saved — the caller then reloads the profile and
// persists/applies cfg. activeProfile is in/out ("" = the default profile).
// seedSeg/seedField non-empty opens straight into the rule editor pre-filled.
bool runProfileSettings(const std::wstring& configDir, std::wstring& activeProfile,
                        MllpConfig& cfg,
                        const std::wstring& seedSeg = std::wstring(), int seedField = 0,
                        const SegmentDB* segDb = nullptr);

// Plug-in settings: MLLP master switch, save-received, global non-loopback
// permission. Returns true if the user saved; the caller persists cfg.
bool runPluginSettings(MllpConfig& cfg);

} // namespace SettingsMac
