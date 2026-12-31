import Combine
import Foundation
import MediaAccessibility
import SwiftUI
import UIKit
import os

private let subtitleLogger = Logger(subsystem: "cc.bili", category: "Subtitle")

extension VideoDetailViewModel {
    func loadSubtitleTracksForCurrentVideo(forceReload:Bool=false) async {
        #if DEBUG
            if await loadSubtitleFixtureIfRequested() { return }
        #endif
        guard await waitForPlaybackStartupRelease(acceptsFailure: true) != nil, !Task.isCancelled else { return }
        guard let cid = selectedCID, (detail.aid != nil || !detail.bvid.isEmpty) else {
            subtitleLogger.info(
                "subtitle load skipped: aid=\(self.detail.aid.map(String.init) ?? "nil") cid=\(self.selectedCID.map(String.init) ?? "nil")"
            )
            return
        }
        await loadSubtitleTracks(aid:detail.aid,cid:cid,bvid:detail.bvid,forceReload:forceReload)
    }
    func loadSubtitleTracks(aid:Int?,cid:Int,bvid:String?,forceReload:Bool=false) async {
        let store=subtitleRenderStore
        guard !Task.isCancelled,selectedCID==cid else{return}
        let purpose=BiliRequestAccountUse.commentWeb.purpose
        let auth=api.requestSnapshot(purpose:purpose),scope=PlaybackCDNRouteHealthScope.current()
        let contextKey="\(bvid ?? "")|\(cid)|\(auth.currentUserMID.map(String.init) ?? "guest")|\(auth.playbackCredentialVersion)|\(auth.isAccountPurposeEnabled)|\(auth.guestModeEnabled)|\(scope.key)"
        func currentContext()->Bool{
            let now=api.requestSnapshot(purpose:purpose)
            return scope.isCurrent() && now.currentUserMID==auth.currentUserMID
                && now.playbackCredentialVersion==auth.playbackCredentialVersion
                && now.isAccountPurposeEnabled==auth.isAccountPurposeEnabled
                && now.guestModeEnabled==auth.guestModeEnabled && now.cookieHeader==auth.cookieHeader
                && selectedCID==cid && detail.bvid==bvid
        }
        if store.supplementalContext != contextKey{
            store.invalidateTrackLoad();chapterStore.reset();markDanmakuMaskUnavailable(forCID:cid)
            store.setSupplementalContext(contextKey,cueScope:VideoSubtitleCacheScope(accountMID:auth.currentUserMID,
                credentialVersion:auth.playbackCredentialVersion,guestMode:auth.guestModeEnabled,network:scope,cid:cid))
        }
        guard let token=store.beginTrackLoad(forCID:cid,oncePerContext:!forceReload) else{return}
        var cancelled=false
        store.setLoadErrorMessage(nil)
        defer {store.finishTrackLoad(token,cancelled:cancelled || Task.isCancelled)}
        do {
            let supplemental = try await api.fetchVideoPlayerSupplementalInfo(aid: aid, cid: cid, bvid: bvid)
            guard !Task.isCancelled,currentContext(),store.ownsTrackLoad(token) else{cancelled=true;return}
            let tracks = supplemental.subtitles
            store.setTracks(tracks, forCID: cid)
            updateDanmakuMaskInfo(supplemental.dmMask, forCID: cid)
            chapterStore.replace(with: supplemental.viewPoints, forCID: cid)
            updateSponsorBlockViewPoints(supplemental.viewPoints, forCID: cid)
            if libraryStore.sponsorBlockEnabled && libraryStore.sponsorBlockDataSourceMode != .remoteOnly
                && libraryStore.sponsorBlockLocalSubtitlesEnabled && sponsorBlockRemoteSegments.isEmpty
            {
                scheduleLocalSponsorSubtitleFetchIfNeeded(cid: cid)
            }
            subtitleLogger.info(
                "tracks loaded: count=\(tracks.count) lans=\(tracks.map(\.lan), privacy: .public) dmMask=\(supplemental.dmMask?.normalizedURL != nil, privacy: .public)"
            )
            await applySubtitlePreference()
        } catch is CancellationError {cancelled=true;return} catch {
            guard !Task.isCancelled,currentContext(),store.ownsTrackLoad(token) else{cancelled=true;return}
            markDanmakuMaskUnavailable(forCID: cid)
            store.setLoadErrorMessage("字幕轨加载失败")
            subtitleLogger.error("track fetch failed: \(String(describing: error), privacy: .public)")
        }
    }
    func refreshSubtitleCredentialScopeIfNeeded() async{
        guard let previous=subtitleRenderStore.subtitleCueScope,let cid=selectedCID else{return}
        let auth=api.requestSnapshot(purpose:BiliRequestAccountUse.commentWeb.purpose)
        let now=VideoSubtitleCacheScope(accountMID:auth.currentUserMID,credentialVersion:auth.playbackCredentialVersion,
            guestMode:auth.guestModeEnabled,network:.current(),cid:cid)
        guard previous != now else{return}
        subtitleRenderStore.invalidateTrackLoad()
        chapterStore.reset();markDanmakuMaskUnavailable(forCID:cid)
        await loadSubtitleTracksForCurrentVideo()
    }
    func applySubtitlePreference() async {
        let isMuted = stablePlayerViewModel.map { $0.isMuted || $0.volume <= 0 } ?? false
        let lan = libraryStore.videoSubtitlePreference.preferredTrack(in: subtitleRenderStore.tracks, isMuted: isMuted)?
            .lan
        await selectSubtitleTrack(lan: lan)
    }
    func selectSubtitleTrack(lan: String?) async {
        let store = subtitleRenderStore
        guard let lan else {
            store.setSelectedLan(nil)
            return
        }
        let selectionCID = selectedCID
        let auth=api.requestSnapshot(purpose:BiliRequestAccountUse.commentWeb.purpose)
        let currentScope=VideoSubtitleCacheScope(accountMID:auth.currentUserMID,credentialVersion:auth.playbackCredentialVersion,
            guestMode:auth.guestModeEnabled,network:.current(),cid:selectionCID ?? 0)
        let fixtureOnly:Bool
#if DEBUG
        fixtureOnly=ProcessInfo.processInfo.arguments.contains("--subtitle-fixture")
#else
        fixtureOnly=false
#endif
        guard fixtureOnly || store.subtitleCueScope==currentScope else{
            store.invalidateTrackLoad();chapterStore.reset()
            if let cid=selectionCID{markDanmakuMaskUnavailable(forCID:cid)}
            return
        }
        let selectionGeneration = store.trackContentGeneration
        store.setSelectedLan(lan)
        store.setLoadErrorMessage(nil)
        if store.cues(for:lan)?.isEmpty != false {
            guard let track = store.tracks.first(where: { $0.lan == lan }) else {
                subtitleLogger.info("select lan=\(lan, privacy: .public) track missing")
                return
            }
            guard let cid=selectionCID else{return}
            let loaded:[VideoSubtitleCue]
            do{
                loaded=try await VideoSubtitleCueTransport.load(track:track){ raw in
                    try await api.fetchVideoSubtitleCues(subtitleURL:raw,declaredTrack:track,cid:cid,expectedScope:currentScope)
                }
                guard !Task.isCancelled,selectedCID==selectionCID,store.trackContentGeneration==selectionGeneration,
                      store.selectedLan==lan else{return}
            }catch is CancellationError{return}catch{
                guard !Task.isCancelled,selectedCID==selectionCID,store.trackContentGeneration==selectionGeneration,
                      store.selectedLan==lan else{return}
                store.setLoadErrorMessage("字幕内容加载失败")
                subtitleLogger.error("subtitle cue fetch failed")
                return
            }
            store.storeCues(loaded, for: lan)
            refreshLocalSponsorBlockSegmentsIfNeeded()
            if loaded.isEmpty { store.setLoadErrorMessage("该字幕轨内容为空") }
        } else {
            subtitleLogger.info("select lan=\(lan, privacy: .public) cached=true")
        }
        if let player = stablePlayerViewModel { store.updateCurrentCue(at: player.playbackClock.currentTime) }
    }
    #if DEBUG
        private func loadSubtitleFixtureIfRequested() async -> Bool {
            guard ProcessInfo.processInfo.arguments.contains("--subtitle-fixture") else { return false }
            let store = subtitleRenderStore
            store.setTracks(
                [
                    VideoSubtitleTrack(lan: "zh", lanDoc: "中文", isAI: false),
                    VideoSubtitleTrack(lan: "ai-zh", lanDoc: "中文", isAI: true),
                ], forCID: selectedCID)
            store.storeCues(
                [
                    VideoSubtitleCue(from: 0, to: 300, content: "字幕夹具第一句"),
                    VideoSubtitleCue(from: 300, to: 600, content: "字幕夹具第二句"),
                ], for: "zh")
            store.storeCues([VideoSubtitleCue(from: 0, to: 600, content: "AI 夹具句")], for: "ai-zh")
            store.setLoadErrorMessage(nil)
            subtitleLogger.info("subtitle fixture injected")
            if ProcessInfo.processInfo.arguments.contains("--subtitle-fixture-auto-sheet") {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard let self else { return }
                    self.isShowingSubtitleSelection = true
                    subtitleLogger.info("fixture auto sheet requested")
                }
            }
            await selectSubtitleTrack(
                lan: libraryStore.videoSubtitlePreference.preferredTrack(in: store.tracks, isMuted: false)?.lan)
            return true
        }
    #endif
}

