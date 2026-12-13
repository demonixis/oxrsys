// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <cstdint>
#include <cstring>
#include <string>

#include <Protocol.h>

// Pure admission decision for a WiFi ClientConnect, factored out of StreamingServer
// so the second-client case is unit-testable without a live session.
//
// The control thread accepts any ClientConnect while WiFi is enabled, whatever the
// server state. HandleClientConnect then resets the tracking history and rebuilds
// the encoder for the newcomer, so a second client that connects while a headset is
// streaming hijacks the session: the single TrackingReceiver interleaves two clocks
// and the rendered head pose jumps (seen as violent shaking in the headset when the
// desktop simulator auto-connected beside a real Steam Frame, 2026-10-17).
//
// Policy: while a client is connected, a ClientConnect from a DIFFERENT address is
// refused. A ClientConnect from the same address is still accepted, because that is
// how a client resends a lost ClientConnect and how a restarted client (new source
// port, same host) reconnects before the liveness watchdog has noticed the old one
// is gone. The port is deliberately not compared.
//
// The transport is part of the identity. A USB ADB session records the placeholder
// address "127.0.0.1", and a Wi-Fi peer-to-peer bridge (PeerToPeerBridge) relays the
// headset over loopback from 127.0.0.1:<bridgeControlPort>, so a local loopback WiFi
// client (e.g. the desktop simulator) must not pass as either one reconnecting, and a
// USB or peer-to-peer ClientConnect must not take over another transport's session.
// A USB ClientConnect while USB owns the session, or a peer-to-peer ClientConnect while
// the peer-to-peer bridge owns the session, is a reconnect: there is only one ADB
// reverse path and one relayed peer-to-peer link at a time.
namespace oxrsys
{

inline bool IsPeerToPeerControlSource(bool peerToPeerReady,
                                      uint16_t peerToPeerControlPort,
                                      uint32_t sourceAddrHostOrder,
                                      uint16_t sourcePortHostOrder)
{
    return peerToPeerReady && peerToPeerControlPort != 0 &&
           sourceAddrHostOrder == 0x7F000001u &&
           sourcePortHostOrder == peerToPeerControlPort;
}

struct ClientAdmissionDecision
{
    bool accept = true;
    // True when the refusal should be logged: the first refusal of a given address,
    // then at most once per logIntervalNs for the same address, so a retrying
    // client cannot flood the log.
    bool log = false;
};

// Remembered between decisions: which address was last refused and when it was
// last logged.
struct ClientAdmissionState
{
    std::string lastRefusedIp;
    int64_t lastRefusalLogNs = 0;
};

inline ClientAdmissionDecision EvaluateClientAdmission(ClientAdmissionState& state,
                                                       bool clientConnected,
                                                       const std::string& connectedIp,
                                                       const std::string& candidateIp,
                                                       int64_t nowNs,
                                                       int64_t logIntervalNs,
                                                       bool connectedUsesUsbAdb = false,
                                                       bool candidateUsesUsbAdb = false,
                                                       bool connectedUsesPeerToPeer = false,
                                                       bool candidateUsesPeerToPeer = false)
{
    ClientAdmissionDecision decision;
    const bool sameClient = connectedUsesUsbAdb == candidateUsesUsbAdb &&
                            connectedUsesPeerToPeer == candidateUsesPeerToPeer &&
                            (candidateUsesUsbAdb || candidateUsesPeerToPeer ||
                             connectedIp == candidateIp);
    if (!clientConnected || connectedIp.empty() || sameClient)
    {
        return decision;
    }
    decision.accept = false;
    if (state.lastRefusedIp != candidateIp || state.lastRefusalLogNs == 0 ||
        nowNs - state.lastRefusalLogNs >= logIntervalNs)
    {
        decision.log = true;
        state.lastRefusedIp = candidateIp;
        state.lastRefusalLogNs = nowNs;
    }
    return decision;
}

// A WiFi ServerDisconnect ends the session only when it comes from the admitted WiFi
// client. A refused headset that times out waiting for video sends ServerDisconnect on
// its way back to discovery; honouring it from any source would let that headset end the
// connected client's session, and would let a WiFi peer end a USB ADB or peer-to-peer
// session.
inline bool ShouldHonorWifiDisconnect(bool clientConnected,
                                      bool clientUsesUsbAdb,
                                      const std::string& connectedIp,
                                      const std::string& sourceIp,
                                      bool connectedUsesPeerToPeer = false,
                                      bool sourceUsesPeerToPeer = false)
{
    return clientConnected && !clientUsesUsbAdb && !connectedIp.empty() &&
           connectedUsesPeerToPeer == sourceUsesPeerToPeer &&
           connectedIp == sourceIp;
}

// UDP control payloads (LatencyReport, RequestKeyframe, NackRequest, StreamConfigAck)
// are accepted only from the admitted non-USB-ADB client so unadmitted peers or stray
// loopback traffic cannot race on ABR state or disrupt an active session.
inline bool ShouldAcceptWifiControlPayload(bool clientConnected,
                                           bool clientUsesUsbAdb,
                                           const std::string& connectedIp,
                                           const std::string& sourceIp,
                                           bool connectedUsesPeerToPeer = false,
                                           bool sourceUsesPeerToPeer = false)
{
    return ShouldHonorWifiDisconnect(clientConnected, clientUsesUsbAdb, connectedIp, sourceIp,
                                     connectedUsesPeerToPeer, sourceUsesPeerToPeer);
}

// Clients resend ClientConnect until video arrives. A ClientConnect from the connected client
// that asks for exactly what it negotiated before keeps the running encoder (the server only
// forces an IDR); any difference in what the encoder or session was built from rebuilds it.
inline bool IsSameClientConnect(const oxr::protocol::ClientConnect& connected,
                                const oxr::protocol::ClientConnect& candidate)
{
    return connected.versionMajor == candidate.versionMajor &&
           connected.versionMinor == candidate.versionMinor &&
           connected.preferredCodec == candidate.preferredCodec &&
           connected.maxBitrateMbps == candidate.maxBitrateMbps &&
           connected.refreshRateHz == candidate.refreshRateHz &&
           std::strncmp(connected.deviceName, candidate.deviceName,
                        sizeof(connected.deviceName)) == 0 &&
           connected.clientCapabilities == candidate.clientCapabilities &&
           connected.audioSampleRateHz == candidate.audioSampleRateHz &&
           connected.supportedCodecs == candidate.supportedCodecs;
}

} // namespace oxrsys
