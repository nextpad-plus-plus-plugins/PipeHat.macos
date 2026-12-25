#pragma once
// macOS port of TransformProvider.h — external transform providers.
//
// The contract is unchanged from Windows (and is just a UNIX filter, which is
// now literal): stdin <- the raw message, stdout -> the transformed message,
// stderr -> diagnostics, exit 0 = success. The command line is run through
// `/bin/sh -c`, so anything you can type in Terminal is a provider.
//
// Provider file format (`PipeHat.providers` in the plugin config dir), same
// `key.attr=value` shape as PipeHat.profile:
//
//     iris.command = bun /Users/me/iris-xform-bench/xform.ts
//     iris.workdir = /Users/me/iris-xform-bench
//     iris.timeout = 20000
//     iris.desc    = InterSystems IRIS DTL
//
// The Windows build's provider update reporting (version/updatecheck/updateurl)
// is parsed but UNUSED here: the macOS port has no Check for Updates command
// (plugin updates come through Plugins Admin, and growing a network fetch for
// provider versions is not worth the surface). The fields stay accepted so a
// provider package written for both platforms parses cleanly.
#include <string>
#include <vector>
#include <thread>
#include <algorithm>
#include <cstdint>
#include <cwchar>

#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#include <cerrno>
#include <cstring>

#include "SciUtils.h"   // utf8ToW / wToUtf8

extern char** environ;

namespace xform {

struct Provider {
    std::wstring name;
    std::wstring command;      // full command line, run via /bin/sh -c
    std::wstring workdir;      // optional; empty = inherit PipeHat's
    std::wstring desc;         // optional; shown in the picker
    uint32_t timeoutMs = 15000;  // a hung engine must never freeze the editor

    // Parsed for cross-platform package compatibility; unused on macOS (no
    // Check for Updates command in this port — see the header comment).
    std::wstring version;
    std::wstring updateRepo;
    std::wstring updateUrl;
};

struct RunResult {
    bool launched = false;
    bool timedOut = false;
    int exitCode = 0;
    std::string out;           // raw stdout bytes
    std::string err;           // raw stderr bytes
    std::wstring failure;      // set when the process could not be started
    bool ok() const { return launched && !timedOut && exitCode == 0; }
};

// ── Path / file helpers ───────────────────────────────────────────────────

namespace detail {

inline std::wstring readUtf8(const std::wstring& path) {
    std::string p = wToUtf8(path);
    int fd = open(p.c_str(), O_RDONLY);
    if (fd < 0) return std::wstring();
    std::string bytes;
    char buf[4096];
    ssize_t got;
    while ((got = read(fd, buf, sizeof(buf))) > 0) bytes.append(buf, (size_t)got);
    close(fd);
    if (bytes.empty()) return std::wstring();

    // Skip a UTF-8 BOM so it cannot become part of the first provider's name.
    size_t off = (bytes.size() >= 3 && (unsigned char)bytes[0] == 0xEF &&
                  (unsigned char)bytes[1] == 0xBB && (unsigned char)bytes[2] == 0xBF) ? 3 : 0;
    return utf8ToW(bytes.substr(off));
}

inline std::wstring dirOf(const std::wstring& path) {
    size_t p = path.find_last_of(L'/');
    return p == std::wstring::npos ? std::wstring() : path.substr(0, p);
}

inline bool isAbsolute(const std::wstring& p) {
    return !p.empty() && (p[0] == L'/' || p[0] == L'~');
}

// ${DIR} -> the folder the provider file lives in.
inline std::wstring expandDir(const std::wstring& s, const std::wstring& base) {
    if (base.empty()) return s;
    static const std::wstring tok = L"${DIR}";
    std::wstring out;
    out.reserve(s.size());
    size_t i = 0;
    for (;;) {
        size_t p = s.find(tok, i);
        if (p == std::wstring::npos) { out.append(s, i, std::wstring::npos); break; }
        out.append(s, i, p - i);
        out += base;
        i = p + tok.size();
    }
    return out;
}

inline bool suffixMatch(const std::string& name, const std::string& suffix) {
    return name.size() > suffix.size() &&
           name.compare(name.size() - suffix.size(), suffix.size(), suffix) == 0;
}

// Sorted so the picker menu order is stable across machines.
inline std::vector<std::wstring> glob(const std::wstring& dir, const std::string& suffix) {
    std::vector<std::wstring> out;
    if (dir.empty()) return out;
    DIR* d = opendir(wToUtf8(dir).c_str());
    if (!d) return out;
    while (struct dirent* e = readdir(d)) {
        if (e->d_type == DT_DIR) continue;
        std::string name = e->d_name;
        if (suffixMatch(name, suffix))
            out.push_back(dir + L"/" + utf8ToW(name));
    }
    closedir(d);
    std::sort(out.begin(), out.end());
    return out;
}

inline std::vector<std::wstring> subdirs(const std::wstring& dir) {
    std::vector<std::wstring> out;
    if (dir.empty()) return out;
    DIR* d = opendir(wToUtf8(dir).c_str());
    if (!d) return out;
    while (struct dirent* e = readdir(d)) {
        if (e->d_type != DT_DIR) continue;
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
        out.push_back(dir + L"/" + utf8ToW(e->d_name));
    }
    closedir(d);
    std::sort(out.begin(), out.end());
    return out;
}

} // namespace detail

// ── Registry ──────────────────────────────────────────────────────────────

class Registry {
public:
    void parse(const std::wstring& text) {
        clear();
        parseInto(text, std::wstring());
        prune();
    }

