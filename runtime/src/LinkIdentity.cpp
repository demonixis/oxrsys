// SPDX-License-Identifier: MPL-2.0

#include "LinkIdentity.h"

#include <Security/Security.h>

#include <algorithm>
#include <ctime>

namespace oxrsys::link
{
namespace
{
using Bytes = std::vector<uint8_t>;
using View = std::span<const uint8_t>;
constexpr size_t VerifierSize = 8;
constexpr size_t RsaSize = 256;

template<typename T>
auto Adopt(T* object)
{
    return std::unique_ptr<T, decltype(&CFRelease)>(object, CFRelease);
}

auto Data(View bytes)
{
    return Adopt(CFDataCreate(nullptr, bytes.data(), bytes.size()));
}

Bytes CopyData(CFDataRef data)
{
    return {CFDataGetBytePtr(data), CFDataGetBytePtr(data) + CFDataGetLength(data)};
}

// Security exports an RSA public key as PKCS#1. Wrap it in the X.509 v1
// structures used by Link. All fields here are fixed or generated locally.
Bytes Der(uint8_t tag, std::initializer_list<Bytes> fields)
{
    size_t length = 0;
    for (const auto& field : fields)
        length += field.size();
    Bytes result{tag};
    if (length > 255)
        result.insert(result.end(), {0x82, uint8_t(length >> 8)});
    else if (length >= 128)
        result.push_back(0x81);
    result.push_back(uint8_t(length));
    for (const auto& field : fields)
        result.insert(result.end(), field.begin(), field.end());
    return result;
}

Bytes Date(std::time_t time)
{
    std::tm utc{};
    gmtime_r(&time, &utc);
    const bool generalized = utc.tm_year >= 150;
    char value[16];
    const size_t size = std::strftime(value, sizeof(value), generalized ? "%Y%m%d%H%M%SZ" : "%y%m%d%H%M%SZ", &utc);
    return Der(generalized ? 0x18 : 0x17, {Bytes(value, value + size)});
}

// PKCS#1 rsaEncryption (1.2.840.113549.1.1.1) or sha256WithRSAEncryption (.11).
Bytes Algorithm(uint8_t id)
{
    return Der(0x30, {{0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, id, 0x05, 0}});
}

Bytes SelfSignedCertificate(SecKeyRef key)
{
    const auto publicKey = Adopt(SecKeyCopyPublicKey(key));
    if (!publicKey)
        return {};
    const auto rsa = Adopt(SecKeyCopyExternalRepresentation(publicKey.get(), nullptr));
    Bytes serial(16);
    if (!rsa || SecRandomCopyBytes(kSecRandomDefault, serial.size(), serial.data()) != errSecSuccess)
        return {};
    serial[0] = (serial[0] & 0x7f) | 1;
    const Bytes commonName = Der(0x0c, {{'O', 'X', 'R', 'S', 'y', 's'}});
    const Bytes attribute = Der(0x30, {{0x06, 3, 0x55, 4, 3}, commonName}); // commonName (2.5.4.3)
    const Bytes name = Der(0x30, {Der(0x31, {attribute})});
    const auto now = std::time(nullptr);
    const Bytes validity = Der(0x30, {Date(now - 300), Date(now + 365 * 86400)});
    const Bytes publicInfo = Der(0x30, {Algorithm(1), Der(0x03, {{0}, CopyData(rsa.get())})});
    const Bytes body = Der(0x30, {Der(0x02, {serial}), Algorithm(11), name, validity, name, publicInfo});
    const auto signature = Adopt(SecKeyCreateSignature(key, kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256,
                                                       Data(body).get(), nullptr));
    if (!signature)
        return {};
    return Der(0x30, {body, Algorithm(11), Der(0x03, {{0}, CopyData(signature.get())})});
}

// Consume one DER field, rejecting indefinite, non-minimal or oversized lengths.
View ReadField(View& input, uint8_t tag)
{
    if (input.size() < 2 || input.front() != tag)
        return {};
    size_t length = input[1];
    input = input.subspan(2);
    if (length >= 128)
    {
        const size_t count = length - 128;
        if (count < 1 || count > 2 || input.size() < count || !input.front())
            return {};
        length = 0;
        for (auto byte : input.first(count))
            length = length * 256 + byte;
        if (length < 128)
            return {};
        input = input.subspan(count);
    }
    if (input.size() < length)
        return {};
    const auto field = input.first(length);
    input = input.subspan(length);
    return field;
}

bool VerifyPeer(View der, SecCertificateRef certificate, SecKeyRef key)
{
    const auto subject = Adopt(SecCertificateCopyNormalizedSubjectSequence(certificate));
    const auto issuer = Adopt(SecCertificateCopyNormalizedIssuerSequence(certificate));
    if (!subject || !issuer || !CFEqual(subject.get(), issuer.get()) || SecKeyGetBlockSize(key) != RsaSize ||
        !SecKeyIsAlgorithmSupported(key, kSecKeyOperationTypeEncrypt, kSecKeyAlgorithmRSAEncryptionOAEPSHA1))
        return false;

    // Explicit anchors may be trusted without verifying their own signature.
    // Verify the exact encoded TBSCertificate before trusting this peer locally.
    auto fields = ReadField(der, 0x30);
    const auto encoded = fields;
    if (!der.empty() || ReadField(fields, 0x30).empty())
        return false;
    const auto body = encoded.first(encoded.size() - fields.size());
    const auto algorithm = Algorithm(11);
    if (fields.size() < algorithm.size() || !std::equal(algorithm.begin(), algorithm.end(), fields.begin()))
        return false;
    fields = fields.subspan(algorithm.size());
    const auto signature = ReadField(fields, 0x03);
    if (!fields.empty() || signature.size() != RsaSize + 1 || signature.front() != 0 ||
        !SecKeyVerifySignature(key, kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256, Data(body).get(),
                               Data(signature.subspan(1)).get(), nullptr))
        return false;

    const auto policy = Adopt(SecPolicyCreateBasicX509());
    SecTrustRef trust = nullptr;
    if (!policy || SecTrustCreateWithCertificates(certificate, policy.get(), &trust) != errSecSuccess)
        return false;
    const auto evaluation = Adopt(trust);
    const void* values[] = {certificate};
    const auto anchors = Adopt(CFArrayCreate(nullptr, values, 1, &kCFTypeArrayCallBacks));
    return anchors && SecTrustSetNetworkFetchAllowed(evaluation.get(), false) == errSecSuccess &&
           SecTrustSetAnchorCertificates(evaluation.get(), anchors.get()) == errSecSuccess &&
           SecTrustSetAnchorCertificatesOnly(evaluation.get(), true) == errSecSuccess &&
           SecTrustEvaluateWithError(evaluation.get(), nullptr);
}
} // namespace

bool LinkIdentity::Initialize()
{
    peerKey_.reset();
    privateKey_.reset();
    certificate_.clear();
    const int bits = RsaSize * 8;
    const auto size = Adopt(CFNumberCreate(nullptr, kCFNumberIntType, &bits));
    const void* keys[] = {kSecAttrKeyType, kSecAttrKeySizeInBits, kSecAttrIsPermanent};
    const void* values[] = {kSecAttrKeyTypeRSA, size.get(), kCFBooleanFalse};
    const auto attributes = Adopt(CFDictionaryCreate(nullptr, keys, values, 3, &kCFTypeDictionaryKeyCallBacks,
                                                     &kCFTypeDictionaryValueCallBacks));
    auto key = Adopt(SecKeyCreateRandomKey(attributes.get(), nullptr));
    if (!key)
        return false;
    certificate_ = SelfSignedCertificate(key.get());
    if (certificate_.empty())
        return false;
    privateKey_ = std::move(key);
    return true;
}

bool LinkIdentity::SetPeer(View certificate)
{
    peerKey_.reset();
    if (!privateKey_ || certificate.empty() || certificate.size() > 65535)
        return false;
    const auto peer = Adopt(SecCertificateCreateWithData(nullptr, Data(certificate).get()));
    if (!peer)
        return false;
    auto key = Adopt(SecCertificateCopyKey(peer.get()));
    if (!key || !VerifyPeer(certificate, peer.get(), key.get()))
        return false;
    peerKey_ = std::move(key);
    return true;
}

Bytes LinkIdentity::Encrypt(View verifier) const
{
    if (!peerKey_ || verifier.size() != VerifierSize)
        return {};
    const auto output = Adopt(SecKeyCreateEncryptedData(peerKey_.get(), kSecKeyAlgorithmRSAEncryptionOAEPSHA1,
                                                       Data(verifier).get(), nullptr));
    return output && CFDataGetLength(output.get()) == RsaSize ? CopyData(output.get()) : Bytes{};
}

Bytes LinkIdentity::Decrypt(View ciphertext) const
{
    if (!privateKey_ || ciphertext.size() != RsaSize)
        return {};
    const auto output = Adopt(SecKeyCreateDecryptedData(privateKey_.get(), kSecKeyAlgorithmRSAEncryptionOAEPSHA1,
                                                       Data(ciphertext).get(), nullptr));
    return output && CFDataGetLength(output.get()) == VerifierSize ? CopyData(output.get()) : Bytes{};
}

} // namespace oxrsys::link
