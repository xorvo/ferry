import SwiftUI
import UIKit

/// Visual tokens, fluid press physics, haptics, and shared precision components
/// used identically across the main Ferry app and FerryShare extension.
public enum FerryTheme {
    public static let canvas = Color(red: 0.031, green: 0.035, blue: 0.031)       // #080908
    public static let surface = Color(red: 0.075, green: 0.088, blue: 0.072)      // #131612
    public static let surfaceElevated = Color(red: 0.105, green: 0.125, blue: 0.098)
    public static let surfaceSelected = Color(red: 0.125, green: 0.165, blue: 0.105)
    public static let hairline = Color.white.opacity(0.085)
    public static let lime = Color(red: 0.757, green: 0.988, blue: 0.298)         // #C1FC4C
    public static let ink = Color(red: 0.988, green: 0.988, blue: 0.976)          // #FCFCF9
    public static let sub = Color(red: 0.647, green: 0.655, blue: 0.639)          // #A5A7A3
    public static let amber = Color(red: 1.0, green: 0.71, blue: 0.28)
    public static let cyan = Color(red: 0.36, green: 0.88, blue: 0.91)
    public static let coral = Color(red: 1.0, green: 0.42, blue: 0.40)

    /// Critically damped default UI spring (no distracting overshoot).
    public static var uiSpring: Animation {
        .spring(response: 0.30, dampingFraction: 1.0)
    }

    /// Subtle under-damped spring for momentum-driven toasts & card snaps.
    public static var gestureSpring: Animation {
        .spring(response: 0.34, dampingFraction: 0.84)
    }
}

public enum FerryHaptics {
    public static func selection() {
        let gen = UISelectionFeedbackGenerator()
        gen.prepare()
        gen.selectionChanged()
    }

    public static func tap() {
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.prepare()
        gen.impactOccurred()
    }

    public static func medium() {
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.prepare()
        gen.impactOccurred()
    }

    public static func success() {
        let gen = UINotificationFeedbackGenerator()
        gen.prepare()
        gen.notificationOccurred(.success)
    }

    public static func warning() {
        let gen = UINotificationFeedbackGenerator()
        gen.prepare()
        gen.notificationOccurred(.warning)
    }

    public static func error() {
        let gen = UINotificationFeedbackGenerator()
        gen.prepare()
        gen.notificationOccurred(.error)
    }
}

/// Instant touch-down scale feedback (`scale(0.97)` on press, 140ms ease-out).
public struct FerryPressButtonStyle: ButtonStyle {
    public var pressedScale: CGFloat

