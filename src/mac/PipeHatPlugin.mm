// PipeHat — HL7 v2.x workbench for Nextpad++ (macOS port of main.cpp).
// Original Windows plugin: MIT © 2026 Shawn Iachetta (github.com/iacsha/PipeHat-npp).
//
// Port shape:
//  - All Scintilla traffic keeps the upstream (SciFnDirect fn, sptr_t ptr)
//    signature; `fn` is a trampoline over NppData._sendMessage and `ptr` is the
//    editor-view pseudo-handle, so the core compiles unchanged.
//  - View routing: hwndFrom equal to the sub-view handle maps to the sub view;
//    anything else maps to the CURRENT view. Public 1.1.4 stamps every
//    forwarded SCN notification with the main-view handle, so hwndFrom must
//    never be trusted for main-vs-current resolution there; 1.1.5 stamps the
//    source view, which this rule honors for the sub view.
//  - Indicators come from NPPM_ALLOCATEINDICATOR (4 slots), falling back to
//    the upstream fixed numbers 18–21 on hosts without the allocator.
//  - Worker-thread results marshal through dispatch_async(main) instead of a
//    hidden Win32 window; NPPM_MENUCOMMAND(IDM_FILE_NEW) is asynchronous on
//    this host, so "new tab + set text" polls for the buffer switch first.
//  - Check for Updates is NOT ported: plugin updates come through Plugins
//    Admin, and the provider-package version check went with it.
//  - Saved received messages live under ~/Library/Application Support/PipeHat/
//    received (the LOCALAPPDATA analogue: machine-local, not synced).

#import <Cocoa/Cocoa.h>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

#include "PluginDefs.h"
#include "SciUtils.h"
#include "HL7Lexer.h"
#include "ScintillaStyler.h"
#include "SegmentDB.h"
#include "MessageTreePanelMac.h"
#include "PHIScrubber.h"
#include "ConformanceProfile.h"
#include "EndpointProfile.h"
#include "Validator.h"
#include "MessageIndex.h"
#include "MessageRefresh.h"
#include "SettingsMac.h"
#include "MllpConfig.h"
#include "MllpProtocol.h"
#include "MllpTransport.h"
#include "TransformProvider.h"

#include <string>
#include <vector>
#include <set>
#include <unordered_map>
#include <fstream>
#include <iterator>
#include <thread>
#include <regex>
#include <ctime>
#include <cwctype>
#include <dirent.h>
#include <sys/stat.h>
#include <unistd.h>

// Menu command id of File > New (Windows parity value; dispatched by the host).
#define PIPEHAT_IDM_FILE_NEW 41001

// ── Global state ──
NppData g_nppData;   // extern'd by ScintillaStyler.cpp / MessageTreePanelMac.mm

// Trampoline: every (fn, ptr) pair in the core routes here.
static sptr_t sciDirectTrampoline(sptr_t ptr, unsigned int msg, uptr_t wParam, sptr_t lParam) {
    return (sptr_t)g_nppData._sendMessage((NppHandle)ptr, msg, (uintptr_t)wParam, (intptr_t)lParam);
}

static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return g_nppData._sendMessage(g_nppData._nppHandle, msg, w, l);
}

// Scintilla indicator slots for squiggles. Allocated at READY; the upstream
// fixed numbers stay as the fallback for hosts without the allocator.
static int INDIC_CONFORMANCE = 18;
static int INDIC_VALIDATION  = 19;
static int INDIC_DIFF        = 20;  // Compare Views field-difference highlight
static int INDIC_CURFIELD    = 21;  // current-field-under-caret highlight

struct ScintillaView {
    uintptr_t handle = 0;
    SciFnDirect fnDirect = nullptr;
    sptr_t ptrDirect = 0;
    bool isHL7 = false;
    bool tipShown = false;   // this plugin owns the calltip currently up
    ScintillaStyler styler;
    HL7Lexer lexer;
};

static ScintillaView g_viewMain;
static ScintillaView g_viewSub;
static SegmentDB g_segmentDB;
static MessageTreePanel g_treeView;
static PHIScrubber g_phiScrubber;
static ConformanceProfile g_profile;
static std::wstring g_activeProfile;   // active endpoint profile slug ("" = default)
static endpoint::Profile g_endpoint;   // resolved [Profile] facets + [Connection]

// ── MLLP networking (off by default) ──
static MllpConfig        g_mllp;
static mllpnet::Listener g_listener;
// The GLOBAL half of the non-loopback opt-in, from PipeHat.ini. The effective
// permission is this AND the profile's own flag; either one false = loopback.
static bool g_mllpAllowNonLoopbackGlobal = false;
// Cleartext-PHI acknowledgements, keyed by endpoint fingerprint, per session.
static std::vector<std::wstring> g_mllpCleartextAcked;
static int g_mllpListenerItemIdx = -1;   // g_funcItems index of the listener toggle
static int g_treeToggleItemIdx = -1;     // g_funcItems index of the tree toggle

static void saveMllpConfig();
static void updateListenerCheck();
static void cmdCompareViews();

static std::wstring endpointFingerprint() {
    return g_mllp.host + L"|" + std::to_wstring(g_mllp.sendPort) + L"|" +
           std::to_wstring(g_mllp.listenPort) + L"|" + g_mllp.effectiveBindAddr() + L"|" +
           (g_mllp.allowNonLoopback ? L"1" : L"0") + L"|" +
           endpoint::environmentName(g_endpoint.meta.environment);
}

// Tracks whether the user wants the tree panel shown. The panel only appears
// when this is true AND the active buffer is HL7.
static bool g_treeIntent = false;

// Per-activation budget for the SCN_PAINTED styling self-heal.
static int g_healCount = 0;

static FuncItem g_funcItems[32];
static int g_nbFuncItems = 0;
static ShortcutKey g_shortcuts[32];
static int g_nbShortcuts = 0;

// ── Alert helpers ──
static void alertInfo(NSString* title, NSString* msg) {
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = title; a.informativeText = msg;
    a.alertStyle = NSAlertStyleInformational;
    [a runModal];
}
static void alertWarn(NSString* title, NSString* msg) {
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = title; a.informativeText = msg;
    a.alertStyle = NSAlertStyleWarning;
    [a runModal];
}
static void alertError(NSString* title, NSString* msg) {
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = title; a.informativeText = msg;
    a.alertStyle = NSAlertStyleCritical;
    [a runModal];
}
// Yes/No with Yes first unless defaultNo, matching MB_DEFBUTTON2 semantics.
static bool alertYesNo(NSString* title, NSString* msg, bool warning, bool defaultNo) {
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = title; a.informativeText = msg;
    a.alertStyle = warning ? NSAlertStyleWarning : NSAlertStyleInformational;
    if (defaultNo) {
        [a addButtonWithTitle:@"No"];
        [a addButtonWithTitle:@"Yes"];
        return [a runModal] == NSAlertSecondButtonReturn;
    }
    [a addButtonWithTitle:@"Yes"];
    [a addButtonWithTitle:@"No"];
    return [a runModal] == NSAlertFirstButtonReturn;
}
// Yes/No/Cancel; returns 1 yes, 0 no, -1 cancel.
static int alertYesNoCancel(NSString* title, NSString* msg, bool warning) {
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = title; a.informativeText = msg;
    a.alertStyle = warning ? NSAlertStyleWarning : NSAlertStyleInformational;
    [a addButtonWithTitle:@"Yes"];
    [a addButtonWithTitle:@"No"];
    [a addButtonWithTitle:@"Cancel"];
    NSModalResponse r = [a runModal];
    if (r == NSAlertFirstButtonReturn) return 1;
    if (r == NSAlertSecondButtonReturn) return 0;
    return -1;
}

static NSString* nsw(const std::wstring& w) {
    std::string u8 = wToUtf8(w);
    return [NSString stringWithUTF8String:u8.c_str()] ?: @"";
}
static NSString* nsu(const std::string& u8) {
    return [NSString stringWithUTF8String:u8.c_str()] ?: @"";
}

// ── Event log (PHI-aware: metadata only, never field values) ──
static std::wstring configDirW() {
    char d[2048] = {0};
    npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(d), (intptr_t)d);
    return d[0] ? utf8ToW(std::string(d)) : std::wstring();
}

static void logEvent(const std::wstring& category, const std::wstring& msg) {
    std::wstring dir = configDirW();
    if (dir.empty()) return;
    std::string path = wToUtf8(dir) + "/PipeHat.log";

    time_t now = time(nullptr);
    struct tm tmv;
    localtime_r(&now, &tmv);
    char ts[32];
    snprintf(ts, sizeof(ts), "%04d-%02d-%02d %02d:%02d:%02d",
             tmv.tm_year + 1900, tmv.tm_mon + 1, tmv.tm_mday,
             tmv.tm_hour, tmv.tm_min, tmv.tm_sec);
    std::string line = std::string(ts) + " [" + wToUtf8(category) + "] " + wToUtf8(msg) + "\n";
    std::ofstream out(path.c_str(), std::ios::binary | std::ios::app);
    if (out) out.write(line.data(), (std::streamsize)line.size());
}

static void cmdOpenEventLog() {
    std::wstring dir = configDirW();
    if (dir.empty()) return;
    std::string path = wToUtf8(dir) + "/PipeHat.log";
    struct stat st{};
    if (stat(path.c_str(), &st) != 0)
        logEvent(L"LOG", L"Event log created");
    npp(NPPM_DOOPEN, 0, (intptr_t)path.c_str());
}

// ── View helpers ──
static ScintillaView& getCurrentView() {
    intptr_t which = 0;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    return (which == 0) ? g_viewMain : g_viewSub;
}

static uintptr_t getCurrentScintillaHandle() {
    intptr_t which = 0;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    return (which == 0) ? (uintptr_t)g_nppData._scintillaMainHandle
                        : (uintptr_t)g_nppData._scintillaSecondHandle;
}

// Resolve an SCN notification's source view. Public 1.1.4 stamps every
// forwarded notification with the main-view handle, so only a sub-view stamp
// is trusted; everything else goes to the CURRENT view (fleet rule).
static ScintillaView& viewForNotification(uintptr_t hwndFrom) {
    if (hwndFrom == (uintptr_t)g_nppData._scintillaSecondHandle) return g_viewSub;
    return getCurrentView();
}

static void initScintillaView(ScintillaView& view, uintptr_t handle) {
    view.handle = handle;
    view.fnDirect = sciDirectTrampoline;
    view.ptrDirect = (sptr_t)handle;
    view.isHL7 = false;
    view.styler.init(handle, view.fnDirect, view.ptrDirect);
}

// Recognize HL7 by file extension too, so a .hl7 buffer activates even before
// the first MSH line is fully typed.
static bool currentPathHasHl7Ext() {
    intptr_t bufId = npp(NPPM_GETCURRENTBUFFERID);
    if (!bufId) return false;
    char path[2048] = {0};
    npp(NPPM_GETFULLPATHFROMBUFFERID, (uintptr_t)bufId, (intptr_t)path);
    std::string p = path;
    auto endsWith = [&](const char* ext) {
        size_t n = strlen(ext);
        if (p.size() < n) return false;
        for (size_t k = 0; k < n; k++)
            if (tolower((unsigned char)p[p.size() - n + k]) != ext[k]) return false;
        return true;
    };
    return endsWith(".hl7") || endsWith(".hl7v2");
}

// Segments that conventionally hang beneath a parent segment.
static bool isDetailSegment(const std::wstring& seg) {
    static const wchar_t* kDetail[] = {
        L"OBX", L"NTE", L"DG1", L"AL1", L"PR1", L"SPM", L"ROL",
        L"AIS", L"AIG", L"AIL", L"AIP", L"IN2", L"IN3"
    };
    for (const wchar_t* d : kDetail) if (seg == d) return true;
    return false;
}

// Set Scintilla fold levels so Toggle HL7 Folding collapses groups.
static void setFoldLevels(ScintillaView& view) {
    if (!view.fnDirect) return;
    SciFnDirect fn = view.fnDirect;
    sptr_t ptr = view.ptrDirect;
    int lineCount = (int)fn(ptr, SCI_GETLINECOUNT, 0, 0);
    int lastHeaderLine = -1;

    for (int li = 0; li < lineCount; li++) {
        std::wstring wl = getLineW(fn, ptr, li);
        std::wstring seg = view.lexer.extractSegmentID(wl.c_str(), (int)wl.size());

        if (!seg.empty() && isDetailSegment(seg)) {
            fn(ptr, SCI_SETFOLDLEVEL, li, SC_FOLDLEVELBASE + 1);
            if (lastHeaderLine >= 0) {
                int hl = (int)fn(ptr, SCI_GETFOLDLEVEL, lastHeaderLine, 0);
                fn(ptr, SCI_SETFOLDLEVEL, lastHeaderLine,
                   (hl & SC_FOLDLEVELNUMBERMASK) | SC_FOLDLEVELHEADERFLAG);
            }
        } else {
            fn(ptr, SCI_SETFOLDLEVEL, li, SC_FOLDLEVELBASE);
            lastHeaderLine = li;
        }
    }
}

// Turn on HL7 mode for a view and paint it. (The Windows SCLEX_CONTAINER call
// is dropped: it is a silent no-op on Scintilla 5, which this host always is;
// the SCN_PAINTED self-heal is what actually keeps the colors alive.)
static void applyHL7Styling(ScintillaView& view) {
    if (!view.handle || !view.fnDirect) return;
    view.isHL7 = true;
    view.lexer.reset();
    view.styler.defineStyles();
    view.styler.styleAll();
    setFoldLevels(view);
    g_treeView.refresh(view.handle, view.fnDirect, view.ptrDirect, view.lexer, g_segmentDB);
}

// Lightweight recolor for the SCN_PAINTED self-heal.
static void healStyling(ScintillaView& view) {
    view.isHL7 = true;
    view.styler.defineStyles();
    view.styler.styleAll();
}

static void checkAndEnableHL7(ScintillaView& view) {
    if (!view.handle || !view.fnDirect) return;

    bool isHL7 = ScintillaStyler::detectHL7(view.handle, view.fnDirect, view.ptrDirect)
                 || currentPathHasHl7Ext();

    // Re-apply on EVERY activation of an HL7 buffer: the host resets each
    // buffer's styling to its language on switch.
    if (isHL7) {
        applyHL7Styling(view);
    } else if (view.isHL7) {
        view.isHL7 = false;
    }
}

// Single source of truth for panel visibility.
static void updateTreeVisibility(ScintillaView& view) {
    if (g_treeIntent && view.isHL7) {
        g_treeView.show();
        g_treeView.refresh(view.handle, view.fnDirect, view.ptrDirect, view.lexer, g_segmentDB);
    } else {
        g_treeView.hide();
    }
}

