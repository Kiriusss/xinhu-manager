import AppKit
import SwiftUI

enum FoxStyle {
    // Warm vermilion for selection, lunar gold for the secondary trace.
    private static func tone(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                           green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }
    static let accent = tone(0xB22C39, 0xFF827C)
    static let gold = tone(0x91610D, 0xEBBF74)
    static let hairline = Color.primary.opacity(0.105)
}

enum PanelDestination: Equatable {
    case processes(ResourceOrder)
    case layout
    case shortcut(Int)
}

struct FoxRule: View {
    var body: some View { Rectangle().fill(FoxStyle.hairline).frame(height: 1) }
}

struct FoxControl: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle())
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.45 : 1)
    }
}

// Keep glyphs on the panel's normal label color. Only the background
// uses glass, which can adapt independently of the icon and text.
struct GlassAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .padding(.horizontal, 12).frame(minWidth: 42, minHeight: 32)
            .contentShape(Capsule())
            .background { Color.clear.glassEffect(.regular.interactive(), in: .capsule) }
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.65 : 1)
    }
}

struct SectionLine: View {
    let title: String
    var note = ""
    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 0)
            Text(note).font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.85)
        }
    }
}

// The underline keeps the active page obvious with or without color.
struct PageRail: View {
    let items: [String]
    let active: Int
    var compact = false
    let choose: (Int) -> Void
    @State private var hovered: Int?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { index in
                let selected = index == active
                Button { choose(index) } label: {
                    Text(items[index])
                        .font(.system(size: compact ? 12 : 13.5, weight: selected ? .semibold : .medium))
                        .lineLimit(1).minimumScaleFactor(0.9)
                        .foregroundStyle(selected ? FoxStyle.accent : (hovered == index ? Color.primary : .secondary))
                        .frame(minWidth: items[index] == "CC Switch" ? (compact ? 65 : 79) : 0,
                               maxWidth: .infinity, minHeight: compact ? 27 : 33)
                        .padding(.bottom, 3)
                        .overlay(alignment: .bottom) {
                            if selected {
                                HStack(spacing: 2) {
                                    Capsule().frame(width: 12, height: 1.5)
                                    Rectangle().frame(width: 4, height: 4).rotationEffect(.degrees(45))
                                    Capsule().frame(width: 12, height: 1.5)
                                }.foregroundStyle(FoxStyle.accent).offset(y: 1)
                            }
                        }
                }
                .buttonStyle(FoxControl()).onHover { yes in hovered = yes ? index : nil }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.background(alignment: .bottom) { FoxRule() }
    }
}
