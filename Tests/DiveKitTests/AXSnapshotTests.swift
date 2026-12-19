import AppKit
import XCTest
@testable import DiveKit

final class AXSnapshotTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
    private func raw(_ role: String, _ title: String? = nil, x: CGFloat = 10, y: CGFloat = 10, w: CGFloat = 80, h: CGFloat = 24, _ tweak: (inout AXRaw) -> Void = { _ in }) -> AXRaw {
        var r = AXRaw(role: role, title: title, frame: CGRect(x: x, y: y, width: w, height: h), canPress: role == "AXButton")
        tweak(&r); return r
    }
    private func build(_ raws: [AXRaw], stop: AXStop = .complete) -> AXSnapshot {
        AXSnapshot.build(appName: "Brave", pid: 7, windowTitle: "Tab", raws: raws, visible: screen, stop: stop, visited: raws.count,
                         grid: { p in (Int(p.x), Int(p.y)) })
    }

    // MARK: formatting, ordering, truncation
    func testLineFormat() {
        let s = build([raw("AXButton", "Search", x: 640, y: 107)])
        XCTAssertEqual(s.elements[0].id, 1)
        XCTAssertEqual(AXFormat.line(s.elements[0], grid: (680, 119)), "#1 button \"Search\" (640,107 80x24) @680,119")
        XCTAssertTrue(s.text.contains("app: Brave"))
        XCTAssertTrue(s.text.contains("window: Tab"))
    }
    func testIdsFollowReadingOrder() {
        let s = build([raw("AXButton", "C", x: 300, y: 50), raw("AXButton", "A", x: 10, y: 12), raw("AXButton", "B", x: 200, y: 14), raw("AXButton", "D", x: 5, y: 200)])
        XCTAssertEqual(s.elements.map(\.label), ["A", "B", "C", "D"])
        XCTAssertEqual(s.elements.map(\.id), [1, 2, 3, 4])
    }
    func testTruncationAndCleaning() {
        let long = String(repeating: "x", count: 100)
        XCTAssertEqual(AXFormat.clean(long).count, 60)
        XCTAssertTrue(AXFormat.clean(long).hasSuffix("…"))
        XCTAssertEqual(AXFormat.clean("a \n  \"b\"\t c"), "a 'b' c")
    }
    func testFiltersHiddenZeroSizeOffscreenAndUnlabeledText() {
        let s = build([raw("AXButton", "Hidden") { $0.hidden = true }, raw("AXButton", "Zero", w: 0), raw("AXButton", "Off", x: 5000),
                       raw("AXStaticText") { _ in }, raw("AXGroup", "Group"), raw("AXButton", "Keep")])
        XCTAssertEqual(s.elements.map(\.label), ["Keep"])
    }
    func testRowsNeedActionOrText() {
        let s = build([raw("AXRow") { $0.canPress = false }, raw("AXRow") { $0.canPress = true }, raw("AXCell", "Inbox")])
        XCTAssertEqual(s.elements.count, 2)
    }
    func testSecureFieldValueIsNeverListed() {
        let s = build([raw("AXTextField", "Password", y: 5) { $0.subrole = "AXSecureTextField"; $0.value = "hunter2" }, raw("AXTextField", "Name", y: 50) { $0.value = "Ann" }])
        XCTAssertFalse(s.text.contains("hunter2"))
        XCTAssertTrue(s.text.contains("value=\"Ann\""))
    }
    func testStaticTextDuplicatingControlIsDropped() {
        let s = build([raw("AXButton", "Save", y: 10), raw("AXStaticText", y: 40) { $0.value = "Save" }, raw("AXStaticText", y: 80) { $0.value = "Total: 4" }])
        XCTAssertEqual(s.elements.map(\.label), ["Save", "Total: 4"])
    }
    func testSparseNoticeAndFlags() {
        XCTAssertTrue(build([raw("AXButton", "Only")]).text.contains("sparse"))
        let many = (0..<6).map { raw("AXButton", "B\($0)", y: CGFloat($0) * 30) }
        XCTAssertFalse(build(many).text.contains("sparse"))
        let flagged = build([raw("AXButton", "Go") { $0.enabled = false; $0.focused = true }])
        XCTAssertTrue(flagged.text.contains("focused disabled"))
    }

    // MARK: budgets
    func testNodeBudget() {
        var limits = AXLimits(); limits.maxNodes = 10
        var seen = 0
        let stop = AXTraversal.bfs(roots: [0], limits: limits, children: { n, _ in [n * 3 + 1, n * 3 + 2, n * 3 + 3] }, visit: { _, _ in seen += 1 })
        XCTAssertEqual(stop, .nodeLimit)
        XCTAssertEqual(seen, 10)
    }
    func testDepthBudget() {
        var limits = AXLimits(); limits.maxDepth = 3
        var maxDepth = 0
        let stop = AXTraversal.bfs(roots: [0], limits: limits, children: { n, _ in [n + 1] }, visit: { _, d in maxDepth = max(maxDepth, d) })
        XCTAssertEqual(stop, .complete)
        XCTAssertEqual(maxDepth, 3)
    }
    func testTimeBudget() {
        var clock = 0.0
        var limits = AXLimits(); limits.budget = 0.3
        var seen = 0
        let stop = AXTraversal.bfs(roots: [0], limits: limits, now: { clock += 0.1; return clock }, children: { n, _ in [n + 1] }, visit: { _, _ in seen += 1 })
        XCTAssertEqual(stop, .timeBudget)
        XCTAssertLessThan(seen, 5)
    }
    func testBreadthFirstOrder() {
        var order: [Int] = []
        _ = AXTraversal.bfs(roots: [0], limits: AXLimits(), children: { n, _ in n < 3 ? [n * 2 + 1, n * 2 + 2] : [] }, visit: { n, _ in order.append(n) })
        XCTAssertEqual(order, [0, 1, 2, 3, 4, 5, 6])
    }
    func testTruncatedTreeSaysSo() {
        XCTAssertTrue(build([raw("AXButton", "A")], stop: .nodeLimit).text.contains("truncated"))
    }

    // MARK: registry
    func testStaleRevisionRejected() {
        let registry = AXRegistry()
        registry.install(build([raw("AXButton", "A")]), revision: "rev1")
        if case .found = registry.lookup(1, revision: "rev1") {} else { XCTFail() }
        guard case .stale = registry.lookup(1, revision: "rev0") else { return XCTFail() }
        registry.install(build([raw("AXButton", "A")]), revision: "rev2")
        guard case .stale = registry.lookup(1, revision: "rev1") else { return XCTFail() }
        guard case .unknown = registry.lookup(9, revision: "rev2") else { return XCTFail() }
        XCTAssertTrue(AXRegistry.message(registry.lookup(1, revision: "rev1"), id: 1).contains("older observation"))
    }
    func testNoSnapshotMeansNone() {
        guard case .none = AXRegistry().lookup(1, revision: "x") else { return XCTFail() }
    }

    // MARK: app kind
    func testAppKindDetection() {
        XCTAssertEqual(AXAppKind.detect(bundleID: "com.brave.Browser", frameworks: []), .chromium)
        XCTAssertEqual(AXAppKind.detect(bundleID: "com.apple.Safari", frameworks: []), .native)
        XCTAssertEqual(AXAppKind.detect(bundleID: "com.x.app", frameworks: ["Electron Framework.framework"]), .electron)
        XCTAssertEqual(AXAppKind.detect(bundleID: "x", frameworks: ["Google Chrome Framework.framework"]), .chromium)
    }

    // MARK: risk
    func testRiskOfElementLabels() {
        for label in ["Send", "Delete message", "Pay now", "Buy now", "Submit", "Remove from cart", "Confirm purchase", "Confirm and pay", "Place order"] {
            XCTAssertTrue(ActionRisk.riskyElement(kind: "button", labels: [label], buttonLike: true), label)
        }
        for label in ["Search", "Next", "Cancel", "Sender info"] {
            XCTAssertFalse(ActionRisk.riskyElement(kind: "button", labels: [label], buttonLike: true), label)
        }
        XCTAssertTrue(ActionRisk.riskyElement(kind: "button", labels: [], buttonLike: true))
        XCTAssertFalse(ActionRisk.riskyElement(kind: "row", labels: [], buttonLike: false))
    }

    // MARK: commands
    private func parse(_ s: String) -> Command? { if case .success(let c)? = CommandParser.parse(s) { return c }; return nil }
    func testParseElementCommands() {
        XCTAssertEqual(parse("press-el 12"), .pressElement(12))
        XCTAssertEqual(parse("press-el #12"), .pressElement(12))
        XCTAssertEqual(parse("focus-el 3"), .focusElement(3))
        XCTAssertEqual(parse("type-el 4 \"hello world\""), .typeElement(4, "hello world"))
        XCTAssertEqual(parse("type-el 4 a:b"), .typeElement(4, "a:b"))
        XCTAssertEqual(parse("scroll-el 5 down 3"), .scrollElement(5, direction: .down, notches: 3))
        XCTAssertEqual(parse("scroll-el 5 up"), .scrollElement(5, direction: .up, notches: 5))
        for bad in ["press-el", "press-el x", "type-el 4", "scroll-el 5 sideways", "press-el 0", "scroll-el 5 up 99"] {
            guard case .failure? = CommandParser.parse(bad) else { return XCTFail(bad) }
        }
        XCTAssertTrue(CommandParser.reference.contains("press-el"))
        XCTAssertEqual(parse("click 10,20"), .click(x: 10, y: 20, button: .left, count: 1))
    }

    // MARK: executor
    private var frontPID: pid_t { NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 10 }
    @MainActor private func frame(pid: pid_t? = nil) -> Frame {
        Frame(jpeg: Data(), pixelSize: .zero, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800), displayID: 42, frontPID: pid ?? frontPID)
    }
    @MainActor private func run(_ line: String, tree: [AXRaw], revision: (Frame) -> String = { $0.observationID }) async -> BatchResult {
        let executor = Executor()
        let f = frame()
        var snap = AXSnapshot.build(appName: "A", pid: frontPID, windowTitle: "", raws: tree, visible: f.bounds, stop: .complete, visited: 1)
        snap.text = ""
        executor.elements.install(snap, revision: revision(f))
        executor.displays = { [(UInt32(42), f.bounds)] }
        executor.axPress = { _ in XCTFail("must not press"); return true }
        return await executor.run([line], on: f, step: 1)
    }
    @MainActor func testExecutorRejectsStaleIds() async {
        let r = await run("press-el 1", tree: [raw("AXButton", "Search")], revision: { _ in "old" })
        XCTAssertTrue(r.report.contains("older observation"), r.report)
    }
    @MainActor func testExecutorRejectsUnknownId() async {
        let r = await run("press-el 7", tree: [raw("AXButton", "Search")])
        XCTAssertTrue(r.report.contains("No element #7"), r.report)
    }
    @MainActor func testExecutorRequiresConfirmForRiskyElement() async {
        let r = await run("press-el 1", tree: [raw("AXButton", "Send")])
        XCTAssertTrue(r.report.contains("confirm"), r.report)
        XCTAssertTrue(r.failed)
    }
    @MainActor func testExecutorNeverTypesIntoSecureField() async {
        let r = await run("type-el 1 secret", tree: [raw("AXTextField", "Password") { $0.subrole = "AXSecureTextField" }])
        XCTAssertTrue(r.report.contains("passwords"), r.report)
    }
}
