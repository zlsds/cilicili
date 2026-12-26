import Foundation
enum DesktopCommand: String, CaseIterable, Identifiable, Codable {
    case popular, history, openFile, togglePlayback, backwards, forwards, recommend, dynamic, search, profile, slower, faster, comments, playerFullscreen
    var id:Self{self}
    var title:String{switch self{
        case .popular:"热门";case .history:"观看历史";case .openFile:"打开视频文件…";case .togglePlayback:"播放／暂停";case .backwards:"后退 10 秒";case .forwards:"前进 10 秒";case .recommend:"推荐";case .dynamic:"动态";case .search:"搜索";case .profile:"我的";case .slower:"降低倍速";case .faster:"提高倍速";case .comments:"评论区";case .playerFullscreen:"播放器全屏"
    }}
    var initial:BindingKey{switch self{
        case .popular:BindingKey("1");case .history:BindingKey("2");case .openFile:BindingKey("o");case .togglePlayback:BindingKey("k");case .backwards:BindingKey("[",option:true);case .forwards:BindingKey("]",option:true);case .recommend:BindingKey("3");case .dynamic:BindingKey("4");case .search:BindingKey("5");case .profile:BindingKey("6");case .slower:BindingKey("[",shift:true);case .faster:BindingKey("]",shift:true);case .comments:BindingKey("b",shift:true);case .playerFullscreen:BindingKey("u")
    }}

}
// App commands require Command; editing and standard system shortcuts remain reserved.
struct BindingKey: Codable, Equatable {
    let key: String
    let option: Bool
    let shift: Bool
    init(_ key: String, option: Bool = false, shift: Bool = false) { self.key = key; self.option = option; self.shift = shift }
    var label: String { (option ? "⌥" : "") + (shift ? "⇧" : "") + "⌘" + key.uppercased() }
    var permitted: Bool {
        guard key.count == 1, "abcdefghijklmnopqrstuvwxyz0123456789[]".contains(key) else { return false }
        // Preserve common editing, window, environment and system commands, including their variants.
        return !["q","w","h","m","n","a","c","v","x","z","f","g","p","s","t"].contains(key)
    }
}
struct KeyMap {
    private(set) var values = Dictionary(uniqueKeysWithValues: DesktopCommand.allCases.map { ($0, $0.initial) })
    mutating func set(_ key: BindingKey, for command: DesktopCommand) -> Bool {
        guard key.permitted, !values.contains(where: { $0.key != command && $0.value == key }) else { return false }
        values[command] = key
        return true
    }
    init(data: Data? = nil) {
        guard let data, let decoded = try? JSONDecoder().decode([String:BindingKey].self, from: data) else { return }
        // Preserve valid previous assignments even when adding new commands. Assign missing
        // commands an unused default (or a deterministic unused allowed combination).
        var restored=[DesktopCommand:BindingKey]();var used=Set<String>()
        for command in DesktopCommand.allCases{
            guard let key=decoded[command.rawValue],key.permitted,used.insert(key.label).inserted else{continue}
            restored[command]=key
        }
        let candidates="1234567890bdeijkloruy[]".flatMap{key in [BindingKey(String(key)),BindingKey(String(key),option:true),BindingKey(String(key),shift:true),BindingKey(String(key),option:true,shift:true)]}.filter(\.permitted)
        for command in DesktopCommand.allCases where restored[command]==nil{
            let preferred=command.initial
            guard let key=([preferred]+candidates).first(where:{!used.contains($0.label)}) else{return}
            used.insert(key.label);restored[command]=key
        }
        values=restored
    }
    var data: Data? { try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: values.map { ($0.key.rawValue, $0.value) })) }
}

// App-local presentation state only. Window fullscreen remains AppKit-owned.
struct PlayerFullscreenPresentation {
    private(set) var isActive=false
    mutating func enter(hasMedia:Bool){if hasMedia{isActive=true}}
    mutating func toggle(hasMedia:Bool){isActive=hasMedia && !isActive}
    mutating func exit(){isActive=false}
    func effectiveVisibility<T>(normal:T,immersive:T)->T{isActive ? immersive:normal}
}
