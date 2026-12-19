import AppKit
import SwiftUI

// MARK: - Palette

enum Theme {
    static let cyan = Color(red: 0.30, green: 0.88, blue: 1.0)
    static let blue = Color(red: 0.25, green: 0.50, blue: 1.0)
    static let violet = Color(red: 0.62, green: 0.42, blue: 1.0)
    static let amber = Color(red: 1.0, green: 0.72, blue: 0.28)
    static let mint = Color(red: 0.32, green: 1.0, blue: 0.74)
    static let red = Color(red: 1.0, green: 0.36, blue: 0.40)

    static func tint(_ s: JarvisState) -> Color {
        switch s {
        case .listening: return cyan
        case .transcribing, .thinking: return violet
        case .tool: return amber
        case .speaking: return mint
        case .error: return red
        case .idle, .starting: return blue
        }
    }
}

// MARK: - Glass building blocks

/// Real behind-window blur (sees the desktop through the panel).
struct VisualEffect: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        v.isEmphasized = true
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) { v.material = material }
}

/// Liquid Glass on macOS 26+, frosted material before that.
struct GlassBackground<S: Shape>: ViewModifier {
    let shape: S
    var tint: Color = .white
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.tint(tint.opacity(0.08)), in: shape)
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }
    private func fallback(_ content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: shape)
            .overlay(shape.stroke(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.05)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8))
    }
}

extension View {
    func glass<S: Shape>(_ shape: S, tint: Color = .white) -> some View { modifier(GlassBackground(shape: shape, tint: tint)) }
}

// MARK: - Orb

/// Holographic orb: rotating HUD rings with tick marks, an audio-reactive spectrum ring and a glowing core.
/// It only animates while JARVIS is busy or listening; when idle it is a still image (≈0% CPU).
struct OrbView: View {
    let state: JarvisState
    let level: Float

    private var busy: Bool {
        switch state { case .thinking, .tool, .transcribing, .speaking, .starting: return true; default: return false }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 40, paused: !(busy || state.isListening))) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let tint = Theme.tint(state)
            let speed: Double = busy ? 1.0 : (state.isListening ? 0.6 : 0.15)
            let breathe = 0.5 + 0.5 * sin(t * (busy ? 3.0 : 1.2))
            let audio = Double(min(1, level * 1.4))
            Canvas { g, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                let r = min(size.width, size.height) / 2

                // Outer glow
                let glowR = r * (0.78 + 0.10 * breathe + 0.18 * audio)
                g.fill(Path(ellipseIn: CGRect(x: c.x - glowR, y: c.y - glowR, width: glowR * 2, height: glowR * 2)),
                       with: .radialGradient(Gradient(colors: [tint.opacity(0.45), tint.opacity(0.12), .clear]),
                                             center: c, startRadius: 0, endRadius: glowR))

                // Spectrum ring (reacts to the microphone / speech)
                let bars = 72
                for i in 0..<bars {
                    let a = Double(i) / Double(bars) * 2 * .pi
                    let wave = 0.5 + 0.5 * sin(a * 6 + t * 5 * speed) * cos(a * 3 - t * 3 * speed)
                    let h = r * (0.03 + 0.16 * audio * wave + (busy ? 0.035 * wave : 0))
                    let inner = r * 0.60
                    var p = Path()
                    p.move(to: CGPoint(x: c.x + cos(a) * inner, y: c.y + sin(a) * inner))
                    p.addLine(to: CGPoint(x: c.x + cos(a) * (inner + h), y: c.y + sin(a) * (inner + h)))
                    g.stroke(p, with: .color(tint.opacity(0.35 + 0.5 * wave)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                }

                // HUD rings: arcs, dashed tick rings, rotating in alternate directions
                let rings: [(Double, Double, Double, Bool)] = [(0.92, 0.70, 1.0, false), (0.84, 0.35, -1.6, true),
                                                                 (0.76, 0.55, 2.3, false), (0.50, 0.80, -0.9, true)]
                for (k, ring) in rings.enumerated() {
                    let (f, span, dir, dashed) = ring
                    let rr = r * f
                    let start = Angle.radians(t * speed * dir * 0.6 + Double(k) * 1.7)
                    var p = Path()
                    p.addArc(center: c, radius: rr, startAngle: start, endAngle: start + .radians(2 * .pi * span), clockwise: false)
                    let style = dashed ? StrokeStyle(lineWidth: 1.2, dash: [2, 5]) : StrokeStyle(lineWidth: 1.8, lineCap: .round)
                    g.stroke(p, with: .linearGradient(Gradient(colors: [tint.opacity(0.95), Theme.violet.opacity(0.4), tint.opacity(0.05)]),
                                                      startPoint: CGPoint(x: c.x - rr, y: c.y - rr),
                                                      endPoint: CGPoint(x: c.x + rr, y: c.y + rr)), style: style)
                }

                // Core
                let coreR = r * (0.30 + 0.03 * breathe + 0.12 * audio)
                var core = g
                core.addFilter(.blur(radius: 2))
                core.fill(Path(ellipseIn: CGRect(x: c.x - coreR, y: c.y - coreR, width: coreR * 2, height: coreR * 2)),
                          with: .radialGradient(Gradient(colors: [.white, tint, tint.opacity(0.15)]),
                                                center: c, startRadius: 0, endRadius: coreR))
                // Specular highlight
                let hl = CGRect(x: c.x - coreR * 0.55, y: c.y - coreR * 0.75, width: coreR * 0.7, height: coreR * 0.45)
                g.fill(Path(ellipseIn: hl), with: .color(.white.opacity(0.35)))
            }
        }
        .frame(width: 190, height: 190)
        .accessibilityLabel(state.label)
    }
}

