import Combine
import SwiftUI
import UIKit
import UserNotifications

@MainActor final class PlayerHostWindow: UIWindow {}

@MainActor enum AppOrientationLock {
    private(set) static var supportedOrientations: UIInterfaceOrientationMask = .portrait
    static func update(
        to orientations: UIInterfaceOrientationMask, in scene: UIWindowScene?, requestsGeometryUpdate: Bool = false
    ) {
        let didChange = supportedOrientations != orientations
        supportedOrientations = orientations
        let targetScenes = scenes(matching: scene)
        guard didChange || requestsGeometryUpdate else { return }
        requestInterfaceUpdates(in: targetScenes)
        if requestsGeometryUpdate { requestGeometryUpdate(to: orientations, in: targetScenes) }
    }
    static func resolvedSupportedOrientations(for window: UIWindow?) -> UIInterfaceOrientationMask {
        if let scene = window?.windowScene,
           let leaseMask = VideoFullscreenOrientationLease.shared.supportedInterfaceOrientations(for: scene)
        {
            return leaseMask
        }
        if supportedOrientations != .portrait { return supportedOrientations }
        if AdaptiveLayoutPolicy.allowsUnrestrictedRootOrientation(for: window) {
            return window?.traitCollection.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
        }
        return .portrait
    }
    static func resolvedSupportedOrientations(for scene: UIWindowScene) -> UIInterfaceOrientationMask {
        if let leaseMask = VideoFullscreenOrientationLease.shared.supportedInterfaceOrientations(for: scene) {
            return leaseMask
        }
        if supportedOrientations != .portrait { return supportedOrientations }
        if let window = primaryOrientationWindow(in: scene),
           AdaptiveLayoutPolicy.allowsUnrestrictedRootOrientation(for: window)
        {
            return window.traitCollection.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
        }
        return .portrait
    }
    static func restorePortrait(in scene: UIWindowScene? = nil) {
        let targetScenes = scenes(matching: scene)
        let compactPortraitScenes = targetScenes.filter {
            !AdaptiveLayoutPolicy.allowsUnrestrictedRootOrientation(for: primaryOrientationWindow(in: $0))
        }
        let needsGeometryUpdate = compactPortraitScenes.contains {
            !$0.effectiveGeometry.interfaceOrientation.isPortrait
        }
        guard supportedOrientations != .portrait || needsGeometryUpdate else { return }
        supportedOrientations = .portrait
        requestInterfaceUpdates(in: targetScenes)
        if needsGeometryUpdate { requestGeometryUpdate(to: .portrait, in: compactPortraitScenes) }
    }
    nonisolated static func shouldSnapSceneToPortraitOnDisplayTransition(
        supportedOrientations: UIInterfaceOrientationMask, allowsUnrestrictedRootOrientation: Bool,
        isScenePortrait: Bool
    ) -> Bool { supportedOrientations == .portrait && !allowsUnrestrictedRootOrientation && !isScenePortrait }
    static func reconcileDisplayOrientation(in scene: UIWindowScene? = nil) {
        let targetScenes = scenes(matching: scene)
        guard !targetScenes.isEmpty else { return }
        requestInterfaceUpdates(in: targetScenes)
        let scenesToSnapPortrait = targetScenes.filter { candidateScene in
            shouldSnapSceneToPortraitOnDisplayTransition(
                supportedOrientations: supportedOrientations,
                allowsUnrestrictedRootOrientation: AdaptiveLayoutPolicy.allowsUnrestrictedRootOrientation(
                    for: primaryOrientationWindow(in: candidateScene)),
                isScenePortrait: candidateScene.effectiveGeometry.interfaceOrientation.isPortrait)
        }
        if !scenesToSnapPortrait.isEmpty { requestGeometryUpdate(to: .portrait, in: scenesToSnapPortrait) }
    }
    static func requestGeometryUpdate(
        to orientations: UIInterfaceOrientationMask, in scene: UIWindowScene?,
        onError: (@MainActor (Error) -> Void)? = nil
    ) { requestGeometryUpdate(to: orientations, in: scenes(matching: scene), onError: onError) }
    private static func primaryOrientationWindow(in scene: UIWindowScene) -> UIWindow? {
        scene.windows.first { $0.isKeyWindow && $0.participatesInAppOrientationChrome }
            ?? scene.windows.first(where: \.participatesInAppOrientationChrome)
    }
    private static func scenes(matching scene: UIWindowScene?) -> [UIWindowScene] {
        scene.map { [$0] } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    }
    private static func requestInterfaceUpdates(in scenes: [UIWindowScene]) {
        for controller in scenes.flatMap(\.windows).filter(\.participatesInAppOrientationChrome).compactMap(
            \.rootViewController)
        {
            var cursor: UIViewController? = controller
            while let current = cursor {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                current.setNeedsUpdateOfHomeIndicatorAutoHidden()
                cursor = current.presentedViewController
            }
        }
    }
    private static func requestGeometryUpdate(
        to orientations: UIInterfaceOrientationMask, in scenes: [UIWindowScene],
        onError: (@MainActor (Error) -> Void)? = nil
    ) {
        for scene in scenes {
            scene.requestGeometryUpdate(UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: orientations)) {
                error in if let onError { Task { @MainActor in onError(error) } }
            }
        }
    }
}

