import SwiftUI

/// Animated central orb. Hue follows the state, pulse follows microphone level.
struct OrbView: View {
    let state: JarvisState
    let level: Float

    private var tint: Color {
        switch state {
        case .listening: return Color(red: 0.25, green: 0.85, blue: 1.0)
        case .transcribing, .thinking: return Color(red: 0.55, green: 0.45, blue: 1.0)
        case .tool: return Color(red: 1.0, green: 0.7, blue: 0.25)
        case .speaking: return Color(red: 0.3, green: 1.0, blue: 0.7)
        case .error: return Color(red: 1.0, green: 0.35, blue: 0.35)
        case .idle, .starting: return Color(red: 0.35, green: 0.6, blue: 1.0)
        }
    }

    private var busy: Bool {
        switch state { case .thinking, .tool, .transcribing, .speaking, .starting: return true; default: return false }
    }

    var body: some View {
        // Animate only while something is happening; when idle the orb is static (≈0% CPU).
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !(busy || state.isListening))) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let breathe = 0.5 + 0.5 * sin(t * (busy ? 3.2 : 1.1))
            let audio = Double(level)
            ZStack {
                Circle().fill(tint.opacity(0.18)).blur(radius: 18)
                    .scaleEffect(1.0 + 0.12 * breathe + 0.35 * audio)
                ForEach(0..<3) { i in
                    Circle()
                        .trim(from: 0, to: 0.62)
                        .stroke(tint.opacity(0.75 - Double(i) * 0.2), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.radians(t * (busy ? 1.6 : 0.35) * (i % 2 == 0 ? 1 : -1) + Double(i)))
                        .scaleEffect(0.72 + Double(i) * 0.12 + 0.06 * audio)
                }
                Circle()
                    .fill(RadialGradient(colors: [.white.opacity(0.95), tint, tint.opacity(0.2)],
                                         center: .center, startRadius: 2, endRadius: 46))
                    .scaleEffect(0.5 + 0.05 * breathe + 0.3 * audio)
                    .shadow(color: tint, radius: 18)
            }
        }
        .frame(width: 150, height: 150)
        .accessibilityLabel(state.label)
    }
}

struct PanelView: View {
    @ObservedObject var controller: Controller

    var body: some View {
        VStack(spacing: 10) {
            OrbView(state: controller.state, level: controller.level)
                .onTapGesture { controller.hotkeyPressed() }
                .padding(.top, 6)
            Label(controller.state == .idle ? "Pronto · \(controller.hint)" : controller.state.label,
                  systemImage: controller.state.symbol)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(controller.entries) { e in
                            EntryRow(entry: e).id(e.id)
                        }
                    }.padding(.horizontal, 4)
                }
                .onChange(of: controller.entries.count) { _, _ in
                    if let last = controller.entries.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 6) {
                TextField("Digite ou diga “\(controller.config.wakePhrase)”", text: $controller.typed)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { controller.submitTyped() }
                Button { controller.hotkeyPressed() } label: {
                    Image(systemName: controller.state.isListening ? "stop.circle.fill" : "mic.circle.fill").font(.title2)
                }
                .buttonStyle(.plain)
                .help("Falar (⌥⌘J)")
                Button { controller.toggleListening() } label: {
                    Image(systemName: controller.listeningEnabled ? "ear.fill" : "ear.trianglebadge.exclamationmark")
                        .font(.title3)
                        .foregroundStyle(controller.listeningEnabled ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(controller.listeningEnabled ? "Escuta contínua ligada (clique para desligar)" : "Escuta contínua desligada")
            }
        }
        .padding(14)
        .frame(width: 360, height: 520)
        .background(.ultraThinMaterial)
    }
}

struct EntryRow: View {
    let entry: Entry
    var body: some View {
        switch entry.kind {
        case .user:
            Text(entry.text).font(.system(size: 13)).padding(8)
                .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            Text(entry.text).font(.system(size: 13)).padding(8)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                .frame(maxWidth: .infinity, alignment: .leading)
        case .tool:
            Text(entry.text).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                .lineLimit(3)
        case .system:
            Text(entry.text).font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }
}
