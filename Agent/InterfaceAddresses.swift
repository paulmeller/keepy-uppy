import Foundation

/// Every IPv4 address on an interface that is up, in a stable order.
///
/// `GetifaddrsNetworkAddressReader` drops the interface names, which are what
/// tells a Tailscale address from one a phone carrier handed out.
func currentInterfaceAddresses() -> [InterfaceAddress] {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return [] }
    defer { freeifaddrs(head) }

    var found: [InterfaceAddress] = []
    var cursor = head
    while let entry = cursor {
        let interface = entry.pointee
        cursor = interface.ifa_next
        guard Int32(interface.ifa_flags) & (IFF_UP | IFF_RUNNING) == (IFF_UP | IFF_RUNNING),
              let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET)
        else { continue }
        let raw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
        }
        let text = [24, 16, 8, 0].map { String(raw >> UInt32($0) & 0xFF) }.joined(separator: ".")
        found.append(InterfaceAddress(interface: String(cString: interface.ifa_name), address: text))
    }
    return found.sorted { ($0.interface, $0.address) < ($1.interface, $1.address) }
}
