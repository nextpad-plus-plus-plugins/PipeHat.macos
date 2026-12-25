#pragma once
// macOS replacement for the Windows build's SciUtils.h.
//
// The upstream code talks to Scintilla exclusively through the
// (SciFnDirect fn, sptr_t ptr) pair. There is no direct-function access on the
// macOS host, so the plugin shell installs a trampoline as `fn` and passes the
// editor-view pseudo-handle as `ptr`; every core call site compiles unchanged.
//
// wchar_t is UTF-32 on macOS (one wchar_t per code point, no surrogates), so
// the UTF-8 <-> wide conversions are hand-rolled here instead of
// MultiByteToWideChar/WideCharToMultiByte.

#include <string>
#include <cstdint>
#include "Scintilla.h"

typedef sptr_t (*SciFnDirect)(sptr_t ptr, unsigned int msg, uptr_t wParam, sptr_t lParam);

// ── UTF-8 <-> UTF-32 (std::wstring) ─────────────────────────────────────────

// Decode UTF-8 -> one wchar_t per code point. Invalid bytes become U+FFFD one
// byte at a time, so byte-offset mapping stays monotonic.
inline std::wstring utf8ToW(const std::string& bytes) {
    std::wstring w;
    w.reserve(bytes.size());
    size_t i = 0, n = bytes.size();
    while (i < n) {
        unsigned char c = (unsigned char)bytes[i];
        uint32_t cp = 0xFFFD;
        size_t len = 1;
        if (c < 0x80) { cp = c; }
        else if ((c & 0xE0) == 0xC0 && i + 1 < n && (bytes[i+1] & 0xC0) == 0x80) {
            cp = ((c & 0x1F) << 6) | (bytes[i+1] & 0x3F);
            len = 2;
            if (cp < 0x80) { cp = 0xFFFD; len = 1; }
        }
        else if ((c & 0xF0) == 0xE0 && i + 2 < n &&
                 (bytes[i+1] & 0xC0) == 0x80 && (bytes[i+2] & 0xC0) == 0x80) {
            cp = ((c & 0x0F) << 12) | ((bytes[i+1] & 0x3F) << 6) | (bytes[i+2] & 0x3F);
            len = 3;
            if (cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF)) { cp = 0xFFFD; len = 1; }
        }
        else if ((c & 0xF8) == 0xF0 && i + 3 < n &&
                 (bytes[i+1] & 0xC0) == 0x80 && (bytes[i+2] & 0xC0) == 0x80 &&
                 (bytes[i+3] & 0xC0) == 0x80) {
            cp = ((c & 0x07) << 18) | ((bytes[i+1] & 0x3F) << 12) |
                 ((bytes[i+2] & 0x3F) << 6) | (bytes[i+3] & 0x3F);
            len = 4;
            if (cp < 0x10000 || cp > 0x10FFFF) { cp = 0xFFFD; len = 1; }
        }
        w.push_back((wchar_t)cp);
        i += len;
    }
    return w;
}

inline void appendUtf8(std::string& out, uint32_t cp) {
    if (cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) cp = 0xFFFD;
    if (cp < 0x80) out.push_back((char)cp);
    else if (cp < 0x800) {
        out.push_back((char)(0xC0 | (cp >> 6)));
        out.push_back((char)(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
        out.push_back((char)(0xE0 | (cp >> 12)));
        out.push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back((char)(0x80 | (cp & 0x3F)));
    } else {
        out.push_back((char)(0xF0 | (cp >> 18)));
        out.push_back((char)(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back((char)(0x80 | (cp & 0x3F)));
    }
}

inline std::string wToUtf8Range(const wchar_t* w, size_t n) {
    std::string out;
    out.reserve(n);
    for (size_t i = 0; i < n; i++) appendUtf8(out, (uint32_t)w[i]);
    return out;
}

inline std::string wToUtf8(const std::wstring& w) { return wToUtf8Range(w.data(), w.size()); }

// Byte length of a wide string once encoded as UTF-8. Scintilla addresses
// everything in BYTES while this plugin walks lines as wchar_t, so any wchar
// offset handed back to Scintilla has to be converted first.
inline int utf8Len(const std::wstring& w) {
    int n = 0;
    for (wchar_t c : w) {
        uint32_t cp = (uint32_t)c;
        n += (cp < 0x80) ? 1 : (cp < 0x800) ? 2 : (cp < 0x10000) ? 3 : 4;
    }
    return n;
}

inline int utf8LenRange(const wchar_t* w, int count) {
    int n = 0;
    for (int i = 0; i < count; i++) {
        uint32_t cp = (uint32_t)w[i];
        n += (cp < 0x80) ? 1 : (cp < 0x800) ? 2 : (cp < 0x10000) ? 3 : 4;
    }
    return n;
}

// wchar count of the first `byteCount` UTF-8 bytes (byte offset -> wchar offset).
inline int wcharLenOfUtf8Prefix(const std::string& bytes, int byteCount) {
    if (byteCount < 0) byteCount = 0;
    if (byteCount > (int)bytes.size()) byteCount = (int)bytes.size();
    int n = 0;
    for (int i = 0; i < byteCount; i++)
        if (((unsigned char)bytes[i] & 0xC0) != 0x80) n++;
    return n;
}

// ── Safe line readers (same contract as the Windows helpers) ────────────────

inline std::string getLineUtf8(SciFnDirect fn, sptr_t ptr, int line) {
    if (!fn || line < 0) return std::string();
    int len = (int)fn(ptr, SCI_LINELENGTH, line, 0);
    if (len <= 0) return std::string();
    std::string bytes(static_cast<size_t>(len) + 1, '\0');
    int got = (int)fn(ptr, SCI_GETLINE, line, (sptr_t)&bytes[0]);
    if (got < 0) got = 0;
    if (got > len) got = len;
    bytes.resize(static_cast<size_t>(got));
    while (!bytes.empty() && (bytes.back() == '\r' || bytes.back() == '\n'))
        bytes.pop_back();
    return bytes;
}

inline std::wstring getLineW(SciFnDirect fn, sptr_t ptr, int line) {
    return utf8ToW(getLineUtf8(fn, ptr, line));
}
