import Testing
@testable import LarynxCore

@Test func aBusyMacGetsNoLivePreview() {
    #expect(BusyMac.allowsPreview(load: 2.5, cores: 12))
    #expect(BusyMac.allowsPreview(load: 7.9, cores: 12))
    #expect(!BusyMac.allowsPreview(load: 8.0, cores: 12))
    #expect(!BusyMac.allowsPreview(load: 20, cores: 12))
    #expect(!BusyMac.allowsPreview(load: 6, cores: 8))
    #expect(BusyMac.allowsPreview(load: nil, cores: 12))
}

/// Dictating into a password field shows no live words in the pill, however calm the Mac.
@Test func aPrivateFieldGetsNoLiveWords() {
    #expect(!BusyMac.allowsPreview(load: 0.5, cores: 12, privateField: true))
    #expect(BusyMac.allowsPreview(load: 0.5, cores: 12, privateField: false))
}
