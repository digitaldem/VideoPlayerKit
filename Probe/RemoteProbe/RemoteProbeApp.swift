//
//  RemoteProbeApp.swift
//  RemoteProbe
//
//  A player-shaped screen for proving Siri Remote input end to end: the kit's real VLC player
//  under a focusable full-screen SwiftUI view with onMoveCommand, as the apps build it, plus
//  counters the UI tests read. Launch arguments pick the variant:
//
//    take     RemoteGestures on screen, taking every left/right click
//    decline  RemoteGestures on screen, declining every click (they must still become moves)
//    sibling  control: October's tap recognisers on a background view (must see nothing)
//    purekit  control: a focused UIKit view in a window with no SwiftUI (sees every arrow)
//
//  In take/decline, a select press removes RemoteGestures from the screen, so the tests can check
//  that clicks go back to onMoveCommand once the screen that wanted them has gone.
//

import SwiftUI
import UIKit
import VideoPlayerKit

private let args = ProcessInfo.processInfo.arguments

@main
struct RemoteProbeApp: App {
    @UIApplicationDelegateAdaptor(ProbeAppDelegate.self) var delegate
    var body: some Scene {
        WindowGroup { ProbeScreen() }
    }
}

struct ProbeScreen: View {
    private enum Focus { case video }
    @FocusState private var focus: Focus?
    @State private var clicks: [String] = []
    @State private var moves: [String] = []
    @State private var commands: [String] = []
    @State private var installed = true

    private let mode = ["take", "decline", "sibling"].first(where: args.contains) ?? "take"
    private let clip = Bundle.main.url(forResource: "clip", withExtension: "mp4")!.absoluteString

    var body: some View {
        ZStack(alignment: .topLeading) {
            VideoPlayer(url: clip, referer: "", isLive: false, isMuted: true)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 8) {
                Text("mode \(mode)").accessibilityIdentifier("mode")
                Text("clicks \(clicks.joined(separator: ","))").accessibilityIdentifier("clicks")
                Text("moves \(moves.joined(separator: ","))").accessibilityIdentifier("moves")
                Text("commands \(commands.joined(separator: ","))").accessibilityIdentifier("commands")
                Text("installed \(installed)").accessibilityIdentifier("installed")
            }
            .padding(60)
            .background(.black.opacity(0.6))
        }
        .focusable(true)
        .focused($focus, equals: .video)
        .focusEffectDisabled(true)
        .onMoveCommand { moves.append(name($0)) }
        .onPlayPauseCommand { commands.append("playpause") }
        .onExitCommand { commands.append("menu") }
        .background {
            if mode == "sibling" {
                SiblingRecognisers(onClick: { clicks.append($0) })
            } else if installed {
                RemoteGestures { arrow in
                    clicks.append(arrow == .left ? "left" : "right")
                    return mode == "take"
                }
            }
        }
        .onLongPressGesture(minimumDuration: 0) { installed = false }
        .onAppear { focus = .video }
    }

    private func name(_ d: MoveCommandDirection) -> String {
        switch d {
        case .left: "left"
        case .right: "right"
        case .up: "up"
        case .down: "down"
        @unknown default: "other"
        }
    }
}

/// Control: the October 2026 attempt -- tap recognisers on an interaction-enabled background view.
struct SiblingRecognisers: UIViewRepresentable {
    let onClick: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onClick: onClick) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = true
        for (type, action) in [(UIPress.PressType.leftArrow, #selector(Coordinator.left)),
                               (UIPress.PressType.rightArrow, #selector(Coordinator.right))] {
            let r = UITapGestureRecognizer(target: context.coordinator, action: action)
            r.allowedPressTypes = [NSNumber(value: type.rawValue)]
            view.addGestureRecognizer(r)
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    final class Coordinator: NSObject {
        let onClick: (String) -> Void
        init(onClick: @escaping (String) -> Void) { self.onClick = onClick }
        @objc func left() { onClick("left") }
        @objc func right() { onClick("right") }
    }
}

// MARK: - control: a window with no SwiftUI in it

final class ProbeAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: session.role)
        if args.contains("purekit") { config.delegateClass = PureSceneDelegate.self }
        return config
    }
}

final class PureSceneDelegate: NSObject, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: scene)
        w.rootViewController = PureController()
        w.makeKeyAndVisible()
        window = w
    }
}

final class PureController: UIViewController {
    private let label = UILabel()
    private let pad = PureView()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .darkGray
        pad.frame = view.bounds
        pad.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pad.onPress = { [weak self] in self?.label.text = (self?.label.text ?? "") + $0 }
        view.addSubview(pad)
        label.frame = CGRect(x: 60, y: 60, width: 1700, height: 80)
        label.accessibilityIdentifier = "pureclicks"
        label.text = "clicks "
        view.addSubview(label)
        let mode = UILabel(frame: CGRect(x: 60, y: 160, width: 600, height: 60))
        mode.text = "mode purekit"
        mode.accessibilityIdentifier = "mode"
        view.addSubview(mode)
    }

    override var preferredFocusEnvironments: [UIFocusEnvironment] { [pad] }
}

final class PureView: UIView {
    var onPress: ((String) -> Void)?
    override var canBecomeFocused: Bool { true }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses {
            if p.type == .leftArrow { onPress?("left,") }
            if p.type == .rightArrow { onPress?("right,") }
        }
        super.pressesBegan(presses, with: event)
    }
}
