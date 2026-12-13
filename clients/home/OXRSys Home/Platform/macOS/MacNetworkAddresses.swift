// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation

/// An IPv4 address of this Mac that a headset can type into its manual-connect field.
struct MacNetworkAddress: Equatable, Identifiable {
    enum Kind: Int, Comparable {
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
}

enum MacNetworkAddresses {
    /// Reachable addresses: up and running, IPv4, not loopback, not link-local.
    static func current(wifiInterface: String?) -> [MacNetworkAddress] {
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
        return addresses(from: entries, wifiInterface: wifiInterface)
    }

    static func addresses(
        from entries: [(interfaceName: String, address: String)],
        wifiInterface: String?
    ) -> [MacNetworkAddress] {
        entries
            .filter { !$0.address.hasPrefix("127.") && !$0.address.hasPrefix("169.254.") }
            .map {
                MacNetworkAddress(
                    interfaceName: $0.interfaceName,
                    address: $0.address,
                    kind: kind(interfaceName: $0.interfaceName, address: $0.address, wifiInterface: wifiInterface)
                )
            }
            .sorted { ($0.kind, $0.interfaceName, $0.address) < ($1.kind, $1.interfaceName, $1.address) }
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