extension UIWindow {
    fileprivate var participatesInAppOrientationChrome: Bool { !isHidden && alpha > 0 && !(self is PlayerHostWindow) }
}

@MainActor final class AppSceneDelegate: NSObject, UIWindowSceneDelegate {
    @objc(supportedInterfaceOrientationsForWindowScene:)
    func supportedInterfaceOrientations(for windowScene: UIWindowScene) -> UIInterfaceOrientationMask {
        AppOrientationLock.resolvedSupportedOrientations(for: windowScene)
    }
    func windowScene(
        _ windowScene: UIWindowScene,
        didUpdate coordinateSpace: any UICoordinateSpace,
        interfaceOrientation previousInterfaceOrientation: UIInterfaceOrientation,
        traitCollection previousTraitCollection: UITraitCollection
    ) {
        guard #unavailable(iOS 26.0) else { return }
        VideoFullscreenOrientationLease.shared.enforceActiveOrientationIfNeeded(in: windowScene)
        NativeFullscreenOrientationLease.shared.enforceActiveOrientationIfNeeded(in: windowScene)
    }
    @available(iOS 26.0, *)
    func windowScene(
        _ windowScene: UIWindowScene,
        didUpdateEffectiveGeometry previousEffectiveGeometry: UIWindowScene.Geometry
    ) {
        VideoFullscreenOrientationLease.shared.enforceActiveOrientationIfNeeded(in: windowScene)
        NativeFullscreenOrientationLease.shared.enforceActiveOrientationIfNeeded(in: windowScene)
    }
}

