import SwiftUI

/// Shared colors and metrics, modeled on ChatGPT's dark theme: one canvas, hairline borders, a white pill for the
/// primary action and outlines for the rest. No gradients, glow or hue.
///
/// Window main areas are frosted glass (`WindowBackground`) with no cards on it: groups are rows separated by hairlines
/// (`DividedStack`, `GlassFormStyle`), and only fields and chips keep a shape, in a translucent `fill` so the glass
/// shows through. Opaque cards on the glass read as holes in it.
///
/// OpenAI publishes no design tokens; the values are read by eye (third-party write-ups put the canvas near #212121
/// and the sidebar near #171717). Treat them as approximations to tune.
public enum Theme {
    /// Main background.
    public static let canvas = Color(hex: 0x212121)
    /// Sidebar background, one step darker than `canvas`.
    public static let sidebar = Color(hex: 0x171717)
    /// Raised elements on an opaque background: the notch's boxes and the sidebar's hover state.
    public static let surface = Color(hex: 0x2F2F2F)
    /// Hover, pressed and selected states, one step above `surface`.
    public static let surfaceRaised = Color(hex: 0x3C3C3C)
    /// Fields and chips on the glass (the composer, search and text fields, tags): translucent white.
    public static let fill = Color.white.opacity(0.09)
    /// Selected or "off" states on the glass, one step above `fill`: a switch's track, a picked segment, a badge.
    public static let fillStrong = Color.white.opacity(0.16)
    public static let border = Color.white.opacity(0.10)
    public static let borderStrong = Color.white.opacity(0.22)
    public static let text = Color(hex: 0xECECEC)
    public static let secondary = Color(hex: 0xB4B4B4)
    public static let tertiary = Color(hex: 0x8E8E8E)
    /// Status colors. Deliberately identical: status is conveyed by icon and wording, not color.
    public static let good = Color(hex: 0xECECEC)
    public static let warn = Color(hex: 0xECECEC)
    /// Card corner radius; the composer and buttons are capsules.
    public static let radius: CGFloat = 16
}

/// The flat canvas background for windows.
public struct AppBackground: View {
    public init() {}
    public var body: some View { Theme.canvas.ignoresSafeArea() }
}

/// A behind-window blur for a window's main area. Uses the dark `underWindowBackground` material (lighter ones turn
/// pale gray over a bright desktop and wash out white text) and stays active when the window is inactive.
/// `ImageRenderer` cannot draw it, so still renders use `AppBackground`.
public struct FrostedGlass: NSViewRepresentable {
    public init() {}
    public func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.blendingMode = .behindWindow
        v.material = .underWindowBackground
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }
    public func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// A window's main-area background: `FrostedGlass` in the live app, the flat `AppBackground` under `stillMotion`
/// (previews and tests), since `ImageRenderer` cannot draw the glass. Every window uses it, so they all match Home.
public struct WindowBackground: View {
    @Environment(\.stillMotion) private var still
    public init() {}
    public var body: some View {
        if still { AppBackground() } else { FrostedGlass().ignoresSafeArea() }
    }
}

/// Rows separated by hairlines, with nothing behind them: how a group is drawn on the glass. Each direct child (each
/// element of a `ForEach` included) is a row.
public struct DividedStack<Content: View>: View {
    var content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }
    public var body: some View {
        Group(subviews: content) { rows in
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    if row.id != rows.first?.id { Divider().overlay(Theme.border) }
                    row
                }
            }
        }
    }
}

/// Draws a `Form` as headed groups of rows separated by hairlines, with no panels behind them, so Settings matches the
/// other windows on the glass. A custom style no longer lays out labeled fields: put a text field, secure field or
/// stepper in a `LabeledContent` (drawn by `GlassLabeledContentStyle`) to keep its label.
public struct GlassFormStyle: FormStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        AdaptiveScroll {
            VStack(alignment: .leading, spacing: 24) {
                ForEach(sections: configuration.content) { section in
                    VStack(alignment: .leading, spacing: 4) {
                        if !section.header.isEmpty {
                            section.header.font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.secondary)
                        }
                        DividedStack {
                            ForEach(section.content) { row in row.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 9) }
                        }
                        if !section.footer.isEmpty { section.footer.font(.system(size: 12)).foregroundStyle(Theme.tertiary) }
                    }
                }
            }
            .padding(.horizontal, 28).padding(.top, 14).padding(.bottom, 24)
        }
    }
}

/// A labeled row as a grouped form draws it: the label on the left, the value or control right-aligned in the
/// secondary color (a control that sets its own color keeps it).
public struct GlassLabeledContentStyle: LabeledContentStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            configuration.label.foregroundStyle(Theme.text)
            Spacer(minLength: 0)
            configuration.content.foregroundStyle(Theme.secondary).multilineTextAlignment(.trailing)
        }
    }
}

