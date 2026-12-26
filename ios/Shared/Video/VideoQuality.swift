enum VideoQuality: String, Codable, CaseIterable, Sendable {
    case uhd30
    case hd60 // No longer recorded. Clips from Build 6 and earlier still play.
    case hd30

    var width: Int { self == .uhd30 ? 3840 : 1920 }
    var height: Int { self == .uhd30 ? 2160 : 1080 }
    var fps: Int { self == .hd60 ? 60 : 30 }
    var bitRate: Int {
        switch self {
        case .uhd30: 28_000_000
        case .hd60: 12_000_000
        case .hd30: 8_000_000
        }
    }
    static let audioBitRate = 128_000
}

extension VideoQuality {
    // Build 6 rejects the two older formats past a minute.
    var maximumDurationMS: Int { self == .hd30 ? 7_200_000 : 60_000 }
}

/// Measured on the finished clear file, including sound.
enum VideoLimit {
    static let ultraBytes = 100_000_000
    static let bytes = 500_000_000
}

enum VideoPlayback: String, Codable, CaseIterable, Sendable {
    case once
    case loop
}