struct VideoDetailPlayerSurfaceSubtitleLayer: View {
    @ObservedObject var store: VideoDetailSubtitleStore
    let controlsVisibility: PlayerPlaybackControlsVisibilityModel
    let clock: PlayerPlaybackClock
    let cid: Int?
    let isFullscreen: Bool
    var contentInsets: EdgeInsets = EdgeInsets()
    let extraControlsClearance: CGFloat
    let controlsOverlayVideo: Bool
    let loadTracks: () async -> Void
    init(
        store: VideoDetailSubtitleStore, controlsVisibility: PlayerPlaybackControlsVisibilityModel,
        clock: PlayerPlaybackClock, cid: Int?, isFullscreen: Bool, contentInsets: EdgeInsets = EdgeInsets(),
        extraControlsClearance: CGFloat = 0, controlsOverlayVideo: Bool = true,
        loadTracks: @escaping () async -> Void
    ) {
        self.store = store
        self.controlsVisibility = controlsVisibility
        self.clock = clock
        self.cid = cid
        self.isFullscreen = isFullscreen
        self.contentInsets = contentInsets
        self.extraControlsClearance = extraControlsClearance
        self.controlsOverlayVideo = controlsOverlayVideo
        self.loadTracks = loadTracks
    }
    fileprivate typealias Layout=VideoSubtitleCaptionStyle.Layout
    nonisolated static func shouldObservePlaybackClock(selectedLan:String?)->Bool {
        selectedLan?.isEmpty==false
    }
    static func resolvedBottomPadding(controlsVisible:Bool,isFullscreen:Bool,contentBottomInset:CGFloat,
        extraControlsClearance:CGFloat=0)->CGFloat{
        VideoSubtitleCaptionStyle.resolvedBottomPadding(controlsVisible:controlsVisible,isFullscreen:isFullscreen,
            contentBottomInset:contentBottomInset,extraControlsClearance:extraControlsClearance)
    }
    static func resolvedCaptionScale(for relativeCharacterSize:CGFloat)->CGFloat{
        VideoSubtitleCaptionStyle.resolvedCaptionScale(for:relativeCharacterSize)
    }
    static func resolvedFontSize(isFullscreen:Bool,relativeCharacterSize:CGFloat)->CGFloat{
        VideoSubtitleCaptionStyle.resolvedFontSize(isFullscreen:isFullscreen,relativeCharacterSize:relativeCharacterSize)
    }
    var body: some View {
        Group {
            if Self.shouldObservePlaybackClock(selectedLan: store.selectedLan) {
                VideoDetailActiveSubtitleCueOverlay(
                    store: store, cueState: store.cueState, controlsVisibility: controlsVisibility, clock: clock,
                    isFullscreen: isFullscreen, contentInsets: contentInsets,
                    extraControlsClearance: extraControlsClearance, controlsOverlayVideo: controlsOverlayVideo)
            } else if let message = store.loadErrorMessage {
                VideoDetailSubtitleLoadErrorOverlay(
                    message: message, controlsVisibility: controlsVisibility, isFullscreen: isFullscreen,
                    contentInsets: contentInsets, extraControlsClearance: extraControlsClearance,
                    controlsOverlayVideo: controlsOverlayVideo)
            } else {
                Color.clear
            }
        }.allowsHitTesting(false).task(id: cid) { await loadTracks() }
    }
}

