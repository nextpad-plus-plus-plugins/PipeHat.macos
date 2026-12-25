// Tests for the macOS transform runner (posix_spawn through /bin/sh -c) and
// the POSIX registry file helpers. Exits non-zero on failure.
#include "TransformProvider.h"
#include <cstdio>
#include <string>

static int g_failures = 0;
#define CHECK(cond, name)                                      \
    do {                                                       \
        if (cond) { printf("  ok  %s\n", name); }              \
        else { printf("FAIL  %s\n", name); g_failures++; }     \
    } while (0)

int main() {
    // Identity filter: stdin -> stdout byte-exact.
    {
        xform::Provider p;
        p.name = L"cat";
        p.command = L"cat";
        std::string input = "MSH|^~\\&|A|B\rPID|1||42\r";
        xform::RunResult r = xform::run(p, input);
        CHECK(r.ok(), "cat launches and exits 0");
        CHECK(r.out == input, "stdout is byte-exact");
        CHECK(r.err.empty(), "stderr is empty");
    }
    // Non-zero exit with stderr captured.
    {
        xform::Provider p;
        p.name = L"fail";
        p.command = L"echo diag >&2; exit 3";
        xform::RunResult r = xform::run(p, "x");
        CHECK(r.launched && !r.timedOut, "failing provider still runs");
        CHECK(r.exitCode == 3, "exit code is reported");
        CHECK(r.err.find("diag") != std::string::npos, "stderr is captured");
    }
    // Timeout kills a hung provider.
    {
        xform::Provider p;
        p.name = L"hang";
        p.command = L"sleep 30";
        p.timeoutMs = 300;
        xform::RunResult r = xform::run(p, "x");
        CHECK(r.launched, "hung provider launched");
        CHECK(r.timedOut, "timeout fires");
    }
    // Large output does not deadlock (fills the pipe buffer many times over).
    {
        xform::Provider p;
        p.name = L"big";
        p.command = L"head -c 1000000 /dev/zero | tr '\\0' 'x'";
        xform::RunResult r = xform::run(p, "");
        CHECK(r.ok(), "1 MB producer exits 0");
        CHECK(r.out.size() == 1000000, "all 1 MB arrived");
    }
    // Registry parsing: precedence, ${DIR}, relative workdir, timeout.
    {
        xform::Registry reg;
        reg.parse(
            L"# comment\n"
            L"a.command = cat\n"
            L"a.desc = first\n"
            L"a.timeout = 2500\n"
            L"broken.desc = no command, pruned\n");
        CHECK(reg.count() == 1, "provider without a command is pruned");
        const xform::Provider* a = reg.find(L"a");
        CHECK(a && a->desc == L"first" && a->timeoutMs == 2500, "attributes parse");

        xform::Registry reg2;
        reg2.parseInto(L"x.command = run ${DIR}/tool\nx.workdir = sub\n", L"/base");
        reg2.prune();
        const xform::Provider* x = reg2.find(L"x");
        CHECK(x && x->command == L"run /base/tool", "${DIR} expands to the source folder");
        CHECK(x && x->workdir == L"/base/sub", "relative workdir resolves against the source folder");
    }

    printf(g_failures ? "FAILURES: %d\n" : "ALL PASS\n", g_failures);
    return g_failures ? 1 : 0;
}
