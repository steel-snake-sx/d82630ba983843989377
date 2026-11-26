import SwiftUI

struct UXLibrarySectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        layout {
            UXSectionTitle(title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            trailing()
                .font(.footnote.weight(.semibold))
                .foregroundStyle(UXColor.accent)
        }
    }
}

struct UXLibrarySectionAction: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .multilineTextAlignment(.leading)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

struct UXLibraryRow<Leading: View>: View {
    let title: String
    let subtitle: String?
    let trailingSymbol: String?
    @ViewBuilder let leading: () -> Leading

    init(_ title: String, subtitle: String? = nil, trailingSymbol: String? = "chevron.right",
         @ViewBuilder leading: @escaping () -> Leading) {
        self.title = title
        self.subtitle = subtitle
        self.trailingSymbol = trailingSymbol
        self.leading = leading
    }

    var body: some View {
        HStack(spacing: 11) {
            leading()
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(UXColor.text)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(UXColor.muted)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let trailingSymbol {
                Image(systemName: trailingSymbol)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(UXColor.muted)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(minHeight: 54)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct UXLibraryEmpty: View {
    let title: String
    let subtitle: String?
    let symbol: String

    init(_ title: String, subtitle: String? = nil, symbol: String) {
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
    }

    var body: some View {
        VStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.title2)
                .accessibilityHidden(true)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(UXColor.text)
            if let subtitle {
                Text(subtitle).font(.footnote)
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(UXColor.muted)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 15)
        .padding(.vertical, 20)
        .accessibilityElement(children: .combine)
    }
}

struct UXLibraryIcon: View {
    let symbol: String
    var color: Color = UXColor.accent

    var body: some View {
        Image(systemName: symbol)
            .font(.subheadline)
            .foregroundStyle(color)
            .frame(width: 30, height: 30)
            .background(color.opacity(0.16), in: .rect(cornerRadius: 8))
            .accessibilityHidden(true)
    }
}

struct UXLibraryProgress: View {
    let fraction: Double
    var tint: Color = UXColor.accent
    var decorative = false

    private var clamped: Double { fraction.isFinite ? min(1, max(0, fraction)) : 0 }

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(UXColor.line)
                .overlay(alignment: .leading) {
                    Capsule().fill(tint).frame(width: geometry.size.width * clamped)
                }
        }
        .frame(height: 4)
        .accessibilityLabel("Прогресс")
        .accessibilityValue(clamped.formatted(.percent.precision(.fractionLength(0))))
        .accessibilityHidden(decorative)
    }
}

struct UXLibraryPage<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, content: content)
                .frame(maxWidth: 900)
                .padding(.horizontal, 19)
                .padding(.top, 23)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
        }
        .background(UXColor.background.ignoresSafeArea())
    }
}

func uxWatchTimestamp(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "0:00" }
    let total = Int(seconds)
    let hours = total / 3_600
    let minutes = total / 60 % 60
    let remainder = total % 60
    if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, remainder) }
    return String(format: "%d:%02d", minutes, remainder)
}
