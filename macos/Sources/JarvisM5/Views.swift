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

// MARK: - Shared animation helpers

/// Deterministic pseudo-random in [0, 1) for particle seeds.
@inline(__always) func hash01(_ i: Int, _ k: Double) -> Double {
    let v = sin(Double(i) * 12.9898 + k * 78.233) * 43758.5453
    return v - floor(v)
}

extension JarvisState {
    var isBusy: Bool {
        switch self { case .thinking, .tool, .transcribing, .speaking, .starting: return true; default: return false }
    }
}

/// Which JARVIS windows are on screen: hidden windows pause every animation (≈0% CPU).
@MainActor final class UIVisibility: ObservableObject {
    static let shared = UIVisibility()
    @Published var panel = false
    @Published var island = false
}

// MARK: - Ambient background (aurora + drifting particles)

/// Slow aurora blobs and rising light particles behind the glass. Runs at a low frame rate and brightens with the voice.
struct AmbientBackground: View {
    let tint: Color
    let level: Float
    var busy = false
    var running = true
    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            TimelineView(.animation(minimumInterval: busy ? 1 / 30 : 1 / 15, paused: !running)) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                let boost = Double(min(1, level * 1.5))
                ZStack {
                    // Aurora: big blurred color fields; only their offsets change, so the GPU just moves cached layers
                    let blobs: [(Color, Double, Double, Double, Double)] = [(tint, 0.13, 0.0, 0.50, 0.30), (Theme.violet, 0.09, 2.1, 0.42, 0.55),
                                                                            (Theme.cyan, 0.11, 4.2, 0.34, 0.80)]
                    ForEach(0..<3, id: \.self) { i in
                        let (col, sp, ph, rf, yb) = blobs[i]
                        let d = size.width * rf * 2
                        Circle().fill(col.opacity(0.24 + 0.12 * boost))
                            .frame(width: d, height: d)
                            .blur(radius: 46)
                            .position(x: size.width * (0.5 + 0.40 * sin(t * sp + ph)),
                                      y: size.height * (yb + 0.10 * cos(t * sp * 1.3 + ph * 0.7)))
                    }
                    // Particles rising like dust in a light beam
                    Canvas { g, size in
                        for i in 0..<48 {
                            let speed = 5 + hash01(i, 2) * 16 * (busy ? 1.8 : 1)
                            let h = size.height + 20
                            let y = h - (t * speed + hash01(i, 3) * h).truncatingRemainder(dividingBy: h) - 10
                            let x = hash01(i, 1) * size.width + sin(t * 0.4 + Double(i)) * 10
                            let twinkle = 0.5 + 0.5 * sin(t * (0.8 + hash01(i, 5) * 3) + Double(i))
                            let edge = min(1, min(y, size.height - y) / 80)
                            let alpha = max(0, twinkle * edge * (0.25 + 0.55 * boost + (busy ? 0.15 : 0)))
                            let r = 0.6 + hash01(i, 4) * 1.5
                            let col = i % 3 == 0 ? Color.white : tint
                            g.fill(Path(ellipseIn: CGRect(x: x - r * 2.5, y: y - r * 2.5, width: r * 5, height: r * 5)), with: .color(col.opacity(alpha * 0.15)))
                            g.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)), with: .color(col.opacity(alpha)))
                        }
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Glowing border whose light runs around the shape. The gradient is drawn once into a GPU layer and only rotated,
/// then masked by the outline, so each frame costs a transform instead of a redraw.
struct LiveBorder<S: InsettableShape>: View {
    let shape: S
    let tint: Color
    var busy = false
    var width: CGFloat = 1.3
    var running = true
    var body: some View {
        GeometryReader { geo in
            let side = hypot(geo.size.width, geo.size.height)
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !running)) { ctx in
                let deg = ctx.date.timeIntervalSinceReferenceDate * (busy ? 120 : 35)
                let light = AngularGradient(colors: [tint, Theme.violet.opacity(0.55), .white.opacity(0.10), .clear, .clear,
                                                     tint.opacity(0.45), .white.opacity(0.9), tint], center: .center)
                let spinning = Rectangle().fill(light).frame(width: side, height: side).drawingGroup()
                    .rotationEffect(.degrees(deg))
                    .frame(width: geo.size.width, height: geo.size.height)
                ZStack {
                    spinning.mask(shape.strokeBorder(lineWidth: width))
                    spinning.mask(shape.strokeBorder(lineWidth: width * 4).blur(radius: 6)).opacity(busy ? 0.75 : 0.4)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Orb

/// Holographic orb: glow, audio-reactive spectrum ring, rotating HUD rings, three tilted orbits with satellites,
/// listening ripples and a glowing core. Idle it breathes slowly at a low frame rate.
struct OrbView: View {
    let state: JarvisState
    let level: Float
    var size: CGFloat = 190
    var running = true

    var body: some View {
        let busy = state.isBusy, listening = state.isListening
        TimelineView(.animation(minimumInterval: busy || listening ? 1 / 45 : 1 / 20, paused: !running)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let tint = Theme.tint(state)
            let speed: Double = busy ? 1.0 : (listening ? 0.6 : 0.18)
            let breathe = 0.5 + 0.5 * sin(t * (busy ? 3.0 : 1.1))
            let audio = Double(min(1, level * 1.4))
            let f = Frame(t: t, tint: tint, speed: speed, breathe: breathe, audio: audio, busy: busy, listening: listening)
            Canvas { g, sz in
                let c = CGPoint(x: sz.width / 2, y: sz.height / 2)
                let r = min(sz.width, sz.height) / 2
                Self.drawGlow(g, c, r, f)
                Self.drawRipples(g, c, r, f)
                Self.drawSpectrum(g, c, r, f)
                Self.drawRings(g, c, r, f)
                Self.drawOrbits(g, c, r, f)
                Self.drawCore(g, c, r, f)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(state.label)
    }

    /// Values shared by every layer of one animation frame.
    private struct Frame {
        let t: Double, tint: Color, speed: Double, breathe: Double, audio: Double
        let busy: Bool, listening: Bool
    }

    private static func drawGlow(_ g: GraphicsContext, _ c: CGPoint, _ r: CGFloat, _ f: Frame) {
        let tint = f.tint, breathe = f.breathe, audio = f.audio
        // Outer glow
        let glowR = r * (0.80 + 0.10 * breathe + 0.18 * audio)
        g.fill(Path(ellipseIn: CGRect(x: c.x - glowR, y: c.y - glowR, width: glowR * 2, height: glowR * 2)),
               with: .radialGradient(Gradient(colors: [tint.opacity(0.45), tint.opacity(0.12), .clear]),
                                     center: c, startRadius: 0, endRadius: glowR))
    }

    private static func drawRipples(_ g: GraphicsContext, _ c: CGPoint, _ r: CGFloat, _ f: Frame) {
        let t = f.t, tint = f.tint, audio = f.audio, listening = f.listening
        // Listening ripples
        if listening {
            for k in 0..<3 {
                let ph = (t * 0.7 + Double(k) / 3).truncatingRemainder(dividingBy: 1)
                let rr = r * (0.55 + 0.45 * ph)
                g.stroke(Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)),
                         with: .color(tint.opacity((1 - ph) * (0.25 + 0.5 * audio))), lineWidth: 1.4)
            }
        }
    }

    private static func drawSpectrum(_ g: GraphicsContext, _ c: CGPoint, _ r: CGFloat, _ f: Frame) {
        let t = f.t, tint = f.tint, speed = f.speed, breathe = f.breathe, audio = f.audio, busy = f.busy
        // Spectrum ring
        let bars = 84
        for i in 0..<bars {
            let a = Double(i) / Double(bars) * 2 * .pi
            let wave = 0.5 + 0.5 * sin(a * 6 + t * 5 * speed) * cos(a * 3 - t * 3 * speed)
            let h = r * (0.03 + 0.17 * audio * wave + (busy ? 0.04 * wave : 0.012 * breathe))
            let inner = r * 0.60
            var p = Path()
            p.move(to: CGPoint(x: c.x + cos(a) * inner, y: c.y + sin(a) * inner))
            p.addLine(to: CGPoint(x: c.x + cos(a) * (inner + h), y: c.y + sin(a) * (inner + h)))
            g.stroke(p, with: .color(tint.opacity(0.30 + 0.55 * wave)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        }
    }

    private static func drawRings(_ g: GraphicsContext, _ c: CGPoint, _ r: CGFloat, _ f: Frame) {
        let t = f.t, tint = f.tint, speed = f.speed
        // HUD rings
        let rings: [(Double, Double, Double, Bool)] = [(0.92, 0.70, 1.0, false), (0.84, 0.35, -1.6, true),
                                                       (0.76, 0.55, 2.3, false), (0.50, 0.80, -0.9, true)]
        for (k, ring) in rings.enumerated() {
            let (frac, span, dir, dashed) = ring
            let rr = r * frac
            let start = Angle.radians(t * speed * dir * 0.6 + Double(k) * 1.7)
            var p = Path()
            p.addArc(center: c, radius: rr, startAngle: start, endAngle: start + .radians(2 * .pi * span), clockwise: false)
            let style = dashed ? StrokeStyle(lineWidth: 1.2, dash: [2, 5]) : StrokeStyle(lineWidth: 1.8, lineCap: .round)
            g.stroke(p, with: .linearGradient(Gradient(colors: [tint.opacity(0.95), Theme.violet.opacity(0.4), tint.opacity(0.05)]),
                                              startPoint: CGPoint(x: c.x - rr, y: c.y - rr),
                                              endPoint: CGPoint(x: c.x + rr, y: c.y + rr)), style: style)
        }
    }

    private static func drawOrbits(_ g: GraphicsContext, _ c: CGPoint, _ r: CGFloat, _ f: Frame) {
        let t = f.t, tint = f.tint, speed = f.speed, audio = f.audio
        // Tilted orbits with satellites (atom-like)
        for k in 0..<3 {
            let tilt = Double(k) * .pi / 3 + t * 0.05
            let rx = r * 0.98, ry = r * 0.30
            var orbit = Path(ellipseIn: CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2))
            orbit = orbit.applying(CGAffineTransform(rotationAngle: tilt)).applying(CGAffineTransform(translationX: c.x, y: c.y))
            g.stroke(orbit, with: .color(tint.opacity(0.10)), lineWidth: 0.7)
            let ang = t * speed * (1.6 + 0.4 * Double(k)) * 1.4 + Double(k) * 2
            let px = rx * cos(ang), py = ry * sin(ang)
            let sp = CGPoint(x: c.x + px * cos(tilt) - py * sin(tilt), y: c.y + px * sin(tilt) + py * cos(tilt))
            let sr = 2.2 + 1.5 * audio
            g.fill(Path(ellipseIn: CGRect(x: sp.x - sr * 3, y: sp.y - sr * 3, width: sr * 6, height: sr * 6)),
                   with: .radialGradient(Gradient(colors: [tint.opacity(0.6), .clear]), center: sp, startRadius: 0, endRadius: sr * 3))
            g.fill(Path(ellipseIn: CGRect(x: sp.x - sr, y: sp.y - sr, width: sr * 2, height: sr * 2)), with: .color(.white.opacity(0.9)))
        }
    }

    private static func drawCore(_ g: GraphicsContext, _ c: CGPoint, _ r: CGFloat, _ f: Frame) {
        let t = f.t, tint = f.tint, breathe = f.breathe, audio = f.audio
        // Core
        let coreR = r * (0.30 + 0.035 * breathe + 0.12 * audio)
        var core = g
        core.addFilter(.blur(radius: 2))
        core.fill(Path(ellipseIn: CGRect(x: c.x - coreR, y: c.y - coreR, width: coreR * 2, height: coreR * 2)),
                  with: .radialGradient(Gradient(colors: [.white, tint, tint.opacity(0.15)]),
                                        center: c, startRadius: 0, endRadius: coreR))
        // Swirl inside the core
        var swirl = Path()
        swirl.addArc(center: c, radius: coreR * 0.62, startAngle: .radians(t * 1.5), endAngle: .radians(t * 1.5 + 2.2), clockwise: false)
        g.stroke(swirl, with: .color(.white.opacity(0.45)), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
        let hl = CGRect(x: c.x - coreR * 0.55, y: c.y - coreR * 0.75, width: coreR * 0.7, height: coreR * 0.45)
        g.fill(Path(ellipseIn: hl), with: .color(.white.opacity(0.35)))
    }
}

/// Small orb for the island.
struct MiniOrb: View {
    let state: JarvisState
    let level: Float
    var running = true
    var body: some View {
        let active = state.isBusy || state.isListening
        TimelineView(.animation(minimumInterval: active ? 1 / 40 : 1 / 12, paused: !running)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let tint = Theme.tint(state)
            let audio = Double(min(1, level * 1.5))
            let breathe = 0.5 + 0.5 * sin(t * (active ? 3 : 1.2))
            Canvas { g, sz in
                let c = CGPoint(x: sz.width / 2, y: sz.height / 2), r = min(sz.width, sz.height) / 2
                let gr = r * (0.9 + 0.1 * breathe + 0.2 * audio)
                g.fill(Path(ellipseIn: CGRect(x: c.x - gr, y: c.y - gr, width: gr * 2, height: gr * 2)),
                       with: .radialGradient(Gradient(colors: [tint.opacity(0.55), .clear]), center: c, startRadius: 0, endRadius: gr))
                for k in 0..<2 {
                    var p = Path()
                    let s = t * (active ? 2.4 : 0.6) * (k == 0 ? 1 : -1.4) + Double(k)
                    p.addArc(center: c, radius: r * (k == 0 ? 0.82 : 0.66), startAngle: .radians(s), endAngle: .radians(s + 3.6), clockwise: false)
                    g.stroke(p, with: .color(tint.opacity(0.9 - 0.3 * Double(k))), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                }
                let cr = r * (0.36 + 0.05 * breathe + 0.15 * audio)
                g.fill(Path(ellipseIn: CGRect(x: c.x - cr, y: c.y - cr, width: cr * 2, height: cr * 2)),
                       with: .radialGradient(Gradient(colors: [.white, tint, tint.opacity(0.2)]), center: c, startRadius: 0, endRadius: cr))
            }
        }
    }
}

/// Five audio bars for the island.
struct LevelBars: View {
    let level: Float
    let tint: Color
    let active: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !active)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(0..<5, id: \.self) { i in
                    let w = 0.5 + 0.5 * sin(t * (6 + Double(i)) + Double(i) * 1.3)
                    let h = active ? 4 + 14 * (0.25 + Double(min(1, level * 1.6))) * w : 4
                    Capsule().fill(LinearGradient(colors: [tint, tint.opacity(0.4)], startPoint: .top, endPoint: .bottom))
                        .frame(width: 3, height: h)
                }
            }
            .frame(height: 20)
        }
    }
}

/// "…" bubble shown while JARVIS is thinking.
struct ThinkingBubble: View {
    let tint: Color
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { i in
                    let p = 0.5 + 0.5 * sin(t * 6 - Double(i) * 0.8)
                    Circle().fill(tint.opacity(0.4 + 0.6 * p)).frame(width: 6, height: 6)
                        .offset(y: -3 * p).shadow(color: tint.opacity(p), radius: 4)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            .glass(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }
}

/// Moving highlight band across a view while JARVIS works.
struct Shimmer: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        content.overlay {
            if on {
                TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in
                    let p = (ctx.date.timeIntervalSinceReferenceDate * 0.7).truncatingRemainder(dividingBy: 1)
                    GeometryReader { geo in
                        LinearGradient(colors: [.clear, .white.opacity(0.28), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: geo.size.width * 0.4)
                            .offset(x: -geo.size.width * 0.4 + p * geo.size.width * 1.4)
                    }
                }
                .allowsHitTesting(false)
                .mask(content)
            }
        }
    }
}

// MARK: - Panel

struct PanelView: View {
    @ObservedObject var controller: Controller
    @ObservedObject private var vis = UIVisibility.shared
    var onClose: () -> Void = {}
    var onMinimize: () -> Void = {}
    var onQuit: () -> Void = {}
    /// Snapshot rendering (ImageRenderer can't draw AppKit-backed views): stand-ins for blur, scroll view and text field.
    var snapshot = false
    @FocusState private var typing: Bool
    private let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)