    void clear() {
        m_providers.clear();
        m_locked.clear();
    }

    // Append providers from one source. Names already claimed by an earlier
    // source are ignored, so a hand-edited PipeHat.providers always beats a
    // dropped-in folder.
    void parseInto(const std::wstring& text, const std::wstring& baseDir) {
        m_base = baseDir;
        for (const auto& p : m_providers) m_locked.push_back(p.name);

        size_t start = 0;
        while (start <= text.size()) {
            size_t nl = text.find(L'\n', start);
            std::wstring line = text.substr(start, (nl == std::wstring::npos ? text.size() : nl) - start);
            start = (nl == std::wstring::npos ? text.size() + 1 : nl + 1);
            parseLine(trim(line));
        }
        m_base.clear();
    }

    void prune() {
        for (size_t i = m_providers.size(); i-- > 0;)
            if (m_providers[i].command.empty()) m_providers.erase(m_providers.begin() + i);
    }

    // Precedence order:
    //   <configDir>/PipeHat.providers            the hand-edited file
    //   <configDir>/providers/*.provider         loose drop-ins
    //   <configDir>/providers/<pkg>/*.provider   a drop-in folder
    void loadFromDir(const std::wstring& configDir) {
        clear();
        if (configDir.empty()) return;

        parseInto(detail::readUtf8(configDir + L"/PipeHat.providers"), configDir);

        const std::wstring root = configDir + L"/providers";
        for (const auto& f : detail::glob(root, ".provider"))
            parseInto(detail::readUtf8(f), detail::dirOf(f));
        for (const auto& sub : detail::subdirs(root))
            for (const auto& f : detail::glob(sub, ".provider"))
                parseInto(detail::readUtf8(f), detail::dirOf(f));

        prune();
    }

    const std::vector<Provider>& providers() const { return m_providers; }
    size_t count() const { return m_providers.size(); }

    const Provider* find(const std::wstring& name) const {
        for (const auto& p : m_providers) if (p.name == name) return &p;
        return nullptr;
    }