private struct VideoDetailActiveSubtitleCueOverlay: View {
    let store:VideoDetailSubtitleStore
    @ObservedObject var cueState:VideoDetailSubtitleStore.CueState
    @ObservedObject var controlsVisibility:PlayerPlaybackControlsVisibilityModel
    let clock:PlayerPlaybackClock
    let isFullscreen:Bool
    let contentInsets:EdgeInsets
    let extraControlsClearance:CGFloat
    let controlsOverlayVideo:Bool
    var body:some View{
        SharedVideoSubtitleCueOverlay(cueState:cueState,
            controlsVisible:controlsOverlayVideo && controlsVisibility.isVisible && controlsVisibility.opacity>0.5,
            isFullscreen:isFullscreen,contentInsets:contentInsets,extraControlsClearance:extraControlsClearance)
            .onReceive(clock.$currentTime){store.updateCurrentCue(at:$0)}
    }
}

private struct VideoDetailSubtitleLoadErrorOverlay: View {
    let message: String
    @ObservedObject var controlsVisibility: PlayerPlaybackControlsVisibilityModel
    let isFullscreen: Bool
    let contentInsets: EdgeInsets
    let extraControlsClearance: CGFloat
    let controlsOverlayVideo: Bool
    private var controlsVisibilityAreVisible: Bool {
        controlsOverlayVideo && controlsVisibility.isVisible && controlsVisibility.opacity > 0.5
    }
    private var bottomPadding: CGFloat {
        VideoDetailPlayerSurfaceSubtitleLayer.resolvedBottomPadding(
            controlsVisible: controlsVisibilityAreVisible, isFullscreen: isFullscreen,
            contentBottomInset: contentInsets.bottom, extraControlsClearance: extraControlsClearance)
    }
    private var horizontalPadding: CGFloat {
        VideoDetailPlayerSurfaceSubtitleLayer.Layout.horizontalPadding
            + max(0, max(contentInsets.leading, contentInsets.trailing))
    }
    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            Text(message).font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.9)).padding(
                .horizontal, 10
            ).padding(.vertical, 5).background(
                Color.black.opacity(VideoDetailPlayerSurfaceSubtitleLayer.Layout.backgroundOpacity),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            ).padding(.horizontal, horizontalPadding).padding(.bottom, bottomPadding)
        }
    }
}

