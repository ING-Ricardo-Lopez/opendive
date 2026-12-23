import AppKit

// Accessibility-tree perception. A snapshot lists the actionable UI elements of the frontmost
// app's focused window (plus its menu bar) as numbered text lines. The model can act on a line
// by id (`press-el 12`) instead of guessing coordinates.
//
// Layout of this file:
//   1. Pure parts (no AX calls): budgeted BFS, filtering, formatting, registry.
//   2. The AXUIElement-walking part (`AXSnapshotter`) and element actions (`AXActions`).

// MARK: - Pure parts

public struct AXLimits: Sendable, Equatable {
    public var maxDepth = 14
    public var maxNodes = 350
    public var budget: TimeInterval = 0.3
    public var maxLines = 220
    public var maxTextLines = 80
    public init() {}
}

public enum AXStop: Equatable, Sendable { case complete, nodeLimit, timeBudget }

/// Breadth-first walk with a depth, node-count and time budget. `children` is only asked for
/// nodes shallower than `maxDepth`. Generic so the budget logic can be tested without AX.
public enum AXTraversal {
    public static func bfs<N>(roots: [N], limits: AXLimits, now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                              children: (N, Int) -> [N], visit: (N, Int) -> Void) -> AXStop {
        let deadline = now() + limits.budget
        var queue = roots.map { ($0, 0) }
        var index = 0, visited = 0
        while index < queue.count {
            if now() >= deadline { return .timeBudget }
            if visited >= limits.maxNodes { return .nodeLimit }
            let (node, depth) = queue[index]
            index += 1
            visited += 1
            visit(node, depth)
            if depth < limits.maxDepth { for child in children(node, depth) { queue.append((child, depth + 1)) } }
        }
        return .complete
    }
}

/// Raw attributes of one node, as read from AX (or built by tests).
public struct AXRaw: @unchecked Sendable {
    public var role: String
    public var subrole: String?
    public var title: String?
    public var desc: String?
    public var value: String?
    public var placeholder: String?
    public var frame: CGRect?
    public var enabled = true
    public var focused = false
    public var hidden = false
    public var canPress = false
    public var element: AXUIElement?
    public init(role: String, subrole: String? = nil, title: String? = nil, desc: String? = nil, value: String? = nil,
                placeholder: String? = nil, frame: CGRect? = nil, enabled: Bool = true, focused: Bool = false,
                hidden: Bool = false, canPress: Bool = false, element: AXUIElement? = nil) {
        self.role = role; self.subrole = subrole; self.title = title; self.desc = desc; self.value = value
        self.placeholder = placeholder; self.frame = frame; self.enabled = enabled; self.focused = focused
        self.hidden = hidden; self.canPress = canPress; self.element = element
    }
}

/// One numbered line of a snapshot.
public struct AXElement: @unchecked Sendable {
    public var id = 0
    public var kind: String
    public var label: String
    /// Every distinct title/description string, for risk checks.
    public var labels: [String]
    public var value: String?
    public var frame: CGRect
    public var enabled: Bool
    public var focused: Bool
    public var canPress: Bool
    public var secure: Bool
    public var element: AXUIElement?
    public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    public var isTextInput: Bool { ["textfield", "textarea", "searchfield", "combobox", "secure"].contains(kind) }
    /// Roles whose label is checked against the irreversible-action list (same set as coordinate clicks).
    public var isButtonLike: Bool { ["button", "menuitem", "menubar", "link", "menubutton"].contains(kind) }
}

public enum AXFormat {
    /// Collapses whitespace, drops quotes, truncates with an ellipsis.
    public static func clean(_ s: String?, limit: Int = 60) -> String {
        guard let s else { return "" }
        let flat = s.components(separatedBy: .whitespacesAndNewlines.union(.controlCharacters)).filter { !$0.isEmpty }
            .joined(separator: " ").replacingOccurrences(of: "\"", with: "'")
        return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
    }