    // The documented default written to the config dir on first run.
    static std::wstring defaultFileText() {
        return
            L"# PipeHat external transform providers\n"
            L"# Plugins > PipeHat > Transform with...\n"
            L"#\n"
            L"# PipeHat pipes the active message to a command and shows you what comes\n"
            L"# back. It does not care which engine is on the other end.\n"
            L"#\n"
            L"# Contract (the command runs through /bin/sh -c):\n"
            L"#   stdin   <- the raw message\n"
            L"#   stdout  -> the transformed message\n"
            L"#   stderr  -> diagnostics (compile errors, timings)\n"
            L"#   exit 0  =  success, non-zero = failure\n"
            L"#\n"
            L"# Format (one attribute per line; the name is everything before the dot,\n"
            L"# so provider names may not themselves contain a dot):\n"
            L"#   <name>.command = command line                (required)\n"
            L"#   <name>.workdir = working directory           (optional)\n"
            L"#   <name>.timeout = milliseconds                (optional, default 15000)\n"
            L"#   <name>.desc    = description for the picker  (optional)\n"
            L"# '#' begins a comment.\n"
            L"#\n"
            L"# DROP-IN PROVIDERS\n"
            L"# You can also install a provider as a folder instead of editing this\n"
            L"# file. Anything matching these is picked up automatically:\n"
            L"#   providers/*.provider\n"
            L"#   providers/<package>/*.provider\n"
            L"# Inside a .provider file, ${DIR} expands to that file's own folder and\n"
            L"# a relative workdir resolves against it, so a package works wherever it\n"
            L"# is unzipped. Install = unzip a folder. Uninstall = delete it.\n"
            L"# Names defined in THIS file win over any drop-in that reuses them.\n"
            L"#\n"
            L"# Examples -- uncomment and point at your own wrapper:\n"
            L"#\n"
            L"# iris.command = bun /Users/me/iris-xform-bench/xform.ts\n"
            L"# iris.workdir = /Users/me/iris-xform-bench\n"
            L"# iris.timeout = 20000\n"
            L"# iris.desc    = InterSystems IRIS DTL\n"
            L"#\n"
            L"# mirth.command = node /Users/me/mirth-xform/run.js\n"
            L"# mirth.desc    = Mirth JavaScript transformer\n"
            L"#\n"
            L"# xslt.command = java -jar /usr/local/lib/saxon.jar -s:- -xsl:map.xsl\n"
            L"# xslt.desc    = Saxon XSLT\n";
    }

private:
    std::vector<Provider> m_providers;
    std::vector<std::wstring> m_locked;
    std::wstring m_base;

    bool isLocked(const std::wstring& name) const {
        for (const auto& n : m_locked) if (n == name) return true;
        return false;
    }

    static std::wstring trim(const std::wstring& s) {
        size_t a = s.find_first_not_of(L" \t\r\n");
        if (a == std::wstring::npos) return std::wstring();
        size_t b = s.find_last_not_of(L" \t\r\n");
        return s.substr(a, b - a + 1);
    }

    Provider& slot(const std::wstring& name) {
        for (auto& p : m_providers) if (p.name == name) return p;
        m_providers.push_back(Provider{});
        m_providers.back().name = name;
        return m_providers.back();
    }

