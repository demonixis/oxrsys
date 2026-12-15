// SPDX-License-Identifier: MPL-2.0

#include "LinkIdentity.h"

#include <catch2/catch_test_macros.hpp>
#include <Security/Security.h>

using oxrsys::link::LinkIdentity;

TEST_CASE("USB Link exchanges challenges using independent transient identities", "[link][identity]")
{
    LinkIdentity host, peer;
    const std::vector<uint8_t> challenge{0, 1, 2, 3, 0x80, 0xfe, 0xff, 0};
    CHECK(host.Certificate().empty());
    CHECK(host.Encrypt(challenge).empty());
    REQUIRE(host.Initialize());
    REQUIRE(peer.Initialize());
    CHECK(host.Certificate() != peer.Certificate());

    const auto& der = host.Certificate();
    CFDataRef data = CFDataCreate(nullptr, der.data(), der.size());
    SecCertificateRef certificate = SecCertificateCreateWithData(nullptr, data);
    CFRelease(data);
    REQUIRE(certificate);
    CFStringRef name = nullptr;
    const OSStatus status = SecCertificateCopyCommonName(certificate, &name);
    CFRelease(certificate);
    REQUIRE(status == errSecSuccess);
    REQUIRE(name);
    CHECK(CFEqual(name, CFSTR("OXRSys")));
    CFRelease(name);

    REQUIRE(host.SetPeer(peer.Certificate()));
    REQUIRE(peer.SetPeer(host.Certificate()));
    const auto encrypted = host.Encrypt(challenge);
    REQUIRE(encrypted.size() == 256);
    CHECK(encrypted != host.Encrypt(challenge));
    CHECK(peer.Decrypt(encrypted) == challenge);
    CHECK(host.Decrypt(encrypted).empty());
    CHECK(host.Decrypt(peer.Encrypt(challenge)) == challenge);

    REQUIRE(peer.Initialize());
    CHECK(peer.Decrypt(encrypted).empty());
    CHECK(peer.Encrypt(challenge).empty());
}

TEST_CASE("USB Link rejects invalid certificates and clears the previous peer", "[link][identity]")
{
    LinkIdentity host, peer;
    REQUIRE(host.Initialize());
    REQUIRE(peer.Initialize());
    REQUIRE(host.SetPeer(peer.Certificate()));
    auto tampered = peer.Certificate();
    tampered.back() ^= 1;
    CHECK_FALSE(host.SetPeer(tampered));
    CHECK(host.Encrypt(std::vector<uint8_t>(8)).empty());
    CHECK_FALSE(host.SetPeer({}));
    CHECK_FALSE(host.SetPeer(std::vector<uint8_t>(256, 0xff)));
    CHECK_FALSE(host.SetPeer(std::span(peer.Certificate()).first(64)));
    auto trailing = peer.Certificate();
    trailing.push_back(0);
    CHECK_FALSE(host.SetPeer(trailing));
}

TEST_CASE("USB Link rejects malformed verifiers and ciphertexts", "[link][identity]")
{
    LinkIdentity host, peer;
    REQUIRE(host.Initialize());
    REQUIRE(peer.Initialize());
    REQUIRE(host.SetPeer(peer.Certificate()));
    CHECK(host.Encrypt(std::vector<uint8_t>(7)).empty());
    CHECK(host.Encrypt(std::vector<uint8_t>(9)).empty());
    CHECK(peer.Decrypt(std::vector<uint8_t>(255)).empty());
    CHECK(peer.Decrypt(std::vector<uint8_t>(256)).empty());
    CHECK(peer.Decrypt(std::vector<uint8_t>(257)).empty());
    auto encrypted = host.Encrypt(std::vector<uint8_t>(8));
    REQUIRE(encrypted.size() == 256);
    encrypted.front() ^= 0x20;
    CHECK(peer.Decrypt(encrypted).empty());
}
