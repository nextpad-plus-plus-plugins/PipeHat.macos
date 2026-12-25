#include "ScintillaStyler.h"
#include "HL7Lexer.h"
#include "SegmentDB.h"
#include "PluginDefs.h"
#include "TriggerEventDB.h"
#include "HL7Escape.h"
#include "MessageIndex.h"
#include "HL7DataTypes.h"
#include "NppPluginInterfaceMac.h"
#include <string>
#include <vector>
#include <cstring>
#include <cwctype>
#include <cstdio>

// Provided by the plugin shell: the host NppData and the trampoline.
extern NppData g_nppData;

ScintillaStyler::ScintillaStyler() {}

void ScintillaStyler::init(uintptr_t viewHandle, SciFnDirect fnDirect, sptr_t ptrDirect) {
    m_hScintilla = viewHandle;
    m_sciFn = fnDirect;
    m_sciPtr = ptrDirect;
}

sptr_t ScintillaStyler::sci(unsigned int msg, uptr_t wParam, sptr_t lParam) {
    if (m_sciFn) return m_sciFn(m_sciPtr, msg, wParam, lParam);
    return 0;
}

void ScintillaStyler::sciV(unsigned int msg, uptr_t wParam, sptr_t lParam) {
    sci(msg, wParam, lParam);
}

int ScintillaStyler::sciGetLength() { return (int)sci(SCI_GETLENGTH); }
int ScintillaStyler::sciGetLineCount() { return (int)sci(SCI_GETLINECOUNT); }
int ScintillaStyler::sciGetLineEnd(int line) { return (int)sci(SCI_GETLINEENDPOSITION, line); }

bool ScintillaStyler::darkModeEnabled() {
    return g_nppData._sendMessage(g_nppData._nppHandle, NPPM_ISDARKMODEENABLED, 0, 0) != 0;
}

// Colours are Scintilla COLORREF (0x00BBGGRR). The light scheme mirrors the
// Windows build (HL7Soup-style structured look); the dark scheme carries the
// same hue roles onto a dark background.
static const Hl7Palette kLightPalette = {
    0xC00000,   // segment id: bold blue
    0x0A66C8,   // field separator: orange
    0x999999, 0xAAAAAA, 0x888888, 0xBBBBBB,
    0x008888,   // escape sequence: teal
    0xF7F0E6,   // alternate field tint
    0x1010A0,   // continuation text: dark red
    0xD0D0FF,   // continuation wash: pink
};
static const Hl7Palette kDarkPalette = {
    0xFF9E64,   // segment id: light blue
    0x2E8CE6,   // field separator: orange
    0x8A8A8A, 0x7A7A7A, 0x6E6E6E, 0x626262,
    0xCCCC33,   // escape sequence: bright teal
    0x383028,   // alternate field tint (slightly lifted from a dark bg)
    0x6B6BFF,   // continuation text: light red
    0x283060,   // continuation wash: dark red
};

