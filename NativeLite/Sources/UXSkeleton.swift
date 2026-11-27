import SwiftUI

struct UXSkeletonBlock: View {
    var radius: CGFloat = 6

    var body: some View {
        RoundedRectangle(cornerRadius: radius).fill(UXColor.muted.opacity(0.17))
    }
}

struct UXSkeleton<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        content
            .overlay {
                if !reduceMotion && scenePhase == .active {
                    TimelineView(.animation(minimumInterval: 1 / 15)) { context in
                        let phase = context.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: 2.4) / 2.4
                        GeometryReader { geometry in
                            let width = geometry.size.width
                            LinearGradient(colors: [.clear, UXColor.muted.opacity(0.16), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: width * 0.6)
                                .offset(x: width * (1.6 * phase - 0.6))
                        }
                    }
                    .mask { content }
                    .allowsHitTesting(false)
                }
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }
}
