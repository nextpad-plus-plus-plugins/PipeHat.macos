# 🎩 PipeHat (macOS)

macOS port of **PipeHat** by Shawn Iachetta (MIT, upstream v2.5.1,
<https://github.com/iacsha/PipeHat-npp>) for Nextpad++: an HL7 v2.x message
workbench. Syntax highlighting driven by each message's own MSH delimiters,
hover tooltips with field definitions and coded-value decoding, a dockable
message tree, a fail-closed PHI scrubber, conformance checking with endpoint
profiles, structural validation, field-aware Compare Views, pretty-print and
Join Wrapped Segments, external transform providers, and MLLP send / listen /
replay over TCP (off by default).

Works on Nextpad++ 1.1.3+. On 1.1.4 and earlier the host stamps every
forwarded editor notification with the main view, so sub-view events are
resolved against the current view (self-correcting; on 1.1.5 the true source
view is honored).

## Port notes

- The HL7 core (lexer, segment DB, PHI scrubber, message index, validator,
  conformance + endpoint profiles, MLLP framing) is upstream code compiled
  unchanged — all Scintilla traffic keeps the upstream `(SciFnDirect, sptr_t)`
  signature, with a trampoline over the host's `_sendMessage` behind it. The
  upstream standalone harnesses run under ctest (6 suites).
- Styling follows the host theme: light and dark palettes picked by
  `NPPM_ISDARKMODEENABLED`, based on the editor's own `STYLE_DEFAULT` (the
  Windows build hardcodes a light scheme). The SCN_PAINTED self-heal that
  keeps the manual styling alive is ported as-is.
- Indicators come from `NPPM_ALLOCATEINDICATOR` (4 slots; upstream's fixed
  18–21 remain the fallback). The mouse-dwell time is tighten-only and the
  calltip is cancelled only when this plugin showed it.
- Win32 dialogs → AppKit: Profile Settings (facets, connection, rule grid,
  New-profile wizard, Delete with inheritance warning), Plug-in Settings, and
  the rule editor keep the Windows semantics exactly (browse-never-writes,
  populate guard, the two-halves non-loopback permission, AND never OR).
- Winsock → BSD sockets; `CreateProcess` transform runner → `posix_spawn`
  through `/bin/sh -c` (a provider's `command` is a shell command line here).
- Received messages (opt-in) save to `~/Library/Application Support/PipeHat/
  received` — machine-local like `%LOCALAPPDATA%`, never a synced folder.
  **Clear Received Messages** now confirms before deleting.
- **Not ported:** Check for Updates (plugin updates come through Plugins
  Admin; the provider-package version check went with it — `version`/
  `updatecheck` lines in `.provider` files are parsed and ignored).
  `TlsChannel` was dead code upstream (not even built) and is skipped.
- Shortcuts are the Windows `Ctrl+Alt+Shift+…` chords as `⌃⌥⇧…`; Next Field
  is menu-only (no mac mapping for the Right-arrow VK code). Remap anything
  in Settings → Shortcut Mapper → Plugin commands.
- Fold-margin clicks are consumed by the host; use Toggle HL7 Folding.

## ⚠️ PHI scrubber — read before you rely on it

Unchanged from upstream: the scrubber is a **best-effort de-identification
aid, not a compliance guarantee**. It runs fail-closed (unprocessed fields,
coverage gaps and residual identifier patterns switch the completion dialog
to a warning), and it **empties the undo buffer on purpose** so originals are
not recoverable with ⌘Z. The on-disk original and backup snapshots may still
contain pre-scrub PHI. Review scrubbed output before sharing it.

## MLLP — off by default

MLLP is cleartext; PHI crosses the network unencrypted. It ships disabled,
binds loopback-only unless BOTH the plug-in setting and the profile opt in,
and the first send/listen per endpoint per session shows a cleartext warning.
Need TLS? Front it with stunnel, exactly as the upstream README describes.

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j8
ctest --test-dir build
cmake --install build
```
