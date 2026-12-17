import AppKit

@main struct Check {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let pid = Int32(CommandLine.arguments[1])!
        let log = CommandLine.arguments[2]
        func lines() throws -> [String] {
            try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").map(String.init)
        }
        guard let number = try lines().first.flatMap(UInt32.init),
              let window = (CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String:Any]])?.first,
              window[kCGWindowOwnerPID as String] as? Int32 == pid,
              let raw = window[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: raw) else { throw InputError("Test window missing") }
        let driver = InputDriver()
        driver.restrictedPID = pid
        let initial = CGEvent(source: nil)!.location
        var samples = 0
        func sample() {
            precondition(CGEvent(source: nil)!.location == initial, "Physical pointer moved")
            samples += 1
        }
        driver.onPointer = { _ in sample() }
        driver.onPress = { _ in sample() }
        let a = CGPoint(x: rect.minX + 70, y: rect.maxY - 90)
        let b = CGPoint(x: rect.minX + 260, y: rect.maxY - 150)
        // Wait for both activation and the window server's hit test before dispatch.
        if driver.frontPID() != pid { NSRunningApplication(processIdentifier: pid)?.activate() }
        func ready() -> Bool {
            driver.separatePointer && driver.frontPID() == pid &&
                ReviewTarget.windowAt(a)?.window == number && ReviewTarget.windowAt(b)?.window == number
        }
        for _ in 0..<40 {
            if ready() { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard ready() else { throw InputError("Test window must be active and unobstructed") }
        var verified = false
        try await driver.approachClick(at: a) {
            precondition(samples == 0, "Moved before verification")
            verified = true
        }
        precondition(verified && samples >= 1 && driver.pointer == a)
        try await Task.sleep(for: .milliseconds(70))
        try await driver.click(count: 2)
        try await driver.click(b, button: .right)
        try await driver.click(button: .middle)
        try await driver.scroll(at: a, direction: .down, notches: 1)
        try await driver.scroll(pixelsDown: -42, right: 0)
        try await driver.drag(from: a, to: b)
        try await Task.sleep(for: .milliseconds(200))
        sample()
        var events = Array(try lines().dropFirst())
        precondition(events.contains("drag 260 150"))
        events.removeAll { $0.hasPrefix("drag ") }
        precondition(events == ["down1 70 90", "up 70 90", "down2 70 90", "up 70 90",
                                "right 260 150", "rightUp 260 150", "middle 260 150", "middleUp 260 150",
                                "downScroll 70 90", "upScroll 70 90", "down1 70 90", "up 260 150"])
        print("PASS", samples, "physical pointer checks at", initial)
    }
}