@MainActor final class AppDelegate: NSObject, UIApplicationDelegate {
    private var hasRegisteredSceneLifecycleObservers = false
    isolated deinit { if hasRegisteredSceneLifecycleObservers { NotificationCenter.default.removeObserver(self) } }
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        if connectingSceneSession.role == .windowApplication {
            configuration.delegateClass = AppSceneDelegate.self
        }
        return configuration
    }
    func application(
        _ application: UIApplication,
        willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UIWindow.appearance().backgroundColor = LaunchAppearance.backgroundColor
        UINavigationBar.appearance().tintColor = .label
        UIToolbar.appearance().tintColor = .label
        return true
    }
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        LaunchAppearance.applyToConnectedWindows()
        if !hasRegisteredSceneLifecycleObservers {
            hasRegisteredSceneLifecycleObservers = true
            let center = NotificationCenter.default
            center.addObserver(
                self, selector: #selector(handleSceneDidEnterBackgroundNotification(_:)),
                name: UIScene.didEnterBackgroundNotification, object: nil)
            center.addObserver(
                self, selector: #selector(handleSceneWillEnterForegroundNotification(_:)),
                name: UIScene.willEnterForegroundNotification, object: nil)
        }
        AppMemoryPressureMonitor.shared.start()
        Task { @MainActor in
            PlayerSystemMediaControls.clear()
            let retiredCleanupFlagKey = "cc.bili.dailyPicks.retiredReminderCleaned.v1"
            if !UserDefaults.standard.bool(forKey: retiredCleanupFlagKey) {
                let retiredDailyPicksReminderIDs = ["cc.bili.dailyPicks.dailyReminder"]
                let notificationCenter = UNUserNotificationCenter.current()
                notificationCenter.removePendingNotificationRequests(withIdentifiers: retiredDailyPicksReminderIDs)
                notificationCenter.removeDeliveredNotifications(withIdentifiers: retiredDailyPicksReminderIDs)
                UserDefaults.standard.set(true, forKey: retiredCleanupFlagKey)
            }
        }
        return true
    }
    @objc private func handleSceneDidEnterBackgroundNotification(_ notification: Notification) {
        _ = handleSceneDidEnterBackground(notification)
    }
    @objc private func handleSceneWillEnterForegroundNotification(_ notification: Notification) {
        handleSceneWillEnterForeground(notification)
    }
    @discardableResult func handleSceneDidEnterBackground(_ notification: Notification) -> Bool {
        let app = UIApplication.shared
        let context = Self.makeSceneLifecycleEvaluationContext(
            for: notification, activePlayerWindowScene: ActivePlaybackCoordinator.shared.activePlayerWindowScene,
            connectedScenes: app.connectedScenes, applicationState: app.applicationState)
        guard Self.shouldPauseActivePlaybackForSceneDidEnterBackground(context) else {
            let role = (notification.object as? UIWindowScene)?.session.role.rawValue ?? "none"
            PlayerMetricsLog.diagnostic(
                "appLifecycle ignoreSceneBackground role=\(role) matchingPlayer=\(context.matchesActivePlayerWindowScene) hasActiveScene=\(context.hasActivePlayerWindowScene) otherFG=\(context.hasOtherForegroundApplicationScene) appState=\(context.applicationState.rawValue)"
            )
            return false
        }
        return ActivePlaybackCoordinator.shared.pauseActivePlaybackForAppBackground()
    }
    func handleSceneWillEnterForeground(_ notification: Notification) {
        if AppOrientationLock.supportedOrientations == .portrait {
            AppOrientationLock.reconcileDisplayOrientation(in: notification.object as? UIWindowScene)
        }
        let app = UIApplication.shared
        let context = Self.makeSceneLifecycleEvaluationContext(
            for: notification, activePlayerWindowScene: ActivePlaybackCoordinator.shared.activePlayerWindowScene,
            connectedScenes: app.connectedScenes, applicationState: app.applicationState)
        if Self.shouldRestoreActivePlaybackForSceneWillEnterForeground(context) {
            ActivePlaybackCoordinator.shared.restoreActivePlaybackForAppForeground()
        }
    }
    struct SceneLifecycleEvaluationContext {
        let hasNotificationObject, isWindowScene, isApplicationWindowScene, hasPrimaryAppWindow: Bool
        let matchesActivePlayerWindowScene, hasActivePlayerWindowScene, hasOtherForegroundApplicationScene: Bool
        let applicationState: UIApplication.State
    }
    static func makeSceneLifecycleEvaluationContext(
        for notification: Notification, activePlayerWindowScene: UIWindowScene?, connectedScenes: Set<UIScene>,
        applicationState: UIApplication.State
    ) -> SceneLifecycleEvaluationContext {
        let object = notification.object
        let windowScene = object as? UIWindowScene
        let isAppScene = windowScene?.session.role == .windowApplication
        let hasPrimaryWindow = windowScene?.windows.contains { !($0 is PlayerHostWindow) } ?? false
        let matchesActive =
            (windowScene != nil && activePlayerWindowScene != nil) && (windowScene === activePlayerWindowScene)
        let hasOtherFG = connectedScenes.compactMap { $0 as? UIWindowScene }.contains { candidate in
            candidate !== windowScene && candidate.session.role == .windowApplication
                && (candidate.activationState == .foregroundActive || candidate.activationState == .foregroundInactive)
                && candidate.windows.contains { !($0 is PlayerHostWindow) }
        }
        return SceneLifecycleEvaluationContext(
            hasNotificationObject: object != nil, isWindowScene: windowScene != nil,
            isApplicationWindowScene: isAppScene, hasPrimaryAppWindow: hasPrimaryWindow,
            matchesActivePlayerWindowScene: matchesActive, hasActivePlayerWindowScene: activePlayerWindowScene != nil,
            hasOtherForegroundApplicationScene: hasOtherFG, applicationState: applicationState)
    }
    static func shouldPauseActivePlaybackForSceneDidEnterBackground(_ context: SceneLifecycleEvaluationContext) -> Bool
    {
        guard context.hasNotificationObject else {
            return context.applicationState != .active && !context.hasOtherForegroundApplicationScene
        }
        guard context.isWindowScene, context.isApplicationWindowScene else { return false }
        return context.hasActivePlayerWindowScene
            ? context.matchesActivePlayerWindowScene
            : (context.hasPrimaryAppWindow && !context.hasOtherForegroundApplicationScene)
    }
    static func shouldRestoreActivePlaybackForSceneWillEnterForeground(_ context: SceneLifecycleEvaluationContext)
        -> Bool
    {
        guard context.hasNotificationObject else { return true }
        guard context.isWindowScene, context.isApplicationWindowScene else { return false }
        return context.hasActivePlayerWindowScene ? context.matchesActivePlayerWindowScene : context.hasPrimaryAppWindow
    }
    func applicationWillTerminate(_ application: UIApplication) {
        ActivePlaybackCoordinator.shared.stopActivePlayback()
        PlayerSystemMediaControls.clear()
    }
    func applicationDidEnterBackground(_ application: UIApplication) {
        ActivePlaybackCoordinator.shared.pauseActivePlaybackForAppBackground()
    }
    func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
        ActivePlaybackCoordinator.shared.pauseActivePlaybackForAppBackground(pausesActivePictureInPicture: true)
    }
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?)
        -> UIInterfaceOrientationMask
    { AppOrientationLock.resolvedSupportedOrientations(for: window) }
    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        MemoryPressureEvictionCoordinator.evict(
            level: .warning,
            cancelInFlightImageLoads: true,
            cleansTemporaryFiles: false)
    }
}

