// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <Security/SecKey.h>

#include <cstdint>
#include <memory>
#include <span>
#include <type_traits>
#include <vector>

namespace oxrsys::link
{

// One USB connection. Neither key nor certificate is installed in a keychain.
class LinkIdentity
{
public:
    bool Initialize();
    const std::vector<uint8_t>& Certificate() const { return certificate_; }
    bool SetPeer(std::span<const uint8_t> certificate);
    std::vector<uint8_t> Encrypt(std::span<const uint8_t> verifier) const;
    std::vector<uint8_t> Decrypt(std::span<const uint8_t> ciphertext) const;

private:
    using Key = std::unique_ptr<std::remove_pointer_t<SecKeyRef>, decltype(&CFRelease)>;
    Key privateKey_{nullptr, CFRelease};
    Key peerKey_{nullptr, CFRelease};
    std::vector<uint8_t> certificate_;
};

} // namespace oxrsys::link