// ── Message-boundary helpers (shared) ──
static hl7::MessageIndex buildIndex(SciFnDirect fn, sptr_t ptr) {
    int lineCount = (int)fn(ptr, SCI_GETLINECOUNT, 0, 0);
    hl7::MessageIndex idx;
    idx.build(lineCount, [fn, ptr](int i) { return getLineW(fn, ptr, i); });
    return idx;
}

static std::vector<int> collectContinuationLines(SciFnDirect fn, sptr_t ptr) {
    int lineCount = (int)fn(ptr, SCI_GETLINECOUNT, 0, 0);
    std::vector<std::wstring> lines;
    lines.reserve(lineCount);
    for (int li = 0; li < lineCount; li++) lines.push_back(getLineW(fn, ptr, li));

    hl7::MessageIndex index = buildIndex(fn, ptr);
    std::vector<int> out;

    if (index.empty()) {
        HL7Delimiters d;
        return hl7val::continuationLines(lines, d.fieldSep);
    }
    for (const auto& span : index.spans()) {
        std::vector<std::wstring> slice(lines.begin() + span.startLine,
                                        lines.begin() + span.endLine + 1);
        for (int rel : hl7val::continuationLines(slice, span.delims.fieldSep))
            out.push_back(rel + span.startLine);
    }
    return out;
}

// Pre-transmission guard; returns false when the user chooses not to send.
static bool confirmWrappedBeforeSend(SciFnDirect fn, sptr_t ptr, NSString* title) {
    std::vector<int> cont = collectContinuationLines(fn, ptr);
    if (cont.empty()) return true;

    std::wstring msg =
        L"This document has " + std::to_wstring(cont.size()) +
        (cont.size() == 1 ? L" line that continues" : L" lines that continue") +
        L" the segment above it (line" + (cont.size() == 1 ? L" " : L"s ");
    for (size_t i = 0; i < cont.size() && i < 10; i++) {
        if (i) msg += L", ";
        msg += std::to_wstring(cont[i] + 1);
    }
    if (cont.size() > 10) msg += L", ...";
    msg += L").\n\nSegments are terminated by the line break, so each of those lines "
           L"will be sent as a separate segment and the receiver will reject or "
           L"mis-parse the message.\n\nRun Join Wrapped Segments first.\n\nSend anyway?";

    return alertYesNo(title, nsw(msg), true, /*defaultNo*/true);
}

// ── PHI scrubber ──
struct Replacement {
    int startByte;
    int endByte;
    std::string replacement;
};

// Independent segment-ID derivation for the anonymize-mode coverage check.
// Deliberately does NOT call HL7Lexer::extractSegmentID (see upstream C6).
static std::wstring rawSegmentID(const std::wstring& line) {
    size_t i = 0;
    while (i < line.size() && (line[i] == L' ' || line[i] == L'\t')) i++;
    if (i + 3 > line.size()) return L"";
    auto alpha = [](wchar_t c) { return c >= L'A' && c <= L'Z'; };
    auto alnum = [](wchar_t c) { return (c >= L'A' && c <= L'Z') || (c >= L'0' && c <= L'9'); };
    if (!alpha(line[i]) || !alnum(line[i + 1]) || !alnum(line[i + 2])) return L"";
    return line.substr(i, 3);
}

// Fail-closed safety net: high-confidence identifier patterns after a scrub.
static int scanResidualPII(SciFnDirect fn, sptr_t ptr) {
    static const std::wregex ssn(L"[0-9]{3}-[0-9]{2}-[0-9]{4}");
    static const std::wregex email(L"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}");
    static const std::wregex ipv4(L"\\b(?:[0-9]{1,3}\\.){3}[0-9]{1,3}\\b");
    int lineCount = (int)fn(ptr, SCI_GETLINECOUNT, 0, 0);
    int hits = 0;

    auto countMatches = [](const std::wstring& s, const std::wregex& re) {
        return (int)std::distance(std::wsregex_iterator(s.begin(), s.end(), re),
                                  std::wsregex_iterator());
    };

    for (int li = 0; li < lineCount; li++) {
        std::wstring wl = getLineW(fn, ptr, li);
        if (wl.empty()) continue;

        hits += countMatches(wl, ssn);
        hits += countMatches(wl, email);
        hits += countMatches(wl, ipv4);

        int run = 0;
        for (wchar_t c : wl) {
            if (iswdigit(c)) {
                run++;
            } else {
                if (run >= 9) hits++;
                run = 0;
            }
        }
        if (run >= 9) hits++;
    }
    return hits;
}

static void cmdScrubPHI() {
    ScintillaView& view = getCurrentView();
    if (!view.isHL7 || !view.handle || !view.fnDirect) {
        alertInfo(@"Scrub PHI", @"No HL7 document is currently active.");
        return;
    }

    int mode = alertYesNoCancel(@"Scrub Protected Health Information",
        @"How should PHI fields be handled?\n\n"
        @"  Yes  = Anonymize \u2014 replace with realistic fake data\n"
        @"         (fake names, SSNs, phones, addresses, etc.)\n\n"
        @"  No   = Remove \u2014 replace with labels like [NAME], [SSN]\n"
        @"         (clearly shows what was removed)\n\n"
        @"  Cancel = Abort", true);
    if (mode < 0) return;
    bool anonymize = (mode == 1);

    if (!alertYesNo(@"Confirm PHI Scrubbing",
                    anonymize
                        ? @"Replace all PHI with realistic fake data. Make sure you have a backup. Continue?"
                        : @"Replace all PHI with placeholder labels. Make sure you have a backup. Continue?",
                    true, false))
        return;

    SciFnDirect fn = view.fnDirect;
    sptr_t ptr = view.ptrDirect;
    HL7Lexer lexer;
    std::vector<Replacement> replacements;

    int lineCount = (int)fn(ptr, SCI_GETLINECOUNT, 0, 0);

    // Message boundaries + per-message delimiters (load-bearing for correctness).
    hl7::MessageIndex index = buildIndex(fn, ptr);

    int skipped = 0;
    std::set<std::pair<int, int>> covered;
    auto addReplacement = [&](int li, int lineStart, const wchar_t* wline, const HL7Token& tok,
                               const std::wstring& segId, int fieldIdx) {
        int prefixUtf8Len = utf8LenRange(wline, tok.startPos);
        int tokenUtf8Len = utf8LenRange(wline + tok.startPos, tok.length);
        if (tokenUtf8Len <= 0) { skipped++; return; }

        Replacement rep;
        rep.startByte = lineStart + prefixUtf8Len;
        rep.endByte = rep.startByte + tokenUtf8Len;

        std::wstring text;
        if (anonymize) {
            std::wstring original(wline + tok.startPos, tok.length);
            text = g_phiScrubber.generateFake(segId, fieldIdx, original);
        } else {
            text = g_phiScrubber.getLabel(segId, fieldIdx);
        }
        rep.replacement = wToUtf8(text);
        if (rep.replacement.empty()) { skipped++; return; }

        covered.insert({ li, fieldIdx });
        replacements.push_back(rep);
    };

    for (int li = 0; li < lineCount; li++) {
        int lineStart = (int)fn(ptr, SCI_POSITIONFROMLINE, li, 0);

        std::wstring wlStr = getLineW(fn, ptr, li);
        if (wlStr.empty()) continue;
        const wchar_t* wl = wlStr.c_str();
        int wlLen = (int)wlStr.size();

        lexer.setDelimiters(index.delimitersFor(li));

        std::wstring segId = lexer.extractSegmentID(wl, wlLen);
        if (segId.empty()) continue;

        bool isZSegment = (segId[0] == L'Z');

        std::vector<HL7Token> tokens;
        lexer.tokenize(wl, wlLen, tokens);

        // MSH-1 IS the field separator; start the counter one higher for MSH.
        int fieldIdx = (segId == L"MSH") ? 1 : 0;
        for (const auto& tok : tokens) {
            if (tok.type == HL7TokenType::FIELD_SEP) {
                fieldIdx++;
            } else if (tok.type == HL7TokenType::FIELD_VALUE && tok.length > 0) {
                bool scrub = isZSegment || g_phiScrubber.isPHI(segId, fieldIdx);
                if (scrub) addReplacement(li, lineStart, wl, tok, segId, fieldIdx);
            }
        }
    }

    // Anonymize-mode coverage check with an INDEPENDENT raw split (see the
    // upstream C6 post-mortem — the safety net must not share the parser).
    int coverageMisses = 0;
    {
        wchar_t rawFieldSep = HL7Delimiters{}.fieldSep;

        for (int li = 0; li < lineCount; li++) {
            std::wstring wl = getLineW(fn, ptr, li);
            if (wl.size() < 3) continue;
            std::wstring segId = rawSegmentID(wl);
            if (segId.empty()) continue;

            if (segId == L"MSH" && wl.size() > 3) rawFieldSep = wl[3];
            wchar_t fieldSep = rawFieldSep;
            bool isMSH = (segId == L"MSH");
            bool isZ = (segId[0] == L'Z');

            size_t pos = 0; int k = 0;
            while (pos <= wl.size()) {
                size_t sep = wl.find(fieldSep, pos);
                size_t end = (sep == std::wstring::npos) ? wl.size() : sep;
                if (k >= 1) {
                    int fieldIdx = isMSH ? (k + 1) : k;
                    bool nonEmpty = (end > pos);
                    bool shouldScrub = isZ || g_phiScrubber.isPHI(segId, fieldIdx);
                    if (nonEmpty && shouldScrub && !covered.count({ li, fieldIdx }))
                        coverageMisses++;
                }
                if (sep == std::wstring::npos) break;
                pos = sep + 1; k++;
            }
        }
    }

    // Apply replacements in reverse order.
    fn(ptr, SCI_BEGINUNDOACTION, 0, 0);
    for (auto it = replacements.rbegin(); it != replacements.rend(); ++it) {
        fn(ptr, SCI_SETTARGETRANGE, it->startByte, it->endByte);
        fn(ptr, SCI_REPLACETARGET, it->replacement.length(), (sptr_t)it->replacement.c_str());
    }
    fn(ptr, SCI_ENDUNDOACTION, 0, 0);

    // Security: discard undo history so the original PHI cannot be recovered.
    fn(ptr, SCI_EMPTYUNDOBUFFER, 0, 0);

    view.lexer.reset();
    view.styler.styleAll();
    g_treeView.refresh(view.handle, view.fnDirect, view.ptrDirect, view.lexer, g_segmentDB);

    int count = (int)replacements.size();
    NSString* method = anonymize ? @"anonymization (fake data)" : @"removal (placeholder labels)";

    int residual = anonymize ? 0 : scanResidualPII(fn, ptr);

    logEvent(L"SCRUB", L"mode=" + std::wstring(anonymize ? L"anonymize" : L"remove") +
             L" scrubbed=" + std::to_wstring(count) + L" skipped=" + std::to_wstring(skipped) +
             L" residual=" + std::to_wstring(residual) +
             L" coverageMisses=" + std::to_wstring(coverageMisses));

    if (skipped == 0 && residual == 0 && coverageMisses == 0) {
        alertInfo(@"PHI Scrub Complete",
            [NSString stringWithFormat:
                @"Scrubbed %d PHI field(s) using %@.\n\n"
                @"No unprocessed fields, coverage gaps, or residual identifier patterns detected.",
                count, method]);
    } else {
        NSMutableString* warn = [NSMutableString stringWithFormat:
            @"Scrubbed %d PHI field(s) using %@.\n\n", count, method];
        if (skipped > 0)
            [warn appendFormat:@"\u26A0 %d detected PHI field(s) could not be processed and may still be present.\n", skipped];
        if (residual > 0)
            [warn appendFormat:@"\u26A0 %d residual identifier pattern(s) (SSN / long digit runs) remain in the text.\n", residual];
        if (coverageMisses > 0)
            [warn appendFormat:@"\u26A0 %d PHI-mapped field(s) were present but not replaced (parser/coverage gap).\n", coverageMisses];
        [warn appendString:@"\nReview the document manually. Do NOT treat it as de-identified."];
        alertWarn(@"PHI Scrub \u2014 Review Required", warn);
    }
}

// ── Conformance profiles ──

// Where received messages are saved when saving is enabled:
// ~/Library/Application Support/PipeHat/received (machine-local, not synced —
// the LOCALAPPDATA analogue; cleartext PHI must not ride a sync service).
static std::string receivedDirU8() {
    NSArray* paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                         NSUserDomainMask, YES);
    if (paths.count == 0) return std::string();
    NSString* base = [paths[0] stringByAppendingPathComponent:@"PipeHat"];
    NSString* dir = [base stringByAppendingPathComponent:@"received"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return std::string([dir UTF8String] ?: "");
}

// Purge saved received messages (user-invoked; confirms first — deleting files
// without a prompt is not acceptable on this port even for plugin-owned data).
static void cmdClearReceived() {
    std::string dir = receivedDirU8();
    if (dir.empty()) return;

    if (!alertYesNo(@"PipeHat \u2014 Clear Received Messages",
                    [NSString stringWithFormat:
                        @"Delete every saved .hl7 message file in\n%@ ?\n\nThis cannot be undone.",
                        nsu(dir)],
                    true, true))
        return;

    int deleted = 0, failed = 0;
    DIR* d = opendir(dir.c_str());
    if (d) {
        std::vector<std::string> files;
        while (struct dirent* e = readdir(d)) {
            std::string fn = e->d_name;
            if (fn.size() > 4 && fn.compare(fn.size() - 4, 4, ".hl7") == 0)
                files.push_back(dir + "/" + fn);
        }
        closedir(d);
        for (const auto& f : files) {
            if (::unlink(f.c_str()) == 0) deleted++; else failed++;
        }
    }
    logEvent(L"MLLP", L"Cleared received messages (" + std::to_wstring(deleted) + L" deleted, " +
             std::to_wstring(failed) + L" failed)");
    NSMutableString* m = [NSMutableString stringWithFormat:
        @"Deleted %d saved message file(s) from\n%@", deleted, nsu(dir)];
    if (failed > 0)
        [m appendFormat:@"\n\n%d file(s) could not be removed (open elsewhere?) \u2014 close them and clear again.", failed];
    alertInfo(@"PipeHat \u2014 Clear Received Messages", m);
}

static std::wstring profilePathForSlug(const std::wstring& slug) {
    std::wstring dir = configDirW();
    if (dir.empty()) return std::wstring();
    return slug.empty() ? dir + L"/PipeHat.profile"
                        : dir + L"/PipeHat." + slug + L".profile";
}

static std::wstring activeProfilePath() {
    return profilePathForSlug(g_activeProfile);
}

