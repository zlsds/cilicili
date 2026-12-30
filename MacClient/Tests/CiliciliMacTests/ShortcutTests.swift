import XCTest
@testable import CiliciliMac
final class ShortcutTests:XCTestCase {
    func testDefaultsAndRejects() {
        var m=KeyMap(); XCTAssertEqual(m.values.count,DesktopCommand.allCases.count)
        XCTAssertEqual(m.values[.recommend], BindingKey("1"))
        XCTAssertEqual(m.values[.popular], BindingKey("2"))
        XCTAssertEqual(m.values[.dynamic], BindingKey("3"))
        XCTAssertEqual(m.values[.favorites], BindingKey("4"))
        XCTAssertEqual(m.values[.watchLater], BindingKey("5"))
        XCTAssertEqual(m.values[.history], BindingKey("6"))
        XCTAssertEqual(m.values[.refresh], BindingKey("r"))
        XCTAssertEqual(m.values[.navigateBack], BindingKey("["))
        XCTAssertFalse(m.set(BindingKey(","),for:.openFile))
        XCTAssertFalse(m.set(BindingKey("q"),for:.openFile))
        XCTAssertFalse(m.set(BindingKey("2"),for:.openFile))
        XCTAssertTrue(m.set(BindingKey("b",option:true),for:.openFile))
        XCTAssertEqual(KeyMap(data:m.data).values,m.values)
    }

    @MainActor func testWindowStateBrowseSectionCacheAndDesktopInteractionHelpers() {
        let state = WindowState()
        XCTAssertEqual(WindowState.Section.browseSidebarSections, [.recommend, .popular, .dynamic])
        XCTAssertEqual(WindowState.Section.librarySidebarSections, [.favorites, .watchLater, .history])
        XCTAssertFalse(state.available(.navigateBack))

        let recMovie = Movie(bvid: "BV1cacheRec11", title: "Rec 1", pic: nil, owner: nil)
        state.section = .recommend
        state.listing = [recMovie]
        state.saveCurrentBrowseCache()
        XCTAssertTrue(state.hasValidBrowseCache(for: .recommend))

        // Switching to popular and back to recommend restores cached listing without wiping it.
        state.browse(.popular)
        XCTAssertEqual(state.section, .popular)
        XCTAssertTrue(state.listing.isEmpty)
        let popMovie = Movie(bvid: "BV1cachePop22", title: "Pop 1", pic: nil, owner: nil)
        state.listing = [popMovie]
        state.browse(.recommend)
        XCTAssertEqual(state.section, .recommend)
        XCTAssertEqual(state.listing.map(\.bvid), ["BV1cacheRec11"])
        state.browse(.popular)
        XCTAssertEqual(state.listing.map(\.bvid), ["BV1cachePop22"])

        // Search focus request bumps monotonically
        let beforeFocus = state.focusSearchRequestID
        state.requestFocusSearch()
        XCTAssertEqual(state.focusSearchRequestID, beforeFocus + 1)

        // Drop validation accepts local video files and rejects non-video / non-file URLs
        XCTAssertTrue(WindowState.isSupportedLocalVideoFile(URL(fileURLWithPath: "/tmp/sample.mp4")))
        XCTAssertTrue(WindowState.isSupportedLocalVideoFile(URL(fileURLWithPath: "/tmp/clip.mkv")))
        XCTAssertFalse(WindowState.isSupportedLocalVideoFile(URL(fileURLWithPath: "/tmp/notes.txt")))
        XCTAssertFalse(WindowState.isSupportedLocalVideoFile(URL(string: "https://example.com/a.mp4")!))
    }

