import Foundation

/// Whether a console's address is on a network this device is on now: after rest mode a console stops answering
/// discovery for a while, and this tells "asleep at home" (wake it here) from "away from home" (go through PSN).
public enum LocalSubnet {
    /// True when `host` (IPv4) is inside the subnet of one of this device's active IPv4 interfaces.
    public static func contains(_ host: String) -> Bool {
        contains(host, interfaces: activeInterfaces())
    }

    static func contains(_ host: String, interfaces: [(address: String, netmask: String)]) -> Bool {
        guard let target = ipv4(host) else { return false }
        return interfaces.contains { interface in
            guard let address = ipv4(interface.address), let mask = ipv4(interface.netmask), mask != 0 else { return false }
            return address & mask == target & mask
        }
    }

    static func ipv4(_ text: String) -> UInt32? {
        var parsed = in_addr()
        guard inet_pton(AF_INET, text, &parsed) == 1 else { return nil }
        return UInt32(bigEndian: parsed.s_addr)
    }

    /// Up, non-loopback IPv4 interfaces with their netmasks. Not point-to-point ones (cellular `pdp_ip`, VPN `utun`):
    /// their netmask says nothing about a LAN, and a broad one would take a console at home for one nearby.
    static func activeInterfaces() -> [(address: String, netmask: String)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        func text(_ sockaddr: UnsafeMutablePointer<sockaddr>?) -> String? {
            guard let sockaddr, sockaddr.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sockaddr, socklen_t(sockaddr.pointee.sa_len), &host, socklen_t(host.count), nil, 0,
                              NI_NUMERICHOST) == 0 else { return nil }
            return String(cString: host)
        }
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { entry in
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = text(entry.pointee.ifa_addr), let mask = text(entry.pointee.ifa_netmask) else { return nil }
            return (address, mask)
        }
    }
}