    var body: some View {
        let tint = Theme.tint(controller.state)
        let busy = controller.state.isBusy
        let running = vis.panel || snapshot
        ZStack {
            // Glass body: desktop blur + dark tint + living aurora/particles that follow the state
            if snapshot { Color(red: 0.08, green: 0.1, blue: 0.16).opacity(0.72) } else { VisualEffect(material: .hudWindow) }
            LinearGradient(colors: [Color.black.opacity(0.38), Color(red: 0.02, green: 0.05, blue: 0.12).opacity(0.58)],
                           startPoint: .top, endPoint: .bottom)
            AmbientBackground(tint: tint, level: controller.level, busy: busy, running: running)
                .animation(.easeInOut(duration: 0.8), value: controller.state)
            RadialGradient(colors: [tint.opacity(0.25), .clear], center: .init(x: 0.5, y: 0.2), startRadius: 10, endRadius: 300)
                .animation(.easeInOut(duration: 0.6), value: controller.state)
            GridOverlay().opacity(0.05)

            VStack(spacing: 8) {
                header(tint)
                ZStack {
                    OrbView(state: controller.state, level: controller.level, running: running)
                        .onTapGesture { controller.hotkeyPressed() }
                    HUDTicks(tint: tint).frame(width: 236, height: 236).allowsHitTesting(false)
                }
                .frame(height: 200)
                StatusChip(text: controller.state == .idle ? "Pronto · \(controller.hint)" : controller.state.label,
                           symbol: controller.state.symbol, tint: tint, busy: busy)
                history(tint)
                inputBar(tint)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .clipShape(shape)
        .overlay(LiveBorder(shape: shape, tint: tint, busy: busy, running: running))
        .overlay(shape.strokeBorder(.white.opacity(0.05), lineWidth: 6).blur(radius: 4))
        .frame(width: 380, height: 620)
        .environment(\.colorScheme, .dark)
    }

    private func header(_ tint: Color) -> some View {
        HStack(spacing: 8) {
            Circle().fill(tint).frame(width: 7, height: 7).shadow(color: tint, radius: 5)
                .modifier(Pulse(running: vis.panel))
            Text("J·A·R·V·I·S")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .tracking(2.5)
                .lineLimit(1).fixedSize()
                .foregroundStyle(LinearGradient(colors: [.white, tint], startPoint: .leading, endPoint: .trailing))
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 0) {
                TimelineView(.everyMinute) { ctx in
                    Text(ctx.date, format: .dateTime.hour().minute())
                        .font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(.white.opacity(0.6))
                }
                Text("M5 · LOCAL").font(.system(size: 7.5, weight: .medium, design: .monospaced)).foregroundStyle(.white.opacity(0.35))
            }
            .lineLimit(1).fixedSize()
            HeaderButton(symbol: "capsule", help: "Minimizar para a island", action: onMinimize)
            HeaderButton(symbol: "xmark", help: "Esconder (Esc)", action: onClose)
            HeaderButton(symbol: "power", help: "Encerrar o JARVIS (⌘Q): para tudo e fecha o app", danger: true, action: onQuit)
        }
    }

    @ViewBuilder private func history(_ tint: Color) -> some View {
        if snapshot {
            VStack(alignment: .leading, spacing: 8) {
                Spacer(minLength: 0)
                ForEach(controller.entries.suffix(7)) { EntryRow(entry: $0) }
            }.frame(maxHeight: .infinity)
        } else { liveHistory(tint) }
    }

    private func liveHistory(_ tint: Color) -> some View {
        let thinking: Bool = { if case .thinking = controller.state { return true }; return controller.state == .transcribing }()
        return ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(controller.entries) { e in
                        EntryRow(entry: e).id(e.id)
                            .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity).combined(with: .scale(scale: 0.92, anchor: .bottom)),
                                                    removal: .opacity))
                    }
                    if thinking {
                        ThinkingBubble(tint: tint).id("thinking").transition(.scale(scale: 0.6, anchor: .bottomLeading).combined(with: .opacity))
                    }
                }
                .padding(.vertical, 6)
                .animation(.spring(response: 0.4, dampingFraction: 0.8), value: controller.entries.count)
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: thinking)
            }
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.06),
                                         .init(color: .black, location: 0.94), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .onChange(of: controller.entries.count) { _, _ in
                if let last = controller.entries.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
            .onChange(of: thinking) { _, on in if on { withAnimation { proxy.scrollTo("thinking", anchor: .bottom) } } }
        }
        .frame(maxHeight: .infinity)
    }

    private func inputBar(_ tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle").font(.system(size: 12)).foregroundStyle(tint)
                .symbolEffect(.pulse, isActive: controller.state.isBusy)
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

/// Small glass button in the panel header.
struct HeaderButton: View {
    let symbol: String
    let help: String
    var danger = false
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(danger ? Theme.red.opacity(hover ? 1 : 0.85) : .white.opacity(hover ? 1 : 0.7))
                .frame(width: 22, height: 22).glass(Circle(), tint: danger && hover ? Theme.red : .white)
                .scaleEffect(hover ? 1.12 : 1)
        }
        .buttonStyle(.plain).help(help)
        .onHover { h in withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) { hover = h } }
    }
}