    func testPlayerPresentationAndKeyPolicy() {
        var p = PlayerFullscreenPresentation()
        p.enter(hasMedia: false)
        XCTAssertFalse(p.isActive)
        p.enter(hasMedia: true)
        XCTAssertTrue(p.isActive)
        p.enter(hasMedia: true)
        XCTAssertTrue(p.isActive)
        p.exit()
        XCTAssertFalse(p.isActive)

        XCTAssertEqual(MacPlaybackKeyPolicy.command(keyCode: 49, modified: false, repeated: false), .togglePlayback)
        XCTAssertEqual(MacPlaybackKeyPolicy.command(keyCode: 49, modified: false, repeated: true), .ignore)
        XCTAssertEqual(MacPlaybackKeyPolicy.command(keyCode: 123, modified: false, repeated: false), .seek(-10))
        XCTAssertEqual(MacPlaybackKeyPolicy.command(keyCode: 124, modified: false, repeated: false), .seek(10))
        XCTAssertEqual(MacPlaybackKeyPolicy.command(keyCode: 53, modified: false, repeated: false), .exitPlayerFullscreen)
        XCTAssertNil(MacPlaybackKeyPolicy.command(keyCode: 49, modified: true, repeated: false))
    }

    @MainActor func testGestureAdapterSingleCommitAndReset() {
        var adapter = MacPlayerGestureAdapter()
        let activation = UUID()
        let context = MacPlayerGestureContext(
            activationID: activation,
            scope: .init(mediaID: "bv1", cid: 1, isReady: true),
            windowIsKey: true, videoSurfaceEligible: true, canSeek: true,
            canPinchFullscreen: true, isPlayerFullscreen: false,
            position: 20, duration: 100, surfaceWidth: 400
        )
        _ = adapter.scroll(.init(phase: .began, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 1), context: context)
        let preview = adapter.scroll(.init(phase: .changed, precise: true, deltaX: -24, deltaY: 0, invertedFromDevice: true, timestamp: 1.1), context: context)
        XCTAssertTrue(preview.consumed)
        XCTAssertNotNil(preview.previewSeconds)
        XCTAssertNil(preview.committedSeconds)
        let end = adapter.scroll(.init(phase: .ended, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 1.2), context: context)
        XCTAssertEqual(end.committedSeconds, preview.previewSeconds)
        XCTAssertTrue(end.clearPreview)
        let dup = adapter.scroll(.init(phase: .ended, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 1.3), context: context)
        XCTAssertNil(dup.committedSeconds)

        _ = adapter.scroll(.init(phase: .began, precise: true, deltaX: 0, deltaY: 0, invertedFromDevice: true, timestamp: 2), context: context)
        _ = adapter.scroll(.init(phase: .changed, precise: true, deltaX: -24, deltaY: 0, invertedFromDevice: true, timestamp: 2.1), context: context)
        let reset = adapter.reset()
        XCTAssertTrue(reset.clearPreview)
        XCTAssertNil(reset.committedSeconds)
    }

    @MainActor func testWindowStateGesturePreviewDoesNotTouchSliderEditing() {
        let state = WindowState()
        state.duration = 120
        state.position = 30
        state.ready = true
        state.updateGesturePreview(55)
        XCTAssertEqual(state.gesturePreviewSeconds, 55)
        XCTAssertFalse(state.editingSeek)
        XCTAssertEqual(state.sliderValue, 0)
        state.updateGesturePreview(nil)
        XCTAssertNil(state.gesturePreviewSeconds)
        XCTAssertFalse(state.editingSeek)
        state.enterPlayerFullscreen()
        XCTAssertFalse(state.isPlayerFullscreen)
        state.fileTitle = "sample.mp4"
        state.enterPlayerFullscreen()
        XCTAssertTrue(state.isPlayerFullscreen)
        state.exitPlayerFullscreen()
        XCTAssertFalse(state.isPlayerFullscreen)
    }

    func testSharedFeedHeaderLayoutAndContentLayout() {
        XCTAssertTrue(SharedFeedHeaderLayout.Page.recommend.allowsColumnDensity)
        XCTAssertTrue(SharedFeedHeaderLayout.Page.popular.allowsColumnDensity)
        XCTAssertFalse(SharedFeedHeaderLayout.Page.dynamic.allowsColumnDensity)
        XCTAssertFalse(SharedFeedHeaderLayout.Page.profile.allowsColumnDensity)

        XCTAssertEqual(MacDynamicFeedLayoutPolicy.resolve(containerWidth: 640).columns, 1)
        XCTAssertEqual(MacDynamicFeedLayoutPolicy.resolve(containerWidth: 1024).columns, 2)
        XCTAssertEqual(MacDynamicFeedLayoutPolicy.resolve(containerWidth: 2400).columns, 2)
        XCTAssertEqual(MacDynamicFeedLayoutPolicy.resolve(containerWidth: 1400, isAccessibilitySize: true).columns, 1)
    }