static bool readProfileFile(const std::wstring& slug, std::wstring& outText) {
    std::wstring path = profilePathForSlug(slug);
    if (path.empty()) return false;
    std::ifstream in(wToUtf8(path).c_str(), std::ios::binary);
    if (!in) return false;
    std::string bytes((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    outText = utf8ToW(bytes);
    return true;
}

static bool fileExistsW(const std::wstring& path) {
    struct stat st{};
    return stat(wToUtf8(path).c_str(), &st) == 0;
}

// One-time move of the old global [MLLP] connection settings into the active
// profile. Idempotent by construction: only writes a profile that has no
// [Connection] section. Gated to the startup load (see upstream comment).
static void migrateGlobalConnectionIntoProfile() {
    static bool s_migrationAttempted = false;
    if (s_migrationAttempted) return;
    s_migrationAttempted = true;

    if (g_endpoint.hasConnection) return;
    std::wstring path = profilePathForSlug(g_activeProfile);
    if (path.empty() || !fileExistsW(path)) return;

    // Re-read and parse THIS profile's own file rather than reusing g_endpoint
    // (the resolved profile has the parent's rules folded in).
    std::wstring ownText;
    if (!readProfileFile(g_activeProfile, ownText)) return;
    endpoint::Profile p = endpoint::parse(ownText);
    if (p.hasConnection) return;

    p.conn.host             = g_mllp.host;
    p.conn.sendPort         = g_mllp.sendPort;
    p.conn.listenPort       = g_mllp.listenPort;
    p.conn.bindAddr         = g_mllp.bindAddr;
    p.conn.allowNonLoopback = g_mllp.allowNonLoopback;
    p.hasConnection = true;

    std::string bytes = wToUtf8(endpoint::serialize(p));
    std::ofstream out(wToUtf8(path).c_str(), std::ios::binary | std::ios::trunc);
    if (!out) return;
    out.write(bytes.data(), (std::streamsize)bytes.size());
    out.close();
    g_endpoint = endpoint::resolve(g_activeProfile, readProfileFile);
    logEvent(L"Profile", L"Migrated global MLLP connection into profile '" +
                         (g_activeProfile.empty() ? std::wstring(L"(default)") : g_activeProfile) + L"'");
}

static void loadProfile() {
    std::wstring path = activeProfilePath();
    if (path.empty()) return;

    if (!fileExistsW(path)) {
        std::string bytes = wToUtf8(ConformanceProfile::defaultFileText());
        std::ofstream out(wToUtf8(path).c_str(), std::ios::binary);
        if (out) out.write(bytes.data(), (std::streamsize)bytes.size());
    }

    g_endpoint = endpoint::resolve(g_activeProfile, readProfileFile);
    g_profile.parse(g_endpoint.rulesText);

    for (const auto& w : g_endpoint.warnings)
        logEvent(L"Profile", w);

    migrateGlobalConnectionIntoProfile();

    // The profile is authoritative for WHERE this endpoint is, never for
    // WHETHER networking runs at all.
    if (g_endpoint.hasConnection) {
        g_mllp.host             = g_endpoint.conn.host;
        g_mllp.sendPort         = g_endpoint.conn.sendPort;
        g_mllp.listenPort       = g_endpoint.conn.listenPort;
        g_mllp.bindAddr         = g_endpoint.conn.bindAddr;
        // AND, never OR: a dropped-in profile cannot expose a receiver by itself.
        g_mllp.allowNonLoopback =
            g_mllpAllowNonLoopbackGlobal && g_endpoint.conn.allowNonLoopback;
        if (g_endpoint.conn.allowNonLoopback && !g_mllpAllowNonLoopbackGlobal)
            logEvent(L"Profile", L"Profile asks for a non-loopback bind but the global "
                                 L"opt-in in PipeHat.ini is off -- binding loopback");
    }
}

static std::wstring activeProfileLabel() {
    return endpoint::displayName(g_endpoint.meta, g_activeProfile);
}

// ── External transform providers ──
static xform::Registry g_providers;
static std::wstring    g_lastProvider;

static std::wstring providersPath() {
    std::wstring dir = configDirW();
    return dir.empty() ? std::wstring() : dir + L"/PipeHat.providers";
}

static void loadProviders() {
    std::wstring dir = configDirW();
    if (dir.empty()) return;

    std::wstring path = providersPath();
    if (!fileExistsW(path)) {
        std::string bytes = wToUtf8(xform::Registry::defaultFileText());
        std::ofstream out(wToUtf8(path).c_str(), std::ios::binary);
        if (out) out.write(bytes.data(), (std::streamsize)bytes.size());
    }
    mkdir(wToUtf8(dir + L"/providers").c_str(), 0755);

    g_providers.loadFromDir(dir);
}

// Whole active document as UTF-8. UI thread only.
static std::string activeDocUtf8() {
    ScintillaView& view = getCurrentView();
    if (!view.fnDirect) return std::string();
    int len = (int)view.fnDirect(view.ptrDirect, SCI_GETLENGTH, 0, 0);
    if (len <= 0) return std::string();
    std::string u8(static_cast<size_t>(len) + 1, '\0');
    view.fnDirect(view.ptrDirect, SCI_GETTEXT, len + 1, (sptr_t)&u8[0]);
    u8.resize(len);
    return u8;
}

// Normalize lone-CR / CRLF / LF to CRLF so a wire message displays as lines.
static std::string normalizeToCRLF(const std::string& raw) {
    std::string disp; disp.reserve(raw.size());
    for (size_t i = 0; i < raw.size(); ++i) {
        char c = raw[i];
        if (c == '\r') { disp += "\r\n"; if (i + 1 < raw.size() && raw[i + 1] == '\n') ++i; }
        else if (c == '\n') { disp += "\r\n"; }
        else disp.push_back(c);
    }
    return disp;
}

// New tab, then set its text once the host has actually switched buffers.
// NPPM_MENUCOMMAND is asynchronous on this host, so writing into "the current
// view" immediately would clobber the OLD document. Bounded poll (~2 s).
static void newTabWithText(std::string text, void (^then)(void)) {
    intptr_t before = npp(NPPM_GETCURRENTBUFFERID);
    npp(NPPM_MENUCOMMAND, 0, PIPEHAT_IDM_FILE_NEW);

    __block int attempts = 0;
    __block void (^poll)(void) = nil;
    void (^applyText)(void) = ^{
        uintptr_t h = getCurrentScintillaHandle();
        g_nppData._sendMessage(h, SCI_SETTEXT, 0, (intptr_t)text.c_str());
        if (then) then();
    };
    poll = [^{
        intptr_t now = npp(NPPM_GETCURRENTBUFFERID);
        if (now != before || attempts >= 40) {
            applyText();
            poll = nil;   // break the self-reference cycle
            return;
        }
        attempts++;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), poll);
    } copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), poll);
}

// Present a transform outcome on the main thread.
static void presentTransformOutcome(const std::wstring& provider, const xform::RunResult& result) {
    if (!result.launched) {
        alertError(@"PipeHat \u2014 Transform", nsw(result.failure));
        logEvent(L"XFORM", L"Provider '" + provider + L"' failed to start");
        return;
    }
    if (result.timedOut) {
        alertWarn(@"PipeHat \u2014 Transform",
            [NSString stringWithFormat:
                @"Provider '%@' did not finish in time and was stopped.\n\n"
                @"Raise its timeout in PipeHat.providers if the engine is genuinely that slow.",
                nsw(provider)]);
        logEvent(L"XFORM", L"Provider '" + provider + L"' timed out");
        return;
    }
    if (result.exitCode != 0) {
        std::string detail = result.err;
        if (detail.size() > 2000) detail = detail.substr(0, 2000) + "\n...";
        if (detail.empty()) detail = "(the provider wrote nothing to stderr)";
        alertError(@"PipeHat \u2014 Transform failed",
            [NSString stringWithFormat:@"Provider '%@' exited with code %d.\n\n%@",
                nsw(provider), result.exitCode, nsu(detail)]);
        logEvent(L"XFORM", L"Provider '" + provider + L"' exit " +
                 std::to_wstring(result.exitCode));
        return;
    }

    std::string disp = normalizeToCRLF(result.out);

    // Result goes into the OTHER view when one is in use, so Compare Views can
    // box every changed field in both panes. "In use" is read from the host's
    // per-view file counts (there is no window-visibility probe for the
    // pseudo-handles).
    uintptr_t hMain = (uintptr_t)g_nppData._scintillaMainHandle;
    uintptr_t hCur  = getCurrentScintillaHandle();
    uintptr_t hOther = (hCur == hMain) ? (uintptr_t)g_nppData._scintillaSecondHandle : hMain;
    bool otherInUse;
    if (hOther == hMain) {
        otherInUse = npp(NPPM_GETNBOPENFILES, 0, 1 /*PRIMARY_VIEW*/) > 0;
    } else {
        otherInUse = npp(NPPM_GETNBOPENFILES, 0, 2 /*SECOND_VIEW*/) > 0;
    }

    if (otherInUse) {
        g_nppData._sendMessage(hOther, SCI_SETTEXT, 0, (intptr_t)disp.c_str());
        {
            ScintillaView& view = getCurrentView();
            applyHL7Styling(view);
            updateTreeVisibility(view);
        }
        cmdCompareViews();
        logEvent(L"XFORM", L"Provider '" + provider + L"' ok, " +
                 std::to_wstring((int)result.out.size()) + L" bytes returned");
    } else {
        std::wstring prov = provider;
        size_t bytes = result.out.size();
        newTabWithText(disp, ^{
            ScintillaView& view = getCurrentView();
            applyHL7Styling(view);
            updateTreeVisibility(view);
            alertInfo(@"PipeHat \u2014 Transform",
                @"The transformed message opened in a new tab.\n\n"
                @"Move it to the other view (View > Move/Clone Current Document > "
                @"Move to Other View), and from then on every run lands there and "
                @"PipeHat diffs it against the source for you.");
            logEvent(L"XFORM", L"Provider '" + prov + L"' ok, " +
                     std::to_wstring((int)bytes) + L" bytes returned");
        });
    }
}

static void runProvider(const xform::Provider& p) {
    std::string input = activeDocUtf8();
    if (input.empty()) {
        alertInfo(@"PipeHat \u2014 Transform",
                  @"There is no message in the active view to transform.");
        return;
    }

    // Catch "wrong tab" before the provider does.
    {
        ScintillaView& view = getCurrentView();
        bool looksHL7 = view.isHL7 ||
                        (view.handle && view.fnDirect &&
                         ScintillaStyler::detectHL7(view.handle, view.fnDirect, view.ptrDirect));
        if (!looksHL7) {
            bool go = alertYesNo(@"PipeHat \u2014 Transform",
                @"HL7 message not detected in the active view.\n\n"
                @"PipeHat looks for an MSH, FHS, or BHS segment in the first few "
                @"lines. Open an HL7 message and try again.\n\n"
                @"If this really is HL7 that detection missed \u2014 leading junk "
                @"lines, or a fragment with no header \u2014 use Enable HL7 "
                @"Highlighting to force HL7 mode on this document.\n\n"
                @"Run the transform on it anyway?", true, true);
            if (!go) {
                logEvent(L"XFORM", L"Provider '" + p.name + L"' cancelled \u2014 no HL7 detected");
                return;
            }
            logEvent(L"XFORM", L"Provider '" + p.name + L"' forced on non-HL7 buffer");
        }
    }

    g_lastProvider = p.name;
    logEvent(L"XFORM", L"Provider '" + p.name + L"' invoked on " +
             std::to_wstring((int)input.size()) + L" bytes");

    xform::Provider copy = p;   // the worker must not reference g_providers
    std::thread([copy, input]() {
        xform::RunResult result = xform::run(copy, input);
        std::wstring provider = copy.name;
        dispatch_async(dispatch_get_main_queue(), ^{
            presentTransformOutcome(provider, result);
        });
    }).detach();
}

// Target object for popup menus: records the clicked item's tag.
@interface PHMenuPickTarget : NSObject
@property(nonatomic) NSInteger picked;
- (void)menuPick:(NSMenuItem*)sender;
@end
@implementation PHMenuPickTarget
- (void)menuPick:(NSMenuItem*)sender { self.picked = sender.tag; }
@end

// Popup picker at the mouse location (the Windows build's TrackPopupMenu
// shape: no window, appears where the mouse already is). The menu's tracking
// loop runs inside popUpMenuPositioningItem, so the action has fired by the
// time it returns. Returns the picked 0-based index or -1.
static int popupPick(const std::vector<std::pair<std::wstring, bool>>& items) {
    @autoreleasepool {
        PHMenuPickTarget* target = [[PHMenuPickTarget alloc] init];
        target.picked = -1;
        NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
        for (size_t i = 0; i < items.size(); i++) {
            NSMenuItem* mi = [[NSMenuItem alloc] initWithTitle:nsw(items[i].first)
                                                        action:@selector(menuPick:)
                                                 keyEquivalent:@""];
            mi.tag = (NSInteger)i;
            mi.target = target;
            if (items[i].second) mi.state = NSControlStateValueOn;
            [menu addItem:mi];
        }
        [menu popUpMenuPositioningItem:nil atLocation:[NSEvent mouseLocation] inView:nil];
        return (int)target.picked;
    }
}

static void cmdTransformWith() {
    if (g_providers.count() == 0) {
        bool open = alertYesNo(@"PipeHat \u2014 Transform",
            @"No transform providers are configured.\n\n"
            @"PipeHat can run the active message through any command that reads the "
            @"message on stdin and writes the result to stdout \u2014 an IRIS wrapper, "
            @"a Mirth script, an XSLT processor, anything you can put behind a "
            @"command line.\n\n"
            @"Install one by unzipping it into the 'providers' folder next to this "
            @"file, or declare it yourself in PipeHat.providers.\n\n"
            @"Open PipeHat.providers now?", false, false);
        if (open) {
            loadProviders();            // seeds the documented default if absent
            std::wstring path = providersPath();
            if (!path.empty())
                npp(NPPM_DOOPEN, 0, (intptr_t)wToUtf8(path).c_str());
        }
        return;
    }

    const std::vector<xform::Provider>& list = g_providers.providers();
    if (list.size() == 1) { runProvider(list[0]); return; }

    std::vector<std::pair<std::wstring, bool>> items;
    for (const auto& p : list) {
        std::wstring label = p.name;
        if (!p.desc.empty()) label += L" \u2014 " + p.desc;
        items.push_back({ label, false });
    }
    int pick = popupPick(items);
    if (pick >= 0 && pick < (int)list.size()) runProvider(list[(size_t)pick]);
}

