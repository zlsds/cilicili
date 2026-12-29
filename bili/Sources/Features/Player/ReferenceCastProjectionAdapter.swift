import Foundation

/// An explicit cast media grant is separate from the actual playback plan.
/// Retiring/changing the native owner or expiry prevents a later remote submit.
@MainActor final class ReferenceCastPermit:Equatable {
    nonisolated let id=UUID()
    private let expiresAt:Date
    private let ownerIsCurrent:@MainActor @Sendable ()->Bool
    init(expiresAt:Date,ownerIsCurrent:@escaping @MainActor @Sendable ()->Bool) {
        self.expiresAt=expiresAt;self.ownerIsCurrent=ownerIsCurrent
    }
    func isCurrent()->Bool {ownerIsCurrent() && PlayURLMediaExpiration.isReusable(expirationDate:expiresAt)}
    nonisolated static func ==(lhs:ReferenceCastPermit,rhs:ReferenceCastPermit)->Bool {lhs.id==rhs.id}
}

@MainActor extension PlayerStateViewModel {
    /// No independent BiliAPIClient.fetchCastPlayURL on a shared VOD owner.
    /// The Catalog authorizes a separate integrated movie declaration while the
    /// original current DASH plan remains the local playback/recovery owner.
    func resolveReferenceCastProjection(preferredQuality:Int?,forceFresh:Bool=false,
        additionalOwnerFence:@escaping @MainActor @Sendable ()->Bool={true}) async throws->BiliAPIClient.CastResolvedMedia {
        guard let context=referencePlaybackContext,context.owns(ownerID:referencePlaybackOwnerID),
              let catalog=context.receipt.catalogIfCurrent else{throw CatalogError.changedScope}
        let ownerID=referencePlaybackOwnerID,revision=context.planGeneration,original=context.currentPlan
        let presentationOwner:@MainActor @Sendable ()->Bool={[weak self,weak context] in
            guard let self,let context else{return false}
            return !self.isTerminated && self.referencePlaybackContext===context &&
                context.owns(ownerID:ownerID) && context.planGeneration==revision
        }
        let fence:@MainActor @Sendable ()->Bool={presentationOwner() && additionalOwnerFence()}
        let movie=context.receipt.movie,cid=context.receipt.cid
        let projection=try await catalog.castProjection(movie:movie,cid:cid,original:original,
            requestedQuality:preferredQuality ?? original.variant.quality,forceFresh:forceFresh,ownerIsCurrent:fence)
        try Task.checkCancellation();guard fence() else{throw CatalogError.changedScope}
        let permit=ReferenceCastPermit(expiresAt:projection.expiresAt,ownerIsCurrent:presentationOwner)
        guard permit.isCurrent() else{throw CatalogError.changedScope}
        let title=BiliAPIClient.castQualityTitle(for:projection.quality,data:projection.data)
        return .init(url:projection.url,backupURLs:projection.backups,title:movie.title,mimeType:"video/mp4",
            headers:["Referer":"https://www.bilibili.com/video/\(BiliVideoID.canonicalPlayableID(movie.bvid))",
                     "User-Agent":BiliSharedPlayURLQuery.userAgent(for:.web)],
            requiresHeaderProxyByDefault:projection.requiresHeaderProxy,isLive:false,qualityTitle:title,
            actualQuality:projection.quality,availableQualities:CastQualityOption.vodOptions(from:projection.data,
                fallbackQuality:projection.quality,fallbackTitle:title),referenceCastPermit:permit)
    }
}