    /// Short model-facing kind for an AX role, or nil when the role is never listed.
    public static func kind(role: String, subrole: String?) -> String? {
        switch role {
        case "AXButton": return "button"
        case "AXCheckBox": return subrole == "AXSwitch" ? "switch" : "checkbox"
        case "AXRadioButton": return subrole == "AXTabButton" ? "tab" : "radio"
        case "AXPopUpButton": return "popup"
        case "AXMenuButton": return "menubutton"
        case "AXMenuItem": return "menuitem"
        case "AXMenuBarItem": return "menubar"
        case "AXTextField": return subrole == "AXSecureTextField" ? "secure" : subrole == "AXSearchField" ? "searchfield" : "textfield"
        case "AXTextArea": return "textarea"
        case "AXComboBox": return "combobox"
        case "AXLink": return "link"
        case "AXSlider": return "slider"
        case "AXDisclosureTriangle": return "disclosure"
        case "AXRow": return "row"
        case "AXCell": return "cell"
        case "AXStaticText": return "text"
        case "AXTab": return "tab"
        default: return nil
        }
    }

    /// Turns raw nodes into listable elements. Skips hidden, zero-size and off-screen nodes,
    /// rows/cells with neither action nor text, and unlabeled static text.
    public static func element(from raw: AXRaw, visible: CGRect) -> AXElement? {
        guard !raw.hidden, let frame = raw.frame, frame.width >= 1, frame.height >= 1, frame.intersects(visible),
              let kind = kind(role: raw.role, subrole: raw.subrole) else { return nil }
        let secure = kind == "secure"
        let title = clean(raw.title), desc = clean(raw.desc), value = clean(raw.value)
        let placeholder = clean(raw.placeholder)
        var label = [title, desc].first { !$0.isEmpty } ?? ""
        if label.isEmpty { label = placeholder }
        var shownValue: String?
        switch kind {
        case "text":
            let text = [value, title, desc].first { !$0.isEmpty } ?? ""
            guard !text.isEmpty else { return nil }
            label = text
        case "slider", "checkbox", "switch", "radio", "popup", "tab":
            if !value.isEmpty, value != label { shownValue = value }
        case "row", "cell":
            if label.isEmpty { label = value }
            guard raw.canPress || !label.isEmpty else { return nil }
        default: break
        }
        var labels: [String] = []
        for candidate in [title, desc] where !candidate.isEmpty && !labels.contains(candidate) { labels.append(candidate) }
        return AXElement(kind: kind, label: label, labels: labels, value: shownValue, frame: frame, enabled: raw.enabled,
                         focused: raw.focused, canPress: raw.canPress, secure: secure, element: raw.element)
    }

    /// `#12 button "Search" (640,107 80x24) @412,101` plus optional flags.
    public static func line(_ e: AXElement, grid: (x: Int, y: Int)?) -> String {
        var s = "#\(e.id) \(e.kind)"
        if !e.label.isEmpty { s += " \"\(e.label)\"" }
        if let v = e.value { s += " value=\"\(v)\"" }
        s += " (\(Int(e.frame.minX.rounded())),\(Int(e.frame.minY.rounded())) \(Int(e.frame.width.rounded()))x\(Int(e.frame.height.rounded())))"
        if let grid { s += " @\(grid.x),\(grid.y)" }
        if e.focused { s += " focused" }
        if !e.enabled { s += " disabled" }
        if e.canPress, !e.isButtonLike, e.kind != "text" { s += " pressable" }
        return s
    }

    /// Reading order: top to bottom in 10-point bands, then left to right.
    static func readingOrder(_ a: AXElement, _ b: AXElement) -> Bool {
        let ay = Int((a.frame.minY / 10).rounded(.down)), by = Int((b.frame.minY / 10).rounded(.down))
        return ay != by ? ay < by : a.frame.minX < b.frame.minX
    }
}

/// The result of one walk: numbered elements and their text rendering.
public struct AXSnapshot: @unchecked Sendable {
    public static let sparseThreshold = 5
    public var appName: String
    public var pid: pid_t
    public var windowTitle: String
    public var elements: [AXElement]
    public var stop: AXStop
    public var truncated: Bool
    public var visited: Int
    public var useful: Int { elements.filter { $0.kind != "text" }.count }
    public var sparse: Bool { useful < Self.sparseThreshold }
    public var text = ""
    public var grid: ((CGPoint) -> (x: Int, y: Int)?)?

