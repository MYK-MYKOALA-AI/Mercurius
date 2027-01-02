import SwiftUI
import CursusCore

struct StepEdge: Shape {
    func path(in r: CGRect) -> Path {
        let w = r.width, h = r.height
        var path = Path()
        let points: [(CGFloat,CGFloat)] = [(4,0),(w-4,0),(w-4,2),(w-2,2),(w-2,4),(w,4),
            (w,h-4),(w-2,h-4),(w-2,h-2),(w-4,h-2),(w-4,h),(4,h),(4,h-2),(2,h-2),
            (2,h-4),(0,h-4),(0,4),(2,4),(2,2),(4,2)]
        path.addLines(points.map { CGPoint(x: $0.0 + r.minX, y: $0.1 + r.minY) })
        path.closeSubpath()
        return path
    }
}

enum PopupSign {
    case ready, working, copied, warning, secure, silence, short, tick, live
    var rows: [String] {
        switch self {
        case .ready: ["..###..",".#...#.","#..#..#","#...#.#",".#...#.","..###.."]
        case .working: ["#######",".#...#.","..#.#..","..#.#..",".#...#.","#######"]
        case .copied: ["#####..","#...##.","#.....#","#.###.#","#.....#","#######"]
        case .warning: ["...#...","..#.#..","..#.#..",".#.#.#.",".#...#.","#######"]
        case .secure: ["..###..",".#...#.",".#...#.","#######","###.###","#######"]
        case .silence: ["#.###..",".#.#...","..##...",".#.#.#.","..###..",".#.#.#."]
        case .short: ["...#...","..###..",".#.#.#.","...#...","...#...","#######"]
        case .tick: ["......#",".....##","#...##.","##.##..",".###...","..#...."]
        case .live: []
        }
    }
}