    void parseLine(const std::wstring& line) {
        if (line.empty() || line[0] == L'#') return;
        size_t dot = line.find(L'.');
        size_t eq  = line.find(L'=');
        if (dot == std::wstring::npos || eq == std::wstring::npos || dot > eq) return;
        std::wstring name = trim(line.substr(0, dot));
        std::wstring attr = trim(line.substr(dot + 1, eq - dot - 1));
        std::wstring val  = trim(line.substr(eq + 1));
        if (name.empty() || attr.empty()) return;
        if (isLocked(name)) return;

        val = detail::expandDir(val, m_base);

        Provider& p = slot(name);
        if      (attr == L"command") p.command = val;
        else if (attr == L"desc")    p.desc    = val;
        else if (attr == L"version") p.version = val;
        else if (attr == L"updateurl") p.updateUrl = val;
        else if (attr == L"updatecheck") {
            if (val.find(L'/') != std::wstring::npos && val.find(L' ') == std::wstring::npos)
                p.updateRepo = val;
        }
        else if (attr == L"workdir") {
            if (!m_base.empty()) {
                if (val.empty() || val == L".")      val = m_base;
                else if (!detail::isAbsolute(val))   val = m_base + L"/" + val;
            }
            p.workdir = val;
        }
        else if (attr == L"timeout") {
            long ms = wcstol(val.c_str(), nullptr, 10);
            if (ms > 0) p.timeoutMs = (uint32_t)ms;
        }
    }
};

// ── Process runner ────────────────────────────────────────────────────────

namespace detail {

inline void drain(int fd, std::string& sink) {
    char buf[4096];
    ssize_t got;
    while ((got = read(fd, buf, sizeof(buf))) > 0)
        sink.append(buf, (size_t)got);
}

} // namespace detail

// Run `input` through the provider and return what it produced.
//
// Never call this on the UI thread: it blocks for up to `timeoutMs`.
//
// Deadlock note (same as Windows): stdin write, stdout read, and stderr read
// run on separate threads, so a child that fills a pipe buffer the parent is
// not draining cannot deadlock the run. The timeout is enforced by a bounded
// waitpid poll on this thread, followed by SIGKILL.
inline RunResult run(const Provider& p, const std::string& input) {
    RunResult r;

    int inPipe[2] = { -1, -1 }, outPipe[2] = { -1, -1 }, errPipe[2] = { -1, -1 };
    if (pipe(inPipe) != 0 || pipe(outPipe) != 0 || pipe(errPipe) != 0) {
        r.failure = L"Could not create pipes for the provider process.";
        for (int* pp : { inPipe, outPipe, errPipe })
            for (int i = 0; i < 2; i++) if (pp[i] >= 0) close(pp[i]);
        return r;
    }
    // Parent ends must not leak into other children.
    fcntl(inPipe[1], F_SETFD, FD_CLOEXEC);
    fcntl(outPipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(errPipe[0], F_SETFD, FD_CLOEXEC);

    std::string cmdU8 = wToUtf8(p.command);
    std::string wdU8  = wToUtf8(p.workdir);

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, inPipe[0], STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&fa, outPipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, errPipe[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&fa, inPipe[0]);
    posix_spawn_file_actions_addclose(&fa, outPipe[1]);
    posix_spawn_file_actions_addclose(&fa, errPipe[1]);
    if (!wdU8.empty()) {
        // The un-suffixed addchdir needs a newer deployment target than the
        // minOS 11 floor; the _np spelling is identical and present since 10.15.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        posix_spawn_file_actions_addchdir_np(&fa, wdU8.c_str());
#pragma clang diagnostic pop
    }

    const char* argv[] = { "/bin/sh", "-c", cmdU8.c_str(), nullptr };
    pid_t pid = -1;
    int rc = posix_spawn(&pid, "/bin/sh", &fa, nullptr,
                         const_cast<char* const*>(argv), environ);
    posix_spawn_file_actions_destroy(&fa);

    // The child owns its ends now; ours go either way so EOF is meaningful.
    close(inPipe[0]); close(outPipe[1]); close(errPipe[1]);

    if (rc != 0) {
        r.failure = L"Could not start '" + p.command + L"' (" + utf8ToW(strerror(rc)) + L").";
        close(inPipe[1]); close(outPipe[0]); close(errPipe[0]);
        return r;
    }
    r.launched = true;

    int inWr = inPipe[1], outRd = outPipe[0], errRd = errPipe[0];

    std::thread writer([&, inWr]() {
        signal(SIGPIPE, SIG_IGN);   // a filter that exits early must not kill us
        const char* data = input.data();
        size_t left = input.size();
        while (left > 0) {
            ssize_t wrote = write(inWr, data, left > 32768 ? 32768 : left);
            if (wrote <= 0) break;
            data += wrote; left -= (size_t)wrote;
        }
        close(inWr);   // EOF on the child's stdin -- a filter waits for this
    });

    std::thread errReader([&, errRd]() { detail::drain(errRd, r.err); });
    std::thread outReader([&, outRd]() { detail::drain(outRd, r.out); });

    // Bounded wait: poll waitpid at 20 ms until exit or timeout, then SIGKILL.
    int status = 0;
    bool exited = false;
    uint32_t waited = 0;
    for (;;) {
        pid_t got = waitpid(pid, &status, WNOHANG);
        if (got == pid) { exited = true; break; }
        if (got < 0) break;                      // should not happen; stop waiting
        if (waited >= p.timeoutMs) break;
        usleep(20000);
        waited += 20;
    }
    if (!exited) {
        r.timedOut = true;
        kill(pid, SIGKILL);
        waitpid(pid, &status, 0);
    }

    writer.join();
    errReader.join();
    outReader.join();
    close(outRd); close(errRd);

    if (!r.timedOut) {
        if (WIFEXITED(status)) r.exitCode = WEXITSTATUS(status);
        else r.exitCode = 1;                     // killed by a signal
    } else {
        r.exitCode = 1;
    }
    return r;
}

} // namespace xform
