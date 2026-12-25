#pragma once
// macOS port of ScintillaStyler: manual container-style HL7 colouring.
//
// Differences from Windows:
//  - HWND -> NppHandle pseudo-handle (uintptr_t); all Scintilla traffic goes
//    through the (SciFnDirect trampoline, handle) pair exactly like upstream.
//  - Two palettes. The Windows build hardcodes a light scheme; the fleet rule
//    here is that plugin Scintilla styling follows the host theme, so
//    defineStyles() picks light/dark by NPPM_ISDARKMODEENABLED and bases
//    STYLE_DEFAULT on the editor view's current defaults.
//  - The dwell time is tighten-only (the dwell timer is shared by every
//    plugin; never raise or reset it).
#include <string>
#include <cstdint>
#include "SciUtils.h"

class SegmentDB;
class HL7Lexer;

// One theme's worth of token colours, Scintilla COLORREF (0x00BBGGRR).
struct Hl7Palette {
    int segmentId;      // bold
    int fieldSep;
    int componentSep;
    int repeatSep;
    int escapeSep;
    int subcompSep;
    int escapeSeq;      // bold
    int valueAltBack;   // alternate field background
    int contFore;       // continuation-line (wrapped segment) text
    int contBack;       // continuation-line wash
};

class ScintillaStyler {
public:
    ScintillaStyler();

    void init(uintptr_t viewHandle, SciFnDirect fnDirect, sptr_t ptrDirect);
    void defineStyles();
    void styleAll();
    void styleRange(int startPos, int endPos);

    // Tooltip (calltip) support. showFieldTooltip returns true when it showed
    // a tip, so the caller can cancel only tips this plugin owns.
    void enableTooltips();
    bool showFieldTooltip(int position, HL7Lexer& lexer, SegmentDB& segDB);
    void hideTooltip();

    // The colour defineStyles() last gave SCE_HL7_SEGMENT_ID — the SCN_PAINTED
    // self-heal compares the live style table against this.
    int expectedSegmentFore() const { return m_lastSegmentFore; }

    // HL7 detection
    static bool detectHL7(uintptr_t viewHandle, SciFnDirect fnDirect, sptr_t ptrDirect);

    // True when the host reports dark mode (asked per call; the host can flip).
    static bool darkModeEnabled();

    SciFnDirect sciFn() const { return m_sciFn; }
    sptr_t sciPtr() const { return m_sciPtr; }
    uintptr_t sciWnd() const { return m_hScintilla; }
    int sciGetLength();
    int sciGetLineCount();
    int sciGetLineEnd(int line);

private:
    uintptr_t m_hScintilla = 0;
    SciFnDirect m_sciFn = nullptr;
    sptr_t m_sciPtr = 0;
    int m_lastSegmentFore = 0;

    sptr_t sci(unsigned int msg, uptr_t wParam = 0, sptr_t lParam = 0);
    void sciV(unsigned int msg, uptr_t wParam = 0, sptr_t lParam = 0);

    std::wstring continuationOwner(HL7Lexer& lexer, int line);
};
