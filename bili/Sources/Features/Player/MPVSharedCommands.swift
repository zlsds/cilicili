import Foundation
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
