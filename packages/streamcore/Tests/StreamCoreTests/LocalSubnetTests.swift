import Testing
@testable import StreamCore

@Suite struct LocalSubnetTests {
    let home = [(address: "192.168.0.23", netmask: "255.255.255.0")]

    @Test func sameSubnet() {
        #expect(LocalSubnet.contains("192.168.0.40", interfaces: home))
    }

    @Test func otherNetworksAndBadInput() {
        #expect(!LocalSubnet.contains("192.168.1.40", interfaces: home))
        #expect(!LocalSubnet.contains("10.0.0.5", interfaces: home + [(address: "10.0.1.2", netmask: "255.255.255.0")]))
        #expect(LocalSubnet.contains("10.0.0.5", interfaces: [(address: "10.0.1.2", netmask: "255.255.0.0")]))
        #expect(!LocalSubnet.contains("192.168.0.40", interfaces: []))
        #expect(!LocalSubnet.contains("ps5.local", interfaces: home))
        #expect(!LocalSubnet.contains("192.168.0.40", interfaces: [(address: "192.168.0.23", netmask: "0.0.0.0")]))
    }

    @Test func readsThisMachine() {
        // Whatever this machine is on, its own addresses are inside their subnets.
        for interface in LocalSubnet.activeInterfaces() { #expect(LocalSubnet.contains(interface.address)) }
    }
}
