// SPDX-License-Identifier: MPL-2.0

#include <catch2/catch_test_macros.hpp>

#include "ClientLiveness.h"

#include <cstdint>

using oxrsys::ClientLivenessState;
using oxrsys::EvaluateClientLiveness;

namespace
{
constexpr int64_t kTimeoutNs = 3'000'000'000; // 3s, matching kClientLivenessTimeoutNs
constexpr int64_t kMs = 1'000'000;
} // namespace

TEST_CASE("Client liveness: a new packet count resets the activity clock", "[client-liveness]")
{
    const ClientLivenessState prev{/*lastCountSeen=*/10, /*lastActivityNs=*/1'000 * kMs};
    // Count advanced and now is far past the timeout, but the advance itself is
    // proof of life: no disconnect, and the clock moves to now.
    const auto decision = EvaluateClientLiveness(prev, /*currentCount=*/11,
                                                 /*nowNs=*/10'000 * kMs, kTimeoutNs);
    CHECK_FALSE(decision.disconnect);
    CHECK(decision.state.lastCountSeen == 11);
    CHECK(decision.state.lastActivityNs == 10'000 * kMs);
}

TEST_CASE("Client liveness: silence under the timeout keeps the client", "[client-liveness]")
{
    const ClientLivenessState prev{/*lastCountSeen=*/10, /*lastActivityNs=*/1'000 * kMs};
    // Same count 2.5s later: under the 3s threshold, so the client survives and
    // the remembered state is unchanged.
    const auto decision = EvaluateClientLiveness(prev, /*currentCount=*/10,
                                                 /*nowNs=*/3'500 * kMs, kTimeoutNs);
    CHECK_FALSE(decision.disconnect);
    CHECK(decision.state.lastCountSeen == 10);
    CHECK(decision.state.lastActivityNs == 1'000 * kMs);
}

TEST_CASE("Client liveness: silence past the timeout disconnects", "[client-liveness]")
{
    const ClientLivenessState prev{/*lastCountSeen=*/10, /*lastActivityNs=*/1'000 * kMs};
    // Same count 3.001s later: strictly greater than the threshold -> disconnect.
    const auto decision = EvaluateClientLiveness(prev, /*currentCount=*/10,
                                                 /*nowNs=*/4'001 * kMs, kTimeoutNs);
    CHECK(decision.disconnect);

    // Exactly at the threshold is not "greater than", so it does not disconnect.
    const auto atThreshold = EvaluateClientLiveness(prev, /*currentCount=*/10,
                                                    /*nowNs=*/1'000 * kMs + kTimeoutNs, kTimeoutNs);
    CHECK_FALSE(atThreshold.disconnect);
}

TEST_CASE("Client liveness: a zero activity clock never disconnects", "[client-liveness]")
{
    const ClientLivenessState prev{/*lastCountSeen=*/0, /*lastActivityNs=*/0};
    // No activity has ever been recorded (count still 0); even far past the
    // timeout the client is never disconnected on this path.
    const auto decision = EvaluateClientLiveness(prev, /*currentCount=*/0,
                                                 /*nowNs=*/1'000'000 * kMs, kTimeoutNs);
    CHECK_FALSE(decision.disconnect);
    CHECK(decision.state.lastActivityNs == 0);
}

TEST_CASE("Client liveness monitor: timer ticks alone time out a silent client", "[client-liveness]")
{
    // The control thread checks on a timer while the app submits no frames: the
    // tracking count never moves after the connect, so the checks alone must
    // disconnect the client once it has been silent for longer than the timeout.
    oxrsys::ClientLivenessMonitor monitor;
    monitor.Reset(/*currentCount=*/42, /*nowNs=*/1'000 * kMs);

    int64_t silentNs = 0;
    for (int64_t tickMs = 1'500; tickMs <= 4'000; tickMs += 500)
    {
        CHECK_FALSE(monitor.Check(42, tickMs * kMs, kTimeoutNs, silentNs));
    }
    CHECK(monitor.Check(42, 4'500 * kMs, kTimeoutNs, silentNs));
    CHECK(silentNs == 3'500 * kMs);

    // The disconnect is reported once; later ticks stay quiet until the next connect.
    CHECK_FALSE(monitor.Check(42, 9'000 * kMs, kTimeoutNs, silentNs));

    // A new connect re-arms the watchdog.
    monitor.Reset(/*currentCount=*/0, /*nowNs=*/10'000 * kMs);
    CHECK_FALSE(monitor.Check(0, 12'000 * kMs, kTimeoutNs, silentNs));
    CHECK(monitor.Check(0, 13'500 * kMs, kTimeoutNs, silentNs));
}

TEST_CASE("Client liveness monitor: tracking packets keep the client alive", "[client-liveness]")
{
    oxrsys::ClientLivenessMonitor monitor;
    monitor.Reset(/*currentCount=*/0, /*nowNs=*/1'000 * kMs);
    int64_t silentNs = 0;
    uint64_t count = 0;
    for (int64_t tickMs = 1'500; tickMs <= 20'000; tickMs += 500)
    {
        count += 36; // about 72 Hz of tracking between ticks
        CHECK_FALSE(monitor.Check(count, tickMs * kMs, kTimeoutNs, silentNs));
    }
}
