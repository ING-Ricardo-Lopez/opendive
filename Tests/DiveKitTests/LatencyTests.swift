import AppKit
import XCTest
@testable import DiveKit

final class LatencyTests: XCTestCase {
    func testEmptyScreenshotCannotProduceAFramePacket() {
        XCTAssertThrowsError(try GeminiLive.framePacket(Data(), text: "result", turnComplete: true))
    }

    @MainActor func testSlowCaptureDoesNotConsumeStabilityInterval() async {
        let agent = Agent()
        agent.settings.settle = 1
        var batch = BatchResult()
        batch.touchedDesktop = true
        batch.results = [LineResult(line: "click 1,1", ok: false, note: nil)]
        batch.lastActionAt = ProcessInfo.processInfo.systemUptime - 1
        let start = ProcessInfo.processInfo.systemUptime
        var finished: TimeInterval?
        _ = await agent.settled(after: batch, around: nil) {
            let now = ProcessInfo.processInfo.systemUptime
            if let finished {
                XCTAssertGreaterThanOrEqual(now - finished, 0.089)
                return nil
            }
            XCTAssertGreaterThanOrEqual(now - start, 0.119)
            try? await Task.sleep(nanoseconds: 110_000_000)
            finished = ProcessInfo.processInfo.systemUptime
            return Frame(jpeg: Data([1]), pixelSize: .zero, bounds: .zero, displayID: 1, capturedAt: now)
        }
        XCTAssertNotNil(finished)
    }

    func testWireFormatRetainsEveryByteAndContext() throws {
        for size in [1, 2, 3, 256, 120_001] {
            let jpeg = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
            for text in [nil, "", "🚀 / \"quoted\" \\ \n\u{0000}观察\nobservationID: ABCDEF12"] as [String?] {
                for complete in [false, true] {
                    let data = try GeminiLive.framePacket(jpeg, text: text, turnComplete: complete)
                    let actual = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
                    var parts: [[String: Any]] = [["inlineData": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]]]
                    if let text { parts.append(["text": text]) }
                    let expected: NSDictionary = ["clientContent": ["turns": [["role": "user", "parts": parts]], "turnComplete": complete]]
                    XCTAssertEqual(actual, expected)
                }
            }
        }
    }

    @MainActor func testBlockedVirtualClickDoesNotCaptureOrDispatch() async {
        let executor = Executor()
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let frame = Frame(jpeg: Data([1]), pixelSize: bounds.size, bounds: bounds, displayID: 9)
        executor.displays = { [(UInt32(9), bounds)] }
        executor.input.frontPID = { nil }
        executor.input.onPointer = { _ in XCTFail("Moved before verification") }
        executor.inspectFrame = { _, _ in XCTFail("Captured for an impossible click"); return frame }
        let batch = await executor.run(["click 500,500", "done sent"], on: frame, step: 1)
        XCTAssertTrue(batch.report.contains("Separate pointer requires"), batch.report)
        XCTAssertFalse(batch.touchedDesktop)
        XCTAssertNil(batch.finished)
    }

    @MainActor func testDelayedBatchStillWaitsForStablePixels() async throws {
        let agent = Agent()
        agent.settings.settle = 1
        var batch = BatchResult()
        batch.touchedDesktop = true
        batch.lastActionAt = ProcessInfo.processInfo.systemUptime - 1
        let bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
            bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        var frames = [Frame]()
        let result = await agent.settled(after: batch, around: nil) {
            context.setFillColor(gray: frames.isEmpty ? 0 : 1, alpha: 1)
            context.fill(bounds)
            let frame = Frame(image: context.makeImage()!, bounds: bounds, displayID: 1)
            frames.append(frame)
            return frame
        }
        XCTAssertEqual(frames.count, 3)
        XCTAssertEqual(result?.observationID, frames.last?.observationID)
        for (a, b) in zip(frames, frames.dropFirst()) {
            XCTAssertGreaterThanOrEqual(b.capturedAt - a.capturedAt, 0.089)
        }
    }
}
