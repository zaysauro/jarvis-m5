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
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = Controller()
    var statusItem: NSStatusItem!
    var panel: FloatingPanel!
    var hotKey: HotKey?
    var listenItem: NSMenuItem?
    var sigterm: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateIcon(.starting)
        let menu = NSMenu()
        menu.addItem(withTitle: "Mostrar JARVIS", action: #selector(togglePanel), keyEquivalent: "")
        menu.addItem(withTitle: "Falar  (⌥⌘J)", action: #selector(talk), keyEquivalent: "")
        menu.addItem(withTitle: "Parar de falar", action: #selector(stopSpeaking), keyEquivalent: "")
        listenItem = menu.addItem(withTitle: "Escuta contínua (palavra de ativação)", action: #selector(toggleListening), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Conectar Gmail…", action: #selector(connectGmail), keyEquivalent: "")
        menu.addItem(withTitle: "Editar conexões MCP…", action: #selector(editMCP), keyEquivalent: "")
        menu.addItem(withTitle: "Abrir pasta de dados", action: #selector(openData), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Sair do JARVIS", action: #selector(quit), keyEquivalent: "q")
        for i in menu.items { i.target = self }
        statusItem.menu = menu

        panel = FloatingPanel(content: NSHostingView(rootView: PanelView(controller: controller, onClose: { [weak self] in self?.panel.orderOut(nil) })))
        controller.onStateChange = { [weak self] s in self?.updateIcon(s); self?.writeState(s) }
        writeState(.starting)

        // Local diagnostics: other processes on this Mac can ask for a panel snapshot.
        DistributedNotificationCenter.default().addObserver(forName: .init("com.jarvism5.snapshot"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveSnapshot() }
        }
        // Text request from Shortcuts / scripts on this Mac (same path as typing in the panel).
        DistributedNotificationCenter.default().addObserver(forName: .init("com.jarvism5.ask"), object: nil, queue: .main) { [weak self] n in
            let text = n.userInfo?["text"] as? String ?? ""
            MainActor.assumeIsolated { self?.showPanel(); self?.controller.typed = text; self?.controller.submitTyped() }
        }
        // Debug only (launch with JARVIS_DEBUG_INJECT=1): play a 16 kHz mono WAV into the pipeline as if spoken.
        if ProcessInfo.processInfo.environment["JARVIS_DEBUG_INJECT"] == "1" {
            DistributedNotificationCenter.default().addObserver(forName: .init("com.jarvism5.inject"), object: nil, queue: .main) { [weak self] n in
                let path = n.userInfo?["text"] as? String ?? ""
                MainActor.assumeIsolated { self?.controller.inject(path: path) }
            }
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
        term.setEventHandler { NSApp.terminate(nil) }
        term.resume()
        sigterm = term

        controller.boot()
        if ProcessInfo.processInfo.environment["JARVIS_HIDE_PANEL"] == nil { showPanel() }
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
                                  "panelVisible": panel?.isVisible ?? false, "hotkeyRegistered": hotKey != nil,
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
    }

    func showPanel() {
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
    @objc func talk() { showPanel(); controller.hotkeyPressed() }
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
    @objc func quit() { NSApp.terminate(nil) }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