/// Gentle opacity/scale pulse.
struct Pulse: ViewModifier {
    var running = true
    func body(content: Content) -> some View {
        TimelineView(.animation(minimumInterval: 1 / 15, paused: !running)) { ctx in
            let p = 0.5 + 0.5 * sin(ctx.date.timeIntervalSinceReferenceDate * 2.2)
            content.opacity(0.55 + 0.45 * p).scaleEffect(0.85 + 0.25 * p)
        }
    }
}

/// Static HUD tick marks and corner brackets around the orb.
struct HUDTicks: View {
    let tint: Color
    var body: some View {
        Canvas { g, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2), r = min(size.width, size.height) / 2
            for i in 0..<120 {
                let a = Double(i) / 120 * 2 * .pi
                let long = i % 10 == 0
                let r1 = r * (long ? 0.90 : 0.94), r2 = r * 0.98
                var p = Path()
                p.move(to: CGPoint(x: c.x + cos(a) * r1, y: c.y + sin(a) * r1))
                p.addLine(to: CGPoint(x: c.x + cos(a) * r2, y: c.y + sin(a) * r2))
                g.stroke(p, with: .color(tint.opacity(long ? 0.45 : 0.14)), lineWidth: long ? 1.2 : 0.7)
            }
        }
    }
}