@MainActor enum LaunchAppearance {
    static let backgroundColor =
        UIColor(named: "CiliciliDynamicLaunchBackground")
        ?? UIColor { UIColor.systemBackground.resolvedColor(with: $0) }
    static func apply(to window: UIWindow?) { window?.backgroundColor = backgroundColor }
    static func applyToConnectedWindows() {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).forEach(apply(to:))
    }
}

struct NavigationHistoryEntry: Identifiable, Equatable {
    let id: ObjectIdentifier
    let depth: Int
    let title: String
}

nonisolated enum NavigationHistoryDestinationRole: Equatable, Sendable {
    case page
    case video
}

@MainActor final class NavigationHistoryCallerReference: ObservableObject {
    weak var hostingController: UIViewController?
    weak var navigationController: UINavigationController?
    init(
        hostingController: UIViewController? = nil, navigationController: UINavigationController? = nil
    ) {
        self.hostingController = hostingController
        self.navigationController = navigationController
    }
    func update(hostingController: UIViewController, navigationController: UINavigationController) {
        self.hostingController = hostingController
        self.navigationController = navigationController
    }
}

@MainActor final class NavigationHistoryController: ObservableObject {
    struct VideoOriginReturnPlan: Equatable {
        let pathDepth: Int
        let removalCount: Int
        let activeControllerID: ObjectIdentifier
        let targetControllerID: ObjectIdentifier
    }