    func testOrdinaryForwardedOpusIsNotPresentedAsAnArticle() throws {
        for type in ["DYNAMIC_TYPE_WORD", "DYNAMIC_TYPE_DRAW", "DYNAMIC_TYPE_ARTICLE"] {
            let raw = #"{"id_str":"original","type":"\#(type)","modules":{"module_dynamic":{"major":{"type":"MAJOR_TYPE_OPUS","opus":{"title":"标题","summary":{"text":"完整原文"},"pics":[{"url":"https://i0.hdslb.com/bfs/test.png","width":10,"height":10}]}}}}}"#
            let original = try JSONDecoder.bili.decode(DynamicOriginalItem.self, from: Data(raw.utf8))
            XCTAssertNotNil(original.originalOpus, "existing original navigation must still work")
            XCTAssertEqual(original.article != nil, type == "DYNAMIC_TYPE_ARTICLE")
            XCTAssertEqual(original.imageItems.count, 1)
            XCTAssertTrue(original.hasDisplayableContent)
        }
    }

    @MainActor func testCanonicalSettingsGroupsAndPublicImageSession() {
        XCTAssertEqual(CiliSettingsGroup.allCases.map(\.rawValue), ["体验与浏览", "内容与隐私", "存储与高级"])
        XCTAssertEqual(CiliSettingsDestination.allCases.count, 9)
        XCTAssertEqual(CiliSettingsDestination.detailAndCommentSettings.group, .experience)
        XCTAssertEqual(CiliSettingsDestination.contentFilterSettings.group, .content)
        let configuration = SharedBiliImageTransport.configuration(cache: URLCache(memoryCapacity: 1024, diskCapacity: 0, directory: nil))
        XCTAssertEqual(configuration.httpAdditionalHeaders?["Referer"] as? String, "https://www.bilibili.com/")
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertEqual(configuration.requestCachePolicy, .returnCacheDataElseLoad)
    }

    func testDynamicFeedMixedItemsAndVisibleWindow() throws {
        let json = """
        {
          "has_more": true,
          "offset": "cursor-2",
          "items": [
            {
              "id_str": "dyn-text-1",
              "type": "DYNAMIC_TYPE_WORD",
              "modules": {
                "module_author": {"mid": 11, "name": "UP A"},
                "module_dynamic": {"desc": {"text": "纯文字动态"}}
              }
            },
            {
              "id_str": "dyn-video-1",
              "type": "DYNAMIC_TYPE_AV",
              "modules": {
                "module_author": {"mid": 11, "name": "UP A"},
                "module_dynamic": {"major": {"type": "MAJOR_TYPE_ARCHIVE", "archive": {"bvid": "BV17x411w7KC", "title": "真实视频", "duration_text": "1:05"}}}
              }
            },
            {
              "id_str": "dyn-forward-1",
              "type": "DYNAMIC_TYPE_FORWARD",
              "modules": {
                "module_author": {"mid": 12, "name": "UP B"},
                "module_dynamic": {"desc": {"text": "转发"}}
              },
              "orig": {
                "id_str": "dyn-orig-1",
                "type": "DYNAMIC_TYPE_WORD",
                "modules": {
                  "module_author": {"mid": 13, "name": "原作者"},
                  "module_dynamic": {"desc": {"text": "原动态"}}
                }
              }
            }
          ]
        }
        """
        let page = try JSONDecoder.bili.decode(DynamicFeedData.self, from: Data(json.utf8))
        let displayable = (page.items ?? []).filter(DynamicFeedSharedPolicy.isDisplayable)
        XCTAssertEqual(displayable.count, 3)
        XCTAssertNil(displayable[0].archive?.asVideoItem(author: displayable[0].author))
        XCTAssertEqual(displayable[1].archive?.asVideoItem(author: displayable[1].author)?.bvid, "BV17x411w7KC")
        XCTAssertTrue(displayable[2].isForward)
        XCTAssertNil(displayable[2].original?.archive?.asVideoItem(author: displayable[2].original?.author))

        var window = DynamicFeedVisibleWindow<DynamicFeedItem>()
        window.appendFetched(displayable)
        XCTAssertEqual(window.revealNext(limit: 2), 2)
        XCTAssertEqual(window.visible.count, 2)
        XCTAssertTrue(window.hasBacklog)
        XCTAssertEqual(window.revealNext(limit: 2), 1)
        XCTAssertFalse(window.hasBacklog)

        var visited = Set<String>()
        let step1 = DynamicFeedSharedPolicy.advanceCursor(page, visited: &visited)
        XCTAssertEqual(step1.cursor, "cursor-2")
        XCTAssertTrue(step1.hasMore)
        let step2 = DynamicFeedSharedPolicy.advanceCursor(page, visited: &visited)
        XCTAssertFalse(step2.hasMore)
    }

