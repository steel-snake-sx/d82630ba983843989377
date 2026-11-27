import CoreMotion
import SwiftUI
import UIKit

struct PlayerLandscapePreference {
    static let key = "ux-player-last-landscape-v1"
    var defaults: UserDefaults = .standard

    var last: PlayerScreenDirection {
        defaults.string(forKey: Self.key) == "left" ? .landscapeLeft : .landscapeRight
    }

    func remember(_ direction: PlayerScreenDirection) {
        guard direction.isLandscape else { return }
        let value = direction == .landscapeLeft ? "left" : "right"
        if defaults.string(forKey: Self.key) != value { defaults.set(value, forKey: Self.key) }
    }
}

@MainActor
enum PlayerOrientationPolicy {
    static let settingKey = "ux-rotation-locked-v1"
    private static var players: [String: (owner: UUID, direction: PlayerScreenDirection)] = [:]
    private static var lastLandscapes: [String: PlayerScreenDirection] = [:]

    static func supportedOrientations(for window: UIWindow?) -> UIInterfaceOrientationMask {
        if let scene = window?.windowScene, let player = players[scene.session.persistentIdentifier] {
            return player.direction.mask
        }
        return appRotationLocked ? .portrait : .allButUpsideDown
    }

    private static var appRotationLocked: Bool {
        UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true
    }

    static func lastLandscape(in scene: UIWindowScene?) -> PlayerScreenDirection {
        scene.flatMap { lastLandscapes[$0.session.persistentIdentifier] } ?? PlayerLandscapePreference().last
    }

    static func remember(_ direction: PlayerScreenDirection, owner: UUID, in scene: UIWindowScene) {
        let id = scene.session.persistentIdentifier
        guard direction.isLandscape, players[id]?.owner == owner else { return }
        lastLandscapes[id] = direction
        PlayerLandscapePreference().remember(direction)
    }

    static func setPlayer(_ direction: PlayerScreenDirection, owner: UUID, in scene: UIWindowScene) {
        players[scene.session.persistentIdentifier] = (owner, direction)
        refresh(scene, request: direction.mask)
    }

    static func releasePlayer(owner: UUID, in scene: UIWindowScene, restoring previous: PlayerScreenDirection?) {
        let id = scene.session.persistentIdentifier
        guard players[id]?.owner == owner else { return }
        players.removeValue(forKey: id)
        refresh(scene, request: appRotationLocked ? .portrait : previous?.mask)
    }

    static func refreshApp(in scene: UIWindowScene) {
        guard players[scene.session.persistentIdentifier] == nil else { return }
        refresh(scene, request: appRotationLocked ? .portrait : nil)
    }

    private static func refresh(_ scene: UIWindowScene, request: UIInterfaceOrientationMask?) {
        if let root = (scene.keyWindow ?? scene.windows.first)?.rootViewController {
            // UIKit consults both the application and the covering controller.
            var controller: UIViewController? = root
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
        }
        if let request {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: request)) { _ in
                // iOS may decline geometry changes (e.g. system orientation lock
                // or windowed layouts). The player uses its in-place fallback.
            }
        }
    }
}

private extension PlayerScreenDirection {
    init(interface: UIInterfaceOrientation) {
        switch interface {
        case .landscapeLeft: self = .landscapeLeft
        case .landscapeRight: self = .landscapeRight
        case .portraitUpsideDown: self = .upsideDown
        default: self = .portrait
        }
    }

    var mask: UIInterfaceOrientationMask {
        switch self {
        case .portrait: .portrait
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        case .upsideDown: .portraitUpsideDown
        }
    }
}

@MainActor
final class PlayerOrientation: ObservableObject {
    @Published private(set) var direction = PlayerScreenDirection.portrait
    @Published private(set) var quarterTurns = 0
    private let owner = UUID()
    private let motion = CMMotionManager()
    private weak var scene: UIWindowScene?
    private var fallback: Task<Void, Never>?
    private var recordedLandscapeForRequest: PlayerScreenDirection?
    private var active = false
    private var originalDirection: PlayerScreenDirection?