private struct VideoDetailSplitOrModalSheetContainer<Content: View>: View {
    @Environment(\.videoDetailSplitSheetDismiss) private var splitSheetDismiss
    let title: String
    let titleAccessibilityIdentifier: String
    let close: () -> Void
    @ViewBuilder let content: (@escaping () -> Void) -> Content
    private func closeSheet() { if let splitSheetDismiss { splitSheetDismiss() } else { close() } }
    var body: some View {
        NavigationStack {
            content(closeSheet)
                .appNativeSheetRootChrome(title: title, onClose: closeSheet)
        }
    }
}

struct VideoDetailSubtitleControlButton: UIViewRepresentable {
    @ObservedObject var store: VideoDetailSubtitleStore
    let metrics: PlayerNativeControlMetrics
    let onSelect: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }
    func makeUIView(context: Context) -> UIButton {
        let button = Self.makeBaseButton(primaryAction: context.coordinator.primaryAction)
        button.imageView?.contentMode = .center
        return button
    }
    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.onSelect = onSelect
        Self.applySymbolIfNeeded(
            to: button, store: store, metrics: metrics, lastSymbol: &context.coordinator.lastSymbolName,
            lastIconSize: &context.coordinator.lastIconSize)
    }
    static func makeBaseButton(primaryAction: UIAction?) -> UIButton {
        let button = UIButton(primaryAction: primaryAction)
        button.accessibilityLabel = "字幕"
        button.accessibilityIdentifier = "ui.player.subtitle.toggle"
        button.tintColor = .white
        return button
    }
    static func applySymbolIfNeeded(
        to button: UIButton, store: VideoDetailSubtitleStore, metrics: PlayerNativeControlMetrics,
        lastSymbol: inout String?, lastIconSize: inout CGFloat?
    ) {
        let symbolName = store.selectedLan == nil ? "captions.bubble" : "captions.bubble.fill"
        let pointSize = PlayerPlaybackGlyphSizing.subtitlePointSize(base: metrics.iconSize)
        guard lastSymbol != symbolName || lastIconSize != pointSize else { return }
        lastSymbol = symbolName
        lastIconSize = pointSize
        var configuration = UIButton.Configuration.plain()
        configuration.baseForegroundColor = .white
        configuration.contentInsets = .zero
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: pointSize, weight: .semibold)
        configuration.image = UIImage(systemName: symbolName)
        button.configuration = configuration
    }
    @MainActor final class Coordinator {
        var onSelect: () -> Void
        var lastSymbolName: String?
        var lastIconSize: CGFloat?
        lazy var primaryAction = UIAction { [weak self] _ in self?.onSelect() }
        init(onSelect: @escaping () -> Void) { self.onSelect = onSelect }
    }
}

extension VideoDetailSubtitleStore {
    func makeSubtitleMenuActions(onSelect: @escaping (String?) -> Void) -> [UIAction] {
        tracks.map { track in
            UIAction(
                title: track.isAI ? "\(track.lanDoc)（AI）" : track.lanDoc, state: selectedLan == track.lan ? .on : .off
            ) { _ in onSelect(track.lan) }
        } + [UIAction(title: "关闭字幕", state: selectedLan == nil ? .on : .off) { _ in onSelect(nil) }]
    }
}