static void cmdTransformAgain() {
    if (g_lastProvider.empty()) { cmdTransformWith(); return; }
    const xform::Provider* p = g_providers.find(g_lastProvider);
    if (!p) { cmdTransformWith(); return; }
    runProvider(*p);
}

// ── endpoint profile switching ──
static std::vector<std::wstring> enumerateProfileSlugs() {
    std::vector<std::wstring> out;
    out.push_back(std::wstring());
    std::wstring dir = configDirW();
    if (dir.empty()) return out;

    DIR* d = opendir(wToUtf8(dir).c_str());
    if (!d) return out;
    while (struct dirent* e = readdir(d)) {
        std::string fn = e->d_name;
        // "PipeHat." + slug + ".profile"
        const size_t pre = 8, suf = 8;
        if (fn.size() <= pre + suf) continue;
        if (fn.compare(0, pre, "PipeHat.") != 0) continue;
        if (fn.compare(fn.size() - suf, suf, ".profile") != 0) continue;
        std::wstring slug = utf8ToW(fn.substr(pre, fn.size() - pre - suf));
        if (slug.empty()) continue;
        bool dup = false;
        for (const auto& x : out) if (x == slug) { dup = true; break; }
        if (!dup) out.push_back(slug);
    }
    closedir(d);
    return out;
}

// SECURITY: a profile switch must never open a socket as a side effect.
static void switchActiveProfile(const std::wstring& slug) {
    if (slug == g_activeProfile) return;

    const bool wasRunning = g_listener.running();
    if (wasRunning) {
        g_listener.stop();
        updateListenerCheck();
    }

    g_activeProfile = slug;
    loadProfile();
    saveMllpConfig();

    logEvent(L"Profile", L"Switched to '" + activeProfileLabel() + L"'" +
                         (wasRunning ? L" (listener stopped)" : L""));

    std::wstring msg = L"Active profile: " + activeProfileLabel() + L"\n\n" +
        L"Send to: " + g_mllp.host + L":" + std::to_wstring(g_mllp.sendPort) + L"\n" +
        L"Listener port: " + std::to_wstring(g_mllp.listenPort) + L"\n" +
        L"Listener binds: " + g_mllp.effectiveBindAddr();
    if (wasRunning)
        msg += L"\n\nThe MLLP listener was stopped because the profile changed. "
               L"Turn it back on with Toggle MLLP Listener when you are ready.";
    alertInfo(@"PipeHat \u2014 Profile", nsw(msg));
}

static void cmdSwitchProfile() {
    struct Entry { std::wstring slug, label, app, engine, msgType; int rank; };
    std::vector<Entry> entries;

    for (const auto& slug : enumerateProfileSlugs()) {
        endpoint::Profile p = endpoint::resolve(slug, readProfileFile);
        Entry e;
        e.slug    = slug;
        e.label   = endpoint::displayName(p.meta, slug);
        e.app     = p.meta.application;
        e.engine  = p.meta.engine;
        e.msgType = p.meta.messageType;
        e.rank    = endpoint::environmentRank(p.meta.environment);
        entries.push_back(e);
    }
    if (entries.size() <= 1) {
        alertInfo(@"PipeHat \u2014 Switch Profile",
            @"Only one profile exists.\n\n"
            @"Create another in Profile Settings. A profile carries its own "
            @"conformance rules and its own MLLP connection, so switching profiles "
            @"repoints PipeHat at a different endpoint in one step.");
        return;
    }

    std::stable_sort(entries.begin(), entries.end(), [](const Entry& a, const Entry& b) {
        if (a.app != b.app)         return a.app < b.app;
        if (a.engine != b.engine)   return a.engine < b.engine;
        if (a.msgType != b.msgType) return a.msgType < b.msgType;
        return a.rank < b.rank;
    });

    std::vector<std::pair<std::wstring, bool>> items;
    for (const auto& e : entries)
        items.push_back({ e.label, e.slug == g_activeProfile });
    int pick = popupPick(items);
    if (pick >= 0 && pick < (int)entries.size())
        switchActiveProfile(entries[(size_t)pick].slug);
}

// Plug-in settings: the switches that do NOT follow a profile.
static void cmdPluginSettings() {
    if (SettingsMac::runPluginSettings(g_mllp)) {
        g_mllpAllowNonLoopbackGlobal = g_mllp.allowNonLoopback;

        const std::wstring beforeBind   = g_mllp.effectiveBindAddr();
        const int          beforeListen = g_mllp.listenPort;
        loadProfile();
        saveMllpConfig();

        if (g_listener.running() &&
            (!g_mllp.enabled || g_mllp.listenPort != beforeListen ||
             g_mllp.effectiveBindAddr() != beforeBind)) {
            g_listener.stop();
            updateListenerCheck();
            logEvent(L"Plugin", L"Listener stopped -- plug-in settings changed the bind target");
        }
    }
}

// Profile Settings (endpoint facets, connection, conformance rules).
static void runSettingsSeeded(const std::wstring& seedSeg, int seedField) {
    std::wstring dir = configDirW();
    if (dir.empty()) {
        alertError(@"PipeHat Settings", @"Could not locate the plugin config folder.");
        return;
    }

    const std::wstring before       = g_activeProfile;
    const std::wstring beforeBind   = g_mllp.effectiveBindAddr();
    const int          beforeListen = g_mllp.listenPort;
    if (SettingsMac::runProfileSettings(dir, g_activeProfile, g_mllp,
                                        seedSeg, seedField, &g_segmentDB)) {
        // The dialog edits the GLOBAL permission through cfg.allowNonLoopback.
        g_mllpAllowNonLoopbackGlobal = g_mllp.allowNonLoopback;

        const bool profileChanged = (g_activeProfile != before);
        loadProfile();
        saveMllpConfig();

        const bool endpointMoved = profileChanged ||
                                   g_mllp.listenPort != beforeListen ||
                                   g_mllp.effectiveBindAddr() != beforeBind;
        if (endpointMoved && g_listener.running()) {
            g_listener.stop();
            updateListenerCheck();
            logEvent(L"Profile", L"Listener stopped -- the bind target changed in Settings");
        }
        if (!g_mllp.enabled && g_listener.running()) {
            g_listener.stop();
            updateListenerCheck();
        }
        if (profileChanged)
            logEvent(L"Profile", L"Active profile changed in Settings to '" +
                                 activeProfileLabel() + L"'");
    }
}

static void cmdSettings() { runSettingsSeeded(std::wstring(), 0); }

// ── MLLP networking ──

static std::wstring mllpIniPath() {
    std::wstring dir = configDirW();
    if (dir.empty()) return std::wstring();
    return dir + L"/PipeHat.ini";
}

// Minimal ini read/write (GetPrivateProfileString analogue; two sections).
static std::unordered_map<std::string, std::string> readIni(const std::string& path) {
    std::unordered_map<std::string, std::string> kv;
    std::ifstream in(path.c_str(), std::ios::binary);
    if (!in) return kv;
    std::string line, section;
    while (std::getline(in, line)) {
        while (!line.empty() && (line.back() == '\r' || line.back() == '\n')) line.pop_back();
        size_t a = line.find_first_not_of(" \t");
        if (a == std::string::npos) continue;
        if (line[a] == ';' || line[a] == '#') continue;
        if (line[a] == '[') {
            size_t b = line.find(']', a);
            if (b != std::string::npos) section = line.substr(a + 1, b - a - 1);
            continue;
        }
        size_t eq = line.find('=', a);
        if (eq == std::string::npos) continue;
        std::string key = line.substr(a, eq - a);
        while (!key.empty() && (key.back() == ' ' || key.back() == '\t')) key.pop_back();
        std::string val = line.substr(eq + 1);
        size_t v = val.find_first_not_of(" \t");
        val = (v == std::string::npos) ? std::string() : val.substr(v);
        kv[section + "/" + key] = val;
    }
    return kv;
}

static void loadMllpConfig() {
    std::wstring ini = mllpIniPath();
    if (ini.empty() || !fileExistsW(ini)) return;
    auto kv = readIni(wToUtf8(ini));
    auto get = [&](const char* k, const std::string& def) {
        auto it = kv.find(k);
        return it == kv.end() ? def : it->second;
    };
    g_mllp.enabled = get("MLLP/Enabled", "0") != "0";
    g_mllp.host = utf8ToW(get("MLLP/Host", "127.0.0.1"));
    g_mllp.sendPort   = atoi(get("MLLP/SendPort", "2575").c_str());
    g_mllp.listenPort = atoi(get("MLLP/ListenPort", "2575").c_str());
    g_mllpAllowNonLoopbackGlobal = get("MLLP/AllowNonLoopback", "0") != "0";
    g_mllp.allowNonLoopback = g_mllpAllowNonLoopbackGlobal;
    g_mllp.bindAddr = utf8ToW(get("MLLP/BindAddr", "127.0.0.1"));
    g_mllp.saveReceived = get("MLLP/SaveReceived", "0") != "0";
    g_activeProfile = utf8ToW(get("Conformance/ActiveProfile", ""));
}

static void saveMllpConfig() {
    std::wstring ini = mllpIniPath();
    if (ini.empty()) return;
    std::string out;
    out += "[MLLP]\n";
    out += std::string("Enabled=") + (g_mllp.enabled ? "1" : "0") + "\n";
    out += "Host=" + wToUtf8(g_mllp.host) + "\n";
    out += "SendPort=" + std::to_string(g_mllp.sendPort) + "\n";
    out += "ListenPort=" + std::to_string(g_mllp.listenPort) + "\n";
    // The global opt-in is written from its own variable, never the ANDed one.
    out += std::string("AllowNonLoopback=") + (g_mllpAllowNonLoopbackGlobal ? "1" : "0") + "\n";
    out += "BindAddr=" + wToUtf8(g_mllp.bindAddr) + "\n";
    out += std::string("SaveReceived=") + (g_mllp.saveReceived ? "1" : "0") + "\n";
    out += "[Conformance]\n";
    out += "ActiveProfile=" + wToUtf8(g_activeProfile) + "\n";
    std::ofstream f(wToUtf8(ini).c_str(), std::ios::binary | std::ios::trunc);
    if (f) f.write(out.data(), (std::streamsize)out.size());
}

// Unique-ish control id for ACKs we generate (called on the listener thread).
static std::string genControlId() {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tmv;
    gmtime_r(&ts.tv_sec, &tmv);
    char b[32];
    snprintf(b, sizeof(b), "PH%02d%02d%02d%03d",
             tmv.tm_hour, tmv.tm_min, tmv.tm_sec, (int)(ts.tv_nsec / 1000000));
    return b;
}

// Cleartext-PHI confirmation: once per endpoint fingerprint, per session.
static bool confirmCleartextOnce() {
    const std::wstring fp = endpointFingerprint();
    for (const auto& s : g_mllpCleartextAcked)
        if (s == fp) return true;

    // SECURITY: the environment label can only ADD a confirmation here.
    if (endpoint::requiresExtraConfirm(g_endpoint.meta.environment)) {
        std::wstring pm =
            L"The active profile is marked PROD.\n\n" + activeProfileLabel() +
            L"\n\nSend to / listen on a PRODUCTION endpoint?";
        if (!alertYesNo(@"PipeHat MLLP \u2014 Production Endpoint", nsw(pm), true, true))
            return false;
    }

    std::wstring msg =
        L"Profile: " + activeProfileLabel() + L"\n" +
        L"Send to: " + g_mllp.host + L":" + std::to_wstring(g_mllp.sendPort) + L"\n" +
        L"Listener binds: " + g_mllp.effectiveBindAddr() + L":" +
        std::to_wstring(g_mllp.listenPort) + L"\n\n";
    msg +=
        L"MLLP sends and receives HL7 in CLEARTEXT over TCP.\n\n"
        L"Protected Health Information (PHI) will cross the network unencrypted. "
        L"Only use this over loopback or a trusted network.";
    if (g_mllp.saveReceived)
        msg += L"\n\nReceived messages are ALSO SAVED UNENCRYPTED under:\n"
               L"~/Library/Application Support/PipeHat/received\n"
               L"(Plugins > PipeHat > Clear Received Messages to purge.)";
    msg += L"\n\nContinue?";
    if (alertYesNo(@"PipeHat MLLP \u2014 Cleartext Warning", nsw(msg), true, false)) {
        g_mllpCleartextAcked.push_back(fp);
        return true;
    }
    return false;
}

static void updateListenerCheck() {
    if (g_mllpListenerItemIdx < 0) return;
    int cmdId = g_funcItems[g_mllpListenerItemIdx]._cmdID;
    npp(NPPM_SETMENUITEMCHECK, (uintptr_t)cmdId, g_listener.running() ? 1 : 0);
}

// Outcome of a replay run, marshaled back to the UI thread.
struct ReplaySummary {
    int total = 0;
    int sent = 0;
    int accepted = 0;
    int rejected = 0;
    int noAck = 0;
    int failed = 0;
    bool refreshed = false;
    std::string firstError;
};

// Handle an inbound MLLP message on the main thread: open it in a tab
// (optionally saving to disk first) and colour it.
static void handleInboundMessage(const std::string& payload) {
    std::string disp = normalizeToCRLF(payload);

    // Parse MSH-9 (type) and MSH-10 (control id) for the filename + log.
    auto segs = mllp::segments(payload);
    std::string type = "MSG", ctrl;
    for (auto& s : segs) {
        if (s.size() >= 4 && s.compare(0, 3, "MSH") == 0) {
            auto f = mllp::splitCh(s, s[3]);
            if (f.size() > 8 && !f[8].empty()) type = f[8];   // MSH-9
            if (f.size() > 9) ctrl = f[9];                    // MSH-10
            break;
        }
    }
    auto sanitize = [](std::string s) {
        for (auto& c : s) {
            bool ok = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') ||
                      (c >= 'a' && c <= 'z') || c == '_' || c == '-';
            if (!ok) c = '_';
        }
        return s;
    };
    time_t now = time(nullptr);
    struct tm tmv; localtime_r(&now, &tmv);
    struct timespec tsn; clock_gettime(CLOCK_REALTIME, &tsn);
    char ts[32];
    snprintf(ts, sizeof(ts), "%02d%02d%02d_%03d",
             tmv.tm_hour, tmv.tm_min, tmv.tm_sec, (int)(tsn.tv_nsec / 1000000));
    std::string fname = sanitize(type) + "_" +
                        (ctrl.empty() ? std::string() : sanitize(ctrl) + "_") + ts + ".hl7";

    size_t nsegs = segs.size();
    std::wstring wtype = utf8ToW(type), wctrl = utf8ToW(ctrl), wfname = utf8ToW(fname);

    // Only write PHI to disk when the user has opted in.
    bool savedToDisk = false;
    if (g_mllp.saveReceived) {
        std::string dir = receivedDirU8();
        if (!dir.empty()) {
            std::string path = dir + "/" + fname;
            std::ofstream out(path.c_str(), std::ios::binary);
            if (out) {
                out.write(disp.data(), (std::streamsize)disp.size());
                out.close();
                if (npp(NPPM_DOOPEN, 0, (intptr_t)path.c_str()))
                    savedToDisk = true;
            }
        }
    }

    auto finish = [=]() {
        ScintillaView& view = getCurrentView();
        applyHL7Styling(view);
        updateTreeVisibility(view);
        logEvent(L"MLLP", L"Inbound type=" + wtype + L" control=" + wctrl +
                 L" segments=" + std::to_wstring((int)nsegs) + L", ACK AA, " +
                 (savedToDisk ? (L"saved " + wfname) : std::wstring(L"in-memory (not saved)")));
    };

    if (savedToDisk) {
        finish();
    } else {
        newTabWithText(disp, ^{ finish(); });
    }
}

