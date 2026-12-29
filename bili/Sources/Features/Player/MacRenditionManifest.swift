import Foundation

/// A representation, never a CDN or a signed media URL. Two equal menu labels cannot secretly select a lower quality.
nonisolated struct MacRenditionKey: Hashable, Identifiable, Sendable {
    let quality:Int
    let codec:VideoCodecFamily
    let width,height:Int?
    let fps:String?
    let range:BiliVideoDynamicRange
    var id:Self { self }
    init?(_ variant:PlayVariant) {
        guard variant.isPlayable, let video=variant.videoStream, video.videoCodecFamily != .unknown else { return nil }
        quality=variant.quality; codec=video.videoCodecFamily; width=video.width; height=video.height
        fps=video.frameRate; range=variant.dynamicRange
    }
    var title:String {
        [BiliVideoQuality.title(for:quality), codec.title, fps.map { $0 + " fps" }].compactMap { $0 }.joined(separator:" · ")
    }
    var testIdentifier:String { ["q"+String(quality),codec.storageToken,"\(width ?? 0)x\(height ?? 0)",fps ?? "unknown",range.rawValue].joined(separator:".") }
}
nonisolated struct MacRenditionManifest:Sendable {
    let bvid:String
    let cid:Int
    let data:PlayURLData
    let expiresAt:Date
    let backup,cellular:Bool
    /// Selection only narrows the server-declared video set, never rewrites an address,
    /// admits denied quality, nor synthesizes an entitlement. All audio/format metadata is unchanged.
    static func withDeclaredVideo(_ video:[DASHStream],in data:PlayURLData) -> PlayURLData? {
        guard !video.isEmpty, let dash=data.dash else{return nil}
        return .init(code:data.code,message:data.message,durl:nil,dash:.init(duration:dash.duration,video:video,audio:dash.audio),
            quality:data.quality,acceptQuality:data.acceptQuality,acceptDescription:data.acceptDescription,supportFormats:data.supportFormats,
            lastPlayTime:data.lastPlayTime,lastPlayCID:data.lastPlayCID)
    }
    func exactData(for key:MacRenditionKey)->PlayURLData? {
        let streams=(data.dash?.video ?? []).filter { $0.id==key.quality && $0.videoCodecFamily==key.codec &&
            $0.width==key.width && $0.height==key.height && $0.frameRate==key.fps }
        return Self.withDeclaredVideo(streams,in:data)
    }
    /// Fresh audio recovery requires the same selected representation, not merely
    /// the same video rendition. Signed URLs may change; audio spec may not.
    func exactData(for key:MacRenditionKey,matchingAudio selected:DASHStream)->PlayURLData? {
        guard let data=exactData(for:key),let dash=data.dash,let id=selected.id else{return nil}
        let audio=(dash.audio ?? []).filter {
            $0.id==id && $0.codecs?.lowercased()==selected.codecs?.lowercased() &&
            $0.bandwidth==selected.bandwidth && $0.codecid==selected.codecid
        }
        guard !audio.isEmpty else{return nil}
        return .init(code:data.code,message:data.message,durl:nil,
            dash:.init(duration:dash.duration,video:dash.video,audio:audio),
            quality:data.quality,acceptQuality:data.acceptQuality,acceptDescription:data.acceptDescription,
            supportFormats:data.supportFormats,lastPlayTime:data.lastPlayTime,lastPlayCID:data.lastPlayCID)
    }
    nonisolated struct Option:Sendable {
        let key:MacRenditionKey
        let variant:PlayVariant
    }
    func options(plan:MacDeclaredPlaybackPlan) -> [MacRenditionKey] {
        optionVariants(plan:plan).map(\.key)
    }
    /// Both UI adapters use the same exact server-declared representation
    /// options. The mobile quality label may project a subset, but cannot
    /// reconstruct CDN candidates or rerun a separate selection policy.
    func optionVariants(plan:MacDeclaredPlaybackPlan)->[Option] {
        var seen=Set<MacRenditionKey>()
        // Filter both the actual manifest and the mobile selector result; never expose supportFormats placeholders.
        return (data.dash?.video ?? []).flatMap { stream -> [Option] in
            guard let frozen=Self.withDeclaredVideo([stream], in:data),stream.videoCodecFamily != .unknown else {return []}
            return SharedPlaybackVariantSelection.variants(from:frozen,usesDeclaredAutomaticMPV:plan.networkSelection.isAutomatic,cdnPreference:plan.networkSelection.preference,
                codecPreference:.init(codecOrder:[stream.videoCodecFamily]),requiresHardwareDecode:plan.requiresHardwareDecode,
                prefersBackupAudioURL:backup,scope:plan.scope,isCellularNetwork:cellular,
                declaredNetwork:plan.networkSelection).compactMap { variant -> Option? in
                guard let choice=MacRenditionKey(variant),choice.codec==stream.videoCodecFamily,!seen.contains(choice),
                      let selected=MacDeclaredPlaybackPlan.resolve(data:frozen,scope:plan.scope,credentialVersion:plan.credentialVersion,
                        accountMID:plan.accountMID,codec:.init(codecOrder:[choice.codec]),preferredQuality:choice.quality,
                        requiresHardwareDecode:plan.requiresHardwareDecode,prefersBackupAudioURL:backup,
                        isCellularNetwork:cellular,exactRendition:choice,networkSelection:plan.networkSelection,streamSource:plan.streamSource) else{return nil}
                seen.insert(choice)
                return .init(key:choice,variant:selected.variant)
            }
        }.sorted { a,b in a.key.quality == b.key.quality ? a.key.codec.rawValue < b.key.codec.rawValue : a.key.quality > b.key.quality }
    }
}