    public static func build(appName: String, pid: pid_t, windowTitle: String, raws: [AXRaw], visible: CGRect,
                             stop: AXStop, visited: Int, limits: AXLimits = AXLimits(),
                             grid: ((CGPoint) -> (x: Int, y: Int)?)? = nil) -> AXSnapshot {
        var kept: [AXElement] = []
        var seen = Set<String>()
        var texts = 0
        for raw in raws {
            guard var e = AXFormat.element(from: raw, visible: visible) else { continue }
            let key = "\(e.kind)|\(e.label)|\(Int(e.frame.minX))|\(Int(e.frame.minY))"
            guard seen.insert(key).inserted else { continue }
            if e.kind == "text" { texts += 1; if texts > limits.maxTextLines { continue } }
            e.id = 0
            kept.append(e)
        }
        // Static text only adds context: drop it when it just repeats a listed control's label.
        let controlLabels = Set(kept.filter { $0.kind != "text" }.map(\.label))
        kept = kept.filter { $0.kind != "text" || !controlLabels.contains($0.label) }
        kept.sort(by: AXFormat.readingOrder)
        var truncated = stop != .complete
        if kept.count > limits.maxLines { kept = Array(kept.prefix(limits.maxLines)); truncated = true }
        for i in kept.indices { kept[i].id = i + 1 }
        var snap = AXSnapshot(appName: appName, pid: pid, windowTitle: windowTitle, elements: kept, stop: stop,
                              truncated: truncated, visited: visited, grid: grid)
        snap.text = snap.render()
        return snap
    }

    func render() -> String {
        var out = ["Accessibility tree — app: \(AXFormat.clean(appName)); window: \(AXFormat.clean(windowTitle, limit: 80).isEmpty ? "(none)" : AXFormat.clean(windowTitle, limit: 80))",
                   "Format: #id kind \"label\" (x,y WxH in screen points) @X,Y = click center on the 0-1000 grid. Act with press-el/type-el/focus-el/scroll-el + id."]
        out += elements.map { AXFormat.line($0, grid: grid?($0.center)) }
        if truncated {
            out.append("(tree truncated: \(stop == .timeBudget ? "time budget" : stop == .nodeLimit ? "node limit" : "line limit"); scroll or rely on the screenshot for the rest)")
        }
        if sparse {
            out.append("The accessibility tree is sparse (\(useful) useful elements). Rely on the screenshot and coordinates; ids may be missing for what you see.")
        }
        return out.joined(separator: "\n")
    }
}

/// id → element, valid only for the revision (observationID) it was installed for.
public final class AXRegistry: @unchecked Sendable {
    public enum Lookup { case found(AXElement, pid: pid_t), stale(current: String), unknown, none }
    private let lock = NSLock()
    private var revision: String?
    private var elements: [Int: AXElement] = [:]
    private var pid: pid_t = 0
    public init() {}

    public func install(_ snapshot: AXSnapshot?, revision: String) {
        lock.lock(); defer { lock.unlock() }
        self.revision = revision
        elements = Dictionary(uniqueKeysWithValues: (snapshot?.elements ?? []).map { ($0.id, $0) })
        pid = snapshot?.pid ?? 0
    }

    public func lookup(_ id: Int, revision: String) -> Lookup {
        lock.lock(); defer { lock.unlock() }
        guard let current = self.revision else { return .none }
        guard current == revision else { return .stale(current: current) }
        guard let e = elements[id] else { return .unknown }
        return .found(e, pid: pid)
    }

    public func clear() { lock.lock(); revision = nil; elements = [:]; lock.unlock() }

    /// Error text for a lookup that did not find an element.
    public static func message(_ lookup: Lookup, id: Int) -> String {
        switch lookup {
        case .found: return ""
        case .stale: return "Element #\(id) is from an older observation. Ids are valid only for the latest observationID; use the newest element list."
        case .unknown: return "No element #\(id) in the latest element list. Use an id listed in the newest message, or click by coordinates."
        case .none: return "No accessibility tree for this observation. Use coordinates."
        }
    }
}

