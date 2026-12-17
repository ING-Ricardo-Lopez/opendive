import AppKit
import XCTest
@testable import DiveKit

final class ReviewRegressionTests: XCTestCase {
    @MainActor func testDelayedCallCannotAcquireNewPictureAtReceipt() async {
        func frame() -> Frame { Frame(jpeg: Data(), pixelSize: .zero, bounds: .zero, displayID: 1) }
        let old = frame(), new = frame()
        let state = LiveSessionState()
        state.observed()
        state.observed()
        let receipt = state.ticket
        XCTAssertFalse(state.accepts(receipt, observationID: old.observationID, frame: new))
        XCTAssertFalse(state.accepts(receipt, observationID: "", frame: new))
        XCTAssertTrue(state.accepts(receipt, observationID: new.observationID, frame: new))
        state.interrupt()
        XCTAssertFalse(state.accepts(receipt, observationID: new.observationID, frame: new))
    }

    func testObservationIDIsDecoded() async {
        let live = GeminiLive(apiKey: "offline", model: "test", system: "")
        live.handle(Data(#"{"toolCall":{"functionCalls":[{"id":"1","name":"computer","args":{"commands":"done OK","observationID":"ABC"}}]}}"#.utf8))
        live.close()
        var ids = [String]()
        for await event in live.events {
            if case .toolCall(_, _, let id) = event { ids.append(id) }
        }
        XCTAssertEqual(ids, ["ABC"])
    }

    @MainActor func testReviewAcknowledgementAndCorrection() async {
        XCTAssertTrue(LiveSessionState.keepsReviewOpen("好的。"))
        XCTAssertTrue(LiveSessionState.keepsReviewOpen(" OK! "))
        XCTAssertFalse(LiveSessionState.keepsReviewOpen("好的，等一下"))
        XCTAssertFalse(LiveSessionState.keepsReviewOpen("stop"))
    }

    @MainActor func testTextInterruption() async {
        XCTAssertTrue(LiveSessionState.shouldPauseText(voice: false, hasCorrection: false))
        XCTAssertFalse(LiveSessionState.shouldPauseText(voice: false, hasCorrection: true))
        XCTAssertFalse(LiveSessionState.shouldPauseText(voice: true, hasCorrection: false))
    }

    @MainActor func testResetNotifiesPersistenceOnce() async {
        let executor = Executor()
        var changes = [Bool]()
        executor.onOutcomePending = { changes.append($0) }
        executor.recordOutcome(pending: true)
        executor.reset()
        executor.reset()
        XCTAssertEqual(changes, [true,false])
    }

    func testOnlyForegroundMenuBarItemCanOverrideWindowOwner() {
        let layer = Int(CGWindowLevelForKey(.mainMenuWindow))
        XCTAssertEqual(ReviewTarget.menuOwner(layer: layer, role: kAXMenuBarItemRole, owner: 4, front: 4), 4)
        XCTAssertEqual(ReviewTarget.menuOwner(layer: 101, role: kAXMenuBarItemRole, owner: 4, front: 4), 4)
        XCTAssertNil(ReviewTarget.menuOwner(layer: layer, role: kAXButtonRole, owner: 4, front: 4))
        XCTAssertNil(ReviewTarget.menuOwner(layer: layer, role: kAXMenuBarItemRole, owner: 4, front: 5))
        XCTAssertNil(ReviewTarget.menuOwner(layer: 0, role: kAXMenuBarItemRole, owner: 4, front: 4))
    }

    func testLocalizedInputError() {
        XCTAssertEqual(InputError("Focus the app").localizedDescription, "Focus the app")
    }
}

private final class CorrectionReplay: LiveTransport, @unchecked Sendable {
    let (events, sink) = AsyncStream.makeStream(of: GeminiLive.Event.self)
    var replayStale = false
    var initialID = ""
    var rejected = false
    var onInitial: (() -> Void)?
    func connect() { sink.yield(.ready) }
    func close(_ reason: String?) { sink.finish() }
    func sendAudio(_ pcm: Data) { XCTFail() }
    func sendText(_ text: String) { XCTFail() }
    func sendFrame(_ jpeg: Data, text: String?, turnComplete: Bool) {
        guard let text, text.contains("Updated user request") else {
            initialID = text?.components(separatedBy: "observationID: ").last ?? ""
            onInitial?()
            return
        }
        sink.yield(.speech("old fragment"))
        sink.yield(.interrupted)
        if replayStale {
            XCTAssertFalse(initialID.isEmpty)
            sink.yield(.toolCall(id: "stale", commands: "say obsolete", observationID: initialID))
        } else { done("first", text) }
    }
    private func done(_ id: String, _ text: String) {
        let observation = text.components(separatedBy: "observationID: ").last ?? ""
        sink.yield(.toolCall(id: id, commands: "done revised", observationID: String(observation.prefix(8))))
    }
    func respond(id: String, output: String, frame: Data?) {
        if id == "stale" {
            rejected = output.contains("outdated observationID")
            done("first", output)
        }
        if id == "first" { done("second", output) }
    }
}

extension ReviewRegressionTests {
    @MainActor func testSteeringInterruptAndCompletionReplay() async throws {
        try await replayCorrection(stale: false)
    }

    @MainActor func testLateCallAfterSteeringOnIdenticalScreen() async throws {
        try await replayCorrection(stale: true)
    }

    @MainActor private func replayCorrection(stale: Bool) async throws {
        try XCTSkipUnless(AXIsProcessTrusted() && CGPreflightScreenCaptureAccess())
        let agent = Agent()
        let replay = CorrectionReplay()
        replay.replayStale = stale
        agent.executor.onSay = { _ in XCTFail("Stale command dispatched") }
        agent.settings.shareStartingAppOnly = false
        agent.settings.shareStartingDisplayOnly = false
        agent.transportFactory = { _, _ in replay }
        agent.captureFrame = { id, _ in
            Frame(jpeg: Data(), pixelSize: .zero, bounds: CGDisplayBounds(id), displayID: id)
        }
        replay.onInitial = { [weak agent] in Task { @MainActor in agent?.steer("revised") } }
        let end = expectation(description: "completed after correction")
        agent.onPhase = { phase in
            switch phase {
            case .finished("revised"): end.fulfill()
            case .failed(let failure): XCTFail(failure); end.fulfill()
            default: break
            }
        }
        agent.start("initial")
        defer { agent.stop(nil) }
        await fulfillment(of: [end], timeout: 3)
        XCTAssertEqual(replay.rejected, stale)
    }

    @MainActor func testCorrectionOnlyConsumesOneExpectedInterrupt() async {
        let state = LiveSessionState()
        state.observed()
        state.sentCorrection()
        XCTAssertTrue(state.consumeCorrectionInterrupt())
        XCTAssertFalse(state.consumeCorrectionInterrupt())
        state.sentCorrection()
        state.receivedReply()
        XCTAssertFalse(state.consumeCorrectionInterrupt())
    }

    @MainActor func testSharedKeyboardChecksSystemFocus() async throws {
        let driver = InputDriver()
        driver.frontPID = { 42 }
        driver.restrictedPID = 42
        driver.focusOwner = { 91 }
        XCTAssertThrowsError(try driver.checkOwner(42))
        driver.focusOwner = { nil }
        XCTAssertThrowsError(try driver.checkOwner(42))
        driver.focusOwner = { 42 }
        try driver.checkOwner(42)
    }

    @MainActor func testReviewText() async {
        XCTAssertTrue(LiveSessionState.keepsReviewOpen("确认。"))
        XCTAssertFalse(LiveSessionState.keepsReviewOpen("确认前先等等"))
        let label = Executor.controlLabel("Send\n“Approve”\u{202E}")
        XCTAssertFalse(label.contains("\n"))
        XCTAssertFalse(label.contains("\u{202E}"))
    }
}

extension ReviewRegressionTests {
    func testEchoFallbackRunsOnce() throws {
        var calls = [Bool]()
        let voice = VoiceIO()
        try voice.startGraph(processing: true) { enabled in
            calls.append(enabled)
            if enabled { throw InputError("unavailable") }
        }
        XCTAssertEqual(calls, [true, false])
        XCTAssertFalse(voice.echoCancellationActive)
        XCTAssertThrowsError(try voice.startGraph(processing: false) { _ in throw InputError("no input") })
    }
}

extension ReviewRegressionTests {
    @MainActor func testCancellationMatchesOnlyActiveID() async {
        let state = LiveSessionState()
        state.activeCall = "current"
        XCTAssertFalse(state.cancel(["old"]))
        XCTAssertTrue(state.cancel(["current", "queued"]))
        XCTAssertTrue(state.cancelled.contains("queued"))
    }

    @MainActor func testDragCannotPressRiskyControl() async {
        let executor = Executor()
        let bounds = CGRect(x: -50000, y: -50000, width: 800, height: 600)
        executor.displays = { [(UInt32(9), bounds)] }
        executor.riskyButton = { _ in true }
        let frame = Frame(jpeg: Data(), pixelSize: bounds.size, bounds: bounds, displayID: 9)
        let result = await executor.run(["drag 100 100 100 100"], on: frame, step: 1)
        XCTAssertTrue(result.report.contains("requires confirm"), result.report)
        XCTAssertFalse(executor.input.holdsAnything)
    }
}

extension ReviewRegressionTests {
    func testSpeechOnsetNeedsSustainedUngatedAudioAndResetsAfterSilence() {
        var detector = SpeechOnset()
        func feed(_ value: Int16, count: Int = 640, gated: Bool = false) -> Bool {
            Array(repeating: value, count: count).withUnsafeBufferPointer {
                detector.observe(samples: $0, gated: gated)
            }
        }
        XCTAssertFalse(feed(1000, count: 3200, gated: true))
        XCTAssertFalse(feed(1000))
        XCTAssertFalse(feed(0))
        XCTAssertFalse(feed(1000))
        XCTAssertTrue(feed(1000))
        XCTAssertFalse(feed(1000))
        XCTAssertFalse(feed(0, count: 4000))
        XCTAssertTrue(feed(1000, count: 1280))
    }

    @MainActor func testEmptyControlLabelIsHidden() async {
        XCTAssertEqual(Executor.controlLabel("\n\t“”\u{202E}"), "")
    }

    @MainActor func testNonToolReplyClearsCorrection() async {
        let state = LiveSessionState()
        state.sentCorrection()
        state.receivedReply()
        XCTAssertFalse(state.consumeCorrectionInterrupt())
    }
}

extension ReviewRegressionTests {
    @MainActor func testBoundedContext() async {
        for value in [nil, -1, 0, 100, Int.max] { XCTAssertEqual(GeminiLive.contextLimit(value), 12000) }
        XCTAssertEqual(GeminiLive.contextLimit(20000), 20000)
        let reminder = Agent.reminder("Do not send" + String(repeating: "x", count: 500) + "Use draft")
        XCTAssertEqual(reminder.count, 400)
        XCTAssertTrue(reminder.hasPrefix("Do not send"))
        XCTAssertTrue(reminder.hasSuffix("Use draft"))
    }
}