// Replay every message in the buffer, ONE MLLP FRAME PER MESSAGE.
static void cmdMllpReplay() {
    if (!g_mllp.enabled) {
        alertInfo(@"PipeHat MLLP",
            @"MLLP networking is disabled.\n\nEnable it in Plug-in Settings, then try again.");
        return;
    }
    ScintillaView& view = getCurrentView();
    if (!view.fnDirect) {
        alertInfo(@"PipeHat MLLP", @"No document is active.");
        return;
    }

    SciFnDirect fn = view.fnDirect;
    sptr_t ptr = view.ptrDirect;

    if (!confirmWrappedBeforeSend(fn, ptr, @"PipeHat MLLP \u2014 Wrapped Segment")) return;

    hl7::MessageIndex index = buildIndex(fn, ptr);
    if (index.empty()) {
        alertInfo(@"PipeHat MLLP",
            @"No HL7 messages found in this buffer.\n\nReplay needs at least one MSH.");
        return;
    }

    if (!confirmCleartextOnce()) return;

    // One wire message per span, segments joined with CR (the HL7 terminator).
    std::vector<std::string> messages;
    messages.reserve(index.count());
    for (const auto& span : index.spans()) {
        std::string msg;
        for (int li = span.startLine; li <= span.endLine; li++) {
            std::wstring wl = getLineW(fn, ptr, li);
            while (!wl.empty() && (wl.back() == L'\r' || wl.back() == L'\n')) wl.pop_back();
            if (wl.empty()) continue;
            msg += wToUtf8(wl);
            msg.push_back('\r');
        }
        if (!msg.empty()) messages.push_back(msg);
    }
    if (messages.empty()) {
        alertInfo(@"PipeHat MLLP", @"The messages in this buffer are empty.");
        return;
    }

    std::wstring prompt =
        L"Replay " + std::to_wstring(messages.size()) + L" message(s) to " +
        g_mllp.host + L":" + std::to_wstring(g_mllp.sendPort) +
        L"?\n\nEach message is sent as its own MLLP frame and ACKed separately."
        L"\n\nYes \u2014 refresh MSH-10 (control id) and MSH-7 (datetime) on each."
        L"\nRecommended: receivers deduplicate on control id, so replaying the "
        L"original ids can be silently discarded as duplicates."
        L"\nNo \u2014 send exactly as-is."
        L"\nCancel \u2014 do nothing.";
    int mode = alertYesNoCancel(@"PipeHat \u2014 Replay Messages", nsw(prompt), false);
    if (mode < 0) return;
    bool refresh = (mode == 1);

    if (refresh) {
        std::string stamp = hl7refresh::nowStamp();
        for (size_t i = 0; i < messages.size(); i++)
            messages[i] = hl7refresh::refresh(messages[i], stamp,
                                              hl7refresh::makeControlId(stamp, (int)i + 1));
    }

    std::string host = wToUtf8(g_mllp.host);
    unsigned short port = (unsigned short)g_mllp.sendPort;
    logEvent(L"MLLP", L"Replay initiated: " + std::to_wstring(messages.size()) +
                      L" message(s) to " + g_mllp.host + L":" + std::to_wstring(g_mllp.sendPort) +
                      L", refresh=" + (refresh ? L"yes" : L"no"));

    std::thread([host, port, messages, refresh]() {
        ReplaySummary s;
        s.total = (int)messages.size();
        s.refreshed = refresh;
        for (const auto& m : messages) {
            mllpnet::SendResult r = mllpnet::sendSync(host, port, m, 10000);
            if (!r.connected) {
                s.failed++;
                if (s.firstError.empty()) s.firstError = r.error;
                continue;
            }
            s.sent++;
            if (!r.gotAck) { s.noAck++; continue; }
            mllp::ParsedAck pa = mllp::parseAck(r.ack);
            if (mllp::isPositiveAck(pa.code)) s.accepted++; else s.rejected++;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            std::wstring msg = L"Replayed " + std::to_wstring(s.sent) + L" of " +
                               std::to_wstring(s.total) + L" message(s).\n\n";
            msg += L"Accepted (AA/CA):\t" + std::to_wstring(s.accepted) + L"\n";
            if (s.rejected) msg += L"Rejected (AE/AR):\t" + std::to_wstring(s.rejected) + L"\n";
            if (s.noAck)    msg += L"No ACK:\t\t"        + std::to_wstring(s.noAck) + L"\n";
            if (s.failed)   msg += L"Connect failed:\t"  + std::to_wstring(s.failed) + L"\n";
            msg += L"\nControl IDs: ";
            msg += s.refreshed ? L"refreshed (MSH-10/MSH-7 rewritten)"
                               : L"sent as-is \u2014 duplicates may be silently dropped by the receiver";
            if (!s.firstError.empty()) msg += L"\n\nFirst error: " + utf8ToW(s.firstError);

            bool clean = (s.failed == 0 && s.noAck == 0 && s.rejected == 0 &&
                          s.accepted == s.total);
            if (clean) alertInfo(@"PipeHat MLLP \u2014 Replay", nsw(msg));
            else       alertWarn(@"PipeHat MLLP \u2014 Replay", nsw(msg));

            logEvent(L"MLLP", L"Replay result: sent=" + std::to_wstring(s.sent) +
                              L"/" + std::to_wstring(s.total) +
                              L" accepted=" + std::to_wstring(s.accepted) +
                              L" rejected=" + std::to_wstring(s.rejected) +
                              L" noAck=" + std::to_wstring(s.noAck) +
                              L" failed=" + std::to_wstring(s.failed) +
                              L" refresh=" + (s.refreshed ? L"yes" : L"no"));
        });
    }).detach();
}

static void cmdMllpSend() {
    if (!g_mllp.enabled) {
        alertInfo(@"PipeHat MLLP",
            @"MLLP networking is disabled.\n\nEnable it in Plug-in Settings, then try again.");
        return;
    }
    ScintillaView& view = getCurrentView();
    if (!view.fnDirect) {
        alertInfo(@"PipeHat MLLP", @"No document is active.");
        return;
    }
    if (!confirmWrappedBeforeSend(view.fnDirect, view.ptrDirect,
                                  @"PipeHat MLLP \u2014 Wrapped Segment")) return;
    if (!confirmCleartextOnce()) return;

    int len = (int)view.fnDirect(view.ptrDirect, SCI_GETLENGTH, 0, 0);
    if (len <= 0) {
        alertInfo(@"PipeHat MLLP", @"The document is empty.");
        return;
    }
    std::string bytes(static_cast<size_t>(len) + 1, '\0');
    view.fnDirect(view.ptrDirect, SCI_GETTEXT, len + 1, (sptr_t)&bytes[0]);
    bytes.resize(len);

    // HL7 segments terminate with \r; normalize any \r\n / \n.
    std::string norm; norm.reserve(bytes.size());
    for (size_t i = 0; i < bytes.size(); ++i) {
        char c = bytes[i];
        if (c == '\r') { norm.push_back('\r'); if (i + 1 < bytes.size() && bytes[i + 1] == '\n') ++i; }
        else if (c == '\n') { norm.push_back('\r'); }
        else norm.push_back(c);
    }

    std::string host = wToUtf8(g_mllp.host);
    unsigned short port = (unsigned short)g_mllp.sendPort;
    logEvent(L"MLLP", L"Send initiated to " + g_mllp.host + L":" + std::to_wstring(g_mllp.sendPort));
    std::thread([host, port, norm]() {
        mllpnet::SendResult r = mllpnet::sendSync(host, port, norm, 10000);
        dispatch_async(dispatch_get_main_queue(), ^{
            std::wstring msg;
            bool warn = false, error = false;
            if (!r.connected) {
                msg = L"Send failed: " + utf8ToW(r.error); error = true;
            } else if (!r.gotAck) {
                msg = L"Message sent, but no ACK was received.\n" + utf8ToW(r.error);
                warn = true;
            } else {
                mllp::ParsedAck pa = mllp::parseAck(r.ack);
                std::wstring code = utf8ToW(pa.code);
                bool pos = mllp::isPositiveAck(pa.code);
                msg = (pos ? L"ACK (accepted): " : L"NAK: ") + code;
                if (!pa.controlId.empty()) msg += L"\nControl ID: " + utf8ToW(pa.controlId);
                if (!pa.text.empty())      msg += L"\n" + utf8ToW(pa.text);
                warn = !pos;
            }
            if (error)      alertError(@"PipeHat MLLP \u2014 Send", nsw(msg));
            else if (warn)  alertWarn(@"PipeHat MLLP \u2014 Send", nsw(msg));
            else            alertInfo(@"PipeHat MLLP \u2014 Send", nsw(msg));
            std::wstring res = !r.connected ? L"connect failed"
                             : !r.gotAck    ? L"no ACK"
                             : (L"ACK " + utf8ToW(mllp::parseAck(r.ack).code));
            logEvent(L"MLLP", L"Send result: " + res);
        });
    }).detach();
}

// Start or stop the MLLP listener.
static void cmdMllpToggleListener() {
    if (g_listener.running()) {
        g_listener.stop();
        updateListenerCheck();
        logEvent(L"MLLP", L"Listener stopped");
        alertInfo(@"PipeHat MLLP", @"MLLP listener stopped.");
        return;
    }
    if (!g_mllp.enabled) {
        alertInfo(@"PipeHat MLLP",
            @"MLLP networking is disabled.\n\nEnable it in Plug-in Settings, then try again.");
        return;
    }
    if (!confirmCleartextOnce()) return;

    std::wstring bindW = g_mllp.effectiveBindAddr();
    if (bindW != L"127.0.0.1") {
        if (!alertYesNo(@"PipeHat MLLP \u2014 Non-loopback bind",
                nsw(L"You are about to bind a NON-LOOPBACK interface (" + bindW + L").\n\n"
                    L"This exposes an HL7 receiver on your network that accepts inbound PHI "
                    L"in cleartext. Continue?"), true, true))
            return;
    }

    std::string bind = wToUtf8(bindW);
    unsigned short port = (unsigned short)g_mllp.listenPort;
    std::string err;
    mllpnet::Listener::Handler handler = [](const std::string& raw) -> std::string {
        // Marshal the inbound message to the UI thread for a new buffer.
        std::string copy = raw;
        dispatch_async(dispatch_get_main_queue(), ^{
            handleInboundMessage(copy);
        });
        mllp::AckResult ack = mllp::buildAck(raw, mllp::AckCode::AA, genControlId());
        return ack.ok ? ack.message : std::string();
    };

    if (g_listener.start(bind, port, handler, err)) {
        updateListenerCheck();
        logEvent(L"MLLP", L"Listener started on " + bindW + L":" + std::to_wstring((int)g_listener.port()));
        std::wstring m = L"MLLP listener started on " + bindW + L":" +
                         std::to_wstring((int)g_listener.port()) +
                         L".\n\nInbound messages open in new tabs and are auto-ACKed (AA).";
        alertInfo(@"PipeHat MLLP", nsw(m));
    } else {
        alertError(@"PipeHat MLLP", nsw(L"Could not start the listener: " + utf8ToW(err)));
    }
}

// ── Check Conformance ──
static void cmdCheckConformance() {
    ScintillaView& view = getCurrentView();
    if (!view.isHL7 || !view.fnDirect) {
        alertInfo(@"Check Conformance", @"No HL7 document is currently active.");
        return;
    }
    if (g_profile.ruleCount() == 0) {
        alertInfo(@"Check Conformance",
            @"No conformance rules are defined.\n\n"
            @"Open Profile Settings and add rules like:\n\n"
            @"    PID-8.values=M,F,O,U,A,N\n"
            @"    PID-5.max=48\n\n"
            @"Then re-run Check Conformance.");
        return;
    }

    SciFnDirect fn = view.fnDirect;
    sptr_t ptr = view.ptrDirect;

    fn(ptr, SCI_SETINDICATORCURRENT, INDIC_CONFORMANCE, 0);
    fn(ptr, SCI_INDICSETSTYLE, INDIC_CONFORMANCE, INDIC_SQUIGGLE);
    fn(ptr, SCI_INDICSETFORE, INDIC_CONFORMANCE, 0x0000FF); // red (BGR)
    int docLen = (int)fn(ptr, SCI_GETLENGTH, 0, 0);
    fn(ptr, SCI_INDICATORCLEARRANGE, 0, docLen);

    HL7Lexer lexer;
    int lineCount = (int)fn(ptr, SCI_GETLINECOUNT, 0, 0);
    hl7::MessageIndex index = buildIndex(fn, ptr);

    std::wstring report;
    int violations = 0;

    for (int li = 0; li < lineCount; li++) {
        int lineStart = (int)fn(ptr, SCI_POSITIONFROMLINE, li, 0);
        std::wstring wlStr = getLineW(fn, ptr, li);
        if (wlStr.size() < 3) continue;
        const wchar_t* wl = wlStr.c_str();

        HL7Delimiters dl = index.delimitersFor(li);
        wchar_t fieldSep = dl.fieldSep;
        wchar_t compSep  = dl.compSep;
        lexer.setDelimiters(dl);

        std::wstring segId = lexer.extractSegmentID(wl, (int)wlStr.size());
        if (segId.empty()) continue;
        bool isMSH = (segId == L"MSH");

        size_t pos = 0;
        int k = 0;
        while (pos <= wlStr.size()) {
            size_t sep = wlStr.find(fieldSep, pos);
            size_t end = (sep == std::wstring::npos) ? wlStr.size() : sep;
            if (k >= 1) {
                int fieldIdx = isMSH ? (k + 1) : k;
                std::wstring val = wlStr.substr(pos, end - pos);
                std::wstring v = g_profile.check(segId, fieldIdx, val, compSep);
                if (!v.empty()) {
                    violations++;
                    int prefixBytes = utf8LenRange(wl, (int)pos);
                    int tokBytes = utf8LenRange(wl + pos, (int)(end - pos));
                    if (tokBytes > 0) {
                        fn(ptr, SCI_SETINDICATORCURRENT, INDIC_CONFORMANCE, 0);
                        fn(ptr, SCI_INDICATORFILLRANGE, lineStart + prefixBytes, tokBytes);
                    }
                    if (violations <= 25)
                        report += L"Line " + std::to_wstring(li + 1) + L": " + v + L"\n";
                }
            }
            if (sep == std::wstring::npos) break;
            pos = sep + 1;
            k++;
        }
    }

    logEvent(L"CONFORMANCE", L"rules=" + std::to_wstring((int)g_profile.ruleCount()) +
             L" violations=" + std::to_wstring(violations));

    if (violations == 0) {
        alertInfo(@"Check Conformance",
            [NSString stringWithFormat:@"No conformance violations found (%zu rule(s) checked).",
                g_profile.ruleCount()]);
    } else {
        std::wstring out = L"Found " + std::to_wstring(violations) +
                           L" conformance violation(s):\n\n" + report;
        if (violations > 25) out += L"\n(showing first 25)";
        out += L"\n\nViolating fields are squiggle-underlined in the editor.";
        alertWarn(@"Check Conformance \u2014 Violations", nsw(out));
    }
}

