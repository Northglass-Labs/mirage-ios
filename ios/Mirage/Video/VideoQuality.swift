enum VideoQuality: String, Codable, CaseIterable, Sendable {
    case uhd30
    case hd60

    var width: Int { self == .uhd30 ? 3840 : 1920 }
    var height: Int { self == .uhd30 ? 2160 : 1080 }
    var fps: Int { self == .uhd30 ? 30 : 60 }
    var bitRate: Int { self == .uhd30 ? 28_000_000 : 12_000_000 }
    static let audioBitRate = 128_000
}

enum VideoPlayback: String, Codable, CaseIterable, Sendable {
    case once
    case loop
}