struct VideoDetailSubtitleMenuButton: UIViewRepresentable {
    @ObservedObject var store: VideoDetailSubtitleStore
    let metrics: PlayerNativeControlMetrics
    let onMenuWillOpen: () -> Void
    var onMenuDidClose: () -> Void = {}
    let onSelect: (String?) -> Void
    func makeCoordinator() -> Coordinator {
        Coordinator(onMenuWillOpen: onMenuWillOpen, onMenuDidClose: onMenuDidClose, onSelect: onSelect)
    }
    func makeUIView(context: Context) -> VideoDetailQualityMenuUIButton {
        let coordinator = context.coordinator
        let button = PlayerInlineMenuUIButtonFactory.makeMenuButton(
            accessibilityLabel: "字幕", accessibilityIdentifier: "ui.player.subtitle.toggle",
            showsMenuAsPrimaryAction: true,
            onMenuWillDisplay: { [weak coordinator] in coordinator?.onMenuWillOpen() },
            onMenuDidEnd: { [weak coordinator] in coordinator?.onMenuDidClose() })
        button.imageView?.contentMode = .center
        return button
    }
    func updateUIView(_ button: VideoDetailQualityMenuUIButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.onMenuWillOpen = onMenuWillOpen
        coordinator.onMenuDidClose = onMenuDidClose
        coordinator.onSelect = onSelect
        VideoDetailSubtitleControlButton.applySymbolIfNeeded(
            to: button, store: store, metrics: metrics, lastSymbol: &coordinator.lastSymbolName,
            lastIconSize: &coordinator.lastIconSize)
        if coordinator.lastTracks != store.tracks || coordinator.lastSelectedLan != store.selectedLan
            || button.menu == nil
        {
            coordinator.lastTracks = store.tracks
            coordinator.lastSelectedLan = store.selectedLan
            button.menu = coordinator.makeMenu(store: store)
        }
    }
    @MainActor final class Coordinator {
        var onMenuWillOpen: () -> Void
        var onMenuDidClose: () -> Void
        var onSelect: (String?) -> Void
        var lastSymbolName: String?
        var lastIconSize: CGFloat?
        var lastTracks: [VideoSubtitleTrack]?
        var lastSelectedLan: String?
        init(
            onMenuWillOpen: @escaping () -> Void, onMenuDidClose: @escaping () -> Void,
            onSelect: @escaping (String?) -> Void
        ) {
            self.onMenuWillOpen = onMenuWillOpen
            self.onMenuDidClose = onMenuDidClose
            self.onSelect = onSelect
        }
        func makeMenu(store: VideoDetailSubtitleStore) -> UIMenu {
            UIMenu(title: "字幕", children: store.makeSubtitleMenuActions { [weak self] lan in self?.onSelect(lan) })
        }
    }
}

nonisolated enum VideoDetailSubtitlePresentationPolicy {
    static func rowAccessibilityLabel(title: String, isAI: Bool) -> String {
        isAI ? "\(title)（AI 字幕）" : title
    }
    static func showsTracksSection(trackCount: Int) -> Bool { trackCount > 0 }
    static func showsEmptyTracksHint(trackCount: Int, isLoading: Bool, errorMessage: String?) -> Bool {
        trackCount == 0 && !isLoading && errorMessage == nil
    }
}

nonisolated enum VideoDetailQualityMenuPresentationPolicy {
    static func isSelected(_ item: VideoDetailPlaybackQualityMenuItem) -> Bool {
        item.systemImage == "largecircle.fill.circle"
    }
    static func statusSystemImage(for item: VideoDetailPlaybackQualityMenuItem) -> String? {
        (item.systemImage == "lock.fill" || item.systemImage == "arrow.triangle.2.circlepath") ? item.systemImage : nil
    }
    static func menuActionState(for item: VideoDetailPlaybackQualityMenuItem) -> UIMenuElement.State {
        isSelected(item) ? .on : .off
    }
}