// ── Pretty-print / join / validate ──
static void cmdPrettyPrint() {
    ScintillaView& view = getCurrentView();
    if (!view.isHL7 || !view.fnDirect) {
        alertInfo(@"Pretty-Print", @"No HL7 document is currently active.");
        return;
    }
    SciFnDirect fn = view.fnDirect;
    sptr_t ptr = view.ptrDirect;

    int len = (int)fn(ptr, SCI_GETLENGTH, 0, 0);
    if (len <= 0) return;
    std::string buf(static_cast<size_t>(len) + 1, '\0');
    fn(ptr, SCI_GETTEXT, len + 1, (sptr_t)&buf[0]);
    buf.resize(len);

    std::string out, cur;
    auto flush = [&]() {
        if (!cur.empty()) { if (!out.empty()) out += "\r\n"; out += cur; cur.clear(); }
    };
    for (char c : buf) {
        if (c == '\r' || c == '\n') flush();
        else cur += c;
    }
    flush();

    fn(ptr, SCI_BEGINUNDOACTION, 0, 0);
    fn(ptr, SCI_SETTEXT, 0, (sptr_t)out.c_str());
    fn(ptr, SCI_ENDUNDOACTION, 0, 0);

    view.lexer.reset();
    view.styler.styleAll();
    setFoldLevels(view);
    g_treeView.refresh(view.handle, view.fnDirect, view.ptrDirect, view.lexer, g_segmentDB);
}

static void cmdJoinWrappedSegments() {
    ScintillaView& view = getCurrentView();
    if (!view.isHL7 || !view.fnDirect) {
        alertInfo(@"Join Wrapped Segments", @"No HL7 document is currently active.");
        return;
    }
    SciFnDirect fn = view.fnDirect;
    sptr_t ptr = view.ptrDirect;

    std::vector<int> cont = collectContinuationLines(fn, ptr);
    if (cont.empty()) {
        alertInfo(@"Join Wrapped Segments",
            @"No wrapped segments found. Every line in this document starts with a segment ID.");
        return;
    }

    // Descending, so each deletion leaves the remaining positions intact.
    fn(ptr, SCI_BEGINUNDOACTION, 0, 0);
    for (int i = (int)cont.size() - 1; i >= 0; i--) {
        int li = cont[i];
        if (li <= 0) continue;
        sptr_t from = fn(ptr, SCI_GETLINEENDPOSITION, li - 1, 0);
        sptr_t to   = fn(ptr, SCI_POSITIONFROMLINE, li, 0);
        if (to <= from) continue;
        fn(ptr, SCI_SETTARGETRANGE, (uptr_t)from, to);
        fn(ptr, SCI_REPLACETARGET, 0, (sptr_t)"");
    }
    fn(ptr, SCI_ENDUNDOACTION, 0, 0);

    view.lexer.reset();
    view.styler.styleAll();
    setFoldLevels(view);
    g_treeView.refresh(view.handle, view.fnDirect, view.ptrDirect, view.lexer, g_segmentDB);

    logEvent(L"Repair", L"Joined " + std::to_wstring(cont.size()) + L" wrapped segment line(s)");

    std::wstring msg = L"Joined " + std::to_wstring(cont.size()) +
                       (cont.size() == 1 ? L" wrapped line back into the segment above it."
                                         : L" wrapped lines back into the segments above them.") +
                       L"\n\nUndo (\u2318Z) reverses this.";
    alertInfo(@"Join Wrapped Segments", nsw(msg));
}

static void cmdValidate() {
    ScintillaView& view = getCurrentView();
    if (!view.isHL7 || !view.fnDirect) {
        alertInfo(@"Validate Message", @"No HL7 document is currently active.");
        return;
    }
    SciFnDirect fn = view.fnDirect;
    sptr_t ptr = view.ptrDirect;

    int lineCount = (int)fn(ptr, SCI_GETLINECOUNT, 0, 0);
    std::vector<std::wstring> lines;
    lines.reserve(lineCount);
    for (int li = 0; li < lineCount; li++)
        lines.push_back(getLineW(fn, ptr, li));

    // Validate each message on its own, with its own delimiters.
    hl7::MessageIndex index = buildIndex(fn, ptr);
    std::vector<hl7val::Finding> findings;

    if (index.empty()) {
        HL7Delimiters d;
        findings = hl7val::validate(lines, d.fieldSep, d.escapeSep);
    } else {
        for (const auto& span : index.spans()) {
            std::vector<std::wstring> slice(lines.begin() + span.startLine,
                                            lines.begin() + span.endLine + 1);
            for (auto& f : hl7val::validate(slice, span.delims.fieldSep, span.delims.escapeSep)) {
                f.line += span.startLine;
                findings.push_back(f);
            }
        }
    }

    fn(ptr, SCI_SETINDICATORCURRENT, INDIC_VALIDATION, 0);
    fn(ptr, SCI_INDICSETSTYLE, INDIC_VALIDATION, INDIC_SQUIGGLE);
    fn(ptr, SCI_INDICSETFORE, INDIC_VALIDATION, 0x00A5FF); // orange (BGR)
    fn(ptr, SCI_INDICATORCLEARRANGE, 0, (int)fn(ptr, SCI_GETLENGTH, 0, 0));

    std::wstring report;
    int shown = 0;
    for (const auto& fnd : findings) {
        int lineStart = (int)fn(ptr, SCI_POSITIONFROMLINE, fnd.line, 0);
        const std::wstring& wl = lines[fnd.line];
        int fillStart, fillLen;
        if (fnd.wcharLen <= 0) {
            int lineEnd = (int)fn(ptr, SCI_GETLINEENDPOSITION, fnd.line, 0);
            fillStart = lineStart;
            fillLen = lineEnd - lineStart;
        } else {
            int prefixBytes = utf8LenRange(wl.c_str(), fnd.wcharStart);
            int spanBytes = utf8LenRange(wl.c_str() + fnd.wcharStart, fnd.wcharLen);
            fillStart = lineStart + prefixBytes;
            fillLen = spanBytes;
        }
        if (fillLen > 0) {
            fn(ptr, SCI_SETINDICATORCURRENT, INDIC_VALIDATION, 0);
            fn(ptr, SCI_INDICATORFILLRANGE, fillStart, fillLen);
        }
        if (++shown <= 25)
            report += L"Line " + std::to_wstring(fnd.line + 1) + L": " + fnd.message + L"\n";
    }

    logEvent(L"VALIDATE", L"findings=" + std::to_wstring((int)findings.size()));

    if (findings.empty()) {
        alertInfo(@"Validate Message", @"No structural problems found.");
    } else {
        std::wstring out = L"Found " + std::to_wstring((int)findings.size()) +
                           L" structural finding(s):\n\n" + report;
        if ((int)findings.size() > 25) out += L"\n(showing first 25)";
        out += L"\n\nThese are advisory \u2014 real-world dialects may be fine. "
               L"Flagged spans are squiggle-underlined.";
        alertWarn(@"Validate Message \u2014 Findings", nsw(out));
    }
}

// ── Compare two open messages side by side ──
struct SegOcc {
    std::wstring key;                          // "SEG#occurrence"
    int line = 0;
    int lineStartByte = 0;
    bool isMSH = false;
    std::vector<std::wstring> fields;
    std::vector<std::pair<int, int>> ranges;
};

static std::vector<SegOcc> indexDocForDiff(SciFnDirect fn, sptr_t ptr) {
    std::vector<SegOcc> out;
    if (!fn) return out;

    HL7Lexer lexer;
    int lineCount = (int)fn(ptr, SCI_GETLINECOUNT, 0, 0);
    hl7::MessageIndex index = buildIndex(fn, ptr);

    std::unordered_map<std::wstring, int> occ;
    for (int li = 0; li < lineCount; li++) {
        std::wstring wl = getLineW(fn, ptr, li);
        if (wl.size() < 3) continue;

        wchar_t fieldSep = index.delimitersFor(li).fieldSep;
        lexer.setDelimiters(index.delimitersFor(li));

        std::wstring seg = lexer.extractSegmentID(wl.c_str(), (int)wl.size());
        if (seg.empty()) continue;

        SegOcc so;
        so.key = seg + L"#" + std::to_wstring(++occ[seg]);
        so.line = li;
        so.lineStartByte = (int)fn(ptr, SCI_POSITIONFROMLINE, li, 0);
        so.isMSH = (seg == L"MSH");

        const wchar_t* w = wl.c_str();
        size_t pos = 0;
        while (pos <= wl.size()) {
            size_t sep = wl.find(fieldSep, pos);
            size_t end = (sep == std::wstring::npos) ? wl.size() : sep;
            int prefixBytes = utf8LenRange(w, (int)pos);
            int tokBytes = utf8LenRange(w + pos, (int)(end - pos));
            so.fields.push_back(wl.substr(pos, end - pos));
            so.ranges.push_back({ so.lineStartByte + prefixBytes,
                                  so.lineStartByte + prefixBytes + tokBytes });
            if (sep == std::wstring::npos) break;
            pos = sep + 1;
        }
        out.push_back(std::move(so));
    }
    return out;
}

static void setupDiffIndicator(SciFnDirect fn, sptr_t ptr) {
    fn(ptr, SCI_SETINDICATORCURRENT, INDIC_DIFF, 0);
    fn(ptr, SCI_INDICSETSTYLE, INDIC_DIFF, INDIC_STRAIGHTBOX);
    fn(ptr, SCI_INDICSETFORE, INDIC_DIFF, 0x0080FF);   // orange (BGR)
    fn(ptr, SCI_INDICSETALPHA, INDIC_DIFF, 70);
    fn(ptr, SCI_INDICSETOUTLINEALPHA, INDIC_DIFF, 160);
    int dl = (int)fn(ptr, SCI_GETLENGTH, 0, 0);
    fn(ptr, SCI_INDICATORCLEARRANGE, 0, dl);
}

static void fillDiff(SciFnDirect fn, sptr_t ptr, int a, int b) {
    if (b > a) {
        fn(ptr, SCI_SETINDICATORCURRENT, INDIC_DIFF, 0);
        fn(ptr, SCI_INDICATORFILLRANGE, a, b - a);
    }
}

static void cmdCompareViews() {
    SciFnDirect fnA = sciDirectTrampoline;
    sptr_t ptrA = (sptr_t)(uintptr_t)g_nppData._scintillaMainHandle;
    SciFnDirect fnB = sciDirectTrampoline;
    sptr_t ptrB = (sptr_t)(uintptr_t)g_nppData._scintillaSecondHandle;

    // The sub view's handle routes nowhere when the second view is not open,
    // so gate on the host's per-view file counts first.
    bool subInUse = npp(NPPM_GETNBOPENFILES, 0, 2 /*SECOND_VIEW*/) > 0;
    int lenA = (int)fnA(ptrA, SCI_GETLENGTH, 0, 0);
    int lenB = subInUse ? (int)fnB(ptrB, SCI_GETLENGTH, 0, 0) : 0;
    if (lenA == 0 || lenB == 0) {
        alertInfo(@"Compare Views",
            @"Compare Views needs a message open in EACH of the two views.\n\n"
            @"Open the first message, then move or clone the second into the other "
            @"view (View > Move/Clone Current Document > Move to Other View), and "
            @"run Compare Views again.");
        return;
    }

    std::vector<SegOcc> A = indexDocForDiff(fnA, ptrA);
    std::vector<SegOcc> B = indexDocForDiff(fnB, ptrB);
    setupDiffIndicator(fnA, ptrA);
    setupDiffIndicator(fnB, ptrB);

    std::unordered_map<std::wstring, int> bIndex;
    for (int i = 0; i < (int)B.size(); i++) bIndex[B[i].key] = i;
    std::unordered_map<std::wstring, bool> aSeen;

    int diffs = 0;
    std::wstring report;
    auto note = [&](const std::wstring& s) { if (diffs <= 40) report += s + L"\n"; };

    for (auto& sa : A) {
        aSeen[sa.key] = true;
        auto it = bIndex.find(sa.key);
        if (it == bIndex.end()) {
            int end = (int)fnA(ptrA, SCI_GETLINEENDPOSITION, sa.line, 0);
            fillDiff(fnA, ptrA, sa.lineStartByte, end);
            diffs++; note(L"- " + sa.key + L"  (only in left view)");
            continue;
        }
        SegOcc& sb = B[it->second];
        int maxF = (int)(sa.fields.size() > sb.fields.size() ? sa.fields.size() : sb.fields.size());
        for (int k = 1; k < maxF; k++) {
            if (sa.isMSH) { int mshNo = k + 1; if (mshNo == 7 || mshNo == 10) continue; } // volatile
            std::wstring va = k < (int)sa.fields.size() ? sa.fields[k] : std::wstring();
            std::wstring vb = k < (int)sb.fields.size() ? sb.fields[k] : std::wstring();
            if (va != vb) {
                diffs++;
                if (k < (int)sa.ranges.size()) fillDiff(fnA, ptrA, sa.ranges[k].first, sa.ranges[k].second);
                if (k < (int)sb.ranges.size()) fillDiff(fnB, ptrB, sb.ranges[k].first, sb.ranges[k].second);
                int fieldNo = sa.isMSH ? (k + 1) : k;
                std::wstring segId = sa.key.substr(0, sa.key.find(L'#'));
                note(L"~ " + segId + L"-" + std::to_wstring(fieldNo) +
                     L":  '" + va + L"'  vs  '" + vb + L"'");
            }
        }
    }
    for (auto& sb : B) {
        if (!aSeen.count(sb.key)) {
            int end = (int)fnB(ptrB, SCI_GETLINEENDPOSITION, sb.line, 0);
            fillDiff(fnB, ptrB, sb.lineStartByte, end);
            diffs++; note(L"+ " + sb.key + L"  (only in right view)");
        }
    }

    if (diffs == 0) {
        alertInfo(@"Compare Views",
            @"The two messages match (ignoring MSH-7 datetime and MSH-10 control id).");
    } else {
        std::wstring out = L"Found " + std::to_wstring(diffs) +
            L" difference(s). Differing fields are highlighted in both panes.\n\n" + report;
        if (diffs > 40) out += L"\n(showing first 40)";
        alertWarn(@"Compare Views \u2014 Differences", nsw(out));
    }
}

