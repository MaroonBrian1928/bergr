import Testing
@testable import bergr

struct LinkedSetupTests {
    @Test func readsUserAddressAndKey() {
        #expect(LinkedSetup.parse("demo\n192.168.1.20\nkey-ok\n") == .init(user: "demo", address: "192.168.1.20", keyAdded: true))
    }

    @Test func missingPartsStayNil() {
        #expect(LinkedSetup.parse("demo\n\n") == .init(user: "demo", address: nil, keyAdded: false))
    }

    @Test func aliasGivesWayToTheFoundAddress() {
        #expect(LinkedSetup.address(target: "newcloud", found: "198.23.235.238") == "198.23.235.238")
        #expect(LinkedSetup.address(target: "192.168.1.20", found: "10.0.0.2") == "192.168.1.20")
        #expect(LinkedSetup.address(target: "pi.local", found: nil) == "pi.local")
        #expect(LinkedSetup.address(target: "laptop", found: nil) == "laptop")
    }
}