/// Which apps hide their content from AX until accessibility is switched on.
public enum AXAppKind: Equatable, Sendable {
    case native, chromium, electron

    public static let chromiumBundles: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary", "com.brave.Browser", "com.brave.Browser.beta",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.vivaldi.Vivaldi", "company.thebrowser.Browser",
        "org.chromium.Chromium", "com.operasoftware.Opera", "com.openai.atlas",
    ]

    public static func detect(bundleID: String?, frameworks: [String]) -> AXAppKind {
        if frameworks.contains(where: { $0.hasPrefix("Electron Framework") }) { return .electron }
        if let bundleID, chromiumBundles.contains(bundleID) { return .chromium }
        if frameworks.contains(where: { $0.hasSuffix("Framework.framework") && ($0.contains("Chrome") || $0.contains("Brave") || $0.contains("Chromium")) }) { return .chromium }
        return .native
    }
}

// MARK: - AXUIElement walking

public enum AXSnapshotter {
    private static let enabledLock = NSLock()
    nonisolated(unsafe) private static var enabledPIDs = Set<pid_t>()

    static func kind(of app: NSRunningApplication) -> AXAppKind {
        var frameworks: [String] = []
        if let url = app.bundleURL?.appendingPathComponent("Contents/Frameworks"),
           let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) { frameworks = names }
        return AXAppKind.detect(bundleID: app.bundleIdentifier, frameworks: frameworks)
    }

    /// Chromium and Electron build their web accessibility tree only after a client asks.
    /// Once per pid. Returns true when this call switched it on (the tree needs a moment to build).
    @discardableResult
    static func enableAccessibility(for app: NSRunningApplication) -> Bool {
        let pid = app.processIdentifier
        enabledLock.lock()
        let first = enabledPIDs.insert(pid).inserted
        enabledLock.unlock()
        guard first else { return false }
        let kind = kind(of: app)
        guard kind != .native else { return false }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.1)
        AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        if kind == .electron { AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue) }
        return true
    }

    private static let attributes: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXPlaceholderValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXFocusedAttribute,
        "AXHidden", kAXChildrenAttribute, "AXSelected",
    ]

    private struct Node { var element: AXUIElement; var raw: AXRaw; var children: [AXUIElement]; var selected: Bool; var isMenuBar: Bool }

    private static func clean(_ value: CFTypeRef?) -> CFTypeRef? {
        guard let value else { return nil }
        if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError { return nil }
        return value
    }

    private static func read(_ element: AXUIElement, visible: CGRect, deadline: TimeInterval) -> Node? {
        guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.08)
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values) == .success,
              let list = values as? [CFTypeRef?], list.count == attributes.count else { return nil }
        let v = list.map { clean($0) }
        guard let role = v[0] as? String else { return nil }
        func string(_ i: Int) -> String? {
            if let s = v[i] as? String { return s }
            return nil
        }
        var frame: CGRect?
        if let p = v[5], let s = v[6], CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() {
            var origin = CGPoint.zero, size = CGSize.zero
            if AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) {
                frame = CGRect(origin: origin, size: size)
            }
        }
        let hidden = (v[9] as? Bool) ?? false
        var value: CFTypeRef?
        if !hidden, let frame, visible.contains(frame),
           ["AXStaticText", "AXSlider", "AXCheckBox", "AXRadioButton"].contains(role),
           ProcessInfo.processInfo.systemUptime < deadline {
            AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        }
        var raw = AXRaw(role: role, subrole: string(1), title: string(2), desc: string(3),
                        value: (value as? String) ?? (value as? NSNumber)?.stringValue,
                        placeholder: string(4), frame: frame, enabled: (v[7] as? Bool) ?? true,
                        focused: (v[8] as? Bool) ?? false, hidden: hidden, element: element)
        if ["AXRow", "AXCell", "AXStaticText", "AXImage", "AXGroup"].contains(role) {
            var names: CFArray?
            if AXUIElementCopyActionNames(element, &names) == .success { raw.canPress = (names as? [String])?.contains(kAXPressAction) ?? false }
        } else {
            raw.canPress = ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem",
                            "AXMenuBarItem", "AXLink", "AXDisclosureTriangle", "AXTab"].contains(role)
        }
        let children = (v[10] as? [AXUIElement]) ?? []
        return Node(element: element, raw: raw, children: Array(children.prefix(250)), selected: (v[11] as? Bool) ?? false,
                    isMenuBar: role == "AXMenuBar")
    }

    /// Synchronous and bounded by `limits.budget`. Call it off the main thread.
    public static func capture(app: NSRunningApplication, visible: CGRect, grid: ((CGPoint) -> (x: Int, y: Int)?)? = nil,
                               limits: AXLimits = AXLimits()) -> AXSnapshot? {
        guard AXIsProcessTrusted(), app.processIdentifier != ProcessInfo.processInfo.processIdentifier, !app.isTerminated else { return nil }
        if enableAccessibility(for: app) { Thread.sleep(forTimeInterval: 0.15) }   // Chromium builds its tree lazily
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.08)
        func attribute(_ name: String) -> AXUIElement? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, name as CFString, &raw) == .success, let raw,
                  CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            return (raw as! AXUIElement)
        }
        let window = attribute(kAXFocusedWindowAttribute) ?? attribute(kAXMainWindowAttribute)
        let menuBar = attribute(kAXMenuBarAttribute)
        let roots = [window, menuBar].compactMap { $0 }
        guard !roots.isEmpty else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + limits.budget
        var raws: [AXRaw] = []
        var windowTitle = ""
        var nodes: [Int: Node] = [:]   // keyed by CFHash to pass children through the generic walker
        func node(_ e: AXUIElement) -> Node? {
            let key = Int(CFHash(e))
            if let n = nodes[key] { return n }
            let n = read(e, visible: visible, deadline: deadline)
            if let n { nodes[key] = n }
            return n
        }
        let stop = AXTraversal.bfs(roots: roots, limits: limits, now: { ProcessInfo.processInfo.systemUptime }, children: { e, depth in
            guard let n = node(e) else { return [] }
            if n.raw.hidden { return [] }
            if let f = n.raw.frame, !f.isEmpty, !f.intersects(visible), n.raw.role != "AXMenuBar" { return [] }
            // Menu bar: list the top-level items; descend only into an open menu.
            if n.raw.role == "AXMenuBarItem" && !n.selected { return [] }
            return n.children
        }, visit: { e, _ in
            guard let n = node(e) else { return }
            if n.raw.role == "AXWindow", windowTitle.isEmpty { windowTitle = n.raw.title ?? "" }
            raws.append(n.raw)
        })
        return AXSnapshot.build(appName: app.localizedName ?? "App", pid: pid, windowTitle: windowTitle, raws: raws,
                                visible: visible, stop: stop, visited: nodes.count, limits: limits, grid: grid)
    }
}

