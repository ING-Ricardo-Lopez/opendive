import AppKit
import Carbon.HIToolbox
import DiveKit

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    let agent = Agent()
    let setup = Setup()
    let interrupted = InterruptedTask()
    private var recoveryItem: NSMenuItem?
    private var trackingRequest = false
    let companion = Companion()
    let composer = Composer()
    let ink = InkOverlay()
    let confirm = ConfirmPill()
    private var sessionItem: NSStatusItem?

    private func updateSession(running: Bool, voice: Bool) {
        composer.running = running
        composer.voice = running && voice
        guard running else {
            if trackingRequest {
                trackingRequest = false
                recoveryItem?.isHidden = interrupted.request == nil
            }
            sessionItem?.isVisible = false
            return
        }
        let item = sessionItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        sessionItem = item
        item.isVisible = true
        let button = item.button
        button?.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "Stop OpenDive")
        button?.imagePosition = .imageLeading
        let scope = agent.sharedAppName ?? (agent.settings.shareStartingAppOnly ? "App" : (agent.settings.shareStartingDisplayOnly ? "Display" : "Screen"))
        button?.title = " " + String(scope.prefix(18)) + (voice ? " + Mic" : "") + (TaskLog.level == .debug ? " • REC" : "")
        button?.toolTip = voice ? "Stop OpenDive screen and microphone sharing" : "Stop OpenDive screen access"
        button?.target = self
        button?.action = #selector(stopTask)
    }

    var stopHotKey: EventHotKeyRef?
    var hotKey: EventHotKeyRef?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationWillTerminate(_ notification: Notification) {
        confirm.finish(false)
        agent.stop(nil)
        agent.executor.input.releaseAll()
        SystemCursor.hidden = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)   // a Dock app
        agent.settingUp = { [weak self] in self?.setup.visible == true }
        if let model = UserDefaults.standard.string(forKey: "model") { agent.settings.model = model }
        configurePointer()
        agent.executor.input.onPress = { [weak self] down in self?.companion.press(down) }
        agent.executor.input.onPointer = { [weak self] p in self?.companion.point(at: p) }
        // Stop reasons, verbatim.
        companion.onStop = { [weak self] in self?.confirm.finish(false); self?.agent.stop("Stopped from companion") }
        companion.onContinue = { [weak self] in
            guard let self, self.agent.canResume, !self.agent.running, self.ready(voice: self.agent.lastWasVoice) else { return }
            let continuingRequest = !self.agent.lastWasVoice && self.agent.lastTask != nil
                && self.agent.lastTask == self.interrupted.request
            self.agent.resume()
            if continuingRequest { self.trackingRequest = true; self.recoveryItem?.isHidden = true }
        }
        if let baseIcon = NSApp.applicationIconImage {
            companion.onMark = { mark in mark.display(on: NSApp.dockTile, base: baseIcon) }
        }
        companion.onClose = { [weak self] in
            guard let self else { return }
            self.confirm.finish(false)
            if self.agent.running { self.agent.stop(nil, logReason: "dismissed") }
            self.composer.dismiss()
            self.ink.handle(.clear(id: nil))
        }
        composer.onClose = { [weak self] in self?.hideComposer() }
        agent.executor.onOutcomePending = { pending in
            UserDefaults.standard.set(pending, forKey: "approvedOutcomePending")
        }
        agent.onReviewReminder = { [weak self] in self?.companion.say("Click Approve to continue or Cancel to stop.") }
        agent.onReviewCancelled = { [weak self] in self?.confirm.finish(false) }
        agent.onLevel = { [weak self] value in self?.companion.meter(value) }
        agent.onActivity = { [weak self] running, voice in self?.updateSession(running: running, voice: voice) }
        agent.onPhase = { [weak self] phase in
            guard let self else { return }
            self.composer.running = self.agent.running
            self.composer.voice = self.agent.voiceActive || phase == .listening
            if phase == .connecting { self.composer.flyToPointer() }   // the composer becomes the cursor
            self.show(phase)
        }
        agent.onInk = { [weak self] event in self?.ink.handle(event) }
        agent.onConfirm = { [weak self] text, point, ms in await self?.confirm.ask(text, at: point, ms: ms) ?? false }
        // While a task runs, typing in the bar steers it instead of starting over.
        // Mic: start (or end) a voice conversation.
        composer.onVoice = { [weak self] in
            guard let self else { return }
            if self.agent.voiceActive { self.confirm.finish(false); self.agent.stop("Stopped from composer") }
            else if self.ready(voice: true) { self.agent.startVoice() }
        }
        composer.canSubmit = { [weak self] in self?.ready() ?? false }
        composer.onSubmit = { [weak self] text in
            guard let self else { return }
            if self.agent.running { self.agent.steer(text) }
            else {
                self.agent.start(text)
                self.interrupted.mark(text)
                self.trackingRequest = true
                self.recoveryItem?.isHidden = true
            }
        }
        buildMenu()
        if UserDefaults.standard.bool(forKey: "approvedOutcomePending") {
            let notice = NSAlert()
            notice.messageText = "Check the last approved action"
            notice.informativeText = "It may already have taken effect. Verify the result before submitting another request."
            notice.addButton(withTitle: "I understand")
            notice.runModal()
            UserDefaults.standard.removeObject(forKey: "approvedOutcomePending")
        }
        registerHotKey()
        setup.shortcutAvailable = hotKey != nil
        setup.onVoice = { [weak self] in
            guard let self, self.ready(voice: true) else { return }
            self.agent.startVoice()
        }
        setup.onFinish = { [weak self] in self?.openBar() }
        openBar()
    }

    func applicationDidBecomeActive(_ notification: Notification) { setup.refresh() }

    private func ready(voice: Bool = false) -> Bool {
        guard setup.canProceed(voice: voice) else {
            composer.dismiss()
            setup.show(voice: voice)
            return false
        }
        return true
    }

    private func toggleBar() {
        if composer.isVisible { composer.dismiss() } else { openBar() }
    }

    private func show(_ phase: Agent.Phase) {
        switch phase {
        case .idle: break
        case .connecting: companion.status("Connecting…", working: true); companion.say(""); companion.thinking(true)
        case .listening:
            companion.speechEnded()
            companion.status("Listening", working: true); companion.thinking(false)
        case .thinking: companion.status("Working", working: true); companion.thinking(true)
        case .acting(let line): companion.thinking(false); companion.status("Working", working: true); companion.acting(line)
        case .said(let text): companion.speak(text)   // transient, cumulative partial speech
        case .finished(let summary):
            if trackingRequest { interrupted.clear(); trackingRequest = false }
            // opendive://exec finishes with its line report; show the `done` text when it has one.
            let done = summary.split(separator: "\n").last { $0.hasPrefix("✓ done ") }
            companion.finish(done.map { String($0.dropFirst("✓ done ".count)) } ?? summary, error: false)
        case .failed(let message):
            if trackingRequest {
                recoveryItem?.isHidden = interrupted.request == nil
                trackingRequest = false
            }
            companion.canContinue = agent.canResume
            companion.finish(message, error: true)
        }
    }

    // MARK: menu

    /// Main menu (the app is in the Dock now, so its menu bar replaces the old status item).
    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let app = NSMenu()
        app.addItem(withTitle: "About OpenDive", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Show OpenDive", action: #selector(openBar), keyEquivalent: "n")
        recoveryItem = app.addItem(withTitle: "Review Interrupted Request…", action: #selector(reviewInterrupted), keyEquivalent: "")
        recoveryItem?.isHidden = interrupted.request == nil
        app.addItem(withTitle: "Clear Drawings", action: #selector(clearInk), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Connection Log…", action: #selector(openLogs), keyEquivalent: "")
        let pointer = app.addItem(withTitle: "System Cursor Takeover", action: #selector(togglePointer(_:)), keyEquivalent: "")
        pointer.state = agent.executor.input.separatePointer ? .off : .on
        app.addItem(withTitle: "Gemini API Key…", action: #selector(editKey), keyEquivalent: "")
        let panel = app.addItem(withTitle: "Pin Session Panel", action: #selector(togglePanel(_:)), keyEquivalent: "")
        panel.state = UserDefaults.standard.bool(forKey: "pinSessionPanel") ? .on : .off
        let appScope = app.addItem(withTitle: "Share Starting App Only", action: #selector(toggleAppScope(_:)), keyEquivalent: "")
        appScope.state = agent.settings.shareStartingAppOnly ? .on : .off
        let scope = app.addItem(withTitle: "Share Starting Display Only", action: #selector(toggleScope(_:)), keyEquivalent: "")
        scope.state = agent.settings.shareStartingDisplayOnly ? .on : .off
        app.addItem(withTitle: "Permissions…", action: #selector(reviewPermissions), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide OpenDive", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit OpenDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for i in app.items where i.action.map({ !["orderFrontStandardAboutPanel:", "hide:", "terminate:"].contains(NSStringFromSelector($0)) }) ?? false { i.target = self }
        appItem.submenu = app
        // Edit menu so ⌘V/⌘A work in the composer.
        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        let session = NSMenu(title: "Session")
        session.addItem(withTitle: "Hide Composer", action: #selector(hideComposer), keyEquivalent: "").target = self
        let stop = session.addItem(withTitle: "Stop OpenDive", action: #selector(stopTask), keyEquivalent: ".")
        stop.keyEquivalentModifierMask = [.command, .shift]
        stop.target = self
        let sessionMenu = NSMenuItem()
        main.addItem(sessionMenu)
        sessionMenu.submenu = session
        NSApp.mainMenu = main
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(togglePointer(_:)): return !agent.running
        case #selector(togglePanel(_:)): return !agent.executor.input.separatePointer
        case #selector(stopTask): return agent.running
        case #selector(hideComposer):
            item.title = agent.running ? "Stop OpenDive and Hide Composer" : "Hide Composer"
            return agent.running || companion.isVisible || composer.isVisible
        default: return true
        }
    }

    @objc private func hideComposer() {
        if companion.isVisible { companion.close() }
        else {
            if agent.running { confirm.finish(false); agent.stop(nil, logReason: "dismissed") }
            composer.dismiss()
        }
    }

    // MARK: Dock

    /// Clicking the Dock icon pulls the composer out of the Dock.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openBar()
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Show OpenDive", action: #selector(openBar), keyEquivalent: "").target = self
        if agent.running { menu.addItem(withTitle: "Stop OpenDive", action: #selector(stopFromDock), keyEquivalent: "").target = self }
        return menu
    }

    @objc private func editKey() {
        let alert = NSAlert()
        alert.messageText = "Gemini API Key"
        alert.informativeText = "Save a key in your Mac login Keychain for the next session. Environment variables take priority. Remove deletes only the Keychain entry."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 26))
        field.placeholderString = "Paste your Google AI Studio key"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove")
        do {
            switch alert.runModal() {
            case .alertFirstButtonReturn: try Credentials.saveKey(field.stringValue)
            case .alertThirdButtonReturn: try Credentials.saveKey(nil)
            default: break
            }
        } catch { NSAlert(error: error).runModal() }
    }

    private func configurePointer() {
        let separate = !UserDefaults.standard.bool(forKey: "systemCursorTakeover")
        agent.executor.input.separatePointer = separate
        companion.separatePointer = separate
    }

    @objc private func togglePointer(_ sender: NSMenuItem) {
        guard !agent.running else { return }
        companion.hide()
        sender.state = sender.state == .on ? .off : .on
        UserDefaults.standard.set(sender.state == .on, forKey: "systemCursorTakeover")
        configurePointer()
    }

    @objc private func togglePanel(_ sender: NSMenuItem) {
        sender.state = sender.state == .on ? .off : .on
        UserDefaults.standard.set(sender.state == .on, forKey: "pinSessionPanel")
    }

    @objc private func toggleAppScope(_ sender: NSMenuItem) {
        if agent.running { stopTask() }
        agent.settings.shareStartingAppOnly.toggle()
        UserDefaults.standard.set(agent.settings.shareStartingAppOnly, forKey: "shareStartingAppOnly")
        sender.state = agent.settings.shareStartingAppOnly ? .on : .off
    }

    @objc private func toggleScope(_ sender: NSMenuItem) {
        if agent.running { stopTask() }
        agent.settings.shareStartingDisplayOnly.toggle()
        UserDefaults.standard.set(agent.settings.shareStartingDisplayOnly, forKey: "shareStartingDisplayOnly")
        sender.state = agent.settings.shareStartingDisplayOnly ? .on : .off
    }

    @objc func stopFromDock() { confirm.finish(false); agent.stop("Stopped from the Dock") }
    @objc func clearInk() { ink.handle(.clear(id: nil)) }

    @objc func openBar() {
        guard ready() else { return }
        if !agent.running, companion.isVisible { companion.hide() }
        if let draft = setup.takeDraft() { composer.show(prefilled: draft) }
        else { composer.show() }
    }
    @objc func stopTask() { confirm.finish(false); agent.stop("Stopped from the menu") }
    @objc func stopFromShortcut() { confirm.finish(false); agent.stop("Stop shortcut pressed") }
    @objc func openLogs() {
        try? FileManager.default.createDirectory(at: TaskLog.root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(TaskLog.root)
    }
    @objc func reviewInterrupted() {
        guard !agent.running, let text = interrupted.request, ready() else { return }
        let dialog = NSAlert()
        dialog.messageText = "Review interrupted request"
        dialog.informativeText = "Some actions may already have happened. Check before resubmitting. Only the original request will be restored."
        dialog.addButton(withTitle: "Edit Request")
        dialog.addButton(withTitle: "Cancel")
        dialog.addButton(withTitle: "Discard Reminder")
        switch dialog.runModal() {
        case .alertFirstButtonReturn:
            if !agent.running { composer.show(prefilled: text) }
        case .alertThirdButtonReturn:
            interrupted.clear()
            recoveryItem?.isHidden = true
        default: break
        }
    }

    @objc func reviewPermissions() {
        composer.dismiss()
        setup.show(review: true)
    }

    // MARK: ⌥⌘Space

    /// ⌥⌘Space toggles the composer; ⌘⇧. stops the task.
    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let which = id.id
            DispatchQueue.main.async {
                guard let app = NSApp.delegate as? AppDelegate else { return }
                if which == 2 { app.stopFromShortcut() } else { app.toggleBar() }
            }
            return noErr
        }, 1, &spec, nil, nil)
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(cmdKey | optionKey),
                            EventHotKeyID(signature: OSType(0x4F444956), id: 1), GetApplicationEventTarget(), 0, &hotKey)
        RegisterEventHotKey(UInt32(kVK_ANSI_Period), UInt32(cmdKey | shiftKey),
                            EventHotKeyID(signature: OSType(0x4F444956), id: 2), GetApplicationEventTarget(), 0, &stopHotKey)
    }

    // MARK: opendive:// URLs
    //
    // Any web page or app can open these, so by default they can only show the composer
    // (with a task filled in, which the user still has to send) or stop a task.
    // Scripting and tests opt in with: defaults write io.opendive.agent allowURLControl -bool YES
    //   opendive://run?task=…     start a task (default: prefill the composer instead)
    //   opendive://exec?lines=…   run command lines without a model
    //   opendive://steer?text=…   tell the running task something
    //   opendive://voice          start a voice session
    //   opendive://resume         continue the last stopped task
    //   opendive://snapshot       debug screenshot including OpenDive's overlays
    //   opendive://composer       show / hide the composer
    //   opendive://stop

    @objc func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let raw = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URLComponents(string: raw), url.scheme == "opendive" else { return }
        let value = { (name: String) in url.queryItems?.first { $0.name == name }?.value }
        let scripting = UserDefaults.standard.bool(forKey: "allowURLControl")
        switch url.host {
        case "composer": toggleBar(); return
        case "stop": confirm.finish(false); agent.stop("Stopped from the menu"); return
        case "run" where !scripting:
            if let t = value("task") { setup.prefill(t); openBar() }
            return
        default:
            guard scripting else { NSLog("OpenDive: ignored \(url.host ?? "") URL (allowURLControl is off)"); return }
        }
        guard ready(voice: url.host == "voice" || (url.host == "resume" && agent.lastWasVoice)) else { return }
        switch url.host {
        case "run": if let t = value("task") { agent.start(t) }
        case "exec": if let l = value("lines") { agent.exec(l) }
        case "voice": agent.startVoice()
        case "resume": agent.resume()
        case "steer": if let t = value("text") { agent.steer(t) }
        case "snapshot" where !agent.settings.shareStartingAppOnly && !agent.settings.shareStartingDisplayOnly: // debug: the screen including OpenDive's own overlays
            Task {
                let f = try? await ScreenCapture.capture(display: ScreenCapture.displayUnderPointer(), includeOwnWindows: true)
                await f?.prepareJPEG()
                try? f?.jpeg.write(to: TaskLog.root.appendingPathComponent("snapshot.jpg"))
            }
        default: break
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
