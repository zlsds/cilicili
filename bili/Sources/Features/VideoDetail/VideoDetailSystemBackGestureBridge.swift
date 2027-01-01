import SwiftUI
import UIKit

struct VideoDetailSystemBackGestureBridge: UIViewControllerRepresentable {
    let onNavigationGestureBegan: (() -> Void)?
    let allowsSingleControllerNavigation, preservesSystemGestureDelegates: Bool
    init(
        onNavigationGestureBegan: (() -> Void)?, allowsSingleControllerNavigation: Bool = false,
        preservesSystemGestureDelegates: Bool = false
    ) {
        self.onNavigationGestureBegan = onNavigationGestureBegan
        self.allowsSingleControllerNavigation = allowsSingleControllerNavigation
        self.preservesSystemGestureDelegates = preservesSystemGestureDelegates
    }
    func makeUIViewController(context _: Context) -> Controller {
        Controller(
            onNavigationGestureBegan: onNavigationGestureBegan,
            allowsSingleControllerNavigation: allowsSingleControllerNavigation,
            preservesSystemGestureDelegates: preservesSystemGestureDelegates)
    }
    func updateUIViewController(_ uiViewController: Controller, context _: Context) {
        uiViewController.onNavigationGestureBegan = onNavigationGestureBegan
        uiViewController.allowsSingleControllerNavigation = allowsSingleControllerNavigation
        uiViewController.preservesSystemGestureDelegates = preservesSystemGestureDelegates
        if onNavigationGestureBegan == nil {
            uiViewController.detachFromSystemBackGestures()
        } else {
            uiViewController.syncSystemBackGesturesIfNeeded()
        }
    }
    static func dismantleUIViewController(_ uiViewController: Controller, coordinator _: ()) {
        uiViewController.detachFromSystemBackGestures()
        uiViewController.onNavigationGestureBegan = nil
    }
    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var configuredContentPopID: ObjectIdentifier?
        var configuredScrollPans = NSHashTable<UIGestureRecognizer>.weakObjects()
        weak var attachedNavigationController: UINavigationController?
        private let delegateLease = SystemBackGestureDelegateLease()
        private var lastSyncedNavID: ObjectIdentifier?
        private var lastSyncedTopControllerID: ObjectIdentifier?
        private var lastSyncedControllerCount: Int = -1
        private var lastSyncedPreservesDelegates: Bool?
        private var pendingTransitionSyncCoordinatorID: ObjectIdentifier?
        var onNavigationGestureBegan: (() -> Void)?
        var allowsSingleControllerNavigation, preservesSystemGestureDelegates: Bool
        init(
            onNavigationGestureBegan: (() -> Void)?, allowsSingleControllerNavigation: Bool,
            preservesSystemGestureDelegates: Bool
        ) {
            self.onNavigationGestureBegan = onNavigationGestureBegan
            self.allowsSingleControllerNavigation = allowsSingleControllerNavigation
            self.preservesSystemGestureDelegates = preservesSystemGestureDelegates
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func loadView() { view = ClearPassthroughView() }
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil {
                detachFromSystemBackGestures()
                onNavigationGestureBegan = nil
            } else {
                DispatchQueue.main.async { [weak self] in
                    if let self, self.parent != nil { self.syncSystemBackGesturesIfNeeded(force: true) }
                }
            }
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            syncSystemBackGesturesIfNeeded(force: true)
        }
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            detachFromSystemBackGestures()
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            guard !preservesSystemGestureDelegates, onNavigationGestureBegan != nil else { return }
            if let nav = attachedNavigationController {
                if nav.transitionCoordinator != nil { return }
                if let topVC = nav.topViewController,
                    lastSyncedNavID == ObjectIdentifier(nav),
                    lastSyncedTopControllerID == ObjectIdentifier(topVC),
                    lastSyncedControllerCount == nav.viewControllers.count,
                    lastSyncedPreservesDelegates == false
                {
                    let popOK = nav.interactivePopGestureRecognizer.map { $0.delegate === self && $0.isEnabled } ?? true
                    let contentPopOK =
                        nav.interactiveContentPopGestureRecognizer.map { $0.delegate === self && $0.isEnabled } ?? true
                    if popOK && contentPopOK { return }
                }
            }
            syncSystemBackGesturesIfNeeded()
        }
        func scrollViews(in rootView: UIView) -> [UIScrollView] {
            var result = [UIScrollView]()
            var stack = rootView.subviews
            while let view = stack.popLast() {
                if let scrollView = view as? UIScrollView { result.append(scrollView) }
                stack.append(contentsOf: view.subviews)
            }
            return result
        }
        func enclosingNavigationController() -> UINavigationController? {
            if let navigationController { return navigationController }
            var current = parent
            while let viewController = current {
                if let nav = viewController as? UINavigationController { return nav }
                if let nav = viewController.navigationController { return nav }
                current = viewController.parent
            }
            var responder: UIResponder? = view
            while let current = responder {
                if let vc = current as? UIViewController, let nav = vc.navigationController { return nav }
                responder = current.next
            }
            return nil
        }
        private func belongsToTopViewController(of nav: UINavigationController) -> Bool {
            guard let topVC = nav.topViewController else { return false }
            var cursor: UIViewController? = self
            while let current = cursor {
                if current === topVC { return true }
                if current === nav { return false }
                cursor = current.parent
            }
            return false
        }
        private func isSystemBackGesture(
            _ gestureRecognizer: UIGestureRecognizer, in nav: UINavigationController
        ) -> Bool {
            gestureRecognizer === nav.interactivePopGestureRecognizer
                || gestureRecognizer === nav.interactiveContentPopGestureRecognizer
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var current = touch.view
            while let candidate = current {
                if candidate is UISlider { return false }
                current = candidate.superview
            }
            return true
        }
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let nav = attachedNavigationController ?? enclosingNavigationController(),
                belongsToTopViewController(of: nav),
                allowsSingleControllerNavigation || nav.viewControllers.count > 1,
                nav.transitionCoordinator == nil
            else { return false }
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: nav.view)
            guard velocity.x > 0 && abs(velocity.x) > abs(velocity.y) else { return false }
            onNavigationGestureBegan?()
            return true
        }
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard let nav = attachedNavigationController ?? enclosingNavigationController() else { return false }
            return isSystemBackGesture(gestureRecognizer, in: nav)
                && isSystemBackGesture(otherGestureRecognizer, in: nav)
        }
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard !preservesSystemGestureDelegates,
                let nav = attachedNavigationController ?? enclosingNavigationController(),
                isSystemBackGesture(gestureRecognizer, in: nav),
                let scrollView = otherGestureRecognizer.view as? UIScrollView,
                otherGestureRecognizer === scrollView.panGestureRecognizer,
                scrollView.isDescendant(of: nav.view)
            else { return false }
            let isHorizontallyScrollable = scrollView.contentSize.width > scrollView.bounds.width + 1
            return !isHorizontallyScrollable
        }
        func syncSystemBackGesturesIfNeeded(force: Bool = false) {
            guard parent != nil, onNavigationGestureBegan != nil, let nav = enclosingNavigationController() else {
                return
            }
            if let coordinator = nav.transitionCoordinator {
                let coordinatorID = ObjectIdentifier(coordinator)
                if pendingTransitionSyncCoordinatorID != coordinatorID {
                    pendingTransitionSyncCoordinatorID = coordinatorID
                    coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                        guard let self else { return }
                        if self.pendingTransitionSyncCoordinatorID == coordinatorID {
                            self.pendingTransitionSyncCoordinatorID = nil
                        }
                        self.syncSystemBackGesturesIfNeeded(force: true)
                    }
                }
                return
            }
            guard belongsToTopViewController(of: nav) else { return }
            let navID = ObjectIdentifier(nav)
            let topControllerID = nav.topViewController.map(ObjectIdentifier.init)
            let controllerCount = nav.viewControllers.count
            let delegateStillAttached: Bool = {
                guard !preservesSystemGestureDelegates else { return true }
                let popOK = nav.interactivePopGestureRecognizer.map { $0.delegate === self && $0.isEnabled } ?? true
                let contentPopOK =
                    nav.interactiveContentPopGestureRecognizer.map { $0.delegate === self && $0.isEnabled } ?? true
                return popOK && contentPopOK
            }()
            if !force,
                attachedNavigationController === nav,
                lastSyncedNavID == navID,
                lastSyncedTopControllerID == topControllerID,
                lastSyncedControllerCount == controllerCount,
                lastSyncedPreservesDelegates == preservesSystemGestureDelegates,
                delegateStillAttached
            {
                return
            }
            lastSyncedNavID = navID
            lastSyncedTopControllerID = topControllerID
            lastSyncedControllerCount = controllerCount
            lastSyncedPreservesDelegates = preservesSystemGestureDelegates
            restoreSystemBackGestures(for: nav)
        }
        func restoreSystemBackGestures() {
            guard parent != nil, onNavigationGestureBegan != nil, let nav = enclosingNavigationController(),
                nav.transitionCoordinator == nil, belongsToTopViewController(of: nav)
            else { return }
            restoreSystemBackGestures(for: nav)
        }
        private func restoreSystemBackGestures(for nav: UINavigationController) {
            if let previousNav = attachedNavigationController, previousNav !== nav {
                delegateLease.release()
            }
            attachedNavigationController = nav
            if !preservesSystemGestureDelegates {
                delegateLease.acquire(in: nav, owner: self)
                // O(1) delegate hook `gestureRecognizer(_:shouldBeRequiredToFailBy:)` handles scroll-pan priority.
                return
            }
            delegateLease.release()
            guard let contentPop = nav.interactiveContentPopGestureRecognizer else { return }
            prioritizeSystemContentPopGesture(contentPop, in: nav.topViewController?.view ?? nav.view)
        }
        func prioritizeSystemContentPopGesture(_ contentPopGesture: UIGestureRecognizer, in rootView: UIView) {
            let contentPopID = ObjectIdentifier(contentPopGesture)
            if configuredContentPopID != contentPopID {
                configuredContentPopID = contentPopID
                configuredScrollPans.removeAllObjects()
            }
            for scrollView in scrollViews(in: rootView) {
                let pan = scrollView.panGestureRecognizer
                if !configuredScrollPans.contains(pan) {
                    configuredScrollPans.add(pan)
                    pan.require(toFail: contentPopGesture)
                }
            }
        }
        func detachFromSystemBackGestures() {
            delegateLease.release()
            attachedNavigationController = nil
            configuredContentPopID = nil
            configuredScrollPans.removeAllObjects()
            lastSyncedNavID = nil
            lastSyncedTopControllerID = nil
            lastSyncedControllerCount = -1
            lastSyncedPreservesDelegates = nil
            pendingTransitionSyncCoordinatorID = nil
        }
    }
}

final class ClearPassthroughView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