// MARK: - Panel

struct PanelView: View {
    @ObservedObject var controller: Controller
    var onClose: () -> Void = {}
    /// Snapshot rendering (ImageRenderer can't draw AppKit-backed views): stand-ins for blur, scroll view and text field.
    var snapshot = false
    @FocusState private var typing: Bool
    private let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)

    var body: some View {
        let tint = Theme.tint(controller.state)
        ZStack {
            // Glass body: desktop blur + dark tint + soft color wash that follows the state
            if snapshot { Color(red: 0.08, green: 0.1, blue: 0.16).opacity(0.72) } else { VisualEffect(material: .hudWindow) }
            LinearGradient(colors: [Color.black.opacity(0.35), Color(red: 0.02, green: 0.05, blue: 0.12).opacity(0.55)],
                           startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [tint.opacity(0.28), .clear], center: .init(x: 0.5, y: 0.18), startRadius: 10, endRadius: 320)
                .animation(.easeInOut(duration: 0.6), value: controller.state)
            GridOverlay().opacity(0.06)

            VStack(spacing: 8) {
                header(tint)
                OrbView(state: controller.state, level: controller.level)
                    .onTapGesture { controller.hotkeyPressed() }
                StatusChip(text: controller.state == .idle ? "Pronto · \(controller.hint)" : controller.state.label,
                           symbol: controller.state.symbol, tint: tint)
                history
                inputBar(tint)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(AngularGradient(colors: [tint.opacity(0.9), Theme.violet.opacity(0.5), .white.opacity(0.15),
                                                        tint.opacity(0.6), tint.opacity(0.9)], center: .center), lineWidth: 1.2)
        )
        .overlay(shape.strokeBorder(.white.opacity(0.06), lineWidth: 6).blur(radius: 4))
        .frame(width: 380, height: 620)
        .environment(\.colorScheme, .dark)
    }

    private func header(_ tint: Color) -> some View {
        HStack {
            Circle().fill(tint).frame(width: 7, height: 7).shadow(color: tint, radius: 4)
            Text("J · A · R · V · I · S")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .tracking(2)
                .foregroundStyle(LinearGradient(colors: [.white, tint], startPoint: .leading, endPoint: .trailing))
            Spacer()
            Text("M5 · LOCAL").font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(.white.opacity(0.45))
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.7))
                    .frame(width: 22, height: 22).glass(Circle())
            }
            .buttonStyle(.plain).help("Esconder (Esc)")
        }
    }

    @ViewBuilder private var history: some View {
        if snapshot {
            VStack(alignment: .leading, spacing: 8) {
                Spacer(minLength: 0)
                ForEach(controller.entries.suffix(7)) { EntryRow(entry: $0) }
            }.frame(maxHeight: .infinity)
        } else { liveHistory }
    }

    private var liveHistory: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(controller.entries) { e in
                        EntryRow(entry: e).id(e.id)
                            .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
                    }
                }
                .padding(.vertical, 6)
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: controller.entries.count)
            }
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.06),
                                         .init(color: .black, location: 0.94), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .onChange(of: controller.entries.count) { _, _ in
                if let last = controller.entries.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func inputBar(_ tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle").font(.system(size: 12)).foregroundStyle(tint)
            if snapshot {
                Text("Digite ou diga “\(controller.config.wakePhrase)”").font(.system(size: 13)).foregroundStyle(.white.opacity(0.4))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField("", text: $controller.typed,
                          prompt: Text("Digite ou diga “\(controller.config.wakePhrase)”").foregroundStyle(.white.opacity(0.4)))
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($typing)
                    .onSubmit { controller.submitTyped() }
            }
            CircleButton(symbol: controller.state.isListening ? "stop.fill" : "mic.fill", tint: tint,
                         active: controller.state.isListening, help: "Falar (⌥⌘J)") { controller.hotkeyPressed() }
            CircleButton(symbol: controller.listeningEnabled ? "ear.fill" : "ear.trianglebadge.exclamationmark", tint: tint,
                         active: controller.listeningEnabled,
                         help: controller.listeningEnabled ? "Escuta contínua ligada" : "Escuta contínua desligada") {
                controller.toggleListening()
            }
        }
        .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 6)
        .glass(Capsule(), tint: tint)
        .overlay(Capsule().stroke(tint.opacity(typing ? 0.7 : 0), lineWidth: 1).shadow(color: tint, radius: typing ? 6 : 0))
        .animation(.easeOut(duration: 0.2), value: typing)
    }
}

