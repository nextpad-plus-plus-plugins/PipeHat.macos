// Loopback test for the macOS MllpTransport (BSD sockets): start a listener on
// 127.0.0.1:0 (OS-chosen port), send a framed message with sendSync, verify the
// handler saw the exact bytes and the ACK came back parsed. Exits non-zero on
// failure, like the upstream harnesses.
#include "MllpTransport.h"
#include "MllpProtocol.h"
#include <atomic>
#include <cstdio>
#include <cstring>
#include <string>

static int g_failures = 0;
#define CHECK(cond, name)                                      \
    do {                                                       \
        if (cond) { printf("  ok  %s\n", name); }              \
        else { printf("FAIL  %s\n", name); g_failures++; }     \
    } while (0)

int main() {
    const std::string msg =
        "MSH|^~\\&|SendApp|SendFac|RecvApp|RecvFac|20260101120000||ADT^A01|MSG0001|P|2.5\r"
        "PID|1||12345^^^MRN||DOE^JOHN\r";

    std::string seen;
    std::atomic<int> count{0};
    mllpnet::Listener listener;
    std::string err;
    bool started = listener.start("127.0.0.1", 0,
        [&](const std::string& raw) -> std::string {
            seen = raw;
            count++;
            mllp::AckResult ack = mllp::buildAck(raw, mllp::AckCode::AA, "PH000001");
            return ack.ok ? ack.message : std::string();
        }, err);
    CHECK(started, "listener starts on 127.0.0.1:0");
    if (!started) { printf("  err: %s\n", err.c_str()); return 1; }
    CHECK(listener.port() != 0, "OS assigned a real port");

    mllpnet::SendResult r = mllpnet::sendSync("127.0.0.1", listener.port(), msg, 5000);
    CHECK(r.connected, "sendSync connects");
    CHECK(r.gotAck, "an ACK came back");
    CHECK(count.load() == 1, "handler saw exactly one message");
    CHECK(seen == msg, "handler saw the exact deframed bytes");

    mllp::ParsedAck pa = mllp::parseAck(r.ack);
    CHECK(mllp::isPositiveAck(pa.code), "ACK parses as positive (AA)");
    CHECK(pa.controlId == "MSG0001", "MSA-2 echoes the sent control id");

    // A connection to a closed port must fail cleanly, not hang.
    listener.stop();
    CHECK(!listener.running(), "listener stops");
    mllpnet::SendResult r2 = mllpnet::sendSync("127.0.0.1", listener.port(), msg, 1500);
    CHECK(!r2.connected, "send to the stopped listener fails cleanly");

    printf(g_failures ? "FAILURES: %d\n" : "ALL PASS\n", g_failures);
    return g_failures ? 1 : 0;
}