/// Primary action: a white pill with black text.
public struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .medium))
            .padding(.horizontal, 18).frame(minHeight: 36)
            .foregroundStyle(Color.black)
            .background(Capsule().fill(Color.white.opacity(configuration.isPressed ? 0.78 : 0.95)))
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Capsule())
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Secondary action: an outlined pill.
public struct QuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .medium))
            .padding(.horizontal, 16).frame(minHeight: 34)
            .foregroundStyle(Theme.text)
            .background(Capsule().fill(Color.white.opacity(configuration.isPressed ? 0.1 : 0)))
            .overlay(Capsule().strokeBorder(Theme.borderStrong, lineWidth: 1))
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Capsule())
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// An underlined text button in the text color (no blue link color), for minor actions such as "Show in Finder".
public struct PlainLinkButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13)).underline().foregroundStyle(Theme.text)
            .opacity(configuration.isPressed ? 0.6 : 1).contentShape(Rectangle())
    }
}

/// A non-interactive round send arrow, for a composer that is itself a button.
public struct SendGlyph: View {
    var enabled: Bool
    var size: CGFloat
    public init(enabled: Bool = true, size: CGFloat = 32) { self.enabled = enabled; self.size = size }
    public var body: some View {
        Image(systemName: "arrow.up").font(.system(size: size * 0.44, weight: .bold))
            .foregroundStyle(enabled ? Color.black : Theme.tertiary)
            .frame(width: size, height: size)
            .background(Circle().fill(enabled ? Color.white : Theme.fillStrong))
            .accessibilityHidden(true)
    }
}

/// A send button: a white circle with a black arrow, gray and disabled when `enabled` is false.
public struct SendButton: View {
    var label: String
    var enabled: Bool
    var size: CGFloat
    var action: () -> Void
    public init(_ label: String, enabled: Bool = true, size: CGFloat = 32, action: @escaping () -> Void) {
        self.label = label; self.enabled = enabled; self.size = size; self.action = action
    }
    public var body: some View {
        Button(action: action) { SendGlyph(enabled: enabled, size: size) }
            .buttonStyle(.plain).disabled(!enabled).accessibilityLabel(label)
    }
}

/// A switch drawn in SwiftUI rather than AppKit, so it looks the same everywhere and renders in stills.
public struct PillSwitch: View {
    @Binding var isOn: Bool
    var label: String
    public init(isOn: Binding<Bool>, label: String) { _isOn = isOn; self.label = label }

    public var body: some View {
        Capsule()
            .fill(isOn ? Color.white.opacity(0.95) : Theme.fillStrong)
            .frame(width: 40, height: 24)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle().fill(isOn ? Theme.canvas : Color.white).frame(width: 18, height: 18).padding(3)
            }
            .animation(.easeOut(duration: 0.16), value: isOn)
            .contentShape(Capsule())
            .onTapGesture { isOn.toggle() }
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(isOn ? "On" : "Off")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { isOn.toggle() }
    }
}

/// Draws a `Toggle` as a `PillSwitch` with the label on the left, so toggles in native forms match the app.
public struct PillToggleStyle: ToggleStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
            Spacer(minLength: 8)
            PillSwitch(isOn: configuration.$isOn, label: "")
        }
        .contentShape(Rectangle())
        .onTapGesture { configuration.isOn.toggle() }
    }
}

/// A segmented control: a gray capsule with the selected option raised inside it.
public struct PillPicker<Value: Hashable>: View {
    @Binding var selection: Value
    var options: [Value]
    var title: (Value) -> String
    public init(selection: Binding<Value>, options: [Value], title: @escaping (Value) -> String) {
        _selection = selection; self.options = options; self.title = title
    }
    public var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                Button { withAnimation(.easeOut(duration: 0.15)) { selection = option } } label: {
                    Text(title(option)).font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 14).padding(.vertical, 5)
                        .foregroundStyle(selection == option ? Theme.text : Theme.secondary)
                        .background(Capsule().fill(selection == option ? Theme.fillStrong : .clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == option ? .isSelected : [])
            }
        }
        .padding(3).background(Capsule().fill(Theme.fill))
    }
}

/// A capsule search field with a magnifier and a clear button.
public struct SearchField: View {
    @Binding var text: String
    var prompt: String
    var onSubmit: () -> Void
    public init(text: Binding<String>, prompt: String, onSubmit: @escaping () -> Void = {}) { _text = text; self.prompt = prompt; self.onSubmit = onSubmit }
    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(Theme.tertiary)
            TextField("", text: $text, prompt: Text(prompt).foregroundStyle(Theme.tertiary))
                .textFieldStyle(.plain).font(.system(size: 14)).foregroundStyle(Theme.text).onSubmit(onSubmit)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 13)).foregroundStyle(Theme.tertiary) }
                    .buttonStyle(.plain).accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 12).frame(height: 34)
        .background(Capsule().fill(Theme.fill))
    }
}

/// Draws a text field as a gray capsule, for sheets and forms.
public struct PillTextFieldStyle: TextFieldStyle {
    public init() {}
    public func _body(configuration: TextField<Self._Label>) -> some View {
        configuration.textFieldStyle(.plain).font(.system(size: 14)).foregroundStyle(Theme.text)
            .padding(.horizontal, 14).frame(height: 36)
            .background(Capsule().fill(Theme.fill))
    }
}

