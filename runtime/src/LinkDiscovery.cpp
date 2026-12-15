// SPDX-License-Identifier: MPL-2.0

#include "LinkDiscovery.h"

#include <Security/SecRandom.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <sys/stat.h>
#include <unistd.h>
#include <uuid/uuid.h>

#include <algorithm>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <string_view>

namespace oxrsys::link
{
namespace
{
using Bytes = std::vector<uint8_t>;
using View = std::span<const uint8_t>;
constexpr uint32_t DiscoveryTopic = 205;
constexpr uint32_t PairingTopic = 206;
constexpr uint32_t ServiceVersion = 10;
constexpr auto Version = LinkWelcome::Version;
constexpr std::string_view Service = "HighwindService";
constexpr std::string_view Host = "OXRSys USB";
constexpr std::array<uint8_t, 16> ServiceRevision{0, 0, 0, 0, 5};

bool PublishHostId(const std::filesystem::path& path)
{
    std::error_code error;
    std::filesystem::create_directories(path.parent_path(), error);
    if (error)
        return false;

    uuid_t id;
    uuid_generate_random(id);
    uuid_string_t text;
    uuid_unparse_lower(id, text);
    const auto temporary = path.string() + "." + text;
    const int fd = open(temporary.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0)
        return false;
    constexpr size_t length = sizeof(text) - 1;
    const bool written = write(fd, text, length) == length && fsync(fd) == 0;
    const bool closed = close(fd) == 0;
    // Publish only a complete file. If another app won, use its UUID.
    const bool published = written && closed && (::link(temporary.c_str(), path.c_str()) == 0 || errno == EEXIST);
    unlink(temporary.c_str());
    return published;
}

bool LoadHostId(std::filesystem::path path, std::array<uint8_t, 16>& id)
{
    if (path.empty())
    {
        const char* home = std::getenv("HOME");
        if (!home || home[0] != '/')
            return false;
        path = std::filesystem::path(home) / "Library/Application Support/OXRSys/link-host-id";
    }

    constexpr int flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK;
    int fd = open(path.c_str(), flags);
    if (fd < 0 && errno == ENOENT && PublishHostId(path))
        fd = open(path.c_str(), flags);
    if (fd < 0)
        return false;
    struct stat status{};
    uuid_string_t text{};
    constexpr size_t length = sizeof(text) - 1;
    const bool valid = fstat(fd, &status) == 0 && S_ISREG(status.st_mode) &&
                       status.st_size == length && read(fd, text, length) == length;
    close(fd);
    // Never replace a corrupt or unsupported ID with another host.
    return valid && uuid_parse(text, id.data()) == 0 && (id[6] & 0xf0) == 0x40 && (id[8] & 0xc0) == 0x80;
}

bool ValidConnectRequest(View body)
{
    // The Highwind service records are little-endian inside a big-endian envelope.
    return body.size() == 208 && OSReadLittleInt32(body.data(), 0) == 2 &&
           OSReadLittleInt32(body.data(), 4) == 16 &&
           std::equal(Service.begin(), Service.end(), body.begin() + 120) && body[120 + Service.size()] == 0 &&
           std::equal(ServiceRevision.begin(), ServiceRevision.end(), body.begin() + 184) &&
           OSReadLittleInt32(body.data(), 200) <= ServiceVersion && OSReadLittleInt32(body.data(), 204) >= ServiceVersion;
}
} // namespace

Bytes LinkMessage(uint32_t topic, View body)
{
    if (body.size() > UINT32_MAX)
        return {};
    Bytes message(8 + body.size());
    OSWriteBigInt32(message.data(), 0, uint32_t(body.size()));
    OSWriteBigInt32(message.data(), 4, topic);
    std::copy(body.begin(), body.end(), message.begin() + 8);
    return message;
}

bool LinkDiscovery::Initialize(const std::filesystem::path& hostIdPath)
{
    state_ = State::Failed;
    greeting_ = {};
    challenge_.fill(0);
    ResetTopics();
    pingReplyNs_ = 0;
    // Keys remain in memory for this XR session. Every connection still
    // verifies the peer and exchanges fresh challenges.
    if (!LoadHostId(hostIdPath, uuid_) || (identity_.Certificate().empty() && !identity_.Initialize()))
        return false;
    state_ = State::Welcome;
    return true;
}

bool LinkDiscovery::Greeting(uint8_t byte, std::vector<Bytes>& replies)
{
    const auto phase = greeting_.Feed(byte);
    if (phase == LinkWelcome::Phase::Incomplete)
        return true;
    const bool phase2 = phase == LinkWelcome::Phase::Second;
    if (phase2 && state_ == State::Welcome)
        return false;
    std::string response(greeting_.Prefix());
    response += phase2 ? "commlib_server_phase2_welcome_ack" : "commlib_server_welcome_ack";
    for (uint8_t c : response)
        replies.push_back({c});
    state_ = phase2 ? State::Version : State::Welcome2;
    return true;
}

bool LinkDiscovery::Pair(State current, View body, std::vector<Bytes>& replies)
{
    const auto record = [body](size_t size, uint32_t version, uint32_t type) {
        return body.size() == size && OSReadLittleInt32(body.data(), 0) == version &&
               OSReadLittleInt32(body.data(), 4) == type;
    };
    switch (current)
    {
        case State::Connected:
            // Only a headset-initiated USB attempt that explicitly requests
            // automatic confirmation is supported. Never approve a code flow.
            if (!record(48, 3, 0x10) || OSReadLittleInt32(body.data(), 8) != 0 ||
                OSReadLittleInt32(body.data(), 12) != 1 || !uuid_is_null(body.data() + 16) ||
                uuid_is_null(body.data() + 32))
                return false;
            replies.push_back(LinkMessage(PairingTopic, Bytes{3, 0, 0, 0, 0x11, 0, 0, 0}));
            state_ = State::Pairing;
            break;
        case State::Pairing:
        {
            // Skip the account fields in place. OXRSys supplies neither an
            // account identifier nor proof, only its own fresh nonce.
            if (!record(16 + 256 + 32, 1, 0x20) || OSReadLittleInt32(body.data(), 8) != 0 ||
                OSReadLittleInt32(body.data(), 12) != 256)
                return false;
            Bytes response(48);
            response[0] = 1;
            response[4] = 0x21;
            if (SecRandomCopyBytes(kSecRandomDefault, 32, response.data() + 16) != 0)
                return false;
            replies.push_back(LinkMessage(PairingTopic, response));
            state_ = State::AwaitingConfirmation;
            break;
        }
        case State::AwaitingConfirmation:
            if (!record(8, 1, 0x30))
                return false;
            replies.push_back(LinkMessage(PairingTopic, Bytes{1, 0, 0, 0, 0x31, 0, 0, 0}));
            state_ = State::Confirming;
            break;
        case State::Confirming:
            if (!record(16, 1, 0x41) || OSReadLittleInt32(body.data(), 8) != 2)
                return false;
            state_ = State::Paired;
            break;
        default:
            return false;
    }
    return true;
}

bool LinkDiscovery::Receive(View data, std::vector<Bytes>& replies)
{
    replies.clear();
    if (state_ == State::Paired || state_ == State::Closing || state_ == State::Closed || state_ == State::Failed)
        return false;
    if (data.size() == 1 && (state_ == State::Welcome || state_ == State::Welcome2 || state_ == State::Version))
    {
        if (Greeting(data.front(), replies))
            return true;
        state_ = State::Failed;
        return false;
    }

    const State current = state_;
    state_ = State::Failed;
    if (data.size() < 8 || OSReadBigInt32(data.data(), 0) != data.size() - 8)
        return false;
    const auto topic = OSReadBigInt32(data.data(), 4);
    const auto body = data.subspan(8);
    if (topic == PairingTopic)
        return Pair(current, body, replies);
    if (topic != DiscoveryTopic)
        return false;
    switch (current)
    {
        case State::Version:
            if (!std::equal(Version.begin(), Version.end(), body.begin(), body.end()))
                return false;
            replies.emplace_back(data.begin(), data.end());
            state_ = State::Certificate;
            break;
        case State::Certificate:
            if (!identity_.SetPeer(body))
                return false;
            replies.push_back(LinkMessage(DiscoveryTopic, identity_.Certificate()));
            state_ = State::Challenge;
            break;
        case State::Challenge:
        {
            const auto verifier = identity_.Decrypt(body);
            if (verifier.empty() || SecRandomCopyBytes(kSecRandomDefault, challenge_.size(), challenge_.data()) != 0)
                return false;
            const auto answer = identity_.Encrypt(verifier);
            const auto request = identity_.Encrypt(challenge_);
            if (answer.empty() || request.empty())
                return false;
            replies.push_back(LinkMessage(DiscoveryTopic, answer));
            replies.push_back(LinkMessage(DiscoveryTopic, request));
            state_ = State::Confirmation;
            break;
        }
        case State::Confirmation:
        {
            const auto answer = identity_.Decrypt(body);
            const bool valid = answer.size() == challenge_.size() &&
                               timingsafe_bcmp(answer.data(), challenge_.data(), challenge_.size()) == 0;
            challenge_.fill(0);
            if (!valid)
                return false;
            state_ = State::Connect;
            break;
        }
        case State::Connect:
        {
            if (!ValidConnectRequest(body))
                return false;
            Bytes ack(176);
            OSWriteLittleInt32(ack.data(), 0, 2);
            OSWriteLittleInt32(ack.data(), 4, 17);
            OSWriteLittleInt32(ack.data(), 8, ServiceVersion);
            std::copy(uuid_.begin(), uuid_.end(), ack.begin() + 16);
            std::copy(Host.begin(), Host.end(), ack.begin() + 32);
            std::copy(Service.begin(), Service.end(), ack.begin() + 96);
            std::copy(ServiceRevision.begin(), ServiceRevision.end(), ack.begin() + 160);
            replies.push_back(LinkMessage(DiscoveryTopic, ack));
            state_ = State::Connected;
            break;
        }
        default:
            return false;
    }
    return true;
}

void LinkDiscovery::ResetTopics()
{
    tokens_ = {};
    topicCount_ = 0;
}

Bytes LinkDiscovery::BeginClose()
{
    if (state_ != State::Paired)
        return {};
    state_ = State::Closing;
    ResetTopics();
    return LinkMessage(DiscoveryTopic, Bytes{1, 0, 0, 0, 0x22, 0, 0, 0});
}

LinkDiscovery::Control LinkDiscovery::ReceiveControl(View data, uint64_t nowNs, Bytes& reply)
{
    reply.clear();
    if ((state_ != State::Paired && state_ != State::Closing) ||
        data.size() < 8 || data.size() > FragmentBytes + 8 ||
        OSReadBigInt32(data.data(), 0) != data.size() - 8)
        return Control::Invalid;
    const uint32_t topic = OSReadBigInt32(data.data(), 4);
    const auto body = data.subspan(8);
    if (state_ == State::Paired && topic < topicCount_ && !body.empty())
        return Control::Data;
    if (topic != DiscoveryTopic || body.size() < 8)
        return Control::Invalid;

    const uint32_t version = OSReadLittleInt32(body.data(), 0);
    const uint32_t type = OSReadLittleInt32(body.data(), 4);
    if (version == 1 && type == 0x20 && body.size() == 8)
    {
        reply = LinkMessage(DiscoveryTopic, Bytes{1, 0, 0, 0, 0x21, 0, 0, 0});
        state_ = State::Closed;
        ResetTopics();
        return Control::Disconnected;
    }
    if (state_ == State::Closing)
        return Control::Invalid;
    if (version == 2 && type == 0x50 && body.size() == 56)
    {
        std::array<uint8_t, 16> token;
        std::copy_n(body.begin() + 8, token.size(), token.begin());
        // On the wired pre-streaming channel the headset opens server
        // traffic (index 0), then client traffic (index 1), both class 3.
        const uint32_t index = OSReadLittleInt32(body.data(), 44);
        if (uuid_is_null(token.data()) || OSReadLittleInt32(body.data(), 40) != 3 ||
            index >= tokens_.size() || index > topicCount_)
            return Control::Invalid;
        if (index == topicCount_)
        {
            if (index != 0 && token == tokens_[0])
                return Control::Invalid;
            tokens_[topicCount_++] = token;
        }
        else if (tokens_[index] != token)
            return Control::Invalid;

        // TopicCreateAck has its own layout. Only the request token is
        // echoed. The host supplies the maximum USB fragment size.
        std::array<uint8_t, 48> ack{};
        OSWriteLittleInt32(ack.data(), 0, 2);
        OSWriteLittleInt32(ack.data(), 4, 0x51);
        std::copy(token.begin(), token.end(), ack.begin() + 8);
        OSWriteLittleInt32(ack.data(), 40, FragmentBytes);
        reply = LinkMessage(DiscoveryTopic, ack);
        return Control::Topic;
    }
    if (version == 1 && type == 0x30 && body.size() == 16 && nowNs != 0)
    {
        std::array<uint8_t, 32> pong{};
        OSWriteLittleInt32(pong.data(), 0, 1);
        OSWriteLittleInt32(pong.data(), 4, 0x31);
        OSWriteLittleInt64(pong.data(), 8, OSReadLittleInt64(body.data(), 8));
        OSWriteLittleInt64(pong.data(), 16, nowNs);
        OSWriteLittleInt64(pong.data(), 24, nowNs);
        pingReplyNs_ = nowNs;
        reply = LinkMessage(DiscoveryTopic, pong);
        return Control::Ping;
    }
    if (version == 1 && type == 0x32 && body.size() == 32 && pingReplyNs_ != 0 &&
        OSReadLittleInt64(body.data(), 8) == pingReplyNs_)
    {
        pingReplyNs_ = 0;
        return Control::Clock;
    }
    return Control::Invalid;
}

} // namespace oxrsys::link
