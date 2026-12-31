import SwiftUI

/// The look of the Vibe apps: black, one red, and a slow glow at the top.
extension Color {
    static let vibe = Color(red: 1, green: 0.16, blue: 0.27)
    static let vibeDeep = Color(red: 0.68, green: 0.03, blue: 0.13)
}

struct Aurora: View {
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.scenePhase) private var phase

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 24, paused: still || phase != .active)) { c in
            let t = still ? 0 : c.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 10_000)
            let a = Float(sin(t * 0.31)) * 0.16, b = Float(cos(t * 0.23)) * 0.13, g = Float(sin(t * 0.17)) * 0.1
            MeshGradient(width: 3, height: 3, points: [
                [0, 0], [0.5 + a, 0], [1, 0], [0, 0.42 + b], [0.5 + b, 0.36 + a], [1, 0.5 + g], [0, 1], [0.5, 1], [1, 1],
            ], colors: [
                .vibeDeep.opacity(0.75), .vibe.opacity(0.5), .vibeDeep.opacity(0.35),
                .vibeDeep.opacity(0.22), .vibeDeep.opacity(0.42), .vibe.opacity(0.2),
                .black, .black, .black,
            ])
        }
        .opacity(0.45)
        .frame(height: 400)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.black)
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}
