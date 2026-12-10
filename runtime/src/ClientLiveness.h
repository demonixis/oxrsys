// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <cstdint>
#include <mutex>

// Pure client-liveness decision, factored out of StreamingServer so the reconnect
// watchdog (abrupt UDP client kill -> resume broadcast) is unit-testable without
// a live session. StreamingServer evaluates it from its control thread on a timer,
// so a dead client is timed out even while the app submits no frames.
namespace oxrsys
{

// Snapshot of what the watchdog remembers between checks: the tracking packet
// count last observed, and the clock reading when activity was last seen.
struct ClientLivenessState
{
    uint64_t lastCountSeen = 0;
    int64_t lastActivityNs = 0;
};

struct ClientLivenessDecision
{
    ClientLivenessState state; // stored back by the caller
    bool disconnect = false;   // client is considered gone
};

// Decides whether a connected client is still alive. A change in the tracking
// packet count since prev.lastCountSeen resets the activity clock to nowNs. Once
// the count has stalled, the client is declared disconnected when the last
// activity is older than timeoutNs — but only if activity was ever recorded
// (lastActivityNs != 0), so a client that has produced no packets yet is never
// disconnected on this path.
inline ClientLivenessDecision EvaluateClientLiveness(const ClientLivenessState& prev,
                                                     uint64_t currentCount, int64_t nowNs,
                                                     int64_t timeoutNs)
{
    ClientLivenessDecision decision;
    decision.state = prev;
    if (currentCount != prev.lastCountSeen)
    {
        decision.state.lastCountSeen = currentCount;
        decision.state.lastActivityNs = nowNs;
        return decision;
    }
    if (prev.lastActivityNs != 0 && nowNs - prev.lastActivityNs > timeoutNs)
    {
        decision.disconnect = true;
    }
    return decision;
}

// The watchdog state shared by the thread that admits a client (Reset) and the timer that
// checks it (Check). Check reports a disconnect once: it clears the activity clock, so a
// later check does not fire again until the next Reset.
class ClientLivenessMonitor
{
public:
    void Reset(uint64_t currentCount, int64_t nowNs)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        state_.lastCountSeen = currentCount;
        state_.lastActivityNs = nowNs;
    }

    // Returns true when the client is considered gone. silentNs receives how long it
    // has been silent.
    bool Check(uint64_t currentCount, int64_t nowNs, int64_t timeoutNs, int64_t& silentNs)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        const ClientLivenessDecision decision =
            EvaluateClientLiveness(state_, currentCount, nowNs, timeoutNs);
        silentNs = nowNs - state_.lastActivityNs;
        state_ = decision.state;
        if (decision.disconnect)
        {
            state_.lastActivityNs = 0;
        }
        return decision.disconnect;
    }

private:
    std::mutex mutex_;
    ClientLivenessState state_;
};

} // namespace oxrsys
