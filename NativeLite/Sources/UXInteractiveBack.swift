import SwiftUI
import UIKit

/// Keeps UIKit's interactive pop animator for screens with a custom back bar.
@MainActor
struct UXInteractiveBack: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Probe { Probe() }
    func updateUIViewController(_ controller: Probe, context: Context) { controller.attachIfVisible() }

    final class Probe: UIViewController, UIGestureRecognizerDelegate {
        private weak var popGesture: UIGestureRecognizer?
        private weak var previousDelegate: (any UIGestureRecognizerDelegate)?
        private var previousEnabled = false

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            attachIfVisible()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if let popGesture, popGesture.delegate === self {
                popGesture.delegate = previousDelegate
                popGesture.isEnabled = previousEnabled
            }
            popGesture = nil
        }

        func attachIfVisible() {
            guard viewIfLoaded?.window != nil, let navigationController, isOnTop(in: navigationController),
                  let gesture = navigationController.interactivePopGestureRecognizer, gesture.delegate !== self else { return }
            let previous = gesture.delegate as? Probe
            previousDelegate = previous?.previousDelegate ?? (previous == nil ? gesture.delegate : nil)
            previousEnabled = previous?.previousEnabled ?? gesture.isEnabled
            gesture.delegate = self
            gesture.isEnabled = true
            popGesture = gesture
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let navigationController else { return false }
            return isOnTop(in: navigationController) && navigationController.viewControllers.count > 1
                && navigationController.transitionCoordinator == nil && navigationController.presentedViewController == nil
        }

        private func isOnTop(in navigation: UINavigationController) -> Bool {
            guard let top = navigation.topViewController else { return false }
            var controller = parent
            while let current = controller {
                if current === top { return true }
                controller = current.parent
            }
            return false
        }
    }
}
