import AppKit
import JarvisCore
import SwiftUI

/// Floating, non-activating panel that can appear over any app.
final class FloatingPanel: NSPanel {
    init(content: NSView) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 380, height: 620),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        // Fully transparent window: the SwiftUI view draws its own rounded glass body.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        contentView = content
        content.wantsLayer = true
        content.layer?.backgroundColor = .clear
    }
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }   // Esc hides the panel
    /// ⌘Q in the panel quits JARVIS (the panel never makes the app active, so the menu shortcut alone would not reach it).
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        if e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, e.charactersIgnoringModifiers == "q" {
            (NSApp.delegate as? AppDelegate)?.quit(); return true
        }
        return super.performKeyEquivalent(with: e)
    }
}

/// Window for the island: transparent, above normal windows, never takes keyboard focus.
final class IslandPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 460, height: 116),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }
    override var canBecomeKey: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = Controller()
    var statusItem: NSStatusItem!
    var panel: FloatingPanel!
    let island = IslandPanel()
    /// Minimized to the island (remembered across launches).
    var islandMode = UserDefaults.standard.bool(forKey: "islandMode") {
        didSet { UserDefaults.standard.set(islandMode, forKey: "islandMode"); islandItem?.state = islandMode ? .on : .off }
    }
    var islandItem: NSMenuItem?
    var panelOrigin: NSPoint?
    var hotKey: HotKey?
    var listenItem: NSMenuItem?
    var sigterm: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateIcon(.starting)
        let menu = NSMenu()
        menu.addItem(withTitle: "Mostrar JARVIS", action: #selector(togglePanel), keyEquivalent: "")
        islandItem = menu.addItem(withTitle: "Minimizar para a island", action: #selector(toggleIsland), keyEquivalent: "")
        menu.addItem(withTitle: "Falar  (⌥⌘J)", action: #selector(talk), keyEquivalent: "")
        menu.addItem(withTitle: "Parar de falar", action: #selector(stopSpeaking), keyEquivalent: "")
        listenItem = menu.addItem(withTitle: "Escuta contínua (palavra de ativação)", action: #selector(toggleListening), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Briefing do dia agora", action: #selector(briefingNow), keyEquivalent: "")
        menu.addItem(withTitle: "Conectar Gmail…", action: #selector(connectGmail), keyEquivalent: "")
        menu.addItem(withTitle: "Editar conexões MCP…", action: #selector(editMCP), keyEquivalent: "")
        menu.addItem(withTitle: "Abrir pasta de dados", action: #selector(openData), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Encerrar o JARVIS (para tudo)", action: #selector(quit), keyEquivalent: "q")
        for i in menu.items { i.target = self }
        statusItem.menu = menu

        panel = FloatingPanel(content: NSHostingView(rootView: PanelView(controller: controller,
            onClose: { [weak self] in self?.panel.orderOut(nil) },
            onMinimize: { [weak self] in self?.minimizeToIsland() },
            onQuit: { [weak self] in self?.quit() })))
        islandItem?.state = islandMode ? .on : .off
        controller.onStateChange = { [weak self] s in self?.updateIcon(s); self?.writeState(s) }
        // Pause all animations of a window that is not on screen.
        for (w, isPanel) in [(panel as NSWindow, true), (island as NSWindow, false)] {
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { n in
                guard let w = n.object as? NSWindow else { return }
                let on = w.isVisible && w.occlusionState.contains(.visible)
                MainActor.assumeIsolated { if isPanel { UIVisibility.shared.panel = on } else { UIVisibility.shared.island = on } }
            }
        }
        writeState(.starting)

        // Local diagnostics: other processes on this Mac can ask for a panel snapshot.
        DistributedNotificationCenter.default().addObserver(forName: .init("com.jarvism5.snapshot"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveSnapshot() }
        }
        // Text request from Shortcuts / scripts on this Mac (same path as typing in the panel).
        DistributedNotificationCenter.default().addObserver(forName: .init("com.jarvism5.ask"), object: nil, queue: .main) { [weak self] n in
            let text = n.userInfo?["text"] as? String ?? ""
            MainActor.assumeIsolated { if self?.islandMode != true { self?.showPanel() }; self?.controller.typed = text; self?.controller.submitTyped() }
        }
        // Debug only (launch with JARVIS_DEBUG_INJECT=1): play a 16 kHz mono WAV into the pipeline as if spoken.
        if ProcessInfo.processInfo.environment["JARVIS_DEBUG_INJECT"] == "1" {
            DistributedNotificationCenter.default().addObserver(forName: .init("com.jarvism5.inject"), object: nil, queue: .main) { [weak self] n in
                let path = n.userInfo?["text"] as? String ?? ""
                MainActor.assumeIsolated { self?.controller.inject(path: path) }
            }
        }
        // Local diagnostics / Shortcuts: "on" minimizes to the island, "off" expands the panel.
        DistributedNotificationCenter.default().addObserver(forName: .init("com.jarvism5.island"), object: nil, queue: .main) { [weak self] n in
            let on = (n.userInfo?["text"] as? String ?? "on") == "on"
            MainActor.assumeIsolated { on ? self?.minimizeToIsland() : self?.expandFromIsland() }
        }
        // Same action as the hotkey, for Shortcuts / scripts on this Mac.
        DistributedNotificationCenter.default().addObserver(forName: .init("com.jarvism5.talk"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.talk() }
        }

        hotKey = HotKey { [weak self] in self?.talk() }
        if hotKey == nil { NSLog("JARVIS: could not register ⌥⌘J") }

        // Quit cleanly on SIGTERM (e.g. `pkill`), so child processes are stopped.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in self?.quit() }
        term.resume()
        sigterm = term

        // First use of the day after the Mac wakes also gets the briefing.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.controller.maybeBriefing() } }
        }
        controller.boot()
        if islandMode { showIsland() }
        else if ProcessInfo.processInfo.environment["JARVIS_HIDE_PANEL"] == nil { showPanel() }
    }

    func applicationWillTerminate(_ n: Notification) { controller.shutdown() }

    func updateIcon(_ s: JarvisState) {
        listenItem?.state = controller.listeningEnabled ? .on : .off
        let img = NSImage(systemSymbolName: s.symbol, accessibilityDescription: "JARVIS: \(s.label)")
        img?.isTemplate = true
        statusItem.button?.image = img
        statusItem.button?.toolTip = "JARVIS — \(s.label)"
    }

    /// Current operational state for scripts and diagnostics (~/Library/Application Support/JarvisM5/state.json).
    func writeState(_ s: JarvisState) {
        let obj: [String: Any] = ["state": s == .idle ? "Pronto · \(controller.hint)" : s.label, "symbol": s.symbol,
                                  "listeningEnabled": controller.listeningEnabled, "lastWake": controller.wakeInfo,
                                  "timings": controller.lastTimings.mapValues { (($0 * 100).rounded() / 100) }, "pid": ProcessInfo.processInfo.processIdentifier,
                                  "panelVisible": panel?.isVisible ?? false, "islandVisible": island.isVisible, "hotkeyRegistered": hotKey != nil,
                                  "entries": controller.entries.suffix(12).map { e -> String in
                                      switch e.kind { case .user: return "user: " + e.text; case .assistant: return "jarvis: " + e.text
                                      case .tool: return "tool: " + e.text; case .system: return "system: " + e.text } },
                                  "updated": ISO8601DateFormatter().string(from: Date())]
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: JarvisPaths.supportDirectory.appendingPathComponent("state.json"))
        }
    }

    /// Renders the panel's own view to PNG (no Screen Recording permission needed).
    func saveSnapshot() {
        // SwiftUI render of the panel over a sample wallpaper (the live window's behind-window blur can't be captured
        // without Screen Recording permission, so the backdrop stands in for the desktop).
        let view = ZStack {
            LinearGradient(colors: [Color(red: 0.05, green: 0.1, blue: 0.25), Color(red: 0.35, green: 0.12, blue: 0.4),
                                    Color(red: 0.9, green: 0.45, blue: 0.3)], startPoint: .topLeading, endPoint: .bottomTrailing)
            PanelView(controller: controller, snapshot: true).padding(30)
        }.frame(width: 440, height: 680)
        let r = ImageRenderer(content: view)
        r.scale = 2
        if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
            try? rep.representation(using: .png, properties: [:])?.write(to: JarvisPaths.supportDirectory.appendingPathComponent("panel.png"))
        }
        let islandView = ZStack(alignment: .top) {
            LinearGradient(colors: [Color(red: 0.05, green: 0.1, blue: 0.25), Color(red: 0.35, green: 0.12, blue: 0.4)],
                           startPoint: .leading, endPoint: .trailing)
            Rectangle().fill(.black.opacity(0.85)).frame(height: 24)   // stand-in for the menu bar
            IslandView(controller: controller, snapshot: true).padding(.top, 24)
        }.frame(width: 520, height: 150)
        let ri = ImageRenderer(content: islandView)
        ri.scale = 2
        if let img = ri.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
            try? rep.representation(using: .png, properties: [:])?.write(to: JarvisPaths.supportDirectory.appendingPathComponent("island.png"))
        }
    }

    // MARK: Island

    /// Top center of the screen, just under the menu bar (and the notch).
    func islandFrame(_ screen: NSScreen) -> NSRect {
        let f = screen.frame, v = screen.visibleFrame
        return NSRect(x: f.midX - 230, y: v.maxY - 116, width: 460, height: 116)
    }

    func showIsland() {
        guard let screen = NSScreen.main else { return }
        // A fresh hosting view replays the entrance animation each time.
        island.contentView = NSHostingView(rootView: IslandView(controller: controller,
            onExpand: { [weak self] in self?.expandFromIsland() },
            onTalk: { [weak self] in self?.controller.hotkeyPressed() },
            onQuit: { [weak self] in self?.quit() }))
        island.contentView?.wantsLayer = true
        island.contentView?.layer?.backgroundColor = .clear
        island.setFrame(islandFrame(screen), display: true)
        island.orderFrontRegardless()
        writeState(controller.state)
    }

    /// Panel shrinks toward the top of the screen and fades; the island pops in.
    func minimizeToIsland() {
        islandMode = true
        guard panel.isVisible, let screen = panel.screen ?? NSScreen.main else { showIsland(); return }
        panelOrigin = panel.frame.origin
        let target = NSPoint(x: screen.frame.midX - panel.frame.width / 2, y: screen.visibleFrame.maxY - panel.frame.height * 0.35)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrameOrigin(target)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
                if let o = self.panelOrigin { self.panel.setFrameOrigin(o) }
                self.showIsland()
            }
        })
    }

    /// The island disappears and the panel slides down from it.
    func expandFromIsland() {
        islandMode = false
        island.orderOut(nil)
        guard let screen = NSScreen.main else { showPanel(); return }
        let f = screen.visibleFrame
        let dest = panelOrigin ?? NSPoint(x: f.maxX - 400, y: f.maxY - 640)
        panel.setFrameOrigin(NSPoint(x: screen.frame.midX - panel.frame.width / 2, y: f.maxY - panel.frame.height * 0.35))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.makeKey()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.34
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            panel.animator().setFrameOrigin(dest)
            panel.animator().alphaValue = 1
        }
        writeState(controller.state)
    }

    @objc func briefingNow() { if !islandMode { showPanel() }; controller.maybeBriefing(force: true) }

    @objc func toggleIsland() { islandMode ? expandFromIsland() : minimizeToIsland() }

    func showPanel() {
        controller.maybeBriefing()
        if islandMode { expandFromIsland(); return }
        if !panel.isVisible {
            if let screen = NSScreen.main {
                let f = screen.visibleFrame
                panel.setFrameOrigin(NSPoint(x: f.maxX - 400, y: f.maxY - 640))
            }
        }
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    /// Clicking the Dock icon (or opening the app again) shows the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel(); return true
    }

    @objc func togglePanel() { panel.isVisible ? panel.orderOut(nil) : showPanel() }
    /// In island mode the hotkey keeps JARVIS small: the island shows listening and the reply.
    @objc func talk() { if !islandMode { showPanel() } else if !island.isVisible { showIsland() }; controller.hotkeyPressed() }
    @objc func stopSpeaking() { controller.stopSpeaking() }
    @objc func toggleListening() { controller.toggleListening() }

    @objc func editMCP() {
        MCPConfigFile.writeExampleIfMissing()
        NSWorkspace.shared.open(MCPConfigFile.url)
    }

    /// Asks for the Gmail address and a Google *app password* (typed by the user, stored in the Keychain).
    @objc func connectGmail() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Conectar Gmail (somente leitura)"
        alert.informativeText = """
        O JARVIS lê e resume seus e-mails pelo IMAP, sem marcar nada como lido e sem enviar, mover ou apagar.
        Use uma senha de app do Google (myaccount.google.com/apppasswords; requer verificação em duas etapas), não a senha da conta.
        A senha fica no Porta-chaves do macOS e nunca é enviada ao modelo.
        """
        let box = NSStackView(frame: NSRect(x: 0, y: 0, width: 300, height: 54))
        box.orientation = .vertical; box.spacing = 6
        let address = NSTextField(string: JarvisConfig.load().gmailAddress)
        address.placeholderString = "voce@gmail.com"
        let password = NSSecureTextField(string: "")
        password.placeholderString = "senha de app (16 letras)"
        [address, password].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; box.addArrangedSubview($0)
            $0.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        alert.accessoryView = box
        alert.addButton(withTitle: "Conectar")
        alert.addButton(withTitle: "Abrir página de senhas de app")
        alert.addButton(withTitle: "Cancelar")
        alert.window.initialFirstResponder = address
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            guard !address.stringValue.isEmpty, !password.stringValue.isEmpty else { return }
            _ = Gmail.connect(address: address.stringValue, appPassword: password.stringValue)
            Task {
                let r = await EmailListTool().run(["limit": "1", "unread_only": false])
                await MainActor.run {
                    let ok = NSAlert()
                    ok.messageText = r.ok ? "Gmail conectado ✓" : "Não foi possível conectar"
                    ok.informativeText = r.ok ? "Experimente: “Jarvis, resuma meus e-mails não lidos.”" : r.output
                    ok.runModal()
                }
            }
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(URL(string: "https://myaccount.google.com/apppasswords")!)
        default: break
        }
    }
    @objc func openData() { NSWorkspace.shared.open(JarvisPaths.supportDirectory) }
    /// Kill switch: stops speech and listening, closes every helper process and quits — even if a dialog is open
    /// or something is stuck (hard exit after 3 s).
    @objc func quit() {
        controller.stopSpeaking()
        panel.orderOut(nil); island.orderOut(nil)
        if NSApp.modalWindow != nil { NSApp.abortModal() }
        controller.shutdown()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { exit(0) }
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { .terminateNow }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