struct VideoDetailSubtitleSelectionSheet: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @ObservedObject var store: VideoDetailSubtitleStore
    let onSelect: (String?) -> Void
    let close: () -> Void
    var onRetry: (() -> Void)? = nil
    var body: some View {
        VideoDetailSplitOrModalSheetContainer(
            title: "字幕", titleAccessibilityIdentifier: "ui.player.subtitle.title", close: close
        ) { closeSheet in
            List {
                if store.isLoadingTracks && store.tracks.isEmpty {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("正在加载字幕…").font(.subheadline).foregroundStyle(.secondary)
                        }.padding(.vertical, 4)
                    }
                } else if VideoDetailSubtitlePresentationPolicy.showsTracksSection(trackCount: store.tracks.count) {
                    Section {
                        ForEach(store.tracks) { track in
                            subtitleRow(
                                title: track.lanDoc, isAI: track.isAI, isSelected: store.selectedLan == track.lan,
                                id: "ui.player.subtitle.track.\(track.lan)"
                            ) {
                                onSelect(track.lan)
                                closeSheet()
                            }
                        }
                    }
                } else if VideoDetailSubtitlePresentationPolicy.showsEmptyTracksHint(
                    trackCount: store.tracks.count, isLoading: store.isLoadingTracks,
                    errorMessage: store.loadErrorMessage)
                {
                    Section {
                        Text("当前视频暂无可用字幕").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Section {
                    subtitleRow(
                        title: "关闭字幕", isAI: false, isSelected: store.selectedLan == nil,
                        id: "ui.player.subtitle.track.off"
                    ) {
                        onSelect(nil)
                        closeSheet()
                    }
                }
                if let message = store.loadErrorMessage {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                .accessibilityHidden(true)
                            Text(message).font(.footnote).foregroundStyle(.secondary)
                        }
                        if let onRetry {
                            Button {
                                onRetry()
                            } label: {
                                Label(
                                    store.isLoadingTracks ? "正在重新加载…" : "重新加载字幕",
                                    systemImage: "arrow.clockwise")
                            }.tint(appTintColor).disabled(store.isLoadingTracks)
                                .accessibilityIdentifier("ui.player.subtitle.retry")
                        }
                    }
                }
            }
        }
    }
    private func subtitleRow(title: String, isAI: Bool, isSelected: Bool, id: String, action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).foregroundStyle(.primary)
                if isAI {
                    Text("AI").font(.caption2.weight(.bold)).padding(.horizontal, 5).padding(.vertical, 2).background(
                        appTintColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    ).foregroundStyle(appTintColor).accessibilityHidden(true)
                }
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(
                        appTintColor
                    ).accessibilityHidden(true)
                }
            }.padding(.vertical, 4).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier(id)
            .accessibilityLabel(VideoDetailSubtitlePresentationPolicy.rowAccessibilityLabel(title: title, isAI: isAI))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct VideoDetailInlineQualityMenuControl: View {
    @ObservedObject var store: VideoDetailQualityControlRenderStore
    let metrics: PlayerNativeControlMetrics
    let isLandscape: Bool
    var usesInlineMenu: Bool? = nil
    var usesStandaloneGlass = true
    let onPress: () -> Void
    let onMenuWillOpen: () -> Void
    let onMenuDidClose: () -> Void
    let selectPlayVariant: (PlayVariant) -> Void
    var body: some View {
        if store.hasQualityMenu {
            PlayerNativeSelectorPill(metrics:metrics,standalone:usesStandaloneGlass) {
                VideoDetailInlineQualityMenuButton(
                    store: store, title: store.qualityInlineButtonTitle, metrics: metrics,
                    isLandscape: usesInlineMenu ?? isLandscape,
                    onPress: onPress, onMenuWillOpen: onMenuWillOpen, onMenuDidClose: onMenuDidClose,
                    selectPlayVariant: selectPlayVariant)
            }
        }
    }
}

@MainActor fileprivate enum PlayerInlineMenuUIButtonFactory {
    struct TextStyleKey: Equatable {
        let title: String
        let fontSize: CGFloat
        let horizontalPadding: CGFloat
        let monospacedDigits: Bool
    }

    static func makeMenuButton(
        accessibilityLabel: String, accessibilityIdentifier: String, showsMenuAsPrimaryAction: Bool,
        primaryAction: UIAction? = nil,
        onMenuWillDisplay: @escaping () -> Void, onMenuDidEnd: @escaping () -> Void
    ) -> VideoDetailQualityMenuUIButton {
        let button = VideoDetailQualityMenuUIButton(type: .system)
        if let primaryAction { button.addAction(primaryAction, for: .touchUpInside) }
        button.showsMenuAsPrimaryAction = showsMenuAsPrimaryAction
        button.onMenuWillDisplay = onMenuWillDisplay
        button.onMenuDidEnd = onMenuDidEnd
        button.accessibilityLabel = accessibilityLabel
        button.accessibilityIdentifier = accessibilityIdentifier
        button.overrideUserInterfaceStyle = .dark
        button.tintColor = .white
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    static func measuredSize(for button: UIButton, controlHeight: CGFloat) -> CGSize {
        let measured = button.sizeThatFits(CGSize(width: .greatestFiniteMagnitude, height: controlHeight))
        return CGSize(width: max(ceil(measured.width) + 2, controlHeight), height: controlHeight)
    }

    static func applyTextStyleIfNeeded(
        to button: UIButton, title: String, metrics: PlayerNativeControlMetrics,
        monospacedDigits: Bool, lastKey: inout TextStyleKey?
    ) {
        let fontSize = PlayerNativeSelectorPresentation.fontSize(iconSize: metrics.iconSize)
        let key = TextStyleKey(
            title: title, fontSize: fontSize, horizontalPadding: metrics.qualityHorizontalPadding,
            monospacedDigits: monospacedDigits)
        guard lastKey != key else { return }
        lastKey = key
        var config = UIButton.Configuration.plain()
        config.baseForegroundColor = .white
        config.titleLineBreakMode = .byClipping
        config.contentInsets = NSDirectionalEdgeInsets(
            top: 0, leading: metrics.qualityHorizontalPadding, bottom: 0, trailing: metrics.qualityHorizontalPadding)
        config.title = title
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            [fontSize, monospacedDigits] attrs in
            var updated = attrs
            updated.font = monospacedDigits
                ? .monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
                : .systemFont(ofSize: fontSize, weight: .semibold)
            return updated
        }
        button.configuration = config
        button.invalidateIntrinsicContentSize()
    }
}