    @Published private(set) var entries: [NavigationHistoryEntry] = []
    weak var navigationController: UINavigationController?
    private var titles: [ObjectIdentifier: String] = [:]
    private var roles: [ObjectIdentifier: NavigationHistoryDestinationRole] = [:]
    func register(title: String, controller: UIViewController, in navigation: UINavigationController) {
        guard navigationController == nil || navigationController === navigation else { return }
        navigationController = navigation
        let id = ObjectIdentifier(controller)
        titles[id] = title
        if roles[id] == nil { roles[id] = .page }
    }
    func register(role: NavigationHistoryDestinationRole, controller: UIViewController, in navigation: UINavigationController) {
        guard navigationController == nil || navigationController === navigation else { return }
        navigationController = navigation
        roles[ObjectIdentifier(controller)] = role
    }
    func refresh(pathDepth: Int, rootTitle: String) {
        guard let controllers = navigationController?.viewControllers, controllers.count == pathDepth + 1 else {
            if !entries.isEmpty { entries = [] }
            return
        }
        let liveIDs = Set(controllers.map(ObjectIdentifier.init))
        titles = titles.filter { liveIDs.contains($0.key) }
        roles = roles.filter { liveIDs.contains($0.key) }
        let history = controllers.dropLast().enumerated().reversed().map { depth, controller in
            NavigationHistoryEntry(
                id: ObjectIdentifier(controller), depth: depth,
                title: depth == 0
                    ? rootTitle
                    : titles[ObjectIdentifier(controller)] ?? Self.pageTitle(in: controller) ?? controller
                        .navigationItem.title ?? controller.title ?? "页面")
        }
        if entries != history { entries = history }
    }
    private static func pageTitle(in controller: UIViewController) -> String? {
        var children = controller.children
        while let child = children.first {
            children.removeFirst()
            if let probe = child as? NavigationHistoryTitleProbe.Controller { return probe.historyTitle }
            children.append(contentsOf: child.children)
        }
        return nil
    }
    func removalCount(to entry: NavigationHistoryEntry, pathDepth: Int) -> Int? {
        guard let navigationController, navigationController.transitionCoordinator == nil,
            navigationController.viewControllers.count == pathDepth + 1, entry.depth >= 0, entry.depth < pathDepth,
            ObjectIdentifier(navigationController.viewControllers[entry.depth]) == entry.id
        else { return nil }
        return pathDepth - entry.depth
    }
    private func activeCallerController(for caller: NavigationHistoryCallerReference?) -> UIViewController? {
        guard let navigationController, let callerNavigation = caller?.navigationController,
            callerNavigation === navigationController, let callerController = caller?.hostingController
        else { return nil }
        let controllers = navigationController.viewControllers
        var cursor: UIViewController? = callerController
        while let controller = cursor {
            if controllers.contains(where: { $0 === controller }) {
                return controller === controllers.last ? controller : nil
            }
            if controller is UINavigationController || controller is UITabBarController { break }
            cursor = controller.parent
        }
        return nil
    }
    func callerMatchesOwningStack(_ caller: NavigationHistoryCallerReference?) -> Bool {
        activeCallerController(for: caller) != nil
    }
    func videoOriginReturnPlan(pathDepth: Int, caller: NavigationHistoryCallerReference?) -> VideoOriginReturnPlan? {
        guard let navigationController, navigationController.transitionCoordinator == nil,
            let active = activeCallerController(for: caller)
        else { return nil }
        let controllers = navigationController.viewControllers
        guard pathDepth > 0, controllers.count == pathDepth + 1, controllers.last === active,
            roles[ObjectIdentifier(active)] == .video
        else { return nil }
        var headIndex = controllers.count - 1
        while headIndex > 0, roles[ObjectIdentifier(controllers[headIndex - 1])] == .video {
            headIndex -= 1
        }
        let targetIndex = headIndex - 1
        guard targetIndex >= 0 else { return nil }
        let target = controllers[targetIndex]
        guard roles[ObjectIdentifier(target)] == .page else { return nil }
        let removalCount = pathDepth - targetIndex
        guard removalCount > 0, removalCount <= pathDepth else { return nil }
        return VideoOriginReturnPlan(
            pathDepth: pathDepth, removalCount: removalCount,
            activeControllerID: ObjectIdentifier(active), targetControllerID: ObjectIdentifier(target))
    }
    func validateVideoOriginReturnPlan(
        _ plan: VideoOriginReturnPlan, pathDepth: Int, caller: NavigationHistoryCallerReference?
    ) -> Bool {
        guard let navigationController, navigationController.transitionCoordinator == nil,
            plan.pathDepth == pathDepth, plan.removalCount > 0, pathDepth >= plan.removalCount,
            navigationController.viewControllers.count == pathDepth + 1,
            let active = activeCallerController(for: caller),
            ObjectIdentifier(active) == plan.activeControllerID
        else { return false }
        let controllers = navigationController.viewControllers
        let targetIndex = pathDepth - plan.removalCount
        guard targetIndex >= 0, targetIndex < controllers.count,
            ObjectIdentifier(controllers[targetIndex]) == plan.targetControllerID,
            roles[plan.activeControllerID] == .video, roles[plan.targetControllerID] == .page
        else { return false }
        return true
    }
}