    public init(pressedScale: CGFloat = 0.97) {
        self.pressedScale = pressedScale
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? 0.90 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

public struct FerryToast: Equatable {
    public enum Kind { case success, info, error }
    public let id = UUID()
    public let kind: Kind
    public let message: String
    public let actionLabel: String?
    public let onAction: (() -> Void)?

    public init(
        kind: Kind,
        message: String,
        actionLabel: String? = nil,
        onAction: (() -> Void)? = nil
    ) {
        self.kind = kind
        self.message = message
        self.actionLabel = actionLabel
        self.onAction = onAction
    }

    public static func == (lhs: FerryToast, rhs: FerryToast) -> Bool {
        lhs.id == rhs.id
    }
}

/// Fluid, swipe-up-to-dismiss toast banner with velocity threshold and reduced-motion support.
public struct FerryToastView: View {
    let toast: FerryToast
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragY: CGFloat = 0

    public init(toast: FerryToast, onDismiss: @escaping () -> Void) {
        self.toast = toast
        self.onDismiss = onDismiss
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(iconColor)
            Text(toast.message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(FerryTheme.ink)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let label = toast.actionLabel, let act = toast.onAction {
                Button {
                    FerryHaptics.tap()
                    onDismiss()
                    act()
                } label: {
                    Text(label)
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(FerryTheme.lime, in: Capsule())
                        .foregroundStyle(.black)
                }
                .buttonStyle(FerryPressButtonStyle())
            }
            Button {
                FerryHaptics.tap()
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(FerryTheme.sub)
                    .padding(6)
                    .contentShape(Circle())
            }
            .buttonStyle(FerryPressButtonStyle())
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, 11)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .background(tintFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(borderColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
        .offset(y: dragY)
        .gesture(
            DragGesture(minimumDistance: 6)
                .onChanged { val in
                    let dy = val.translation.height
                    // Rubber-band downward drag, 1:1 upward drag
                    dragY = dy < 0 ? dy : dy * 0.25
                }
                .onEnded { val in
                    let predicted = val.predictedEndTranslation.height
                    if val.translation.height < -24 || predicted < -60 {
                        onDismiss()
                    } else {
                        withAnimation(reduceMotion ? .easeOut(duration: 0.16) : FerryTheme.gestureSpring) {
                            dragY = 0
                        }
                    }
                }
        )
    }

    private var icon: String {
        switch toast.kind {
        case .success: return "checkmark.circle.fill"
        case .info: return "arrow.down.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch toast.kind {
        case .success: return FerryTheme.lime
        case .info: return FerryTheme.cyan
        case .error: return FerryTheme.amber
        }
    }

    private var tintFill: Color {
        switch toast.kind {
        case .error: return Color(red: 0.22, green: 0.10, blue: 0.08).opacity(0.75)
        case .info: return Color(red: 0.07, green: 0.14, blue: 0.16).opacity(0.75)
        case .success: return Color(red: 0.09, green: 0.13, blue: 0.08).opacity(0.75)
        }
    }

    private var borderColor: Color {
        switch toast.kind {
        case .error: return FerryTheme.amber.opacity(0.4)
        case .info: return FerryTheme.cyan.opacity(0.35)
        case .success: return FerryTheme.lime.opacity(0.35)
        }
    }
}

/// Platform badge inside a dark squircle with subtle status accent.
public struct FerryPeerAvatar: View {
    let peer: FerryPeer
    let isSelected: Bool

    public init(peer: FerryPeer, isSelected: Bool) {
        self.peer = peer
        self.isSelected = isSelected
    }

    public var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(isSelected ? accentColor.opacity(0.18) : Color.white.opacity(0.06))
                .frame(width: 44, height: 44)
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(isSelected ? accentColor.opacity(0.6) : FerryTheme.hairline, lineWidth: 1)
                )
                .overlay(
                    Image(systemName: peer.platformIcon)
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(peer.online ? (isSelected ? accentColor : FerryTheme.ink) : FerryTheme.sub)
                )

            Circle()
                .fill(statusDot)
                .frame(width: 11, height: 11)
                .overlay(Circle().stroke(FerryTheme.canvas, lineWidth: 2))
                .offset(x: 2, y: 2)
        }
    }

    private var accentColor: Color {
        peer.accessState == .locked ? FerryTheme.amber : FerryTheme.lime
    }

    private var statusDot: Color {
        guard peer.online else { return Color.gray.opacity(0.6) }
        switch peer.accessState {
        case .trusted: return FerryTheme.lime
        case .askRequired, .open: return FerryTheme.cyan
        case .locked: return FerryTheme.amber
        }
    }
}

/// Live transfer progress card with tabular speed, ETA, and optional Cancel.
public struct FerryProgressCard: View {
    let title: String
    let subtitle: String
    let fraction: Double
    let detailLeft: String
    let detailRight: String?
    let onCancel: (() -> Void)?

    public init(
        title: String,
        subtitle: String,
        fraction: Double,
        detailLeft: String,
        detailRight: String?,
        onCancel: (() -> Void)? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.fraction = fraction
        self.detailLeft = detailLeft
        self.detailRight = detailRight
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FerryTheme.ink)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text("\(Int((fraction * 100).rounded()))%")
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(FerryTheme.lime)
                if let onCancel {
                    Button {
                        FerryHaptics.tap()
                        onCancel()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(FerryTheme.sub)
                    }
                    .buttonStyle(FerryPressButtonStyle())
                    .accessibilityLabel("Cancel transfer")
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.09))
                    Capsule()
                        .fill(FerryTheme.lime)
                        .frame(width: max(6, geo.size.width * CGFloat(min(1, max(0, fraction)))))
                        .animation(.linear(duration: 0.1), value: fraction)
                }
            }
            .frame(height: 6)

            HStack {
                Text(detailLeft)
                    .monospacedDigit()
                Spacer()
                if let detailRight {
                    Text(detailRight)
                        .monospacedDigit()
                }
            }
            .font(.caption2)
            .foregroundStyle(FerryTheme.sub)
        }
        .padding(14)
        .background(FerryTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(FerryTheme.lime.opacity(0.28), lineWidth: 1)
        )
    }
}
