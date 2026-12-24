import CryptoKit
import PencilKit
import XCTest
@testable import Mirage

@MainActor
final class SnapDrawingTests: XCTestCase {
    private typealias Stroke = SnapDrawing.Stroke
    private let red: [UInt8] = [255, 59, 48]

    /// Points that no simpler line comes near.
    private func scribble(_ count: Int) -> [CGPoint] {
        (0..<count).map { CGPoint(x: Double($0 % 97) / 200, y: $0.isMultiple(of: 2) ? 0.1 : 0.9) }
    }

    private func circle(_ radius: Double, steps: Int = 720) -> [CGPoint] {
        (0...steps).map { step in
            let angle = Double(step) / Double(steps) * 2 * .pi
            return CGPoint(x: 0.3 + radius * cos(angle), y: 0.5 + radius * sin(angle))
        }
    }

    private func ink(_ points: [CGPoint], _ color: Int = 2, width: Double = 7) -> PKStroke {
        PKStroke(ink: PKInk(.monoline, color: DrawingDraft.colors[color].value), path: PKStrokePath(controlPoints: points.enumerated().map {
            PKStrokePoint(location: $1, timeOffset: Double($0) / 60, size: CGSize(width: width, height: width), opacity: 1,
                          force: 1, azimuth: 0, altitude: .pi / 2)
        }, creationDate: .now))
    }

    // MARK: What is sent

