import Foundation
import SwiftUI

extension EnvironmentValues {
    @Entry var openOfflineVideoRouteAction:((VideoItem,Int)->Void)?=nil
}

/// A retained local presentation is not the ordinary offline download route.
/// It names one exact native player and verified completed entry, never a
/// network fallback or a request to create another local player implicitly.
nonisolated struct ExplicitOfflineRetainedRoute:Hashable,Sendable {
    let video:VideoItem
    let cid:Int
    let entryID:String
    let playerOwnerID:UUID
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
    /// Called by the actual presented local player; a changed/missing file,
    /// a mismatched media owner, or an unrelated CID cannot write progress.
    @discardableResult func saveExplicitLocalProgress(entryID:String,bvid:String,videoURL:URL?,audioURL:URL?,time:Double)->Bool {
        guard time.isFinite,time>=0,let entry=entry(id:entryID),entry.bvid==bvid,
              let (_,variant)=verifiedExplicitLocalPlayback(bvid:bvid,cid:entry.cid),
              variant.videoURL==videoURL,variant.audioURL==audioURL else{return false}
        updatePlaybackPosition(id:entryID,seconds:time)
        return true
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
        if let player=stablePlayerViewModel,player.metricsID==entry.bvid,
           player.videoStreamURL==variant.videoURL,player.audioStreamURL==variant.audioURL {
            player.explicitOfflineProgressEntryID=entry.id
        }
        scheduleDanmakuLoadIfNeeded()
    }
}