struct StatusChip: View {
    let text: String
    let symbol: String
    let tint: Color
    var body: some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(.white.opacity(0.85))
            .lineLimit(1)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .glass(Capsule(), tint: tint)
            .contentTransition(.opacity)
            .animation(.easeInOut(duration: 0.25), value: text)
    }
}

struct CircleButton: View {
    let symbol: String
    let tint: Color
    let active: Bool
    let help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(active ? Color.black : .white.opacity(0.85))
                .frame(width: 32, height: 32)
                .background(Circle().fill(active ? tint : Color.white.opacity(hover ? 0.16 : 0.08)))
                .shadow(color: active ? tint.opacity(0.8) : .clear, radius: 8)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}

/// Faint HUD grid behind the content.
struct GridOverlay: View {
    var body: some View {
        Canvas { g, size in
            var p = Path()
            stride(from: 0.0, through: size.width, by: 22).forEach { x in p.move(to: .init(x: x, y: 0)); p.addLine(to: .init(x: x, y: size.height)) }
            stride(from: 0.0, through: size.height, by: 22).forEach { y in p.move(to: .init(x: 0, y: y)); p.addLine(to: .init(x: size.width, y: y)) }
            g.stroke(p, with: .color(.white), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
    }
}

struct EntryRow: View {
    let entry: Entry
    var body: some View {
        switch entry.kind {
        case .user:
            Text(entry.text)
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(LinearGradient(colors: [Theme.cyan.opacity(0.35), Theme.blue.opacity(0.25)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.cyan.opacity(0.35), lineWidth: 0.8))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 40)
        case .assistant:
            Text(entry.text)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.95))
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .glass(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 30)
        case .tool:
            HStack(spacing: 6) {
                Image(systemName: entry.text.hasPrefix("✗") ? "xmark.octagon" : "bolt.fill")
                    .foregroundStyle(entry.text.hasPrefix("✗") ? Theme.red : Theme.amber)
                Text(entry.text).lineLimit(2)
            }
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.white.opacity(0.6))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Theme.amber.opacity(0.08), in: Capsule())
        case .system:
            Text(entry.text).font(.system(size: 10, design: .monospaced)).foregroundStyle(.white.opacity(0.38)).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}