struct NavigationHistoryContext {
    let controller: NavigationHistoryController
    let path: Binding<NavigationPath>
    let rootTitle: String
    func refresh() { controller.refresh(pathDepth: path.wrappedValue.count, rootTitle: rootTitle) }
    func pop(to entry: NavigationHistoryEntry) {
        guard let count = controller.removalCount(to: entry, pathDepth: path.wrappedValue.count) else { return }
        path.wrappedValue.removeLast(count)
    }
    func popOne() { if !path.wrappedValue.isEmpty { path.wrappedValue.removeLast() } }
    func ownsCaller(_ caller: NavigationHistoryCallerReference?) -> Bool {
        controller.callerMatchesOwningStack(caller)
    }
    func prepareReturnToOrigin(caller: NavigationHistoryCallerReference?)
        -> NavigationHistoryController.VideoOriginReturnPlan?
    {
        controller.videoOriginReturnPlan(pathDepth: path.wrappedValue.count, caller: caller)
    }
    @discardableResult
    func commitReturnToOrigin(
        _ plan: NavigationHistoryController.VideoOriginReturnPlan,
        caller: NavigationHistoryCallerReference?, beforePop: (() -> Void)? = nil
    ) -> Bool {
        let pathDepth = path.wrappedValue.count
        guard controller.validateVideoOriginReturnPlan(plan, pathDepth: pathDepth, caller: caller) else { return false }
        beforePop?()
        path.wrappedValue.removeLast(plan.removalCount)
        return true
    }
    @discardableResult
    func returnToOrigin(caller: NavigationHistoryCallerReference?, beforePop: (() -> Void)? = nil) -> Bool {
        guard let plan = prepareReturnToOrigin(caller: caller) else { return false }
        return commitReturnToOrigin(plan, caller: caller, beforePop: beforePop)
    }
}

extension EnvironmentValues {
    @Entry var navigationHistoryBackAction: (() -> Void)? = nil
    @Entry var navigationHistoryReturnToOriginAction: (() -> Void)? = nil
    @Entry var navigationHistoryContext: NavigationHistoryContext? = nil
}

extension View {
    func navigationHistoryStack(path: Binding<NavigationPath>, rootTitle: String) -> some View {
        modifier(NavigationHistoryStackModifier(path: path, rootTitle: rootTitle))
    }
    func navigationHistoryTitle(_ title: String) -> some View {
        modifier(NavigationHistoryTitleModifier(title: title, role: nil, caller: nil))
    }
    func navigationHistoryRole(_ role: NavigationHistoryDestinationRole) -> some View {
        modifier(NavigationHistoryTitleModifier(title: nil, role: role, caller: nil))
    }
    func navigationHistoryCaller(_ caller: NavigationHistoryCallerReference) -> some View {
        modifier(NavigationHistoryTitleModifier(title: nil, role: nil, caller: caller))
    }
}

