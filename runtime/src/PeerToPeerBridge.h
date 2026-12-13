// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>

// Wi-Fi peer-to-peer (AWDL) link to a headset, enabled by wifi_peer_to_peer with transport "wifi".
//
// A Network.framework UDP listener that includes peer-to-peer interfaces advertises the Bonjour
// service _oxrsys-p2p._udp under the Mac's computer name. One headset connection is relayed at a
// time; a new connection replaces the previous one. Each datagram on the link carries a channel tag
// (PeerToPeerFraming.h), and the bridge relays it over loopback so StreamingServer receives
// datagrams from 127.0.0.1 while still identifying the active bridge socket and interface:
//   - control: from a socket bound to 127.0.0.1:0 to 127.0.0.1:9946; every reply the server sends
//     to that socket goes back to the headset tagged control
//   - tracking: from a socket bound to 127.0.0.1:0 to 127.0.0.1:9945
//   - video: everything the server sends to 127.0.0.1:9944 goes to the headset tagged video
// Sends to the headset are dropped while the connection is not ready or too many sends are in
// flight; the server's own send path is never blocked.
class PeerToPeerBridge
{
public:
    struct ActiveLinkInfo
    {
        bool ready = false;
        uint16_t controlPort = 0; // Local 127.0.0.1 control socket port (host byte order)
        std::string interfaceName;
    };

    PeerToPeerBridge();
    ~PeerToPeerBridge();

    PeerToPeerBridge(const PeerToPeerBridge&) = delete;
    PeerToPeerBridge& operator=(const PeerToPeerBridge&) = delete;

    // Starts the listener and its Bonjour advertisement. False if the listener cannot be created.
    // onLinkReady runs on the bridge queue each time a headset's link becomes ready.
    bool Start(std::function<void()> onLinkReady);
    // Cancels the listener and the connection and closes the loopback sockets. Idempotent.
    void Stop();

    // Thread-safe snapshot of the active relayed connection's local control port and BSD interface.
    ActiveLinkInfo GetActiveLinkInfo() const;

    struct State;

private:
    std::mutex lifecycleMutex_;
    mutable std::mutex stateMutex_;
    std::shared_ptr<State> state_;
};
