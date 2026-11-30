//
//  RemoteGestures.swift
//  VideoPlayerKit
//

#if os(tvOS)
import SwiftUI
import UIKit
import ObjectiveC

/// Tells a Siri Remote arrow *click* apart from a *swipe*.
///
/// SwiftUI reports both through `onMoveCommand` as the same directional move. While this view is on
/// screen, a left or right click goes to `onArrow` first; return `true` to take it, and it never
/// becomes a move. Return `false` and it carries on to `onMoveCommand` as before. Swipes are touches,
/// not presses, so they are never seen here and always arrive at `onMoveCommand`.
///
///     .background(
///         RemoteGestures { arrow in
///             guard arrow == .right, let end = adBreakEnd else { return false }
///             seek(to: end)
///             return true
///         }
///     )
///
/// **Why it works at the window's `sendEvent`.** Measured in the kit's RemoteProbe UI tests: in a
/// window hosting SwiftUI, an arrow press never reaches a gesture recogniser or a `pressesBegan`
/// anywhere -- not on the window, not on the hosting controller, not on a focused UIKit view inside
/// the SwiftUI tree -- because SwiftUI turns it into a move command before UIKit routes it. The
/// same focused view in a window without SwiftUI receives every arrow. The only point a click is
/// still visible is the window's `sendEvent`, which runs before any of that. October's attempt
/// (corsair bf3043d4) used tap recognisers and so could never have worked, wherever they were hung.
///
/// SwiftUI's window is a plain `UIWindow` it creates itself, so to override `sendEvent` the window
/// *instance* is moved to a subclass that adds the override and no stored state -- the mechanism
/// KVO uses. Nothing else about the window changes, and with no handler on screen the override
/// passes every event straight through.
public struct RemoteGestures: UIViewRepresentable {
    public enum Arrow: Sendable { case left, right }

    private let onArrow: (Arrow) -> Bool

    public init(onArrow: @escaping (Arrow) -> Bool) {
        self.onArrow = onArrow
    }

    public func makeCoordinator() -> Coordinator { Coordinator(onArrow) }

    public func makeUIView(context: Context) -> UIView {
        let marker = WindowMarker()
        marker.coordinator = context.coordinator
        return marker
    }

    public func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onArrow = onArrow
    }

    public static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor public final class Coordinator: NSObject {
        fileprivate var onArrow: (Arrow) -> Bool
        private weak var window: UIWindow?

        fileprivate init(_ onArrow: @escaping (Arrow) -> Bool) { self.onArrow = onArrow }

        fileprivate func attach(to newWindow: UIWindow?) {
            guard newWindow !== window else { return }
            detach()
            guard let newWindow, RemotePressWindow.adopt(newWindow) else { return }
            RemotePressWindow.handlers.append(self)
            window = newWindow
        }

        fileprivate func detach() {
            RemotePressWindow.handlers.removeAll { $0 === self }
            window = nil
        }

        fileprivate func handle(_ arrow: Arrow) -> Bool { onArrow(arrow) }
    }

    /// Zero-size and inert; it exists to learn which window the screen is in.
    private final class WindowMarker: UIView {
        weak var coordinator: Coordinator?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isHidden = true
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override var canBecomeFocused: Bool { false }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            coordinator?.attach(to: window)
        }
    }
}

/// The window subclass a `RemoteGestures` moves its window to. Adds `sendEvent` and nothing else.
final class RemotePressWindow: UIWindow {
    /// Most recent last; the newest screen gets first refusal, as a pushed screen should.
    @MainActor static var handlers: [RemoteGestures.Coordinator] = []
    /// Presses whose began was taken, so their ended/cancelled is swallowed too and nothing
    /// downstream ever sees half a press.
    @MainActor private static var taken = Set<ObjectIdentifier>()

    /// Moves a plain `UIWindow` to this class. Refuses any other subclass rather than guess at
    /// what overriding it would break; the caller then simply never receives a click.
    @MainActor static func adopt(_ window: UIWindow) -> Bool {
        if window is RemotePressWindow { return true }
        guard type(of: window) == UIWindow.self else { return false }
        object_setClass(window, RemotePressWindow.self)
        return true
    }

    /// Decides one press event; `true` means swallow it.
    @MainActor static func take(_ presses: Set<UIPress>) -> Bool {
        guard !presses.isEmpty else { return false }
        // Only an event made entirely of left/right presses is ever swallowed, so select, menu and
        // play/pause can never be lost because they arrived alongside an arrow.
        var arrows: [(UIPress, RemoteGestures.Arrow)] = []
        for press in presses {
            switch press.type {
            case .leftArrow:  arrows.append((press, .left))
            case .rightArrow: arrows.append((press, .right))
            default: return false
            }
        }
        var swallow = true
        for (press, arrow) in arrows {
            let id = ObjectIdentifier(press)
            switch press.phase {
            case .began:
                if handlers.reversed().contains(where: { $0.handle(arrow) }) { taken.insert(id) } else { swallow = false }
            case .ended, .cancelled:
                if taken.remove(id) == nil { swallow = false }
            default:
                if !taken.contains(id) { swallow = false }
            }
        }
        return swallow
    }

    override func sendEvent(_ event: UIEvent) {
        if let presses = event as? UIPressesEvent, Self.take(presses.allPresses) { return }
        super.sendEvent(event)
    }
}
#endif