struct PopupState: Equatable {
    var sign: PopupSign
    var label: String
    var words = ""
    var pending = ""
    var lastMinute = false
    var seconds: Int?
    var shortcut = "fn"
    var levels = Array(repeating: 0.0, count: 8)
    var koa = false
    var blink = false
    static let peekHeight: CGFloat = 28
    let peek: CGFloat = Self.peekHeight
    var dim: Double = 1
    var retryID: UUID?
    var prompt: VocabularySuggestion?
    var undoID: UUID?
    var interactive: Bool { retryID != nil || prompt != nil || undoID != nil }
    var correction: Correction?
    struct Correction: Equatable {
        let prefix, removed, replacement, suffix: String
        var elapsed: Double = 0
    }
    // The level meter, blink and opacity change pixels only. Text, including
    // animated deletions, can change wrapping and needs measurement.
    func needsLayout(after prior: Self) -> Bool {
        var comparable = prior
        comparable.levels = levels
        comparable.blink = blink
        comparable.dim = dim
        return comparable != self
    }
    var voiceLabel: String {
        guard let seconds else { return label }
        return "Hands-free, \(timer(seconds)). \(shortcut) Space to finish, Esc to cancel."
    }
    func timer(_ seconds: Int) -> String {
        seconds >= 540 ? "1 minute left" : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

struct PopupView: View {
    let state: PopupState
    var choose: (VocabularyInbox.Choice) -> Void = { _ in }
    var retry: () -> Void = {}
    var hideKoa: () -> Void = {}
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var opaque
    private var hasWords: Bool { !state.words.isEmpty || !state.pending.isEmpty || state.correction != nil }
    private var isLive: Bool { state.sign == .live }
    private var working: Bool { state.sign == .working }
    private var width: CGFloat? { isLive || working && hasWords || state.prompt != nil ? 360 : nil }

    var body: some View {
        VStack(spacing: 0) {
            if state.koa && isLive {
                HStack {
                    PixelKoa(mood: state.blink ? .blink : .listen)
                        .frame(width: 46, height: state.peek, alignment: .top)
                        .clipped().contentShape(Rectangle())
                        .contextMenu { Button("Hide Koa", action: hideKoa) }
                    Spacer()
                }.padding(.leading, 14)
            }
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    sign.accessibilityHidden(true)
                    if hasWords {
                        transcript.font(.system(size: 13.5)).lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(maxHeight: 54, alignment: .bottom).clipped()
                            .mask(GeometryReader { g in
                                LinearGradient(colors: [g.size.height >= 53 ? .black.opacity(0.55) : .black, .black],
                                               startPoint: .top, endPoint: .init(x: 0.5, y: 1.0/3.0))
                            }).opacity(state.dim)
                    } else if state.sign != .tick {
                        Text(state.label).fixedSize(horizontal: false, vertical: true)
                        if width != nil { Spacer(minLength: 0) }
                    }
                    if state.undoID != nil {
                        Button("Undo") { choose(.undo) }.controlSize(.small)
                    }
                    if state.retryID != nil {
                        Button("Try again", action: retry).buttonStyle(.bordered).controlSize(.small)
                    }
                }.padding(.horizontal, 13).padding(.vertical, state.retryID == nil ? 8 : 4).frame(minHeight: 34)
                    .accessibilityElement(children: state.interactive ? .contain : .combine)
                    .accessibilityLabel(state.voiceLabel)
                if let item = state.prompt {
                    Text("Everywhere also changes ordinary uses of this word.")
                        .font(.caption).foregroundStyle(Color.peach).padding(.horizontal, 10)
                    HStack {
                        if let app = item.app {
                            Button(app.name + " only") { choose(.here) }.lineLimit(1)
                        }
                        Button("Everywhere") { choose(.everywhere) }
                        Button("Skip") { choose(.skip) }
                    }.buttonStyle(.bordered).controlSize(.small).padding(8)
                }
                if state.lastMinute {
                    Text("1 minute left").font(.callout).foregroundStyle(Color.peach).padding(.bottom, 6)
                }
                if let seconds = state.seconds {
                    Divider()
                    HStack(spacing: 8) {
                        Text(state.timer(seconds)).monospacedDigit()
                        Spacer(minLength: 0)
                        Text("\(state.shortcut) Space to finish, Esc to cancel").foregroundStyle(Color.peach)
                    }.font(.system(size: 12)).padding(.horizontal, 13).padding(.vertical, 6)
                }
            }
            .frame(width: width).frame(maxWidth: 360)
            .background {
                StepEdge().fill(.ultraThinMaterial)
                    .overlay(StepEdge().fill(Color.espresso.opacity(opaque || contrast == .increased ? 1 : 0.9)))
                    .overlay(StepEdge().stroke(contrast == .increased ? Color.peach : Color(hex: 0x7A4634), lineWidth: 1))
            }
        }.fixedSize().shadow(color: .black.opacity(0.24), radius: 8, y: 5).font(.system(size: 13.5)).foregroundStyle(Color.cream).environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var sign: some View {
        if isLive || working {
            Rectangle().fill(isLive ? Color.live : .peach).frame(width: 9, height: 9)
                .shadow(color: isLive ? .live.opacity(0.7) : .clear, radius: 5)
        }
        if isLive {
            Canvas { context, _ in
                for (i, level) in state.levels.enumerated() {
                    let n = Int((min(max(level, 0), 1) * 2).rounded())
                    for j in -n...n {
                        let color: Color = j == 0 ? .cream : abs(j) == 1 ? .peach : .clay
                        context.fill(Path(CGRect(x: i*5, y: 8+j*4, width: 3, height: 3)), with: .color(color))
                    }
                }
            }.frame(width: 38, height: 18)
        } else {
            Canvas { context, _ in
                for (y, row) in state.sign.rows.enumerated() {
                    for (x, c) in row.enumerated() where c == "#" {
                        context.fill(Path(CGRect(x: x*2, y: y*2, width: 2, height: 2)),
                                     with: .color(state.sign == .tick ? .cream : .peach))
                    }
                }
            }.frame(width: 14, height: 12)
        }
    }

    private var transcript: Text {
        var value = AttributedString(state.words)
        if let c = state.correction {
            value = AttributedString(c.prefix)
            if c.elapsed < 0.32 {
                let fraction = min(1, max(0, (0.32-c.elapsed)/0.12))
                var old = AttributedString(String(c.removed.prefix(Int(ceil(Double(c.removed.count)*fraction)))))
                old.strikethroughStyle = .init(pattern: .solid, color: .peach)
                old.foregroundColor = Color.cream.opacity(min(0.8, (0.32-c.elapsed)/0.12))
                value += old
            } else {
                var new = AttributedString(c.replacement)
                new.backgroundColor = Color.clay.opacity(max(0, 1-(c.elapsed-0.32)/0.24))
                value += new
            }
            value += AttributedString(c.suffix)
        } else if !state.pending.isEmpty {
            if !state.words.isEmpty { value += AttributedString(" ") }
            var next = AttributedString(state.pending)
            next.foregroundColor = .peach
            value += next
        }
        return Text(value)
    }
}