    func testLinesComeBackAsTheyWereDrawn() throws {
        let strokes = [Stroke(color: red, width: 0.008, points: [CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.4, y: 0.9), CGPoint(x: -0.2, y: 1.1)]),
                       Stroke(color: [0, 0, 0], width: 0.02, points: [CGPoint(x: 1.7, y: 0)]),
                       // From corner to corner of a screen that shows a wide video.
                       Stroke(color: red, width: 0.03, points: [CGPoint(x: 0, y: -1.45), CGPoint(x: 1.8, y: 2.45)])]
        let drawing = try XCTUnwrap(SnapDrawing(strokes))
        let copy = try JSONDecoder().decode(SnapDrawing.self, from: JSONEncoder().encode(drawing))
        XCTAssertEqual(copy, drawing)
        XCTAssertEqual(copy.strokes.map(\.color), strokes.map(\.color))
        for (new, old) in zip(copy.strokes, strokes) {
            XCTAssertEqual(new.width, old.width, accuracy: 0.0001)
            XCTAssertEqual(new.points.count, old.points.count)
            for (point, original) in zip(new.points, old.points) {
                XCTAssertEqual(point.x, original.x, accuracy: 0.0001)
                XCTAssertEqual(point.y, original.y, accuracy: 0.0001)
            }
        }
        XCTAssertNil(SnapDrawing([]))
    }

    func testOnlyPointsThatShowAreKept() {
        let line = (0...500).map { CGPoint(x: Double($0) / 1_000, y: Double($0) / 500) }
        XCTAssertEqual(SnapDrawing.simplified(line, tolerance: 0.0004), [line[0], line[500]])
        let round = circle(0.2), few = SnapDrawing.simplified(round, tolerance: 0.0004)
        XCTAssertLessThan(few.count, 80)
        for point in round {
            let distance = zip(few, few.dropFirst()).map { start, end -> Double in
                let along = CGPoint(x: end.x - start.x, y: end.y - start.y)
                let part = min(1, max(0, ((point.x - start.x) * along.x + (point.y - start.y) * along.y) / (along.x * along.x + along.y * along.y)))
                return hypot(point.x - start.x - part * along.x, point.y - start.y - part * along.y)
            }.min()
            XCTAssertLessThanOrEqual(distance ?? 1, 0.000401)
        }
    }

    func testALongDrawingIsSimplifiedBeforeItIsRefused() throws {
        // Each wave is smaller than the coarsest line but larger than the finest.
        let waves = Stroke(color: red, width: 0.01, points: (0..<900).map {
            CGPoint(x: Double($0) / 1_800, y: 0.5 + ($0.isMultiple(of: 2) ? 0.0006 : -0.0006))
        })
        XCTAssertEqual(SnapDrawing([waves], limit: 4_000)?.strokes[0].points.count, 900)
        let drawing = try XCTUnwrap(SnapDrawing([waves], limit: 2_000))
        XCTAssertLessThan(drawing.strokes[0].points.count, 500)
        let long = Stroke(color: red, width: 0.01, points: scribble(700))
        XCTAssertNil(SnapDrawing([long], limit: 2_000))
        XCTAssertEqual(SnapDrawing([long], limit: nil)?.strokes[0].points.count, 700, "A photo carries no lines")
    }

    func testADrawingThatCannotBeReadShowsNothing() throws {
        let good = try JSONEncoder().encode(XCTUnwrap(SnapDrawing([Stroke(color: red, width: 0.01, points: circle(0.1))])))
        let bytes = try JSONDecoder().decode(Data.self, from: good)
        func strokes(_ data: Data) throws -> Int {
            try JSONDecoder().decode(SnapDrawing.self, from: JSONEncoder().encode(data)).strokes.count
        }
        XCTAssertEqual(try strokes(bytes), 1)
        XCTAssertEqual(try strokes(bytes.dropLast()), 0)
        XCTAssertEqual(try strokes(bytes + [1, 2, 3]), 0)
        XCTAssertEqual(try strokes(Data([2]) + bytes.dropFirst()), 0, "From a later version")
        XCTAssertEqual(try strokes(Data([1, 9, 9, 9, 0, 9, 0, 0])), 0, "A line without points")
        XCTAssertEqual(try strokes(Data()), 0)
        XCTAssertThrowsError(try strokes(Data(repeating: 0, count: SnapDrawing.maximumBytes + 1)))
    }

    // MARK: Drawing it

    private func white(_ width: Int, _ height: Int) throws -> SealedPhoto {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try PhotoCodec.seal(XCTUnwrap(context.makeImage()))
    }

    func testLinesAreDrawnIntoThePhotoUnderItsText() throws {
        let photo = try white(944, 2048), caption = try XCTUnwrap(SnapCaption(text: "L", y: 0.5))
        let line = Stroke(color: red, width: 0.02, points: [CGPoint(x: 0.1, y: 0.25), CGPoint(x: 0.1, y: 0.75)])
        let dot = Stroke(color: [10, 132, 255], width: 0.02, points: [CGPoint(x: 0.3, y: 0.1)])
        let drawing = try XCTUnwrap(SnapDrawing([line, dot]))
        let sent = try PhotoCodec.adding(SnapMarks(drawing: drawing, caption: caption), to: photo)
        XCTAssertNotEqual(sent.key, photo.key)
        let image = try PhotoCodec.render(sent)
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
                                              bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        func check(_ x: Double, _ y: Double, _ color: [UInt8], _ name: String, line: UInt = #line) {
            let place = (Int(y * 2048) * 944 + Int(x * 2048)) * 4
            for (new, old) in zip(bytes[place..<place + 3], color) { XCTAssertEqual(Double(new), Double(old), accuracy: 12, name, line: line) }
        }
        check(0.1, 0.3, red, "The line")
        check(0.107, 0.3, red, "It is 0.02 wide")
        check(0.115, 0.3, [255, 255, 255], "Beside the line")
        check(0.1, 0.23, [255, 255, 255], "Above it")
        check(0.3, 0.1, [10, 132, 255], "A tap leaves a dot")
        check(0.1, 0.5, red.map { UInt8(Double($0) * 0.4) }, "The band of the text is on top")
    }

    func testTheAreaHoldsAllOfTheInk() throws {
        let drawing = try XCTUnwrap(SnapDrawing([Stroke(color: red, width: 0.01, points: [CGPoint(x: 0.2, y: 0.3), CGPoint(x: 0.4, y: 0.6)])]))
        let picture = CGSize(width: 1080, height: 1920)
        let area = SnapMarks(drawing: drawing).area(on: picture)
        XCTAssertTrue(area.contains(CGRect(x: 0.2 * 1920 - 9, y: 0.3 * 1920 - 9, width: 0.2 * 1920 + 18, height: 0.3 * 1920 + 18)))
        XCTAssertLessThan(area.width, 0.2 * 1920 + 24)
        let caption = try XCTUnwrap(SnapCaption(text: "Hi", y: 0.9))
        let both = SnapMarks(drawing: drawing, caption: caption).area(on: picture)
        XCTAssertTrue(both.contains(area) && both.contains(CaptionLayout(caption, picture: picture).band))
        let outside = try XCTUnwrap(SnapDrawing([Stroke(color: red, width: 0.01, points: [CGPoint(x: -0.5, y: 0.5)])]))
        XCTAssertTrue(SnapMarks(drawing: outside).area(on: picture).isEmpty)
        XCTAssertTrue(SnapMarks().isEmpty && !SnapMarks(drawing: drawing).isEmpty && !SnapMarks(caption: caption).isEmpty)
    }

    /// PencilKit's sizes are its own, so what it draws is measured.
    func testLinesStayAsThickAsTheCanvasDrewThem() throws {
        for size in [5, DrawingCanvas.inkWidth, 7, 10] {
            var image: UIImage?
            let line = ink([20, 60, 100, 140, 180].map { CGPoint(x: $0, y: 50) }, width: size)
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                image = PKDrawing(strokes: [line]).image(from: CGRect(x: 0, y: 0, width: 200, height: 100), scale: 4)
            }
            let drawn = try XCTUnwrap(image?.cgImage)
            var bytes = [UInt8](repeating: 0, count: drawn.width * drawn.height * 4)
            let context = try XCTUnwrap(CGContext(data: &bytes, width: drawn.width, height: drawn.height, bitsPerComponent: 8,
                                                  bytesPerRow: drawn.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
            let thickness = (0..<drawn.height).reduce(0.0) { $0 + Double(bytes[($1 * drawn.width + drawn.width / 2) * 4 + 3]) / 255 } / 4
            print("MEASURE", size, thickness, DrawingDraft.thickness(of: CGSize(width: size, height: size)))
            XCTAssertEqual(DrawingDraft.thickness(of: CGSize(width: size, height: size)), thickness, accuracy: 0.6, "\(size)")
        }
    }

    // MARK: Review

    func testTheDraftFollowsTheInk() throws {
        // A portrait video fills the screen, so its sides are outside.
        let picture = VideoFraming.frame(for: CGSize(width: 2160, height: 3840), in: CGSize(width: 393, height: 852))
        var draft = DrawingDraft()
        draft.start()
        draft.finish()
        XCTAssertTrue(draft.drawing == nil && !draft.active, "Done with nothing drawn")

        draft.start()
        let first = ink([CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 213), CGPoint(x: 200, y: 426), CGPoint(x: 393, y: 852)])
        XCTAssertTrue(draft.draw(PKDrawing(strokes: [first]), on: picture, limit: SnapDrawing.maximumBytes))
        let stroke = try XCTUnwrap(draft.drawing?.strokes.first)
        XCTAssertEqual(stroke.color, red)
        XCTAssertEqual(stroke.width, DrawingDraft.thickness(of: CGSize(width: 7, height: 7)) / 852, accuracy: 0.0001)
        XCTAssertEqual(stroke.points[0].x, -picture.minX / 852, accuracy: 0.001)
        XCTAssertEqual(stroke.points[0].y, 0, accuracy: 0.001)
        XCTAssertEqual(stroke.points.last?.y ?? 0, 1, accuracy: 0.003)

        let dot = ink([CGPoint(x: 50, y: 60)], 6)
        XCTAssertTrue(draft.draw(PKDrawing(strokes: [first, dot]), on: picture, limit: SnapDrawing.maximumBytes))
        XCTAssertEqual(draft.drawing?.strokes.map(\.points.count).last, 1)
        XCTAssertEqual(draft.drawing?.strokes.last?.color, [10, 132, 255])
        draft.undo(on: picture, limit: SnapDrawing.maximumBytes)
        XCTAssertEqual(draft.drawing?.strokes.count, 1)
        draft.finish()
        XCTAssertFalse(draft.active)
        XCTAssertNotNil(draft.drawing)
        draft.undo(on: picture, limit: SnapDrawing.maximumBytes)
        XCTAssertNil(draft.drawing, "Taking everything back leaves no drawing")
    }

    func testALineThatDoesNotFitIsRefusedAndTheRestStays() throws {
        let picture = CGRect(x: 0, y: 0, width: 393, height: 852)
        let line = ink([CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 60), CGPoint(x: 90, y: 200)])
        var draft = DrawingDraft()
        draft.start()
        XCTAssertTrue(draft.draw(PKDrawing(strokes: [line]), on: picture, limit: 400))
        let kept = draft.drawing
        let curls = ink(circle(0.4, steps: 400).map { CGPoint(x: $0.x * 852, y: $0.y * 852) })
        XCTAssertFalse(draft.draw(PKDrawing(strokes: [line] + Array(repeating: curls, count: 20)), on: picture, limit: 400))
        XCTAssertTrue(draft.full)
        XCTAssertEqual(draft.drawing, kept)
        XCTAssertEqual(draft.ink.strokes.count, 1)
        XCTAssertTrue(draft.draw(PKDrawing(strokes: [line] + Array(repeating: curls, count: 20)), on: picture, limit: nil), "On a photo")
        XCTAssertFalse(draft.full)
    }
}
