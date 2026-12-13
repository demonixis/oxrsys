// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation

/// An IPv4 address of this Mac that a headset can type into its manual-connect field.
nonisolated struct MacNetworkAddress: Equatable, Identifiable, Sendable {
    nonisolated enum Kind: Int, Comparable, Sendable {
        case wifi
        case ethernet
        case usbNetwork
        case vpn
        case other

        var displayName: String {
            switch self {
            case .wifi:
                return "Wi-Fi"
            case .ethernet:
                return "Ethernet"
            case .usbNetwork:
                return "USB Net"
            case .vpn:
                return "VPN"
            case .other:
                return "Other"
            }
        }

        static func < (lhs: Kind, rhs: Kind) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    var interfaceName: String
    var address: String
    var kind: Kind

    var id: String { "\(interfaceName)|\(address)" }

    var isLinkLocal: Bool {
        address.hasPrefix("169.254.")
    }

    func displayLabel(forAvpUsb: Bool) -> String {
        if isLinkLocal {
            return "USB-Ethernet · \(interfaceName)"
        }
        if forAvpUsb && kind == .ethernet {
            return "Ethernet · \(interfaceName)"
        }
        return kind.displayName
    }
}

nonisolated enum MacNetworkAddresses {
    /// Reachable addresses: up and running, IPv4, not loopback; optionally includes non-Wi-Fi `en*`
    /// link-local addresses (`169.254.*`) used by Vision Pro Developer Strap USB Ethernet.
    static func current(wifiInterface: String?, includeLinkLocal: Bool = false) -> [MacNetworkAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else {
            return []
        }
        defer { freeifaddrs(head) }

        var entries: [(interfaceName: String, address: String)] = []
        var current = head
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0,
                  flags & IFF_RUNNING != 0,
                  flags & IFF_LOOPBACK == 0,
                  let socketAddress = entry.pointee.ifa_addr,
                  socketAddress.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socketAddress, socklen_t(socketAddress.pointee.sa_len), &host,
                              socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            entries.append((String(cString: entry.pointee.ifa_name), String(cString: host)))
        }
        return addresses(from: entries, wifiInterface: wifiInterface, includeLinkLocal: includeLinkLocal)
    }

    static func addresses(
        from entries: [(interfaceName: String, address: String)],
        wifiInterface: String?,
        includeLinkLocal: Bool = false
    ) -> [MacNetworkAddress] {
        var seen = Set<String>()
        let resolved: [MacNetworkAddress] = entries.compactMap { entry in
            guard !entry.address.hasPrefix("127.") else {
                return nil
            }
            if entry.address.hasPrefix("169.254.") {
                guard includeLinkLocal,
                      entry.interfaceName.hasPrefix("en"),
                      entry.interfaceName != wifiInterface else {
                    return nil
                }
            }
            let address = MacNetworkAddress(
                interfaceName: entry.interfaceName,
                address: entry.address,
                kind: kind(interfaceName: entry.interfaceName, address: entry.address, wifiInterface: wifiInterface)
            )
            guard seen.insert(address.id).inserted else {
                return nil
            }
            return address
        }

        if includeLinkLocal {
            return resolved.sorted { lhs, rhs in
                (avpSortRank(lhs), lhs.interfaceName, lhs.address) < (avpSortRank(rhs), rhs.interfaceName, rhs.address)
            }
        }
        return resolved.sorted { ($0.kind, $0.interfaceName, $0.address) < ($1.kind, $1.interfaceName, $1.address) }
    }

    private static func avpSortRank(_ address: MacNetworkAddress) -> Int {
        if address.isLinkLocal {
            return 0
        }
        switch address.kind {
        case .ethernet:
            return 1
        case .wifi:
            return 2
        case .usbNetwork:
            return 3
        case .vpn:
            return 4
        case .other:
            return 5
        }
    }

    static func kind(interfaceName: String, address: String, wifiInterface: String?) -> MacNetworkAddress.Kind {
        if address == QuestUsbNetworkLink.macAddress {
            return .usbNetwork
        }
        if interfaceName == wifiInterface {
            return .wifi
        }
        if ["utun", "ipsec", "ppp", "tun", "tap"].contains(where: { interfaceName.hasPrefix($0) }) {
            return .vpn
        }
        if interfaceName.hasPrefix("en") {
            return .ethernet
        }
        return .other
    }
}