private struct NavigationHistoryStackModifier: ViewModifier {
    let path: Binding<NavigationPath>
    let rootTitle: String
    @StateObject private var controller = NavigationHistoryController()
    func body(content: Content) -> some View {
        content.environment(
            \.navigationHistoryContext,
            NavigationHistoryContext(controller: controller, path: path, rootTitle: rootTitle)
        ).onChange(of: path.wrappedValue.count) { _, _ in
            controller.refresh(pathDepth: path.wrappedValue.count, rootTitle: rootTitle)
        }.onAppear { controller.refresh(pathDepth: path.wrappedValue.count, rootTitle: rootTitle) }
    }
}

private struct NavigationHistoryTitleModifier: ViewModifier {
    let title: String?
    let role: NavigationHistoryDestinationRole?
    let caller: NavigationHistoryCallerReference?
    @Environment(\.navigationHistoryContext) private var history
    func body(content: Content) -> some View {
        content.background {
            NavigationHistoryTitleProbe(title: title, role: role, caller: caller, history: history)
                .allowsHitTesting(false)
        }
    }
}

private struct NavigationHistoryTitleProbe: UIViewControllerRepresentable {
    let title: String?
    let role: NavigationHistoryDestinationRole?
    let caller: NavigationHistoryCallerReference?
    let history: NavigationHistoryContext?
    func makeUIViewController(context: Context) -> Controller {
        Controller(title: title, role: role, caller: caller, history: history)
    }
    func updateUIViewController(_ controller: Controller, context: Context) {
        let inputsChanged =
            controller.historyTitle != title
            || controller.role != role
            || controller.caller !== caller
            || controller.history?.controller !== history?.controller
        controller.historyTitle = title
        controller.role = role
        controller.caller = caller
        controller.history = history
        if inputsChanged {
            controller.markNeedsRegistration()
        }
        if inputsChanged || !controller.hasRegisteredWithNavigationController {
            controller.scheduleRefresh()
        }
    }
    final class Controller: UIViewController {
        var historyTitle: String?
        var role: NavigationHistoryDestinationRole?
        var caller: NavigationHistoryCallerReference?
        var history: NavigationHistoryContext?
        private var isRefreshScheduled = false
        private weak var registeredNavigationController: UINavigationController?
        var hasRegisteredWithNavigationController: Bool {
            guard let registeredNavigationController, let navigation = navigationController else { return false }
            return registeredNavigationController === navigation
        }
        init(
            title: String?, role: NavigationHistoryDestinationRole?, caller: NavigationHistoryCallerReference?,
            history: NavigationHistoryContext?
        ) {
            historyTitle = title
            self.role = role
            self.caller = caller
            self.history = history
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func loadView() { view = ClearPassthroughView() }
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            registeredNavigationController = nil
            if parent != nil {
                scheduleRefresh()
            }
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            refresh()
        }
        func markNeedsRegistration() {
            registeredNavigationController = nil
        }
        func scheduleRefresh() {
            guard history != nil || caller != nil, !isRefreshScheduled else { return }
            isRefreshScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isRefreshScheduled = false
                self.refresh()
            }
        }
        private func refresh() {
            guard let navigation = navigationController, navigation.transitionCoordinator == nil else { return }
            var ancestor = parent
            while let controller = ancestor {
                if navigation.viewControllers.contains(where: { $0 === controller }) {
                    caller?.update(hostingController: controller, navigationController: navigation)
                    if let history {
                        if let historyTitle {
                            history.controller.register(title: historyTitle, controller: controller, in: navigation)
                        }
                        if let role {
                            history.controller.register(role: role, controller: controller, in: navigation)
                        }
                        history.refresh()
                    }
                    registeredNavigationController = navigation
                    return
                }
                ancestor = controller.parent
            }
        }
    }
}

