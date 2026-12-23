import CoreGraphics
import Foundation
@testable import Mirage

/// Most tests hold a single replay.
extension Viewer {
    var replayID: UUID? { replayIDs.count == 1 ? replayIDs.first : nil }

    @discardableResult
    func replay() throws -> CGImage {
        guard let replayID else { throw Failure.unavailable }
        return try replay(replayID)
    }

    func replayVideo() throws {
        guard let replayID else { throw Failure.unavailable }
        try replayVideo(replayID)
    }
}