// ── Copy field path ──
struct CaretField {
    bool ok = false;
    std::wstring path;
    int fieldStartByte = 0;
    int fieldEndByte = 0;
};

static CaretField analyzeCaretField(SciFnDirect fn, sptr_t ptr, int caretPos) {
    CaretField r;
    if (!fn) return r;

    HL7Lexer lexer;
    hl7::MessageIndex index = buildIndex(fn, ptr);

    int line = (int)fn(ptr, SCI_LINEFROMPOSITION, caretPos, 0);

    HL7Delimiters dl = index.delimitersFor(line);
    lexer.setDelimiters(dl);
    wchar_t fieldSep = dl.fieldSep;
    wchar_t compSep  = dl.compSep;
    wchar_t subSep   = dl.subcompSep;

    int lineStart = (int)fn(ptr, SCI_POSITIONFROMLINE, line, 0);
    std::string u8 = getLineUtf8(fn, ptr, line);
    std::wstring w = utf8ToW(u8);
    std::wstring segId = lexer.extractSegmentID(w.c_str(), (int)w.size());
    if (segId.empty()) return r;
    bool isMSH = (segId == L"MSH");

    int caretByte = caretPos - lineStart;
    int caretW = wcharLenOfUtf8Prefix(u8, caretByte);

    // Locate the field the caret sits in and its wchar range.
    int curField = 0, fStartW = 0, fEndW = (int)w.size();
    {
        int fieldIndex = 0, startW = 0;
        for (int i = 0; i <= (int)w.size(); i++) {
            bool atSep = (i < (int)w.size() && w[i] == fieldSep);
            bool atEnd = (i == (int)w.size());
            if (atSep || atEnd) {
                if (caretW >= startW && caretW <= i) { fStartW = startW; fEndW = i; curField = fieldIndex; break; }
                fieldIndex++; startW = i + 1;
            }
        }
    }

    if (curField == 0) {   // caret in the segment id itself
        int endBytes = utf8LenRange(w.c_str(), fEndW);
        r.ok = true; r.path = segId;
        r.fieldStartByte = lineStart;
        r.fieldEndByte = lineStart + endBytes;
        return r;
    }

    int fieldNo = isMSH ? (curField + 1) : curField;
    std::wstring field = w.substr(fStartW, fEndW - fStartW);
    int caretInField = caretW - fStartW;

    int compNo = 1, cStart = 0, cEnd = (int)field.size();
    {
        int idx = 1, start = 0;
        for (int i = 0; i <= (int)field.size(); i++) {
            bool atSep = (i < (int)field.size() && field[i] == compSep);
            bool atEnd = (i == (int)field.size());
            if (atSep || atEnd) {
                if (caretInField >= start && caretInField <= i) { compNo = idx; cStart = start; cEnd = i; break; }
                idx++; start = i + 1;
            }
        }
    }
    std::wstring comp = field.substr(cStart, cEnd - cStart);
    int caretInComp = caretInField - cStart;
    int subNo = 1;
    {
        int idx = 1, start = 0;
        for (int i = 0; i <= (int)comp.size(); i++) {
            bool atSep = (i < (int)comp.size() && comp[i] == subSep);
            bool atEnd = (i == (int)comp.size());
            if (atSep || atEnd) {
                if (caretInComp >= start && caretInComp <= i) { subNo = idx; break; }
                idx++; start = i + 1;
            }
        }
    }

    r.path = segId + L"-" + std::to_wstring(fieldNo);
    if (field.find(compSep) != std::wstring::npos) {
        r.path += L"." + std::to_wstring(compNo);
        if (comp.find(subSep) != std::wstring::npos)
            r.path += L"." + std::to_wstring(subNo);
    }

    int preBytes = utf8LenRange(w.c_str(), fStartW);
    int fldBytes = utf8LenRange(w.c_str() + fStartW, fEndW - fStartW);
    r.ok = true;
    r.fieldStartByte = lineStart + preBytes;
    r.fieldEndByte = lineStart + preBytes + fldBytes;
    return r;
}

static void cmdCopyFieldPath() {
    ScintillaView& view = getCurrentView();
    if (!view.isHL7 || !view.fnDirect) {
        alertInfo(@"Copy Field Path", @"No HL7 document is currently active.");
        return;
    }
    int pos = (int)view.fnDirect(view.ptrDirect, SCI_GETCURRENTPOS, 0, 0);
    CaretField cf = analyzeCaretField(view.fnDirect, view.ptrDirect, pos);
    if (!cf.ok) {
        alertInfo(@"Copy Field Path", @"Place the caret inside a segment first.");
        return;
    }

    NSPasteboard* pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:nsw(cf.path) forType:NSPasteboardTypeString];

    std::string tip = wToUtf8(L"Copied: " + cf.path);
    view.fnDirect(view.ptrDirect, SCI_CALLTIPSHOW, pos, (sptr_t)tip.c_str());
}

static void cmdAddRuleFromField() {
    ScintillaView& view = getCurrentView();
    if (!view.isHL7 || !view.fnDirect) {
        alertInfo(@"Add Rule from Field", @"No HL7 document is currently active.");
        return;
    }
    int pos = (int)view.fnDirect(view.ptrDirect, SCI_GETCURRENTPOS, 0, 0);
    CaretField cf = analyzeCaretField(view.fnDirect, view.ptrDirect, pos);
    size_t dash = cf.ok ? cf.path.find(L'-') : std::wstring::npos;
    if (!cf.ok || dash == std::wstring::npos) {
        alertInfo(@"Add Rule from Field",
                  @"Place the caret inside a field (not the segment id) first.");
        return;
    }
    std::wstring seg = cf.path.substr(0, dash);
    std::wstring rest = cf.path.substr(dash + 1);
    size_t dot = rest.find(L'.');
    int fieldNo = (int)wcstol((dot == std::wstring::npos ? rest : rest.substr(0, dot)).c_str(),
                              nullptr, 10);
    if (seg.empty() || fieldNo <= 0) return;

    logEvent(L"CONFORMANCE", L"Add rule from field " + seg + L"-" + std::to_wstring(fieldNo));
    runSettingsSeeded(seg, fieldNo);
}

// ── Copy as rich text (RTF) ──
static std::string buildRtf(SciFnDirect fn, sptr_t ptr) {
    HL7Lexer lexer;
    int lineCount = (int)fn(ptr, SCI_GETLINECOUNT, 0, 0);
    hl7::MessageIndex index = buildIndex(fn, ptr);

    std::string rtf =
        "{\\rtf1\\ansi\\deff0"
        "{\\fonttbl{\\f0\\fmodern Menlo;}}"
        "{\\colortbl;"
        "\\red0\\green0\\blue192;"      // 1 segment id (blue)
        "\\red200\\green102\\blue20;"   // 2 field separator (orange)
        "\\red136\\green136\\blue136;"  // 3 component/rep/sub separators (gray)
        "\\red32\\green32\\blue32;"     // 4 field value (dark)
        "\\red0\\green136\\blue136;"    // 5 escape sequence (teal)
        "\\red230\\green240\\blue246;"  // 6 alternate field background (light)
        "}"
        "\\f0\\fs20 ";

    auto emit = [&](const wchar_t* s, int n) {
        for (int i = 0; i < n; i++) {
            wchar_t c = s[i];
            if (c == L'\\' || c == L'{' || c == L'}') { rtf.push_back('\\'); rtf.push_back((char)c); }
            else if (c == L'\t') { rtf += "\\tab "; }
            else if (c >= 32 && c < 128) { rtf.push_back((char)c); }
            else if ((uint32_t)c >= 128 && (uint32_t)c <= 0xFFFF) {
                // RTF \u takes a SIGNED 16-bit decimal.
                rtf += "\\u" + std::to_string((int)(int16_t)(uint16_t)c) + "?";
            } else if ((uint32_t)c > 0xFFFF) {
                // Encode supplementary code points as a surrogate pair.
                uint32_t v = (uint32_t)c - 0x10000;
                uint16_t hi = (uint16_t)(0xD800 + (v >> 10));
                uint16_t lo = (uint16_t)(0xDC00 + (v & 0x3FF));
                rtf += "\\u" + std::to_string((int)(int16_t)hi) + "?";
                rtf += "\\u" + std::to_string((int)(int16_t)lo) + "?";
            }
        }
    };

    for (int li = 0; li < lineCount; li++) {
        std::wstring wl = getLineW(fn, ptr, li);
        while (!wl.empty() && (wl.back() == L'\r' || wl.back() == L'\n')) wl.pop_back();
        if (!wl.empty()) {
            lexer.setDelimiters(index.delimitersFor(li));
            std::vector<HL7Token> tokens;
            lexer.tokenize(wl.c_str(), (int)wl.size(), tokens);
            int fieldIdx = 0;
            for (const auto& tok : tokens) {
                int cf = 4; bool alt = false, bold = false;
                switch (tok.type) {
                    case HL7TokenType::SEGMENT_ID:    cf = 1; bold = true; break;
                    case HL7TokenType::FIELD_SEP:     cf = 2; fieldIdx++; break;
                    case HL7TokenType::COMPONENT_SEP:
                    case HL7TokenType::REPEAT_SEP:
                    case HL7TokenType::SUBCOMP_SEP:   cf = 3; break;
                    case HL7TokenType::ESCAPE_SEQ:    cf = 5; bold = true; break;
                    case HL7TokenType::FIELD_VALUE:   cf = 4; alt = ((fieldIdx & 1) == 0); break;
                }
                rtf += "\\cf" + std::to_string(cf);
                if (bold) rtf += "\\b";
                if (alt) rtf += "\\highlight6";
                rtf += " ";
                emit(wl.c_str() + tok.startPos, tok.length);
                if (bold) rtf += "\\b0";
                if (alt) rtf += "\\highlight0";
            }
        }
        rtf += "\\par\n";
    }
    rtf += "}";
    return rtf;
}

static void cmdCopyRichText() {
    ScintillaView& view = getCurrentView();
    if (!view.isHL7 || !view.fnDirect) {
        alertInfo(@"Copy as Rich Text", @"No HL7 document is currently active.");
        return;
    }
    SciFnDirect fn = view.fnDirect;
    sptr_t ptr = view.ptrDirect;

    std::string rtf = buildRtf(fn, ptr);

    int len = (int)fn(ptr, SCI_GETLENGTH, 0, 0);
    std::string u8(static_cast<size_t>(len) + 1, '\0');
    fn(ptr, SCI_GETTEXT, len + 1, (sptr_t)&u8[0]);
    u8.resize(len);

    NSPasteboard* pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    NSData* rtfData = [NSData dataWithBytes:rtf.data() length:rtf.size()];
    [pb setData:rtfData forType:NSPasteboardTypeRTF];
    [pb setString:nsu(u8) forType:NSPasteboardTypeString];

    int pos = (int)fn(ptr, SCI_GETCURRENTPOS, 0, 0);
    const char* tip = "Copied as rich text - paste into Pages / Word / Mail to keep colors";
    fn(ptr, SCI_CALLTIPSHOW, pos, (sptr_t)tip);
}

// Subtly box the field the caret is in, updated as the caret moves.
static void highlightCurrentField(ScintillaView& view) {
    SciFnDirect fn = view.fnDirect;
    sptr_t ptr = view.ptrDirect;
    if (!fn) return;

    fn(ptr, SCI_SETINDICATORCURRENT, INDIC_CURFIELD, 0);
    fn(ptr, SCI_INDICSETSTYLE, INDIC_CURFIELD, INDIC_STRAIGHTBOX);
    fn(ptr, SCI_INDICSETFORE, INDIC_CURFIELD, 0xC08040);  // soft blue (BGR)
    fn(ptr, SCI_INDICSETALPHA, INDIC_CURFIELD, 40);
    fn(ptr, SCI_INDICSETOUTLINEALPHA, INDIC_CURFIELD, 90);

    int docLen = (int)fn(ptr, SCI_GETLENGTH, 0, 0);
    fn(ptr, SCI_INDICATORCLEARRANGE, 0, docLen);

    int pos = (int)fn(ptr, SCI_GETCURRENTPOS, 0, 0);
    CaretField cf = analyzeCaretField(fn, ptr, pos);
    if (cf.ok && cf.fieldEndByte > cf.fieldStartByte) {
        fn(ptr, SCI_SETINDICATORCURRENT, INDIC_CURFIELD, 0);
        fn(ptr, SCI_INDICATORFILLRANGE, cf.fieldStartByte, cf.fieldEndByte - cf.fieldStartByte);
    }
}

// ── Menu commands ──
static void cmdAbout() {
    alertInfo(@"About PipeHat",
        @"PipeHat " HL7_PLUGIN_VERSION " (macOS)\n"
        @"HL7 v2.x for Nextpad++\n\n"
        @"A viewer and toolkit for HL7 messages: syntax highlighting, field\n"
        @"tooltips, message tree, PHI scrubbing, conformance and structural\n"
        @"validation, side-by-side compare, external transforms, and MLLP\n"
        @"send/receive.\n\n"
        @"Activates on MSH / FHS / BHS content or a .hl7 file.\n\n"
        @"macOS port of PipeHat " HL7_PLUGIN_UPSTREAM " \u00A9 2026 Shawn Iachetta, MIT.\n"
        @"github.com/iacsha/PipeHat-npp");
}

static void cmdToggleFold() {
    ScintillaView& view = getCurrentView();
    if (!view.isHL7 || !view.handle) return;

    int lineCount = (int)view.fnDirect(view.ptrDirect, SCI_GETLINECOUNT, 0, 0);
    for (int i = 0; i < lineCount; i++) {
        int level = (int)view.fnDirect(view.ptrDirect, SCI_GETFOLDLEVEL, i, 0);
        if (level & SC_FOLDLEVELHEADERFLAG) {
            view.fnDirect(view.ptrDirect, SCI_TOGGLEFOLD, i, 0);
        }
    }
}

