import Foundation
import SwiftUI

extension EnvironmentValues {
    @Entry var openOfflineVideoRouteAction:((VideoItem,Int)->Void)?=nil
}

@MainActor extension OfflineVideoCacheStore {
    /// Exact completed declaration and physical file proof. A missing DASH
    /// audio file is not treated as a healthy local video-only substitute.
    func verifiedExplicitLocalPlayback(bvid:String,cid:Int)->(OfflineVideoEntry,PlayVariant)? {
        guard cid>0,let entry=completedEntry(bvid:bvid,cid:cid),entry.bvid==bvid,entry.cid==cid,
              let variant=resolveOfflinePlayVariant(for:entry),variant.isPlayable,
              variant.videoURL?.isFileURL==true,
              entry.audioTrack==nil || variant.audioURL?.isFileURL==true else{return nil}
        return(entry,variant)
    }
}

@MainActor extension VideoDetailViewModel {
    /// Platform local-file adapter, never enters Catalog/PlayURL or legacy remote
    /// fallback. Also rechecks the physical cache on retry and part selection.
    func loadExplicitOfflinePlayback(cid:Int) {
        guard playbackOptions.explicitOfflineCID != nil,!isPlaybackTerminatedForNavigation,
              !isPlaybackInvalidatedForNavigation else{return}
        let store=OfflineVideoCacheStore.shared
        guard let (entry,variant)=store.verifiedExplicitLocalPlayback(bvid:detail.bvid,cid:cid) else {
            currentPlayURLData=nil;currentPlayURLContextScope=nil;clearVideoListenAudioVariants()
            playVariants=[];selectedPlayVariant=nil
            state = .failed("本地缓存文件已失效，请重新下载。")
            playURLState = .failed("本地缓存文件已失效，请重新下载。")
            return
        }
        let siblings=store.siblingPages(for:entry.bvid)
        detail=entry.toVideoItem(coverFileURL:store.localCoverURL(for:entry),
            siblingPages:siblings.isEmpty ? nil:siblings)
        selectedCID=entry.cid;hasResolvedDetailMetadata=true
        currentPlayURLData=nil;currentPlayURLContextScope=nil;clearVideoListenAudioVariants()
        playVariants=[variant];selectedPlayVariant=variant;failedPlayVariantIDs.removeAll()
        lastPlayURLSource="offline";playURLElapsedMilliseconds=0
        recordDetailLoadedIfNeeded(source:"offline")
        state = .loaded;playURLState = .loaded
        applyPlayerForLoadedPlayURL(resumeTime:entry.lastPlaybackPosition>0.25 ? entry.lastPlaybackPosition:nil)
        scheduleDanmakuLoadIfNeeded()
    }
}