struct StatusChip: View {
    let text: String
    let symbol: String
    let tint: Color
    var busy = false
    var body: some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(.white.opacity(0.88))
            .symbolEffect(.variableColor.iterative, isActive: busy)
            .lineLimit(1)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .glass(Capsule(), tint: tint)
            .modifier(Shimmer(on: busy))
            .shadow(color: tint.opacity(busy ? 0.5 : 0.2), radius: busy ? 10 : 4)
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

// MARK: - Island

/// Minimized JARVIS: a translucent capsule at the top of the screen with a live mini orb and the current state.
/// It widens to show what JARVIS is saying or doing, and expands back to the panel with a click.
struct IslandView: View {
    @ObservedObject var controller: Controller
    @ObservedObject private var vis = UIVisibility.shared
    var onExpand: () -> Void = {}
    var onTalk: () -> Void = {}
    var onQuit: () -> Void = {}
    var snapshot = false
    @State private var hover = false
    @State private var shown = false

    private var detail: String? {
        switch controller.state {
        case .speaking:
            guard let t = controller.entries.last(where: { $0.kind == .assistant })?.text, !t.isEmpty else { return nil }
            return t
        case .tool:
            return controller.entries.last(where: { $0.kind == .tool })?.text
        case .error(let e): return e
        default: return nil
        }
    }