void ScintillaStyler::defineStyles() {
    const bool dark = darkModeEnabled();
    const Hl7Palette& p = dark ? kDarkPalette : kLightPalette;

    // The editor view's own defaults are the base: the host (re)applies its
    // theme to STYLE_DEFAULT, so reading it back here keeps the document's
    // font, size, foreground and background exactly what the user chose. The
    // CLEARALL then propagates that base before the token styles overlay it.
    int defFore = (int)sci(SCI_STYLEGETFORE, STYLE_DEFAULT);
    int defBack = (int)sci(SCI_STYLEGETBACK, STYLE_DEFAULT);
    sciV(SCI_STYLECLEARALL);

    sciV(SCI_STYLESETFORE, SCE_HL7_SEGMENT_ID, p.segmentId);
    sciV(SCI_STYLESETBOLD, SCE_HL7_SEGMENT_ID, 1);

    sciV(SCI_STYLESETFORE, SCE_HL7_FIELD_SEP, p.fieldSep);
    sciV(SCI_STYLESETFORE, SCE_HL7_COMPONENT_SEP, p.componentSep);
    sciV(SCI_STYLESETFORE, SCE_HL7_REPEAT_SEP, p.repeatSep);
    sciV(SCI_STYLESETFORE, SCE_HL7_ESCAPE_SEP, p.escapeSep);
    sciV(SCI_STYLESETFORE, SCE_HL7_SUBCOMP_SEP, p.subcompSep);

    sciV(SCI_STYLESETFORE, SCE_HL7_ESCAPE_SEQ, p.escapeSeq);
    sciV(SCI_STYLESETBOLD, SCE_HL7_ESCAPE_SEQ, 1);

    // Field values keep the theme's own text colour; only the alternating
    // background marks the field boundary.
    sciV(SCI_STYLESETFORE, SCE_HL7_FIELD_VALUE, defFore);
    sciV(SCI_STYLESETFORE, SCE_HL7_FIELD_VALUE_ALT, defFore);
    sciV(SCI_STYLESETBACK, SCE_HL7_FIELD_VALUE_ALT, p.valueAltBack);

    // A segment split across lines. Deliberately the loudest thing on screen.
    sciV(SCI_STYLESETFORE, SCE_HL7_CONTINUATION, p.contFore);
    sciV(SCI_STYLESETBACK, SCE_HL7_CONTINUATION, p.contBack);
    sciV(SCI_STYLESETBOLD, SCE_HL7_CONTINUATION, 1);
    sciV(SCI_STYLESETEOLFILLED, SCE_HL7_CONTINUATION, 1);

    (void)defBack;
    m_lastSegmentFore = p.segmentId;

    enableTooltips();
}

void ScintillaStyler::enableTooltips() {
    // Tighten-only: the dwell timer is one shared value per editor view; if
    // another plugin already asked for a faster dwell, keep it.
    sptr_t cur = sci(SCI_GETMOUSEDWELLTIME);
    if (cur == SC_TIME_FOREVER || cur > 400)
        sciV(SCI_SETMOUSEDWELLTIME, 400);
}