/// A sidebar row: icon, title, optional status and trailing text. Highlights on hover and when `selected`; without
/// an `action` it is a non-interactive label.
public struct SidebarRow: View {
    var symbol: String?
    var title: String
    var trailing: String?
    var status: HealthStatus?
    var help: String?
    var selected: Bool
    var action: (() -> Void)?
    @State private var hovering = false

    public init(symbol: String? = nil, title: String, trailing: String? = nil, status: HealthStatus? = nil, help: String? = nil, selected: Bool = false, action: (() -> Void)?) {
        self.symbol = symbol; self.title = title; self.trailing = trailing; self.status = status; self.help = help; self.selected = selected; self.action = action
    }

    public var body: some View {
        let row = HStack(spacing: 10) {
            if let symbol { Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(Theme.text).frame(width: 20) }
            Text(title).font(.system(size: 14)).foregroundStyle(Theme.text).lineLimit(1)
            Spacer(minLength: 4)
            if let status { StatusDot(status).font(.system(size: 12)) }
            if let trailing { Text(trailing).font(.system(size: 12)).foregroundStyle(Theme.tertiary).monospacedDigit() }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(selected ? Theme.surfaceRaised : (hovering && action != nil ? Theme.surface : .clear)))
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { hovering = $0 }
        if let action {
            Button(action: action) { row }.buttonStyle(.plain).help(help ?? "").accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            row.help(help ?? "").accessibilityElement(children: .combine)
        }
    }
}

/// A `HealthStatus` icon with a spoken label; states differ by symbol, not color.
public struct StatusDot: View {
    var status: HealthStatus
    public init(_ status: HealthStatus) { self.status = status }
    public var body: some View {
        Image(systemName: symbol).font(.system(size: 15, weight: .medium)).foregroundStyle(color)
            .accessibilityLabel(label)
    }
    private var symbol: String { status == .ok ? "checkmark.circle.fill" : status == .needsAction ? "exclamationmark.circle.fill" : status == .unavailable ? "xmark.circle.fill" : "circle.dashed" }
    private var color: Color { status == .ok ? Theme.good : status == .needsAction ? Theme.warn : status == .unavailable ? Theme.secondary : Theme.tertiary }
    private var label: String { status == .ok ? "Ready" : status == .needsAction ? "Needs attention" : status == .unavailable ? "Unavailable" : "Optional" }
}

/// An SF Symbol on a rounded gray tile. Hidden from accessibility.
public struct SymbolBadge: View {
    var symbol: String
    var size: CGFloat
    public init(_ symbol: String, size: CGFloat = 36) { self.symbol = symbol; self.size = size }
    public var body: some View {
        Image(systemName: symbol).font(.system(size: size * 0.46, weight: .regular)).foregroundStyle(Theme.text)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.3, style: .continuous).fill(Color.white.opacity(0.08)))
            .accessibilityHidden(true)
    }
}

/// Progress dots for a guided flow; the current dot is elongated.
public struct StepDots: View {
    var count: Int, current: Int
    public init(count: Int, current: Int) { self.count = count; self.current = current }
    public var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<count, id: \.self) { i in
                Capsule().fill(i == current ? Theme.text : Color.white.opacity(i < current ? 0.45 : 0.16))
                    .frame(width: i == current ? 22 : 6, height: 6)
            }
        }
        .animation(.easeOut(duration: 0.2), value: current)
        .accessibilityElement().accessibilityLabel("Step \(current + 1) of \(count)")
    }
}

/// A screen title, semibold, marked as a header for accessibility.
public struct Heading: View {
    var text: String, size: CGFloat
    public init(_ text: String, size: CGFloat = 28) { self.text = text; self.size = size }
    public var body: some View {
        Text(text).font(.system(size: size, weight: .semibold)).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
    }
}

/// A thin determinate progress bar, white on a gray track.
public struct ProgressBar: View {
    var fraction: Double
    public init(_ fraction: Double) { self.fraction = fraction }
    public var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.fillStrong)
                Capsule().fill(Color.white.opacity(0.95)).frame(width: max(6, g.size.width * min(1, max(0, fraction))))
                    .animation(.easeOut(duration: 0.25), value: fraction)
            }
        }
        .frame(height: 6)
        .accessibilityElement().accessibilityLabel("Progress").accessibilityValue("\(Int(fraction * 100)) percent")
    }
}

/// A large value above a label, marked by a hairline bar on its leading edge rather than a card.
public struct StatTile: View {
    var value: String, label: String
    public init(_ value: String, _ label: String) { self.value = value; self.label = label }
    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 24, weight: .semibold)).foregroundStyle(Theme.text).contentTransition(.numericText())
            Text(label).font(.system(size: 12)).foregroundStyle(Theme.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) { Rectangle().fill(Theme.borderStrong).frame(width: 2).padding(.vertical, 10) }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A scroll view that becomes a top-aligned, clipped column in still renders, since `ImageRenderer` cannot draw
/// AppKit-backed scroll views.
public struct AdaptiveScroll<Content: View>: View {
    @Environment(\.stillMotion) private var still
    var content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }
    public var body: some View {
        if still { Color.clear.overlay(alignment: .top) { content }.clipped() } else { ScrollView(showsIndicators: false) { content } }
    }
}