    private var title: String {
        switch controller.state {
        case .idle: return controller.listeningEnabled ? "Diga “\(controller.config.wakePhrase)”" : "Pronto"
        case .thinking: return "Pensando…"
        default: return controller.state.label
        }
    }

    var body: some View {
        let tint = Theme.tint(controller.state)
        let busy = controller.state.isBusy
        let wide = detail != nil
        let shape = RoundedRectangle(cornerRadius: wide ? 24 : 22, style: .continuous)
        HStack(spacing: 10) {
            MiniOrb(state: controller.state, level: controller.level, running: vis.island || snapshot).frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("JARVIS").font(.system(size: 9.5, weight: .bold, design: .monospaced)).tracking(1.6)
                        .foregroundStyle(LinearGradient(colors: [.white, tint], startPoint: .leading, endPoint: .trailing))
                    Text(title).font(.system(size: 11.5, weight: .medium, design: .rounded)).foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1).contentTransition(.opacity)
                }
                if let d = detail {
                    Text(d).font(.system(size: 12)).foregroundStyle(.white.opacity(0.92)).lineLimit(2).truncationMode(.head)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            Spacer(minLength: 4)
            LevelBars(level: controller.level, tint: tint, active: (busy || controller.state.isListening) && vis.island)
            if hover {
                HStack(spacing: 6) {
                    IslandButton(symbol: controller.state.isListening ? "stop.fill" : "mic.fill", tint: tint, help: "Falar (⌥⌘J)", action: onTalk)
                    IslandButton(symbol: "arrow.up.left.and.arrow.down.right", tint: tint, help: "Abrir o painel", action: onExpand)
                    IslandButton(symbol: "power", tint: Theme.red, help: "Encerrar o JARVIS", action: onQuit)
                }
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.leading, 8).padding(.trailing, 12).padding(.vertical, 7)
        .frame(width: wide ? 420 : (hover ? 360 : 270), alignment: .leading)
        .background {
            ZStack {
                if snapshot { Color(red: 0.05, green: 0.07, blue: 0.12).opacity(0.85) } else { VisualEffect(material: .hudWindow) }
                LinearGradient(colors: [.black.opacity(0.55), Color(red: 0.02, green: 0.04, blue: 0.1).opacity(0.6)], startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [tint.opacity(busy ? 0.35 : 0.2), .clear], center: .leading, startRadius: 2, endRadius: 160)
            }
            .clipShape(shape)
        }
        .overlay(LiveBorder(shape: shape, tint: tint, busy: busy, width: 1, running: vis.island || snapshot))
        .shadow(color: tint.opacity(busy ? 0.55 : 0.3), radius: busy ? 16 : 10)
        .shadow(color: .black.opacity(0.4), radius: 8, y: 4)
        .contentShape(shape)
        .onTapGesture(perform: onExpand)
        .onHover { h in withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) { hover = h } }
        .scaleEffect(shown || snapshot ? 1 : 0.4, anchor: .top)
        .opacity(shown || snapshot ? 1 : 0)
        .animation(.spring(response: 0.45, dampingFraction: 0.78), value: wide)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: controller.state)
        .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.7)) { shown = true } }
        .frame(width: 460, height: 110, alignment: .top)
        .padding(.top, 6)
        .environment(\.colorScheme, .dark)
        .help("JARVIS — clique para abrir")
    }
}

struct IslandButton: View {
    let symbol: String
    let tint: Color
    let help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(hover ? Color.black : .white.opacity(0.9))
                .frame(width: 26, height: 26)
                .background(Circle().fill(hover ? tint : .white.opacity(0.12)))
                .shadow(color: hover ? tint : .clear, radius: 6)
        }
        .buttonStyle(.plain).help(help)
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
    }
}