bool ScintillaStyler::showFieldTooltip(int position, HL7Lexer& lexer, SegmentDB& segDB) {
    if (!m_hScintilla || position < 0) return false;

    int line = (int)sci(SCI_LINEFROMPOSITION, position);

    std::string lineU8 = getLineUtf8(m_sciFn, m_sciPtr, line);
    std::wstring wline = utf8ToW(lineU8);
    int wlen = (int)wline.size();
    if (wlen <= 0) return false;

    std::wstring segId = lexer.extractSegmentID(wline.c_str(), wlen);
    if (segId.empty()) {
        // Not a segment. If a real segment sits above it, this line is the tail
        // of a segment split by a paste — say so here.
        std::wstring owner = continuationOwner(lexer, line);
        if (owner.empty()) return false;
        std::string tip = "\xE2\x9A\xA0 Line break inside segment " + wToUtf8(owner) +
                          "\nThis line continues the segment above and will be sent as a "
                          "separate segment.\nUse Join Wrapped Segments to repair it.";
        sciV(SCI_CALLTIPSHOW, position + 1, (sptr_t)tip.c_str());
        return true;
    }

    // UTF-8 byte position within the line, clamped to the (EOL-stripped) content.
    int lineStart = (int)sci(SCI_POSITIONFROMLINE, line);
    int byteOffset = position - lineStart;
    if (byteOffset < 0) byteOffset = 0;
    if (byteOffset > (int)lineU8.size()) byteOffset = (int)lineU8.size();
    int wcharOffset = wcharLenOfUtf8Prefix(lineU8, byteOffset);

    HL7FieldPath path = lexer.getPathAtPosition(wline.c_str(), wlen, wcharOffset);
    int fieldIdx = path.field;

    std::string tipText;
    const HL7SegmentDef* segDef = segDB.lookup(segId);

    if (fieldIdx <= 0) {
        // Hovering over segment ID
        if (segDef) {
            tipText = wToUtf8(segId) + " \xE2\x96\xB6 " + wToUtf8(segDef->name);
        } else if (!segId.empty() && segId[0] == L'Z') {
            tipText = wToUtf8(segId) + " \xE2\x96\xB6 Site-defined Z segment";
        } else {
            tipText = wToUtf8(segId) + " \xE2\x96\xB6 Unknown segment";
        }
    } else {
        const HL7FieldDef* fieldDef = segDB.lookupField(segId, fieldIdx);

        std::string pathStr = wToUtf8(segId) + "-" + std::to_string(fieldIdx);
        if (path.repeat > 1) pathStr += "[" + std::to_string(path.repeat) + "]";
        if (path.component > 0) {
            pathStr += "." + std::to_string(path.component);
            if (path.subcomponent > 0) pathStr += "." + std::to_string(path.subcomponent);
        }

        std::string compName;
        if (fieldDef && path.component > 0) {
            std::wstring cn = hl7dt::componentName(fieldDef->dataType, path.component);
            if (!cn.empty()) compName = " \xE2\x96\xB6 " + wToUtf8(cn);
        }

        if (fieldDef) {
            tipText = pathStr + ": " + wToUtf8(fieldDef->name) + compName +
                      "  [" + wToUtf8(fieldDef->dataType) +
                      (fieldDef->required ? ", Required" : "") + "]";
        } else if (segDef) {
            tipText = pathStr + ": (field " + std::to_string(fieldIdx) + " of " +
                      wToUtf8(segDef->name) + ")";
        } else if (segId[0] == L'Z') {
            tipText = pathStr + ": (site-defined Z segment)";
        } else {
            tipText = pathStr;
        }

        // Decode coded values (MSH-9 message type / trigger event, EVN-1 event).
        std::wstring decoded = hl7trig::decodeField(segId, fieldIdx, wline,
                                                    lexer.delimiters().fieldSep,
                                                    lexer.delimiters().compSep);
        if (!decoded.empty())
            tipText += "\n" + wToUtf8(decoded);

        // If the field carries HL7 escape sequences, show the decoded text. Skip
        // MSH-1/MSH-2 (the delimiter-definition fields, where '\' is data).
        const HL7Delimiters& dl = lexer.delimiters();
        bool isMSH = (segId == L"MSH");
        if (!(isMSH && fieldIdx <= 2)) {
            std::wstring raw = hl7trig::fieldValueAt(wline, dl.fieldSep, isMSH, fieldIdx);
            if (hl7esc::containsEscape(raw, dl.escapeSep)) {
                std::wstring dec = hl7esc::decode(raw, dl.escapeSep, dl.fieldSep,
                                                  dl.compSep, dl.repeatSep, dl.subcompSep);
                if (dec != raw)
                    tipText += "\n" + wToUtf8(L"Decoded: " + dec);
            }
        }
    }

    if (!tipText.empty()) {
        if (tipText.size() > 1000) tipText.resize(1000);
        sciV(SCI_CALLTIPSHOW, position + 1, (sptr_t)tipText.c_str());
        return true;
    }
    return false;
}

void ScintillaStyler::hideTooltip() {
    sciV(SCI_CALLTIPCANCEL);
}

void ScintillaStyler::styleAll() {
    int length = sciGetLength();
    styleRange(0, length);
}

std::wstring ScintillaStyler::continuationOwner(HL7Lexer& lexer, int line) {
    // Bounded so a document of prose under a stray segment cannot turn a restyle
    // into a full-buffer walk per line.
    const int kMaxLookback = 64;
    for (int i = line - 1, n = 0; i >= 0 && n < kMaxLookback; i--, n++) {
        std::wstring prev = getLineW(m_sciFn, m_sciPtr, i);
        size_t b = prev.find_first_not_of(L" \t\r\n");
        if (b == std::wstring::npos) return std::wstring();   // blank line ends the run
        std::wstring seg = lexer.extractSegmentID(prev.c_str() + b, (int)(prev.size() - b));
        if (!seg.empty()) return seg;
        // else: prev is itself a continuation (a segment can wrap more than once)
    }
    return std::wstring();
}