// MARK: - Element actions

public enum AXActions {
    static func currentControl(_ element: AXUIElement) -> (kind: String, labels: [String], enabled: Bool)? {
        AXUIElementSetMessagingTimeout(element, 0.08)
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute]
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values) == .success,
              let list = values as? [Any], list.count == attributes.count, let role = list[0] as? String,
              let kind = AXFormat.kind(role: role, subrole: list[1] as? String) else { return nil }
        let labels = [list[2], list[3]].compactMap { $0 as? String }
        return (kind, labels, (list[4] as? Bool) ?? true)
    }

    public static func press(_ element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.3)
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    public static func frame(_ element: AXUIElement) -> CGRect? {
        AXUIElementSetMessagingTimeout(element, 0.2)
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &s) == .success,
              let p, let s, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    public static func focus(_ element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.3)
        guard AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { return false }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXFocusedAttribute as CFString, &value) == .success && (value as? Bool) == true
    }

    /// Sets AXValue and reads it back; false means the caller should type instead.
    public static func setValue(_ element: AXUIElement, _ text: String) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.3)
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue,
              AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFTypeRef) == .success else { return false }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success && (value as? String) == text
    }

    /// Chromium/Electron web fields often ignore AXValue writes, so type keystrokes there.
    public static func prefersKeystrokes(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return true }
        return AXSnapshotter.kind(of: app) != .native
    }
}
