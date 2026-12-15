// SPDX-License-Identifier: MPL-2.0

#pragma once

#include "LinkIdentity.h"
#include "LinkWelcome.h"

#include <array>
#include <filesystem>
#include <string>

namespace oxrsys::link
{

std::vector<uint8_t> LinkMessage(uint32_t topic, std::span<const uint8_t> body);

class LinkDiscovery
{
public:
    enum class State
    {
        Welcome, Welcome2, Version, Certificate, Challenge, Confirmation, Connect, Connected,
        Pairing, AwaitingConfirmation, Confirming, Paired, Closing, Closed, Failed
    };

    State GetState() const { return state_; }
    // Only the public discovery UUID survives across XR sessions.
    bool Initialize(const std::filesystem::path& hostIdPath = {});
    // One nonempty USB transfer in, one USB transfer per reply. Stop at Paired.
    bool Receive(std::span<const uint8_t> data, std::vector<std::vector<uint8_t>>& replies);

    // The two wired IPC topics and clock are negotiated after USB pairing.
    // Transport readiness alone does not mean that Link can launch a game.
    static constexpr uint32_t FragmentBytes = 16 * 1024 - 64;
    enum class Control { Invalid, Topic, Ping, Clock, Data, Disconnected };
    Control ReceiveControl(std::span<const uint8_t> data, uint64_t nowNs, std::vector<uint8_t>& reply);
    std::vector<uint8_t> BeginClose();
    bool HasTopics() const { return topicCount_ == tokens_.size(); }

private:
    void ResetTopics();
    bool Greeting(uint8_t byte, std::vector<std::vector<uint8_t>>& replies);
    bool Pair(State current, std::span<const uint8_t> body, std::vector<std::vector<uint8_t>>& replies);

    State state_ = State::Failed;
    LinkWelcome greeting_;
    LinkIdentity identity_;
    std::array<uint8_t, 8> challenge_{};
    std::array<uint8_t, 16> uuid_{};
    std::array<std::array<uint8_t, 16>, 2> tokens_{};
    size_t topicCount_ = 0;
    uint64_t pingReplyNs_ = 0;
};

} // namespace oxrsys::link