private struct VideoDetailInlineQualityMenuButton: UIViewRepresentable {
    @ObservedObject var store: VideoDetailQualityControlRenderStore
    let title: String
    let metrics: PlayerNativeControlMetrics
    let isLandscape: Bool
    let onPress: () -> Void
    let onMenuWillOpen: () -> Void
    let onMenuDidClose: () -> Void
    let selectPlayVariant: (PlayVariant) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(store: store) }
    func makeUIView(context: Context) -> VideoDetailQualityMenuUIButton {
        let coordinator = context.coordinator
        return PlayerInlineMenuUIButtonFactory.makeMenuButton(
            accessibilityLabel: "清晰度", accessibilityIdentifier: "ui.player.quality.quick",
            showsMenuAsPrimaryAction: false, primaryAction: coordinator.primaryAction,
            onMenuWillDisplay: { [weak coordinator] in coordinator?.onMenuWillOpen() },
            onMenuDidEnd: { [weak coordinator] in coordinator?.onMenuDidClose() })
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: VideoDetailQualityMenuUIButton, context: Context) -> CGSize?
    {
        PlayerInlineMenuUIButtonFactory.measuredSize(for: uiView, controlHeight: metrics.controlHeight)
    }
    func updateUIView(_ button: VideoDetailQualityMenuUIButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.store = store
        coordinator.onPress = onPress
        coordinator.onMenuWillOpen = onMenuWillOpen
        coordinator.onMenuDidClose = onMenuDidClose
        coordinator.selectPlayVariant = selectPlayVariant
        PlayerInlineMenuUIButtonFactory.applyTextStyleIfNeeded(
            to: button, title: title, metrics: metrics, monospacedDigits: false,
            lastKey: &coordinator.lastStyleKey)
        button.accessibilityValue = title
        button.showsMenuAsPrimaryAction = isLandscape && store.hasQualityMenu
        if isLandscape && store.hasQualityMenu {
            if coordinator.cachedMenuItems != store.qualityMenuItems {
                button.menu = coordinator.makeMenu()
                coordinator.cachedMenuItems = store.qualityMenuItems
            }
        } else {
            button.menu = nil
            coordinator.cachedMenuItems = nil
        }
    }
    @MainActor final class Coordinator {
        var store: VideoDetailQualityControlRenderStore
        var onPress: () -> Void = {}
        var onMenuWillOpen: () -> Void = {}
        var onMenuDidClose: () -> Void = {}
        var selectPlayVariant: (PlayVariant) -> Void = { _ in }
        var cachedMenuItems: [VideoDetailPlaybackQualityMenuItem]?
        fileprivate var lastStyleKey: PlayerInlineMenuUIButtonFactory.TextStyleKey?
        lazy var primaryAction = UIAction { [weak self] _ in self?.onPress() }
        init(store: VideoDetailQualityControlRenderStore) { self.store = store }
        func makeMenu() -> UIMenu {
            let actions = store.qualityMenuItems.map { item in
                let statusImage = VideoDetailQualityMenuPresentationPolicy.statusSystemImage(for: item).flatMap {
                    UIImage(systemName: $0)
                }
                return UIAction(
                    title: item.title, subtitle: item.subtitle, image: statusImage,
                    identifier: UIAction.Identifier("quality-\(item.variant.quality)"),
                    attributes: item.isDisabled ? [.disabled] : [],
                    state: VideoDetailQualityMenuPresentationPolicy.menuActionState(for: item)
                ) { [weak self] _ in
                    guard let self, let found = self.store.qualityMenuItems.first(where: { $0.id == item.id }),
                        !found.isDisabled
                    else { return }
                    self.selectPlayVariant(found.variant)
                }
            }
            return UIMenu(title: "清晰度", children: actions)
        }
    }
}

