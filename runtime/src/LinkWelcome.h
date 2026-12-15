// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <cstdint>
#include <string>
#include <string_view>

namespace oxrsys::link
{

// Highwind sends a repeating greeting, one byte per USB transfer. Presence
// of the USB interface alone does not mean that Link uses DISCO discovery.
class LinkWelcome
{
public:
    static constexpr std::string_view Version = "00010001";
    enum class Phase { Incomplete, First, Second };

    Phase Feed(uint8_t byte)
    {
        constexpr std::string_view first = "commlib_client_welcome_message";
        constexpr std::string_view second = "commlib_client_phase2_welcome_message";
        constexpr size_t prefixSize = 4 + Version.size();
        buffer_.push_back(char(byte));
        if (buffer_.size() > prefixSize + second.size())
            buffer_.erase(0, 1);
        const bool phase2 = buffer_.ends_with(second);
        if (!phase2 && !buffer_.ends_with(first))
            return Phase::Incomplete;
        const size_t length = prefixSize + (phase2 ? second : first).size();
        if (buffer_.size() < length)
            return Phase::Incomplete;
        const auto prefix = std::string_view(buffer_).substr(buffer_.size() - length, prefixSize);
        if (prefix.find_first_not_of("0123456789") != std::string_view::npos || !prefix.ends_with(Version))
            return Phase::Incomplete;
        prefix_ = prefix;
        buffer_.clear();
        return phase2 ? Phase::Second : Phase::First;
    }

    const std::string& Prefix() const { return prefix_; }

private:
    std::string buffer_;
    std::string prefix_;
};

} // namespace oxrsys::link
