import SwiftUI
import UIKit

extension View {
    /// Coordinates root `UITabBar` push/pop visibility via `UITabBarController.setTabBarHidden`.
    ///
    /// IMPORTANT: Do NOT add `.toolbarVisibility(.hidden, for: .tabBar)` or `.toolbar(.hidden, for: .tabBar)`
    /// on pushed secondary/detail views. Mixing declarative `.toolbarVisibility(.hidden, for: .tabBar)` with
    /// `setTabBarHidden` detaches `UITabBarController._observingScrollView` on pop (breaking scroll-minimization),
    /// while relying on `.toolbarVisibility(.hidden, for: .tabBar)` alone causes the TabBar to flash in abruptly
    /// after the pop transition completes.
    @ViewBuilder func coordinatesRootTabBarTransitions(
        isDetailPresented: Bool, isEnabled: Bool = true, hidesRootTabBar: Bool = false,
        tabBarColorScheme: ColorScheme? = nil,
        displayedTabs: [AppTab] = [], showsTabBarLabels: Bool? = nil,
        onRootTabTap: (() -> Void)? = nil, capturesSelectedTabTap: Bool = false, isSearchTab: Bool = false
    ) -> some View {
        if isEnabled {
            background(
                NativeRootTabBarTransitionSource(
                    isDetailPresented: isDetailPresented, hidesRootTabBar: hidesRootTabBar,
                    tabBarColorScheme: tabBarColorScheme,
                    displayedTabs: displayedTabs, showsTabBarLabels: showsTabBarLabels,
                    onRootTabTap: onRootTabTap,
                    capturesSelectedTabTap: capturesSelectedTabTap, isSearchTab: isSearchTab))
        } else { self }
    }
}