void ScintillaStyler::styleRange(int startPos, int endPos) {
    if (endPos <= startPos) return;

    int startLine = (int)sci(SCI_LINEFROMPOSITION, startPos);
    int endLine = (int)sci(SCI_LINEFROMPOSITION, endPos);

    HL7Lexer lexer;

    // A buffer can hold many messages, each declaring its own delimiters; the
    // index resolves each line to its own message's separators.
    SciFnDirect fnLocal = m_sciFn;
    sptr_t ptrLocal = m_sciPtr;
    hl7::MessageIndex index;
    index.build(sciGetLineCount(), [fnLocal, ptrLocal](int i) { return getLineW(fnLocal, ptrLocal, i); });
    if (index.empty()) return;

    sciV(SCI_STARTSTYLING, startPos);

    for (int line = startLine; line <= endLine; line++) {
        // Total bytes on the line including EOL — everything must be styled so
        // the styling cursor stays byte-aligned with the document.
        int lineBytes = (int)sci(SCI_LINELENGTH, line);
        int styledBytes = 0;

        std::wstring wline = getLineW(m_sciFn, m_sciPtr, line);
        if (!wline.empty()) {
            lexer.setDelimiters(index.delimitersFor(line));

            bool isContinuation =
                lexer.extractSegmentID(wline.c_str(), (int)wline.size()).empty() &&
                !continuationOwner(lexer, line).empty();

            if (isContinuation) {
                sciV(SCI_SETSTYLING, lineBytes, SCE_HL7_CONTINUATION);
                continue;
            }

            std::vector<HL7Token> tokens;
            lexer.tokenize(wline.c_str(), (int)wline.size(), tokens);

            int fieldIdx = 0;
            for (const auto& token : tokens) {
                int style = SCE_HL7_DEFAULT;
                switch (token.type) {
                    case HL7TokenType::SEGMENT_ID:   style = SCE_HL7_SEGMENT_ID; break;
                    case HL7TokenType::FIELD_SEP:    style = SCE_HL7_FIELD_SEP; fieldIdx++; break;
                    case HL7TokenType::COMPONENT_SEP: style = SCE_HL7_COMPONENT_SEP; break;
                    case HL7TokenType::REPEAT_SEP:   style = SCE_HL7_REPEAT_SEP; break;
                    case HL7TokenType::ESCAPE_SEQ:   style = SCE_HL7_ESCAPE_SEQ; break;
                    case HL7TokenType::SUBCOMP_SEP:  style = SCE_HL7_SUBCOMP_SEP; break;
                    case HL7TokenType::FIELD_VALUE:
                        style = (fieldIdx & 1) ? SCE_HL7_FIELD_VALUE : SCE_HL7_FIELD_VALUE_ALT;
                        break;
                }

                int len = utf8LenRange(wline.c_str() + token.startPos, token.length);
                if (len <= 0) len = token.length;

                sciV(SCI_SETSTYLING, len, style);
                styledBytes += len;
            }
        }

        // Style any remaining bytes (inter-token gaps + EOL) as default so the
        // cumulative styled length matches the document byte length exactly.
        if (lineBytes > styledBytes) {
            sciV(SCI_SETSTYLING, lineBytes - styledBytes, SCE_HL7_DEFAULT);
        }
    }
}

bool ScintillaStyler::detectHL7(uintptr_t viewHandle, SciFnDirect fnDirect, sptr_t ptrDirect) {
    (void)viewHandle;
    // Look at the first few non-blank lines (skipping a UTF-8 BOM and leading
    // blank lines) for an HL7 header segment: MSH, FHS, or BHS.
    int lineCount = (int)fnDirect(ptrDirect, SCI_GETLINECOUNT, 0, 0);
    int checkedContentLines = 0;
    for (int li = 0; li < lineCount && checkedContentLines < 3; li++) {
        std::string s = getLineUtf8(fnDirect, ptrDirect, li);
        if (li == 0 && s.size() >= 3 &&
            (unsigned char)s[0] == 0xEF && (unsigned char)s[1] == 0xBB && (unsigned char)s[2] == 0xBF) {
            s.erase(0, 3); // strip UTF-8 BOM
        }
        if (s.empty()) continue; // skip leading blank lines
        checkedContentLines++;
        if (s.size() >= 3) {
            std::string h = s.substr(0, 3);
            if (h == "MSH" || h == "FHS" || h == "BHS") return true;
        }
    }
    return false;
}