    func testRelatedBrokerForceRefreshAndPaginationEngine() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.withLock { value += 1; return value } }
            var current: Int { lock.withLock { value } }
        }
        let counter = Counter()
        let broker = SharedRelatedVideoBroker<VideoItem>(identity: { $0.bvid })
        let scope = SharedRelatedScope(
            purpose: "main", identity: "guest", credentialVersion: 1, guest: true, networkGeneration: 1, cacheable: true)
        let key = SharedRelatedKey(scope: scope, mediaID: "BV17x411w7KC")
        let fetch: @Sendable () async throws -> [VideoItem] = {
            let n = counter.next()
            return (1...9).map { idx in
                VideoItem(
                    bvid: "BV1REL\(n)\(String(format: "%05d", idx))", aid: idx, title: "Rel \(n)-\(idx)",
                    pic: nil, desc: nil, duration: 60, pubdate: nil, owner: nil, stat: nil, cid: nil, pages: nil,
                    dimension: nil)
            }
        }
        let first = try await broker.load(key, forceRefresh: false, isCurrent: { true }, fetch: fetch)
        let cached = try await broker.load(key, forceRefresh: false, isCurrent: { true }, fetch: fetch)
        XCTAssertEqual(counter.current, 1)
        XCTAssertEqual(first.map(\.bvid), cached.map(\.bvid))
        let forced = try await broker.load(key, forceRefresh: true, isCurrent: { true }, fetch: fetch)
        XCTAssertEqual(counter.current, 2)
        XCTAssertNotEqual(first.first?.bvid, forced.first?.bvid)

        var engine = VideoDetailRelatedPaginationEngine()
        engine.applyInitialPool(forced, currentBVID: "BV17x411w7KC")
        XCTAssertEqual(engine.displayed.count, 6)
        XCTAssertTrue(engine.hasMore)
        XCTAssertEqual(engine.loadNextBatch(), 3)
        XCTAssertEqual(engine.displayed.count, 9)
        XCTAssertTrue(engine.isExhausted)
    }

    func testC1TypedRecoveryAndAudioExhaustionProtection() {
        var coordinator = VideoDetailPlaybackRecoveryCoordinator()
        let audioReason = MacMPVRecoveryPolicy.externalAudioExhaustedReason()
        let audioDecision = MacMPVRecoveryPolicy.recoveryDecision(
            message: DASHAudioRecovery.exhausted,
            reason: audioReason,
            failedVariantID: "v-80",
            selectedVariantID: "v-80",
            hasFallbackVariant: true,
            playURLIsLoading: false,
            recoveryAttemptCount: 0,
            maxRecoveryReloadAttempts: 1,
            isPlaybackInvalidatedForNavigation: false,
            hasPendingNavigationInterruption: false,
            canRequestBoundedPlayURLRefresh: false,
            coordinator: &coordinator)
        XCTAssertEqual(audioDecision.action, .exhausted)
        XCTAssertFalse(audioDecision.shouldMarkFailedVariant)
        XCTAssertFalse(audioDecision.shouldRefreshCDN)

        let preLoadFailure = MacMPVRecoveryPolicy.classifyFailure(
            code: MPVEndFileErrorCode.loadingFailed,
            message: "loading failed",
            hasFileLoaded: false,
            didReportFirstFrame: false)
        XCTAssertEqual(preLoadFailure.layer, .stream)
        XCTAssertEqual(preLoadFailure.category, .openFailureUnknownTrack)
        XCTAssertTrue(VideoDetailPlaybackRecoveryCoordinator.allowsSameRepresentationRouteRetry(
            reason: preLoadFailure,
            hasAttemptedBefore: false,
            usesAutomaticCDNSelection: true,
            isVideoMode: true,
            isOffline: false,
            isLiveStream: false,
            isMPVEngine: true,
            hasPresentedPlayback: false))

        let retryKey = SameRepresentationRouteRetryBudget.Key(
            videoID: "BV17x411w7KC", cid: 1, accountScope: "guest|1", networkGeneration: 1)
        var budget = SameRepresentationRouteRetryBudget()
        XCTAssertFalse(budget.hasSpent(for: retryKey))
        budget.markSpent(for: retryKey)
        XCTAssertTrue(budget.hasSpent(for: retryKey))
        budget.resetForExplicitUserChange()
        XCTAssertFalse(budget.hasSpent(for: retryKey))

        let primary = URL(string: "https://upos-sz-mirrorhwb.bilivideo.com/v?sig=1")!
        let backup = URL(string: "https://upos-sz-mirrorcos.bilivideo.com/v?sig=2")!
        let streamJSON = #"{"id":80,"baseUrl":"https://upos-sz-mirrorhwb.bilivideo.com/v?sig=1","backupUrl":["https://upos-sz-mirrorcos.bilivideo.com/v?sig=2"],"codecs":"avc1.640028","bandwidth":1000000}"#
        let stream = try! JSONDecoder.bili.decode(DASHStream.self, from: Data(streamJSON.utf8))
        let variant = PlayVariant(
            quality: 80, title: "1080P", videoURL: primary, audioURL: nil, videoStream: stream, audioStream: nil,
            codec: "avc1", resolution: "1920x1080", frameRate: "30", bandwidth: 1000000, isHDR: false, badge: nil)
        let memKey = MPVChainFailedVideoURLMemory.Key.make(
            bvid: "BV17x411w7KC", cid: 1, videoStream: stream, accountScope: "guest|1", networkGeneration: 1)
        var memory = MPVChainFailedVideoURLMemory()
        memory.record([primary], for: memKey)
        let alt = MacMPVRecoveryPolicy.selectSameRepresentationAlternate(
            for: variant,
            usesAutomaticCDNSelection: true,
            excludedURLs: memory.urls(for: memKey),
            healthSummary: { host in .empty(host: host ?? "") })
        XCTAssertEqual(alt?.videoURL, backup)
    }

    func testMCDNExclusionCannotBeReappendedByRelayOrRecovery() throws {
        let good=try XCTUnwrap(URL(string:"https://upos-sz-mirrorhw.bilivideo.com/v?sig=1"))
        let blocked=try XCTUnwrap(URL(string:"https://edge.mcdn.bilivideo.cn/v?sig=2"))
        let queryMirror=try XCTUnwrap(URL(string:"https://upos-sz-mirrorcos.bilivideo.com/v?os=mcdn&sig=3"))
        let stream=try JSONDecoder.bili.decode(DASHStream.self,from:Data(#"{"id":80,"baseUrl":"https://upos-sz-mirrorhw.bilivideo.com/v?sig=1","backupUrl":["https://edge.mcdn.bilivideo.cn/v?sig=2","https://upos-sz-mirrorcos.bilivideo.com/v?os=mcdn&sig=3"],"codecs":"avc1.640028","bandwidth":1000000}"#.utf8))
        let scope=try MPVStableVideoRangeRelayScope.resolveDeclaredVideo(stream:stream,selectedVideoURL:good,sessionID:"fixture",
            cdnPreference:.automatic,usesAutomaticSelection:true,approvedDeclaredOrder:[good,blocked,queryMirror],excludeBiliMCDN:true).get()
        XCTAssertEqual(scope.approvedURLs,[good,queryMirror])
        XCTAssertFalse(stream.playbackURLCandidates(cdnPreference:.automatic,excludeBiliMCDN:true).contains(blocked))
        XCTAssertTrue(stream.playbackURLCandidates(cdnPreference:.automatic,excludeBiliMCDN:false).contains(blocked))
        XCTAssertThrowsError(try MPVStableVideoRangeRelayScope.resolveDeclaredVideo(stream:stream,selectedVideoURL:blocked,sessionID:"fixture",
            cdnPreference:.automatic,usesAutomaticSelection:true,excludeBiliMCDN:true).get())
        let optOut=try MPVStableVideoRangeRelayScope.resolveDeclaredVideo(stream:stream,selectedVideoURL:blocked,sessionID:"fixture",
            cdnPreference:.automatic,usesAutomaticSelection:true,excludeBiliMCDN:false).get()
        XCTAssertEqual(optOut.approvedURLs.first,blocked)
        let variant=PlayVariant(quality:80,title:"1080P",videoURL:good,audioURL:nil,videoStream:stream,audioStream:nil,
            codec:"avc1",resolution:"1920x1080",frameRate:"30",bandwidth:1000000,isHDR:false,badge:nil)
        XCTAssertEqual(SharedCDNPlaybackProbeCandidates.urls(for:variant,excludeBiliMCDN:true),[good,queryMirror])
        XCTAssertTrue(SharedCDNPlaybackProbeCandidates.urls(for:variant,excludeBiliMCDN:false).contains(blocked))
        XCTAssertNil(SameRepresentationRouteCandidateSelector.selectAlternateVariant(for:variant,usesAutomaticCDNSelection:true,
            excludedURLs:[queryMirror],excludeBiliMCDN:true))
        XCTAssertEqual(SameRepresentationRouteCandidateSelector.selectAlternateVariant(for:variant,usesAutomaticCDNSelection:true,
            excludedURLs:[queryMirror],excludeBiliMCDN:false)?.videoURL,blocked)
        let failure=[good:MPVStableVideoRangeRelay.RelayStartCandidateEvidence(url:good,disposition:.confirmedUnplayable,reason:"fixture",statusCode:404)]
        XCTAssertNil(MPVStableVideoRangeRelay.selectDirectFallbackURL(primaryURL:good,approvedURLs:[good,blocked],evidence:failure,excludeBiliMCDN:true))
        XCTAssertEqual(MPVStableVideoRangeRelay.selectDirectFallbackURL(primaryURL:good,approvedURLs:[good,blocked],evidence:failure,excludeBiliMCDN:false),blocked)
        XCTAssertEqual(SharedMediaProbeRedirectFence.redirectVerdict(original:good,target:blocked,excludeBiliMCDN:true),.excludedBiliMCDN)
        XCTAssertTrue(SharedMediaProbeRedirectFence.permitsRedirect(original:good,target:blocked,excludeBiliMCDN:false))
        XCTAssertTrue(SharedMediaProbeRedirectFence.permitsRedirect(original:good,target:queryMirror,excludeBiliMCDN:true))
        XCTAssertFalse(SharedMediaProbeRedirectFence.permitsRedirect(original:good,target:URL(string:"https://bilivideo.cn.invalid/v"),excludeBiliMCDN:false))
    }

    func testMCDNPolicySkipDoesNotStartAudioProbeOrCountFailure() async throws {
        let blocked=try XCTUnwrap(URL(string:"https://edge.mcdn.bilivideo.cn/audio"))
        let excluded=await MPVAudioStartupPrecheck.run(runnableURLs:[blocked],knownFailedURLs:[blocked],excludeBiliMCDN:true,probe:{_ in .playable})
        XCTAssertEqual(excluded.probedCount,0)
        XCTAssertEqual(excluded.skippedDeadCount,0)
        XCTAssertFalse(excluded.allConfirmedUnavailable)
        XCTAssertTrue(excluded.confirmedFailedURLs.isEmpty)
        let allowed=await MPVAudioStartupPrecheck.run(runnableURLs:[blocked],knownFailedURLs:[],excludeBiliMCDN:false,probe:{_ in .playable})
        XCTAssertEqual(allowed.probedCount,1)
        XCTAssertEqual(allowed.audioFiles,[blocked.absoluteString])
    }

    func testDetailsDecodesOptionalUgcSeason() throws {
        let json = """
        {
          "cid": 1001,
          "desc": "简介",
          "aid": 2002,
          "pages": [{"cid": 1001, "page": 1, "part": "P1"}],
          "ugc_season": {
            "id": 99,
            "title": "系列合集",
            "sections": [{
              "id": 1,
              "title": "正片",
              "episodes": [
                {"id": 1, "aid": 2002, "bvid": "BV17x411w7KC", "cid": 1001, "title": "第一集"},
                {"id": 2, "aid": 2003, "bvid": "BV1H3Swz7ELg", "cid": 1002, "title": "第二集"}
              ]
            }]
          }
        }
        """
        let details = try JSONDecoder.bili.decode(DesktopCatalog.Details.self, from: Data(json.utf8))
        XCTAssertEqual(details.ugcSeason?.displayTitle, "系列合集")
        XCTAssertEqual(details.ugcSeason?.episodes.filter(\.isPlayable).count, 2)
    }

    func testEpisodeListSelectionReusesSharedModels() throws {
        let json = """
        {
          "cid": 1001,
          "desc": "简介",
          "aid": 2002,
          "pages": [{"cid": 1001, "page": 1, "part": "P1"}],
          "ugc_season": {
            "id": 99,
            "title": "系列合集",
            "sections": [{
              "id": 1,
              "title": "正片",
              "episodes": [
                {"id": 1, "title": ""},
                {"id": 2, "aid": 2002, "bvid": "BV17x411w7KC", "cid": 1001, "title": ""},
                {"id": 3, "bvid": "BV1H3Swz7ELg", "title": "缺少 CID"},
                {"id": 4, "aid": 2003, "bvid": "BV1H3Swz7ELg", "cid": 1002, "title": "  "}
              ]
            }, {
              "id": 2,
              "episodes": [
                {"id": 5, "aid": 2004, "bvid": "BV1Zx411c7mD", "cid": 1003, "title": "保留标题"},
                {"id": 6, "aid": 2005, "bvid": "BV1Q541167Qg", "cid": 1004}
              ]
            }]
          }
        }
        """
        let details = try JSONDecoder.bili.decode(DesktopCatalog.Details.self, from: Data(json.utf8))
        let entries = MacEpisodeListSelection.playableCollectionEntries(from: details.ugcSeason)
        XCTAssertEqual(entries.map(\.title), ["第 2 集", "第 4 集", "保留标题", "第 6 集"])
        XCTAssertTrue(MacEpisodeListSelection.isCollectionSelected(episodeBVID: entries[0].item.bvid, currentBVID: "BV17x411w7KC"))
        XCTAssertFalse(MacEpisodeListSelection.isCollectionSelected(episodeBVID: entries[1].item.bvid, currentBVID: "BV17x411w7KC"))
        XCTAssertEqual(MacEpisodeListSelection.collectionHeaderTitle(for: details.ugcSeason!), "合集 · 系列合集")
        XCTAssertTrue(MacEpisodeListSelection.multiPageItems(from: details.pages).isEmpty)
        let twoPages = [
            VideoPage(cid: 1001, page: 1, part: "上篇", duration: 60, dimension: nil),
            VideoPage(cid: 1002, page: 2, part: nil, duration: 90, dimension: nil)
        ]
        XCTAssertEqual(MacEpisodeListSelection.multiPageItems(from: twoPages).count, 2)
        XCTAssertEqual(MacEpisodeListSelection.pageTitle(twoPages[1]), "第 2 集")
        XCTAssertTrue(MacEpisodeListSelection.isPageSelected(pageCID: 1002, currentCID: 1002))
        XCTAssertFalse(MacEpisodeListSelection.isPageSelected(pageCID: 1001, currentCID: 1002))
    }
}