private struct NativeRootTabBarTransitionSource: UIViewControllerRepresentable {
    @Environment(\.appThemeTintColor) private var appTintColor
    let isDetailPresented, hidesRootTabBar: Bool
    let tabBarColorScheme: ColorScheme?
    let displayedTabs: [AppTab]
    let showsTabBarLabels: Bool?
    let onRootTabTap: (() -> Void)?
    let capturesSelectedTabTap, isSearchTab: Bool
    func makeUIViewController(context _: Context) -> Controller {
        Controller(
            isDetailPresented: isDetailPresented, hidesRootTabBar: hidesRootTabBar,
            tabBarColorScheme: tabBarColorScheme, appTintColor: appTintColor,
            displayedTabs: displayedTabs, showsTabBarLabels: showsTabBarLabels,
            onRootTabTap: onRootTabTap,
            capturesSelectedTabTap: capturesSelectedTabTap, isSearchTab: isSearchTab)
    }
    func updateUIViewController(_ controller: Controller, context _: Context) {
        controller.onRootTabTap = onRootTabTap
        controller.capturesSelectedTabTap = capturesSelectedTabTap
        controller.isSearchTab = isSearchTab
        controller.installRootTabTap()
        controller.update(
            isDetailPresented: isDetailPresented, hidesRootTabBar: hidesRootTabBar,
            tabBarColorScheme: tabBarColorScheme, appTintColor: appTintColor,
            displayedTabs: displayedTabs, showsTabBarLabels: showsTabBarLabels)
    }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) { controller.cleanup() }
    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var onRootTabTap: (() -> Void)?
        var capturesSelectedTabTap, isSearchTab: Bool
        private lazy var rootTabTap: UITapGestureRecognizer = {
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleRootTabTap))
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            return recognizer
        }()
        private var hidesRootTabBar, isDetailPresented: Bool
        private var tabBarColorScheme: ColorScheme?
        private var appTintColor: Color
        private var tabBarTintColor: UIColor
        private var displayedTabs: [AppTab]
        private var showsTabBarLabels: Bool?
        private var isRevealingForPopTransition = false
        private var activeRevealTransitionCoordinatorID: ObjectIdentifier?
        private var didRevealForActivePopTransition = false
        private var hasSyncedTabBarStyle = false
        private var lastSyncedTabBarControllerID: ObjectIdentifier?
        private var lastSyncedTabCount = -1
        private static let comparisonTraits: [UITraitCollection] = [
            UITraitCollection(traitsFrom: [
                UITraitCollection(userInterfaceStyle: .light),
                UITraitCollection(accessibilityContrast: .normal),
            ]),
            UITraitCollection(traitsFrom: [
                UITraitCollection(userInterfaceStyle: .light),
                UITraitCollection(accessibilityContrast: .high),
            ]),
            UITraitCollection(traitsFrom: [
                UITraitCollection(userInterfaceStyle: .dark),
                UITraitCollection(accessibilityContrast: .normal),
            ]),
            UITraitCollection(traitsFrom: [
                UITraitCollection(userInterfaceStyle: .dark),
                UITraitCollection(accessibilityContrast: .high),
            ]),
        ]
        private static let nonSearchTabsByIdentity: [String: AppTab] = Dictionary(
            uniqueKeysWithValues: AppTab.allCases.filter { $0 != .search }.flatMap { tab in
                [(tab.tabBarIdentity, tab), (tab.rawValue, tab)]
            })
        private static let nonSearchTabsByTitle: [String: AppTab] = Dictionary(
            uniqueKeysWithValues: AppTab.allCases.filter { $0 != .search }.map { ($0.title, $0) })
        private static func resolvedAppTab(for uiTab: UITab) -> AppTab? {
            if uiTab is UISearchTab { return nil }
            if let identifier = uiTab.accessibilityIdentifier,
                let matched = nonSearchTabsByIdentity[identifier]
            {
                return matched
            }
            if let matched = nonSearchTabsByIdentity[uiTab.identifier] {
                return matched
            }
            if let matched = nonSearchTabsByTitle[uiTab.title] {
                return matched
            }
            if let label = uiTab.accessibilityLabel,
                let matched = nonSearchTabsByTitle[label]
            {
                return matched
            }
            return nil
        }
        private var reconcileTask: Task<Void, Never>?
        private var settleCheckTask: Task<Void, Never>?
        private var tabBarStyleResyncTask: Task<Void, Never>?
        private var traitChangeRegistration: (any UITraitChangeRegistration)?
        init(
            isDetailPresented: Bool, hidesRootTabBar: Bool, tabBarColorScheme: ColorScheme?,
            appTintColor: Color, displayedTabs: [AppTab], showsTabBarLabels: Bool?,
            onRootTabTap: (() -> Void)?, capturesSelectedTabTap: Bool, isSearchTab: Bool
        ) {
            self.isDetailPresented = isDetailPresented
            self.hidesRootTabBar = hidesRootTabBar
            self.tabBarColorScheme = tabBarColorScheme
            self.appTintColor = appTintColor
            self.tabBarTintColor = UIColor(appTintColor)
            self.displayedTabs = displayedTabs
            self.showsTabBarLabels = showsTabBarLabels
            self.onRootTabTap = onRootTabTap
            self.capturesSelectedTabTap = capturesSelectedTabTap
            self.isSearchTab = isSearchTab
            super.init(nibName: nil, bundle: nil)
        }
        @available(*, unavailable) required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
        override func loadView() {
            let view = UIView(frame: .zero)
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            self.view = view
        }
        override func viewDidLoad() {
            super.viewDidLoad()
            traitChangeRegistration = registerForTraitChanges([UITraitHorizontalSizeClass.self]) {
                (self: Controller, _) in
                self.reconcileAfterEnvironmentTransition()
            }
        }
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent != nil {
                if let tabBarController = enclosingTabBarController() {
                    syncTabBarInterfaceStyleIfNeeded(on: tabBarController)
                }
                reconcileAfterEnvironmentTransition()
            }
        }
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            if let tabBarController = enclosingTabBarController() {
                syncTabBarInterfaceStyleIfNeeded(on: tabBarController)
            }
            // Reveal the root TabBar via `transitionCoordinator` rather than directly inside
            // `viewWillAppear` (where UIKit suppresses animations during pre-transition layout)
            // so `UISearchTab` keeps its search bar docked in the bottom TabBar while playing
            // the official system reveal animation. For interactive pops, defer `setTabBarHidden`
            // until the user commits the swipe (`notifyWhenInteractionChanges`) to avoid a Frame-0
            // layout/safe-area storm while the finger is still dragging.
            guard !hidesRootTabBar, let nav = selectedNavigationController(),
                let coordinator = transitionCoordinator ?? nav.transitionCoordinator,
                let toVC = coordinator.viewController(forKey: .to), isDescendant(of: toVC),
                nav.viewControllers.first === toVC, let tabBarController = enclosingTabBarController(),
                tabBarController.isTabBarHidden
            else { return }
            reconcileTask?.cancel()
            settleCheckTask?.cancel()
            if coordinator.isInteractive {
                beginInteractivePopReveal(with: coordinator)
                return
            }
            let coordinatorID = ObjectIdentifier(coordinator)
            isRevealingForPopTransition = true
            activeRevealTransitionCoordinatorID = coordinatorID
            didRevealForActivePopTransition = false
            let shouldAnimate = animated || coordinator.isAnimated
            let didAnimate = coordinator.animate(
                alongsideTransition: { [weak self] _ in
                    guard let self else { return }
                    self.setRootTabBarHidden(false, animated: shouldAnimate)
                },
                completion: { [weak self] context in
                    self?.finishPopRevealTransition(coordinatorID: coordinatorID, isCancelled: context.isCancelled)
                })
            if !didAnimate {
                isRevealingForPopTransition = false
                activeRevealTransitionCoordinatorID = nil
                didRevealForActivePopTransition = false
                setRootTabBarHidden(false, animated: shouldAnimate)
            }
        }
        private func beginInteractivePopReveal(with coordinator: UIViewControllerTransitionCoordinator) {
            let coordinatorID = ObjectIdentifier(coordinator)
            if isRevealingForPopTransition, activeRevealTransitionCoordinatorID == coordinatorID {
                return
            }
            reconcileTask?.cancel()
            settleCheckTask?.cancel()
            isRevealingForPopTransition = true
            activeRevealTransitionCoordinatorID = coordinatorID
            didRevealForActivePopTransition = false
            coordinator.notifyWhenInteractionChanges { [weak self] context in
                guard let self, !context.isInteractive else { return }
                guard !context.isCancelled,
                    !self.didRevealForActivePopTransition,
                    self.activeRevealTransitionCoordinatorID == nil
                        || self.activeRevealTransitionCoordinatorID == coordinatorID,
                    !self.hidesRootTabBar
                else { return }
                self.didRevealForActivePopTransition = true
                self.setRootTabBarHidden(false, animated: true)
            }
            let didRegisterCompletion = coordinator.animate(alongsideTransition: nil) { [weak self] context in
                self?.finishPopRevealTransition(coordinatorID: coordinatorID, isCancelled: context.isCancelled)
            }
            if !didRegisterCompletion {
                isRevealingForPopTransition = false
                activeRevealTransitionCoordinatorID = nil
            }
        }
        private func finishPopRevealTransition(coordinatorID: ObjectIdentifier, isCancelled: Bool) {
            if activeRevealTransitionCoordinatorID == nil || activeRevealTransitionCoordinatorID == coordinatorID {
                isRevealingForPopTransition = false
                activeRevealTransitionCoordinatorID = nil
                didRevealForActivePopTransition = false
            }
            if isCancelled {
                setRootTabBarHidden(isDetailPresented || hidesRootTabBar, animated: false)
            } else {
                reconcile(animated: false)
            }
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            reconcile(animated: false)
            installRootTabTap()
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            enforceHiddenTabBarIfNeeded()
        }
        override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
            super.viewWillTransition(to: size, with: coordinator)
            coordinator.animate(
                alongsideTransition: { [weak self] _ in self?.enforceHiddenTabBarIfNeeded() },
                completion: { [weak self] _ in self?.reconcileAfterEnvironmentTransition() })
        }
        func installRootTabTap() {
            guard onRootTabTap != nil, let controller = enclosingTabBarController(),
                traitCollection.horizontalSizeClass != .regular
            else {
                removeRootTabTap()
                return
            }
            let tabBar = controller.tabBar
            if rootTabTap.view !== tabBar { tabBar.addGestureRecognizer(rootTabTap) }
        }
        private static func resolvedColorsMatch(_ lhs: UIColor?, _ rhs: UIColor?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case (nil, _), (_, nil): return false
            case let (l?, r?):
                if l === r { return true }
                for traits in comparisonTraits {
                    if !l.resolvedColor(with: traits).isEqual(r.resolvedColor(with: traits)) {
                        return false
                    }
                }
                return true
            }
        }
        func update(
            isDetailPresented: Bool, hidesRootTabBar: Bool, tabBarColorScheme: ColorScheme?,
            appTintColor: Color, displayedTabs: [AppTab], showsTabBarLabels: Bool?
        ) {
            let tintChanged: Bool
            if self.appTintColor == appTintColor {
                tintChanged = false
            } else {
                self.appTintColor = appTintColor
                let resolvedTintColor = UIColor(appTintColor)
                tintChanged = !Self.resolvedColorsMatch(self.tabBarTintColor, resolvedTintColor)
                self.tabBarTintColor = resolvedTintColor
            }
            let appearanceChanged =
                self.tabBarColorScheme != tabBarColorScheme
                || tintChanged
                || self.displayedTabs != displayedTabs
                || self.showsTabBarLabels != showsTabBarLabels
            self.tabBarColorScheme = tabBarColorScheme
            self.displayedTabs = displayedTabs
            self.showsTabBarLabels = showsTabBarLabels
            if let tabBarController = enclosingTabBarController() {
                syncTabBarInterfaceStyleIfNeeded(on: tabBarController, force: appearanceChanged)
            }
            if appearanceChanged {
                scheduleTabBarStyleResync()
            }
            guard self.isDetailPresented != isDetailPresented || self.hidesRootTabBar != hidesRootTabBar else {
                return
            }
            self.isDetailPresented = isDetailPresented
            self.hidesRootTabBar = hidesRootTabBar
            let shouldHide = isDetailPresented || hidesRootTabBar
            if shouldHide {
                isRevealingForPopTransition = false
                activeRevealTransitionCoordinatorID = nil
                didRevealForActivePopTransition = false
                reconcileSoon()
                return
            }
            if viewIfLoaded?.window != nil,
                let tabBarController = enclosingTabBarController(),
                isInSelectedTab(of: tabBarController),
                let navigationController = selectedNavigationController(),
                let coordinator = navigationController.transitionCoordinator
            {
                let coordinatorID = ObjectIdentifier(coordinator)
                if isRevealingForPopTransition,
                    activeRevealTransitionCoordinatorID == nil || activeRevealTransitionCoordinatorID == coordinatorID
                {
                    return
                }
                if coordinator.isInteractive {
                    beginInteractivePopReveal(with: coordinator)
                    return
                }
                reconcileTask?.cancel()
                settleCheckTask?.cancel()
                isRevealingForPopTransition = true
                activeRevealTransitionCoordinatorID = coordinatorID
                didRevealForActivePopTransition = false
                setRootTabBarHidden(false, animated: true)
                let didRegisterCompletion = coordinator.animate(alongsideTransition: nil) { [weak self] context in
                    self?.finishPopRevealTransition(coordinatorID: coordinatorID, isCancelled: context.isCancelled)
                }
                if !didRegisterCompletion {
                    isRevealingForPopTransition = false
                    activeRevealTransitionCoordinatorID = nil
                    didRevealForActivePopTransition = false
                }
                return
            }
            reconcileSoon()
        }
        func cleanup() {
            reconcileTask?.cancel()
            reconcileTask = nil
            settleCheckTask?.cancel()
            settleCheckTask = nil
            tabBarStyleResyncTask?.cancel()
            tabBarStyleResyncTask = nil
            isRevealingForPopTransition = false
            activeRevealTransitionCoordinatorID = nil
            didRevealForActivePopTransition = false
            hasSyncedTabBarStyle = false
            lastSyncedTabBarControllerID = nil
            lastSyncedTabCount = -1
            if let traitChangeRegistration {
                unregisterForTraitChanges(traitChangeRegistration)
                self.traitChangeRegistration = nil
            }
            removeRootTabTap()
        }
        func removeRootTabTap() { rootTabTap.view?.removeGestureRecognizer(rootTabTap) }
        // A minimized tab is a menu button with a non-nil accessibility value:
        // let its first tap only expand the tab bar without triggering scroll-to-top.
        // Once expanded, capture taps that leave a menu-only page or would
        // activate a Search field instead of reselecting the tab.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard onRootTabTap != nil, !isDetailPresented, !hidesRootTabBar, viewIfLoaded?.window != nil,
                (selectedNavigationController()?.viewControllers.count ?? 1) <= 1,
                let controller = enclosingTabBarController()
            else { return false }
            guard
                let selectedTitle = [
                    controller.selectedTab?.accessibilityLabel,
                    controller.selectedTab?.title,
                    controller.selectedViewController?.tabBarItem.accessibilityLabel,
                    controller.selectedViewController?.tabBarItem.title,
                    controller.tabBar.selectedItem?.accessibilityLabel,
                    controller.tabBar.selectedItem?.title,
                ].compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty })
            else { return false }
            let tabBar = controller.tabBar
            var touchedView = touch.view
            while let candidate = touchedView, candidate !== tabBar {
                if candidate.accessibilityLabel == selectedTitle, candidate.accessibilityTraits.contains(.button) {
                    let isCollapsed = candidate.accessibilityValue != nil
                    if isCollapsed {
                        guard isSearchTab else { return false }
                        rootTabTap.cancelsTouchesInView = true
                        return true
                    }
                    guard capturesSelectedTabTap else { return false }
                    rootTabTap.cancelsTouchesInView = true
                    return true
                }
                touchedView = candidate.superview
            }
            return false
        }
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool { true }
        @objc private func handleRootTabTap() {
            guard !isDetailPresented, !hidesRootTabBar else { return }
            onRootTabTap?()
        }
        private func scheduleTabBarStyleResync() {
            tabBarStyleResyncTask?.cancel()
            tabBarStyleResyncTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self, let tabBarController = self.enclosingTabBarController() else {
                    return
                }
                self.syncTabBarInterfaceStyleIfNeeded(on: tabBarController, force: true)
            }
        }
        private func reconcileSoon() {
            reconcileTask?.cancel()
            settleCheckTask?.cancel()
            reconcileTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self, self.viewIfLoaded?.window != nil,
                    let tabBarController = self.enclosingTabBarController(),
                    self.isInSelectedTab(of: tabBarController),
                    let navigationController = self.selectedNavigationController()
                else { return }
                let coordinator = navigationController.transitionCoordinator
                let shouldHide = self.isDetailPresented || self.hidesRootTabBar
                if !shouldHide, let coordinator {
                    let coordinatorID = ObjectIdentifier(coordinator)
                    if self.isRevealingForPopTransition,
                        self.activeRevealTransitionCoordinatorID == nil
                            || self.activeRevealTransitionCoordinatorID == coordinatorID
                    {
                        return
                    }
                    if coordinator.isInteractive {
                        self.beginInteractivePopReveal(with: coordinator)
                        return
                    }
                }
                let animated = coordinator != nil
                self.setRootTabBarHidden(shouldHide, animated: animated)
                if let coordinator {
                    coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                        self?.reconcileSettledState()
                    }
                } else if shouldHide && !self.hidesRootTabBar {
                    self.schedulePostPushSettleCheck()
                }
            }
        }
        private func schedulePostPushSettleCheck() {
            settleCheckTask?.cancel()
            settleCheckTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, let self else { return }
                self.reconcileSettledState()
            }
        }
        private func reconcileAfterEnvironmentTransition() {
            guard viewIfLoaded?.window != nil, let tabBarController = enclosingTabBarController(),
                isInSelectedTab(of: tabBarController)
            else { return }
            reconcileSettledState()
        }
        private func reconcileSettledState() {
            guard !isRevealingForPopTransition, viewIfLoaded?.window != nil,
                let tabBarController = enclosingTabBarController(),
                isInSelectedTab(of: tabBarController),
                let navigationController = selectedNavigationController()
            else { return }
            if let coordinator = navigationController.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                    self?.reconcileSettledState()
                }
                return
            }
            let actuallyHasDetail = navigationController.viewControllers.count > 1
            let shouldHide = hidesRootTabBar || (isDetailPresented && actuallyHasDetail)
            setRootTabBarHidden(shouldHide, animated: false)
        }
        private func reconcile(animated: Bool) {
            guard viewIfLoaded?.window != nil, let tabBarController = enclosingTabBarController(),
                isInSelectedTab(of: tabBarController),
                let navigationController = selectedNavigationController()
            else { return }
            if !hidesRootTabBar && navigationController.transitionCoordinator == nil
                && navigationController.viewControllers.count <= 1
            {
                setRootTabBarHidden(false, animated: animated)
                return
            }
            setRootTabBarHidden(isDetailPresented || hidesRootTabBar, animated: animated)
        }
        private func setRootTabBarHidden(_ hidden: Bool, animated: Bool) {
            guard let tabBarController = enclosingTabBarController() else { return }
            syncTabBarInterfaceStyleIfNeeded(on: tabBarController)
            if tabBarController.isTabBarHidden != hidden {
                tabBarController.setTabBarHidden(hidden, animated: animated)
            }
        }
        /// Pins the root `UITabBar`'s interface style to the app's resolved content appearance so temporary dark
        /// window overrides on video/portrait-feed routes never turn the hidden `UITabBar` dark and cause a
        /// black-to-white flash when popping back to Light Mode Home.
        private static let highContrastUnselectedTabTintColor = UIColor { traitCollection in
            traitCollection.userInterfaceStyle == .dark
                ? UIColor(white: 1.0, alpha: 0.88)
                : UIColor(white: 0.0, alpha: 0.86)
        }
        private var resolvedTargetUserInterfaceStyle: UIUserInterfaceStyle {
            switch tabBarColorScheme {
            case .dark: return .dark
            case .light: return .light
            case nil: return .unspecified
            @unknown default: return .unspecified
            }
        }
        private func needsTabBarStyleSync(on tabBarController: UITabBarController) -> Bool {
            let targetStyle = resolvedTargetUserInterfaceStyle
            let tabBar = tabBarController.tabBar
            if !hasSyncedTabBarStyle
                || lastSyncedTabBarControllerID != ObjectIdentifier(tabBarController)
                || lastSyncedTabCount != tabBarController.tabs.count
                || tabBar.overrideUserInterfaceStyle != targetStyle
            {
                return true
            }
            if targetStyle != .unspecified, tabBar.traitCollection.userInterfaceStyle != targetStyle {
                return true
            }
            return false
        }
        private func syncTabBarInterfaceStyleIfNeeded(
            on tabBarController: UITabBarController, force: Bool = false
        ) {
            guard force || needsTabBarStyleSync(on: tabBarController) else { return }
            let controllerID = ObjectIdentifier(tabBarController)
            let tabCount = tabBarController.tabs.count
            let wasSyncedForController =
                hasSyncedTabBarStyle
                && lastSyncedTabBarControllerID == controllerID
                && lastSyncedTabCount == tabCount
            syncTabBarInterfaceStyle(on: tabBarController)
            hasSyncedTabBarStyle = true
            lastSyncedTabBarControllerID = controllerID
            lastSyncedTabCount = tabCount
            if !wasSyncedForController && !force {
                scheduleTabBarStyleResync()
            }
        }
        private func syncTabBarInterfaceStyle(on tabBarController: UITabBarController) {
            let targetStyle = resolvedTargetUserInterfaceStyle
            let tabBar = tabBarController.tabBar
            // Native tab bar selection follows the same adaptive theme token as SwiftUI.
            // Unselected icons retain the existing neutral high-contrast color.
            if !Self.resolvedColorsMatch(tabBar.tintColor, tabBarTintColor) {
                tabBar.tintColor = tabBarTintColor
            }
            if tabBar.unselectedItemTintColor !== Self.highContrastUnselectedTabTintColor {
                tabBar.unselectedItemTintColor = Self.highContrastUnselectedTabTintColor
            }
            let effectiveShowsLabels = showsTabBarLabels ?? LibraryStore.defaultShowsTabBarLabels
            let nonSearchDisplayedTabs = displayedTabs.filter { $0 != .search }
            var nonSearchTabIndex = 0
            for uiTab in tabBarController.tabs {
                if uiTab is UISearchTab {
                    continue
                }
                let positionalFallback =
                    nonSearchTabIndex < nonSearchDisplayedTabs.count
                    ? nonSearchDisplayedTabs[nonSearchTabIndex] : nil
                nonSearchTabIndex += 1
                guard let appTab = Self.resolvedAppTab(for: uiTab) ?? positionalFallback else {
                    continue
                }
                if uiTab.accessibilityIdentifier != appTab.tabBarIdentity {
                    uiTab.accessibilityIdentifier = appTab.tabBarIdentity
                }
                if uiTab.accessibilityLabel != appTab.title {
                    uiTab.accessibilityLabel = appTab.title
                }
                if let showsTabBarLabels {
                    let targetTitle = showsTabBarLabels ? appTab.title : ""
                    if uiTab.title != targetTitle {
                        uiTab.title = targetTitle
                    }
                }
                let unselected = appTab.tabBarIconImage(isSelected: false, showsLabel: effectiveShowsLabels)
                let selected = appTab.tabBarIconImage(isSelected: true, showsLabel: effectiveShowsLabels)
                if uiTab.image !== unselected {
                    uiTab.image = unselected
                }
                if uiTab.selectedImage !== selected {
                    uiTab.selectedImage = selected
                }
            }
            if tabBar.overrideUserInterfaceStyle != targetStyle {
                UIView.performWithoutAnimation {
                    tabBar.overrideUserInterfaceStyle = targetStyle
                    tabBar.updateTraitsIfNeeded()
                }
            } else if targetStyle != .unspecified, tabBar.traitCollection.userInterfaceStyle != targetStyle {
                UIView.performWithoutAnimation {
                    tabBar.updateTraitsIfNeeded()
                }
            }
        }
        private func enforceHiddenTabBarIfNeeded() {
            guard !isRevealingForPopTransition, viewIfLoaded?.window != nil,
                let tabBarController = enclosingTabBarController(),
                isInSelectedTab(of: tabBarController),
                let navigationController = selectedNavigationController()
            else { return }
            let hasDetailOrTransition =
                navigationController.viewControllers.count > 1 || navigationController.transitionCoordinator != nil
            if hidesRootTabBar || (isDetailPresented && hasDetailOrTransition) {
                if !tabBarController.isTabBarHidden { tabBarController.setTabBarHidden(true, animated: false) }
            } else if !isDetailPresented, !hidesRootTabBar, tabBarController.isTabBarHidden,
                navigationController.transitionCoordinator == nil,
                navigationController.viewControllers.count <= 1
            {
                tabBarController.setTabBarHidden(false, animated: false)
            }
        }
        private func isInSelectedTab(of tabBarController: UITabBarController) -> Bool {
            guard let selected = tabBarController.selectedViewController else { return true }
            return isDescendant(of: selected)
        }
        private func isDescendant(of ancestor: UIViewController) -> Bool {
            var current: UIViewController? = self
            while let candidate = current {
                if candidate === ancestor { return true }
                current = candidate.parent
            }
            return false
        }
        private func enclosingTabBarController() -> UITabBarController? {
            if let tabBarController { return tabBarController }
            var responder: UIResponder? = view
            while let current = responder {
                if let tabBarController = current as? UITabBarController { return tabBarController }
                responder = current.next
            }
            return nil
        }
        private func selectedNavigationController() -> UINavigationController? {
            guard let selected = enclosingTabBarController()?.selectedViewController else { return nil }
            return navigationController(in: selected)
        }
        private func navigationController(in controller: UIViewController) -> UINavigationController? {
            if let navigationController = controller as? UINavigationController { return navigationController }
            if let splitController = controller as? UISplitViewController {
                return navigationController(inSplitViewController: splitController)
            }
            for child in controller.children {
                if let navigationController = navigationController(in: child) { return navigationController }
            }
            return nil
        }
        private func navigationController(inSplitViewController split: UISplitViewController) -> UINavigationController? {
            var candidates: [UINavigationController] = []
            func appendCandidates(from vc: UIViewController?) {
                guard let vc else { return }
                if let nav = vc as? UINavigationController {
                    // Visit nested navigation controllers first (e.g., detail NavigationStack inside compact column).
                    for child in nav.viewControllers {
                        appendCandidates(from: child)
                    }
                    if !candidates.contains(where: { $0 === nav }) {
                        candidates.append(nav)
                    }
                    return
                }
                for child in vc.children {
                    appendCandidates(from: child)
                }
            }
            appendCandidates(from: split.viewController(for: .secondary))
            appendCandidates(from: split.viewController(for: .supplementary))
            if split.isCollapsed {
                appendCandidates(from: split.viewController(for: .compact))
            }
            appendCandidates(from: split.viewController(for: .primary))
            for vc in split.viewControllers.reversed() {
                appendCandidates(from: vc)
            }
            if let transitioning = candidates.first(where: { $0.transitionCoordinator != nil }) {
                return transitioning
            }
            if isDetailPresented, let pushed = candidates.first(where: { $0.viewControllers.count > 1 }) {
                return pushed
            }
            return candidates.first
        }
    }
}
