import XCTest
@testable import Mirage

final class UploadProgressTests: XCTestCase {
    private func manifest(_ sizes: [Int]) -> VideoManifest {
        VideoManifest(attachmentID: UUID(), parts: sizes.enumerated().map {
            .init(index: $0.offset, size: $0.element, digest: Data(repeating: UInt8($0.offset), count: 32))
        })
    }

    func testPercentageGoesByBytesNotParts() {
        let clip = manifest([400, 400, 200])
        XCTAssertEqual(clip.fraction(of: 0), 0)
        XCTAssertEqual(clip.fraction(of: 500), 0.5)
        XCTAssertEqual(clip.fraction(of: 5000), 1)
        XCTAssertEqual(manifest([]).fraction(of: 10), 0)
    }

    func testPercentageNeverGoesBackAndNeverSaysAllOfIt() {
        XCTAssertEqual(UploadState.sending(0).text(live: nil), "Uploading · 0%")
        XCTAssertEqual(UploadState.sending(0.4).text(live: 0.427), "Uploading · 42%")
        // A part that starts again reports less than what is stored.
        XCTAssertEqual(UploadState.sending(0.4).text(live: 0.1), "Uploading · 40%")
        XCTAssertEqual(UploadState.sending(0.8).text(live: 1), "Uploading · 99%")
        XCTAssertEqual(UploadState.finishing.text(live: 1), "Finishing upload…")
        XCTAssertEqual(UploadState.paused.text(live: 0.5), "Upload paused. Mirage will retry automatically.")
    }
}