@MainActor final class SystemBackGestureDelegateLease {
    private final class RootDelegateRecord {
        weak var navigationController: UINavigationController?
        weak var rootEdgePopDelegate: UIGestureRecognizerDelegate?
        weak var rootContentPopDelegate: UIGestureRecognizerDelegate?
        var activeLeaseCount = 0

        init(
            navigationController: UINavigationController,
            rootEdgePopDelegate: UIGestureRecognizerDelegate?,
            rootContentPopDelegate: UIGestureRecognizerDelegate?
        ) {
            self.navigationController = navigationController
            self.rootEdgePopDelegate = rootEdgePopDelegate
            self.rootContentPopDelegate = rootContentPopDelegate
        }
    }

    private static var rootRecords: [ObjectIdentifier: RootDelegateRecord] = [:]

    private weak var navigationController: UINavigationController?
    private weak var ownerObject: AnyObject?
    private weak var inheritedEdgePopDelegate: UIGestureRecognizerDelegate?
    private weak var inheritedContentPopDelegate: UIGestureRecognizerDelegate?
    private var trackedNavigationID: ObjectIdentifier?

    isolated deinit {
        release()
    }

    func acquire(in navigationController: UINavigationController, owner: UIGestureRecognizerDelegate) {
        let ownerObject = owner as AnyObject
        if self.navigationController !== navigationController || self.ownerObject !== ownerObject {
            release()
            Self.pruneStaleRootRecords()
            let navID = ObjectIdentifier(navigationController)
            let record: RootDelegateRecord
            if let existing = Self.rootRecords[navID], existing.navigationController === navigationController {
                record = existing
            } else {
                let created = RootDelegateRecord(
                    navigationController: navigationController,
                    rootEdgePopDelegate: navigationController.interactivePopGestureRecognizer?.delegate,
                    rootContentPopDelegate: navigationController.interactiveContentPopGestureRecognizer?.delegate)
                Self.rootRecords[navID] = created
                record = created
            }
            record.activeLeaseCount += 1
            self.navigationController = navigationController
            self.ownerObject = ownerObject
            self.trackedNavigationID = navID
            self.inheritedEdgePopDelegate = record.rootEdgePopDelegate
            self.inheritedContentPopDelegate = record.rootContentPopDelegate
        }
        for recognizer in [
            navigationController.interactivePopGestureRecognizer,
            navigationController.interactiveContentPopGestureRecognizer,
        ].compactMap(\.self) {
            recognizer.isEnabled = true
            recognizer.delegate = owner
        }
    }

    func release() {
        let nav = navigationController
        let navID = trackedNavigationID
        let record = navID.flatMap { Self.rootRecords[$0] }
        let fallbackEdge = record?.rootEdgePopDelegate ?? inheritedEdgePopDelegate
        let fallbackContent = record?.rootContentPopDelegate ?? inheritedContentPopDelegate

        if let nav {
            if let edge = nav.interactivePopGestureRecognizer,
               edge.delegate == nil || (ownerObject != nil && edge.delegate as AnyObject === ownerObject)
            {
                edge.delegate = fallbackEdge
            }
            if let content = nav.interactiveContentPopGestureRecognizer,
               content.delegate == nil || (ownerObject != nil && content.delegate as AnyObject === ownerObject)
            {
                content.delegate = fallbackContent
            }
        }
        if let navID, let record {
            record.activeLeaseCount = max(0, record.activeLeaseCount - 1)
            if record.activeLeaseCount == 0 {
                Self.rootRecords.removeValue(forKey: navID)
            }
        }
        navigationController = nil
        ownerObject = nil
        inheritedEdgePopDelegate = nil
        inheritedContentPopDelegate = nil
        trackedNavigationID = nil
    }

    private static func pruneStaleRootRecords() {
        rootRecords = rootRecords.filter { $0.value.navigationController != nil }
    }
}
