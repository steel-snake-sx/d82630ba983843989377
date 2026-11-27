import SwiftUI
import UIKit

enum UXColor {
    static let background = adaptive(dark: 0x09090D, light: 0xF3F2F7)
    static let surface = adaptive(dark: 0x18181F, light: 0xFFFFFF)
    static let line = adaptive(dark: 0x2D2D37, light: 0xE3E1E9)
    static let text = adaptive(dark: 0xF5F4F8, light: 0x191820)
    static let muted = adaptive(dark: 0xA1A0AD, light: 0x5E5B6B)
    static var accent: Color { UXAccent.current.ink }
    static var fill: Color { UXAccent.current.fill }

    static func adaptive(dark: UInt32, light: UInt32) -> Color {
        Color(uiColor: UIColor { rgb($0.userInterfaceStyle == .dark ? dark : light) })
    }

    static func rgb(_ value: UInt32) -> UIColor {
        UIColor(red: CGFloat(value >> 16 & 255) / 255,
                green: CGFloat(value >> 8 & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
    }
}

enum UXAccent: String, CaseIterable, Identifiable {
    static let key = "ux-accent-v1"
    case violet, blue, green, pink, orange
    var id: Self { self }

    static var current: Self { UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .violet }
    var title: String {
        switch self {
        case .violet: "Фиолетовый"
        case .blue: "Синий"
        case .green: "Зелёный"
        case .pink: "Розовый"
        case .orange: "Оранжевый"
        }
    }
    var ink: Color {
        switch self {
        case .violet: UXColor.adaptive(dark: 0xB09AFF, light: 0x6840BD)
        case .blue: UXColor.adaptive(dark: 0x94B0FF, light: 0x3458A9)
        case .green: UXColor.adaptive(dark: 0x7ED2B7, light: 0x226957)
        case .pink: UXColor.adaptive(dark: 0xFFA9CA, light: 0x96385E)
        case .orange: UXColor.adaptive(dark: 0xF5B684, light: 0x854B20)
        }
    }
    var fill: Color {
        switch self {
        case .violet: UXColor.adaptive(dark: 0x8055D9, light: 0x6840BD)
        case .blue: UXColor.adaptive(dark: 0x4469C5, light: 0x3458A9)
        case .green: UXColor.adaptive(dark: 0x287C69, light: 0x226957)
        case .pink: UXColor.adaptive(dark: 0xAD4B71, light: 0x96385E)
        case .orange: UXColor.adaptive(dark: 0xA56333, light: 0x854B20)
        }
    }
}

struct UXHeading: View {
    let title: String
    var subtitle: String? = nil
    @ScaledMetric(relativeTo: .largeTitle) private var size = 32.0

    init(_ title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: size, weight: .bold)).foregroundStyle(UXColor.text)
                .accessibilityAddTraits(.isHeader)
            if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(UXColor.muted) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct UXSectionTitle: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(.title3.weight(.bold)).foregroundStyle(UXColor.text)
            .accessibilityAddTraits(.isHeader)
    }
}

struct UXGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(UXColor.surface, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct UXRule: View {
    var body: some View {
        Rectangle().fill(UXColor.line).frame(height: 1 / 3).padding(.leading, 13)
            .accessibilityHidden(true)
    }
}

struct UXSettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title.uppercased()).font(.caption2.weight(.semibold))
                .tracking(0.8).foregroundStyle(UXColor.muted)
                .accessibilityAddTraits(.isHeader)
            UXGroup { content }
        }
    }
}

struct UXSettingsPage<Content: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder var content: Content

    init(_ title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        page(showsTitle: true)
    }

    func uxSubnavigation(_ title: String, back: String) -> some View {
        page(showsTitle: self.title != title).uxSubnavigation(title, back: back)
    }

    private func page(showsTitle: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if showsTitle {
                    UXHeading(title, subtitle: subtitle)
                } else if let subtitle {
                    Text(subtitle).font(.footnote).foregroundStyle(UXColor.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                content
            }
            .padding(.horizontal, 19)
            .padding(.top, 15)
            .padding(.bottom, 24)
        }
        .foregroundStyle(UXColor.text)
        .background(UXColor.background.ignoresSafeArea())
        .scrollDismissesKeyboard(.interactively)
    }
}

struct UXRowLabel: View {
    let title: String
    var subtitle: String? = nil
    var icon: String? = nil
    var iconColor = UXColor.accent
    var chevron = false

    var body: some View {
        HStack(spacing: 11) {
            if let icon {
                Image(systemName: icon)
                    .font(.subheadline)
                    .foregroundStyle(iconColor)
                    .frame(width: 30, height: 30)
                    .background(iconColor.opacity(0.19), in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(UXColor.text)
                if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(UXColor.muted) }
            }
            Spacer(minLength: 8)
            if chevron {
                Image(systemName: "chevron.right").font(.footnote.weight(.medium))
                    .foregroundStyle(UXColor.muted).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, subtitle == nil ? 8 : 11)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

struct UXBackBar: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let back: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            centered(showLabel: true, requireFullTitle: true)
            centered(showLabel: false, requireFullTitle: true)
            centered(showLabel: false, requireFullTitle: false)
        }
        .padding(.horizontal, 13)
        .frame(minHeight: 44)
        .background(UXColor.background)
        .overlay(alignment: .bottom) { Rectangle().fill(UXColor.line).frame(height: 1 / 3) }
    }

    private func centered(showLabel: Bool, requireFullTitle: Bool) -> some View {
        HStack(spacing: 3) {
            Button {
                dismiss()
            } label: {
                backLabel(showLabel).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Назад: \(back)")
            .accessibilityIdentifier("ux-navigation-back")

            Text(title)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(UXColor.text)
                .lineLimit(1)
                .fixedSize(horizontal: requireFullTitle, vertical: false)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("ux-navigation-title")

            backLabel(showLabel).hidden().accessibilityHidden(true)
        }
    }

    private func backLabel(_ showLabel: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "chevron.left").fontWeight(.semibold)
            if showLabel { Text(back).lineLimit(1).fixedSize() }
        }
        .font(.footnote)
        .foregroundStyle(UXColor.accent)
        .frame(minWidth: 44, minHeight: 44, alignment: .leading)
    }
}

extension View {
    func uxTabSurface() -> some View {
        toolbarBackground(UXColor.surface, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
    }

    func uxSettingInsets() -> some View {
        font(.subheadline)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 13)
            .padding(.vertical, 3)
    }

    func uxSubnavigation(_ title: String, back: String) -> some View {
        toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) { UXBackBar(title: title, back: back) }
            .background { UXInteractiveBack().allowsHitTesting(false).accessibilityHidden(true) }
    }
}