static void cmdShowTree() {
    // Toggle intent; visibility is reconciled against whether the current
    // buffer is HL7. Intent is "sticky".
    g_treeIntent = !g_treeIntent;
    updateTreeVisibility(getCurrentView());
}

static void moveToField(bool forward) {
    ScintillaView& view = getCurrentView();
    if (!view.isHL7 || !view.fnDirect) return;

    SciFnDirect fn = view.fnDirect;
    sptr_t ptr = view.ptrDirect;
    char sep = (char)view.lexer.delimiters().fieldSep;

    int pos = (int)fn(ptr, SCI_GETCURRENTPOS, 0, 0);
    int line = (int)fn(ptr, SCI_LINEFROMPOSITION, pos, 0);
    int lineStart = (int)fn(ptr, SCI_POSITIONFROMLINE, line, 0);
    int lineEnd = (int)fn(ptr, SCI_GETLINEENDPOSITION, line, 0);

    int target;
    if (forward) {
        target = lineEnd;
        for (int p = pos; p < lineEnd; p++) {
            if ((char)fn(ptr, SCI_GETCHARAT, p, 0) == sep) { target = p + 1; break; }
        }
    } else {
        target = lineStart;
        for (int p = pos - 2; p >= lineStart; p--) {
            if ((char)fn(ptr, SCI_GETCHARAT, p, 0) == sep) { target = p + 1; break; }
        }
    }
    fn(ptr, SCI_GOTOPOS, target, 0);
}

static void cmdNextField() { moveToField(true); }
static void cmdPrevField() { moveToField(false); }

static void showCalltip(SciFnDirect fn, sptr_t ptr, const std::wstring& text) {
    int pos = (int)fn(ptr, SCI_GETCURRENTPOS, 0, 0);
    std::string utf8 = wToUtf8(text);
    fn(ptr, SCI_CALLTIPSHOW, pos, (sptr_t)utf8.c_str());
}

static void moveToMessage(bool forward) {
    ScintillaView& view = getCurrentView();
    if (!view.handle || !view.fnDirect) return;
    SciFnDirect fn = view.fnDirect;
    sptr_t ptr = view.ptrDirect;

    hl7::MessageIndex index = buildIndex(fn, ptr);
    if (index.empty()) {
        showCalltip(fn, ptr, L"No HL7 messages found in this buffer.");
        return;
    }

    int caretPos  = (int)fn(ptr, SCI_GETCURRENTPOS, 0, 0);
    int caretLine = (int)fn(ptr, SCI_LINEFROMPOSITION, caretPos, 0);

    int target = forward ? index.nextStartLine(caretLine) : index.prevStartLine(caretLine);
    if (target < 0) {
        showCalltip(fn, ptr, forward ? L"Already at the last message."
                                     : L"Already at the first message.");
        return;
    }

    fn(ptr, SCI_GOTOLINE, target, 0);
    fn(ptr, SCI_SCROLLCARET, 0, 0);

    int mi = index.indexAt(target);
    if (mi < 0) return;
    const hl7::MessageSpan* s = index.at((size_t)mi);
    std::wstring msg = L"Message " + std::to_wstring(mi + 1) + L" of " +
                       std::to_wstring(index.count());
    if (!s->type.empty())      msg += L"  \u2014  " + s->type;
    if (!s->controlId.empty()) msg += L"  [" + s->controlId + L"]";
    showCalltip(fn, ptr, msg);
}
static void cmdNextMessage() { moveToMessage(true); }
static void cmdPrevMessage() { moveToMessage(false); }

// Manually force HL7 mode on the current buffer, bypassing auto-detection.
static void cmdEnableHL7() {
    ScintillaView& view = getCurrentView();
    if (!view.handle || !view.fnDirect) return;
    applyHL7Styling(view);
    updateTreeVisibility(view);
}

// ── Plugin exports ──
extern "C" {

NPP_EXPORT void setInfo(NppData notepadPlusData) {
    g_nppData = notepadPlusData;
    initScintillaView(g_viewMain, (uintptr_t)notepadPlusData._scintillaMainHandle);
    initScintillaView(g_viewSub, (uintptr_t)notepadPlusData._scintillaSecondHandle);
}

NPP_EXPORT const char* getName() {
    return HL7_PLUGIN_NAME;
}

NPP_EXPORT FuncItem* getFuncsArray(int* nbF) {
    g_nbFuncItems = 0;
    g_nbShortcuts = 0;

    // ⌃⌥⇧ chords mirror the Windows Ctrl+Alt+Shift defaults. The host only
    // wires chords carrying Control or Command, and VK 39 (Right) has no mac
    // mapping, so Next Field ships menu-only.
    auto chord = [&](unsigned char key) -> ShortcutKey* {
        ShortcutKey* sk = &g_shortcuts[g_nbShortcuts++];
        sk->_isCtrl = true; sk->_isAlt = true; sk->_isShift = true; sk->_isCmd = false;
        sk->_key = key;
        return sk;
    };
    auto add = [&](const char* name, PFUNCPLUGINCMD fn, ShortcutKey* sk) -> int {
        FuncItem* fi = &g_funcItems[g_nbFuncItems];
        memset(fi, 0, sizeof(*fi));
        strncpy(fi->_itemName, name, NPP_MENU_ITEM_SIZE - 1);
        fi->_pFunc = fn;
        fi->_pShKey = sk;
        return g_nbFuncItems++;
    };

    add("Scrub PHI", cmdScrubPHI, chord('H'));
    add("Enable HL7 Highlighting", cmdEnableHL7, chord('E'));
    g_treeToggleItemIdx =
    add("Show HL7 Tree View", cmdShowTree, chord('T'));
    add("Next Field", cmdNextField, nullptr);
    add("Previous Field", cmdPrevField, chord(37 /*VK_LEFT*/));
    add("Next Message", cmdNextMessage, chord(34 /*VK_NEXT (PgDn)*/));
    add("Previous Message", cmdPrevMessage, chord(33 /*VK_PRIOR (PgUp)*/));
    add("Check Conformance", cmdCheckConformance, chord('C'));
    add("Validate Message", cmdValidate, chord('V'));
    add("Compare Views (side by side)", cmdCompareViews, chord('D'));
    add("Pretty-Print (segments per line)", cmdPrettyPrint, chord('R'));
    add("Join Wrapped Segments", cmdJoinWrappedSegments, chord('J'));
    add("Toggle HL7 Folding", cmdToggleFold, chord('G'));
    add("Profile Settings...", cmdSettings, chord('P'));
    add("Plug-in Settings...", cmdPluginSettings, chord('I'));
    add("Switch Endpoint Profile...", cmdSwitchProfile, chord('B'));
    add("Add Conformance Rule from Field", cmdAddRuleFromField, nullptr);
    add("Send Message (MLLP)", cmdMllpSend, chord('M'));
    add("Replay All Messages (MLLP)", cmdMllpReplay, chord('Y'));
    g_mllpListenerItemIdx =
    add("Toggle MLLP Listener", cmdMllpToggleListener, chord('L'));
    add("Copy Field Path", cmdCopyFieldPath, chord('K'));
    add("Copy as Rich Text", cmdCopyRichText, chord('W'));
    add("Transform with...", cmdTransformWith, chord('X'));
    add("Transform Again", cmdTransformAgain, chord('A'));
    add("Open Event Log", cmdOpenEventLog, nullptr);
    add("Clear Received Messages", cmdClearReceived, nullptr);
    add("About PipeHat", cmdAbout, nullptr);

    *nbF = g_nbFuncItems;
    return g_funcItems;
}

NPP_EXPORT void beNotified(SCNotification* notifyCode) {
    if (!notifyCode) return;

    switch (notifyCode->nmhdr.code) {
        case NPPN_BUFFERACTIVATED: {
            g_healCount = 0;   // fresh self-heal budget for the newly active buffer
            ScintillaView& view = getCurrentView();
            checkAndEnableHL7(view);
            updateTreeVisibility(view);
            // Re-assert styling AFTER activation fully settles (the host
            // re-applies the buffer's language around this notification). The
            // SCN_PAINTED self-heal would recover anyway; this avoids a flash.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                ScintillaView& v = getCurrentView();
                checkAndEnableHL7(v);
                updateTreeVisibility(v);
            });
            break;
        }

        case NPPN_FILESAVED:
        case NPPN_FILECLOSED: {
            ScintillaView& view = getCurrentView();
            checkAndEnableHL7(view);
            updateTreeVisibility(view);
            break;
        }

        case NPPN_WORDSTYLESUPDATED:
        case NPPN_DARKMODECHANGED: {
            // The host just restyled every view; our palettes must follow the
            // (possibly flipped) theme and the styling bytes need re-painting.
            if (g_viewMain.isHL7) healStyling(g_viewMain);
            if (g_viewSub.isHL7) healStyling(g_viewSub);
            break;
        }

        case NPPN_READY: {
            // Config first: PipeHat.ini names the active profile, and the
            // global non-loopback permission participates in loadProfile's
            // AND. (The Windows build loads the profile first and re-resolves
            // later; loading the ini first is the corrected order.)
            loadMllpConfig();
            loadProfile();
            loadProviders();

            // Indicator slots from the host allocator (shared ID space).
            int base = 0;
            if (npp(NPPM_ALLOCATEINDICATOR, 4, (intptr_t)&base) && base > 0) {
                INDIC_CONFORMANCE = base;
                INDIC_VALIDATION  = base + 1;
                INDIC_DIFF        = base + 2;
                INDIC_CURFIELD    = base + 3;
            }

            g_treeView.create(g_treeToggleItemIdx);

            ScintillaView& view = getCurrentView();
            checkAndEnableHL7(view);
            // Panel stays hidden at startup (g_treeIntent is false) unless the
            // host's session restore invokes the toggle command.
            updateTreeVisibility(view);
            break;
        }

        case NPPN_SHUTDOWN: {
            if (g_listener.running()) g_listener.stop();
            break;
        }

        case SCN_MODIFIED: {
            if ((notifyCode->modificationType & (SC_MOD_INSERTTEXT | SC_MOD_DELETETEXT)) == 0) break;

            ScintillaView& view = viewForNotification((uintptr_t)notifyCode->nmhdr.hwndFrom);
            if (view.isHL7) {
                // Incremental styling: re-style only the touched lines. The one
                // cross-line dependency is the MSH delimiter line, so edits
                // there fall back to a full restyle.
                SciFnDirect fn = view.fnDirect;
                sptr_t ptr = view.ptrDirect;
                int pos = (int)notifyCode->position;
                int startLine = (int)fn(ptr, SCI_LINEFROMPOSITION, pos, 0);
                int linesAdded = (int)notifyCode->linesAdded;
                int endLine = startLine + (linesAdded > 0 ? linesAdded : 0);

                std::wstring firstLine = getLineW(fn, ptr, startLine);
                bool mshTouched =
                    (view.lexer.extractSegmentID(firstLine.c_str(), (int)firstLine.size()) == L"MSH");

                if (mshTouched) {
                    view.lexer.reset();
                    view.styler.styleAll();
                } else {
                    int a = (int)fn(ptr, SCI_POSITIONFROMLINE, startLine, 0);
                    int b = (int)fn(ptr, SCI_GETLINEENDPOSITION, endLine, 0);
                    view.styler.styleRange(a, b);
                }

                if (linesAdded != 0) {
                    setFoldLevels(view);
                    checkAndEnableHL7(view);
                }
            }
            break;
        }

        case SCN_PAINTED: {
            // Styling self-heal: the host owns the buffer's lexer and wipes
            // manual styling whenever it re-applies the buffer's language.
            // SCN_PAINTED fires after EVERY paint, so checking health here
            // converges no matter when the wipe lands.
            ScintillaView& view = viewForNotification((uintptr_t)notifyCode->nmhdr.hwndFrom);
            if (!view.fnDirect) break;
            SciFnDirect fn = view.fnDirect;
            sptr_t ptr = view.ptrDirect;

            // Cheap health gate first (3 direct calls when everything is fine).
            int len = (int)fn(ptr, SCI_GETLENGTH, 0, 0);
            if (len < 4) break;
            int ch0 = (int)fn(ptr, SCI_GETCHARAT, 0, 0);
            if (ch0 < 'A' || ch0 > 'Z') break;                      // not segment-shaped
            int st0  = (int)fn(ptr, SCI_GETSTYLEAT, 0, 0);
            int fore = (int)fn(ptr, SCI_STYLEGETFORE, SCE_HL7_SEGMENT_ID, 0);
            bool bytesOk = (st0 == SCE_HL7_SEGMENT_ID);
            bool defsOk  = (view.styler.expectedSegmentFore() != 0 &&
                            fore == view.styler.expectedSegmentFore());
            if (bytesOk && defsOk) { g_healCount = 0; break; }      // healthy

            // Unhealthy: confirm it really is HL7, then heal.
            if (!ScintillaStyler::detectHL7(view.handle, fn, ptr) && !currentPathHasHl7Ext()) {
                view.isHL7 = false;
                break;
            }
            if (g_healCount >= 8) break;                            // never ping-pong forever
            g_healCount++;
            logEvent(L"STYLE", L"heal#" + std::to_wstring(g_healCount) +
                     L" bytes=" + (bytesOk ? L"ok" : L"wiped") +
                     L" defs=" + (defsOk ? L"ok" : L"reset") +
                     L" endStyled=" + std::to_wstring((int)fn(ptr, SCI_GETENDSTYLED, 0, 0)) +
                     L"/" + std::to_wstring(len));
            healStyling(view);
            break;
        }

        case SCN_UPDATEUI: {
            if ((notifyCode->updated & SC_UPDATE_SELECTION) == 0) break;
            ScintillaView& view = viewForNotification((uintptr_t)notifyCode->nmhdr.hwndFrom);
            if (view.isHL7) highlightCurrentField(view);
            break;
        }

        case SCN_DWELLSTART: {
            ScintillaView& view = viewForNotification((uintptr_t)notifyCode->nmhdr.hwndFrom);
            if (view.isHL7)
                view.tipShown = view.styler.showFieldTooltip((int)notifyCode->position,
                                                             view.lexer, g_segmentDB);
            break;
        }

        case SCN_DWELLEND: {
            // The calltip is shared across plugins; cancel only one we showed.
            ScintillaView& view = viewForNotification((uintptr_t)notifyCode->nmhdr.hwndFrom);
            if (view.isHL7 && view.tipShown) {
                view.styler.hideTooltip();
                view.tipShown = false;
            }
            break;
        }

        default:
            break;
    }
}

NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
    return 1;
}

} // extern "C"