struct VideoDetailPlaybackSpeedMenuButton: UIViewRepresentable {
    let playbackRate: BiliPlaybackRate
    let metrics: PlayerNativeControlMetrics
    let onMenuWillOpen: () -> Void
    let onMenuDidClose: () -> Void
    let onSelectRate: (BiliPlaybackRate) -> Void
    private var displayTitle: String {
        PlayerNativeSelectorPresentation.speedTitle(rate:playbackRate.rawValue)
    }
    func makeCoordinator() -> Coordinator {
        Coordinator(onMenuWillOpen: onMenuWillOpen, onMenuDidClose: onMenuDidClose, onSelectRate: onSelectRate)
    }
    func makeUIView(context: Context) -> VideoDetailQualityMenuUIButton {
        let coordinator = context.coordinator
        return PlayerInlineMenuUIButtonFactory.makeMenuButton(
            accessibilityLabel: "播放倍速", accessibilityIdentifier: "ui.player.speed.quick",
            showsMenuAsPrimaryAction: true,
            onMenuWillDisplay: { [weak coordinator] in coordinator?.onMenuWillOpen() },
            onMenuDidEnd: { [weak coordinator] in coordinator?.onMenuDidClose() })
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: VideoDetailQualityMenuUIButton, context: Context) -> CGSize?
    {
        PlayerInlineMenuUIButtonFactory.measuredSize(for: uiView, controlHeight: metrics.controlHeight)
    }
    func updateUIView(_ button: VideoDetailQualityMenuUIButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.onMenuWillOpen = onMenuWillOpen
        coordinator.onMenuDidClose = onMenuDidClose
        coordinator.onSelectRate = onSelectRate
        PlayerInlineMenuUIButtonFactory.applyTextStyleIfNeeded(
            to: button, title: displayTitle, metrics: metrics, monospacedDigits: true,
            lastKey: &coordinator.lastStyleKey)
        button.accessibilityValue = playbackRate.title
        if coordinator.lastRate != playbackRate || button.menu == nil {
            coordinator.lastRate = playbackRate
            button.menu = coordinator.makeMenu(selectedRate: playbackRate)
        }
    }
    @MainActor final class Coordinator {
        var onMenuWillOpen: () -> Void
        var onMenuDidClose: () -> Void
        var onSelectRate: (BiliPlaybackRate) -> Void
        var lastRate: BiliPlaybackRate?
        fileprivate var lastStyleKey: PlayerInlineMenuUIButtonFactory.TextStyleKey?
        init(
            onMenuWillOpen: @escaping () -> Void, onMenuDidClose: @escaping () -> Void,
            onSelectRate: @escaping (BiliPlaybackRate) -> Void
        ) {
            self.onMenuWillOpen = onMenuWillOpen
            self.onMenuDidClose = onMenuDidClose
            self.onSelectRate = onSelectRate
        }
        func makeMenu(selectedRate: BiliPlaybackRate) -> UIMenu {
            let actions = BiliPlaybackRate.allCases.map { rate in
                UIAction(
                    title: rate.title,
                    identifier: UIAction.Identifier("speed-\(rate.rawValue)"),
                    state: rate == selectedRate ? .on : .off
                ) { [weak self] _ in
                    self?.onSelectRate(rate)
                }
            }
            return UIMenu(title: "播放倍速", children: actions)
        }
    }
}

@MainActor final class VideoDetailQualityMenuUIButton: UIButton {
    var onMenuWillDisplay: (() -> Void)?
    var onMenuDidEnd: (() -> Void)?
    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        onMenuWillDisplay?()
    }
    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        let notifyClosed: () -> Void = { [weak self] in self?.onMenuDidEnd?() }
        if let animator { animator.addCompletion(notifyClosed) } else { notifyClosed() }
    }
}

struct VideoDetailQuickQualitySelectionSheet: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @ObservedObject var store: VideoDetailQualityControlRenderStore
    let selectPlayVariant: (PlayVariant) -> Void
    let close: () -> Void
    var body: some View {
        VideoDetailSplitOrModalSheetContainer(
            title: "清晰度", titleAccessibilityIdentifier: "ui.player.quality.quick.title", close: close
        ) { closeSheet in
            List {
                if store.isSwitchingPlayQuality {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("切换中").font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }.padding(.vertical, 6).listRowBackground(Color.clear)
                }
                ForEach(store.qualityMenuItems) { item in
                    let isSelected = VideoDetailQualityMenuPresentationPolicy.isSelected(item)
                    let statusLeadingIcon = VideoDetailQualityMenuPresentationPolicy.statusSystemImage(for: item)
                    Button {
                        guard let found = store.qualityMenuItems.first(where: { $0.id == item.id }), !found.isDisabled
                        else { return }
                        selectPlayVariant(found.variant)
                        closeSheet()
                    } label: {
                        HStack(spacing: 12) {
                            if let statusLeadingIcon {
                                Image(systemName: statusLeadingIcon).font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.secondary).frame(width: 20)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).foregroundStyle(.primary)
                                if let subtitle = item.subtitle, !subtitle.isEmpty {
                                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            if isSelected {
                                Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(appTintColor)
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(item.isDisabled).opacity(item.isDisabled ? 0.45 : 1)
                        .accessibilityLabel(item.subtitle.map { "\(item.title), \($0)" } ?? item.title)
                        .accessibilityIdentifier("ui.player.quality.quick.option.\(item.variant.quality)")
                        .accessibilityAddTraits(isSelected ? .isSelected : []).listRowBackground(Color.clear)
                }
            }.scrollContentBackground(.hidden).listStyle(.plain)
        }.commentSheetPresentation()
    }
}