    func start() {
        guard !active else { return }
        active = true
        originalDirection = scene.map { PlayerScreenDirection(interface: $0.interfaceOrientation) }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 0.25
            // Read only at the instant of an explicit manual rotation.
            motion.startDeviceMotionUpdates()
        }
        request()
    }

    func attach(to newScene: UIWindowScene) {
        if newScene !== scene {
            if let scene { PlayerOrientationPolicy.releasePlayer(owner: owner, in: scene, restoring: originalDirection) }
            scene = newScene
            originalDirection = PlayerScreenDirection(interface: newScene.interfaceOrientation)
            request()
        }
        if PlayerScreenDirection(interface: newScene.interfaceOrientation) == direction {
            applyFallback()
        } else if fallback == nil && active {
            applyFallback()
        }
    }

    func stop() {
        guard active else { return }
        active = false
        fallback?.cancel()
        fallback = nil
        motion.stopDeviceMotionUpdates()
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        if let scene { PlayerOrientationPolicy.releasePlayer(owner: owner, in: scene, restoring: originalDirection) }
    }

    func setLandscape(_ enabled: Bool) {
        guard direction.isLandscape != enabled else { return }
        if enabled {
            let previous = PlayerOrientationPolicy.lastLandscape(in: scene)
            if let g = motion.deviceMotion?.gravity {
                direction = .resolveLandscape(x: g.x, y: g.y, z: g.z, otherwise: previous)
            } else {
                switch UIDevice.current.orientation {
                case .landscapeLeft: direction = .landscapeRight
                case .landscapeRight: direction = .landscapeLeft
                default: direction = previous
                }
            }
        } else {
            direction = .portrait
        }
        request()
    }

    private func request() {
        guard active, let scene else { return }
        fallback?.cancel()
        recordedLandscapeForRequest = nil
        PlayerOrientationPolicy.setPlayer(direction, owner: owner, in: scene)
        guard PlayerScreenDirection(interface: scene.interfaceOrientation) != direction else {
            applyFallback()
            return
        }
        // Give a native transition a chance to land before rotating the video
        // and its hit targets in place. Both paths keep the same player view.
        fallback = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(380))
            guard !Task.isCancelled else { return }
            self?.applyFallback()
        }
    }

    private func applyFallback() {
        fallback?.cancel()
        fallback = nil
        guard active, let scene else { return }
        let turns = direction.quarterTurns(relativeTo: .init(interface: scene.interfaceOrientation))
        if quarterTurns != turns { quarterTurns = turns }
        // This is reached after UIKit applied the requested side or after
        // the in-place fallback was applied. A pending request isn't saved.
        if direction.isLandscape, recordedLandscapeForRequest != direction {
            recordedLandscapeForRequest = direction
            PlayerOrientationPolicy.remember(direction, owner: owner, in: scene)
        }
    }
}

enum PlayerViewport {
    static func size(_ size: CGSize, rotatedBy turns: Int) -> CGSize {
        abs(turns) % 2 == 1 ? CGSize(width: size.height, height: size.width) : size
    }

    static func insets(_ safe: EdgeInsets, rotatedBy turns: Int) -> EdgeInsets {
        switch (turns % 4 + 4) % 4 {
        case 1: EdgeInsets(top: safe.trailing, leading: safe.top, bottom: safe.leading, trailing: safe.bottom)
        case 2: EdgeInsets(top: safe.bottom, leading: safe.trailing, bottom: safe.top, trailing: safe.leading)
        case 3: EdgeInsets(top: safe.leading, leading: safe.bottom, bottom: safe.trailing, trailing: safe.top)
        default: safe
        }
    }
}

struct PlayerSceneProbe: UIViewRepresentable {
    var onScene: (UIWindowScene) -> Void

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.onScene = onScene; view.notify() }

    final class Probe: UIView {
        var onScene: ((UIWindowScene) -> Void)?
        private var notificationScheduled = false
        override func didMoveToWindow() { super.didMoveToWindow(); notify() }
        override func layoutSubviews() { super.layoutSubviews(); notify() }

        func notify() {
            guard !notificationScheduled, window != nil else { return }
            notificationScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                notificationScheduled = false
                guard let scene = window?.windowScene else { return }
                onScene?(scene)
            }
        }
    }
}
