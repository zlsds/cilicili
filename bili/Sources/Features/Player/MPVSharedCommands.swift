import Foundation

nonisolated enum MPVSharedHTTPPolicy {
    static let networkTimeoutOption = "15"

    /// Shared HTTP/lavf weak-network tuning for both iOS and macOS libmpv playback.
    /// Intentionally excludes HTTP 429 from retries and never weakens TLS verification.
    static func weakNetworkStreamLavfOptionPairs() -> [(String, String)] {
        [
            ("reconnect", "1"),
            ("reconnect_streamed", "1"),
            ("reconnect_on_network_error", "1"),
            ("reconnect_on_http_error", "408,5xx"),
            ("reconnect_delay_max", "5"),
            ("rw_timeout", "6000000"),
            ("tcp_nodelay", "1"),
            ("http_persistent", "1"),
        ]
    }
}

nonisolated enum MPVSurfaceResizePolicy {
    static func isValidDrawableSize(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 1 && size.height > 1
    }

    static func needsDrawableReconfig(_ size: CGSize, since lastSize: CGSize, pending: Bool = false) -> Bool {
        isValidDrawableSize(size)
            && (pending || abs(size.width - lastSize.width) > 1 || abs(size.height - lastSize.height) > 1)
    }

    static func needsLegacyCrop(nativeResizeEvents: Bool, canRenderOnPlaybackFrame: Bool) -> Bool {
        !nativeResizeEvents || !canRenderOnPlaybackFrame
    }

    static func cropOption(videoWidth: Int, videoHeight: Int, useAlternateCrop: Bool) -> String {
        guard useAlternateCrop, videoWidth > 2, videoHeight > 2 else { return "" }
        return "\(videoWidth - 1)x\(videoHeight)+0+0"
    }

    static func temporaryCropOption(videoWidth: Int, videoHeight: Int, original: String) -> String? {
        let alternate = cropOption(videoWidth: videoWidth, videoHeight: videoHeight, useAlternateCrop: true)
        guard !alternate.isEmpty else { return nil }
        return alternate == original
            ? cropOption(videoWidth: videoWidth, videoHeight: videoHeight, useAlternateCrop: false)
            : alternate
    }
}

#if canImport(Libmpv)
import Libmpv
nonisolated enum MPVSharedCommands {
        @discardableResult
        static func setStringArray(_ mpv: OpaquePointer, name: String, values: [String]) -> Int32 {
            let cStrings: [UnsafeMutablePointer<CChar>?] = values.map { strdup($0) }
            defer {
                for pointer in cStrings {
                    if let pointer { free(pointer) }
                }
            }
            var childNodes: [mpv_node] = cStrings.map { pointer in
                var node = mpv_node()
                node.format = MPV_FORMAT_STRING
                node.u.string = pointer
                return node
            }
            return childNodes.withUnsafeMutableBufferPointer { buffer in
                var list = mpv_node_list()
                list.num = Int32(buffer.count)
                list.values = buffer.baseAddress
                list.keys = nil
                return withUnsafeMutablePointer(to: &list) { listPointer in
                    var rootNode = mpv_node()
                    rootNode.format = MPV_FORMAT_NODE_ARRAY
                    rootNode.u.list = listPointer
                    return mpv_set_property(mpv, name, MPV_FORMAT_NODE, &rootNode)
                }
            }
        }

        @discardableResult
        static func setStringMap(
            _ mpv: OpaquePointer,
            name: String,
            entries: [(String, String)],
            asOption: Bool = false
        ) -> Int32 {
            var cKeys: [UnsafeMutablePointer<CChar>?] = entries.map { strdup($0.0) }
            var cValues: [UnsafeMutablePointer<CChar>?] = entries.map { strdup($0.1) }
            defer {
                for pointer in cKeys where pointer != nil { free(pointer) }
                for pointer in cValues where pointer != nil { free(pointer) }
            }
            guard !cKeys.contains(where: { $0 == nil }), !cValues.contains(where: { $0 == nil }) else {
                return Int32(MPV_ERROR_NOMEM.rawValue)
            }
            var childNodes: [mpv_node] = cValues.map { pointer in
                var node = mpv_node()
                node.format = MPV_FORMAT_STRING
                node.u.string = pointer
                return node
            }
            return cKeys.withUnsafeMutableBufferPointer { keyBuffer in
                childNodes.withUnsafeMutableBufferPointer { valueBuffer in
                    var list = mpv_node_list()
                    list.num = Int32(valueBuffer.count)
                    list.values = valueBuffer.baseAddress
                    list.keys = keyBuffer.baseAddress
                    return withUnsafeMutablePointer(to: &list) { listPointer in
                        var rootNode = mpv_node()
                        rootNode.format = MPV_FORMAT_NODE_MAP
                        rootNode.u.list = listPointer
                        if asOption {
                            return mpv_set_option(mpv, name, MPV_FORMAT_NODE, &rootNode)
                        }
                        return mpv_set_property(mpv, name, MPV_FORMAT_NODE, &rootNode)
                    }
                }
            }
        }

        @discardableResult
        static func runCommand(_ mpv: OpaquePointer, _ args: [String], asyncID: UInt64? = nil) -> Int32 {
            let cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
            defer {
                for pointer in cStrings {
                    if let pointer { free(pointer) }
                }
            }
            var constArgs: [UnsafePointer<CChar>?] = cStrings.map { $0.map { UnsafePointer($0) } }
            constArgs.append(nil)
            return constArgs.withUnsafeMutableBufferPointer { buffer in
                if let asyncID { return mpv_command_async(mpv, asyncID, buffer.baseAddress) }
                return mpv_command(mpv, buffer.baseAddress)
            }
        }

    struct AudioAttachment {let url:String;let id:UInt64}
    /// One in-flight audio-add; consume only exact approved candidates. Shared by mobile and desktop.
    static func attachNextAudio(_ mpv:OpaquePointer,candidates:inout [String],nextID:inout UInt64,onSubmitFailure:(String,Int32)->Void)->AudioAttachment?{
        while !candidates.isEmpty{
            let candidate=candidates.removeFirst();nextID &+= 1;let id=nextID
            let rc=runCommand(mpv,["audio-add",candidate,"select"],asyncID:id)
            guard rc>=0 else{onSubmitFailure(candidate,rc);continue}
            return AudioAttachment(url:candidate,id:id)
        };return nil
    }
    static func externalAudioIsReady(_ handle:OpaquePointer, expected:String)->Bool {
        func string(_ key:String)->String? {
            guard let ptr=mpv_get_property_string(handle,key) else{return nil}
            defer{mpv_free(ptr)}
            return String(cString:ptr)
        }
        var samplerate:Double=0
        return string("current-tracks/audio/external-filename")==expected &&
               string("current-tracks/audio/selected")=="yes" &&
               mpv_get_property(handle,"audio-params/samplerate",MPV_FORMAT_DOUBLE,&samplerate)>=0 && samplerate>0
    }

}
#endif
