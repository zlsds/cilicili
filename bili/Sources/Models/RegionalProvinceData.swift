import Foundation

/// Generated data only; do not edit by hand.
/// Natural Earth 5.1.1 Admin-1, public domain; https://www.naturalearthdata.com/about/terms-of-use/
/// Source archive sha256: efc59726337323058f9446210adc96673179cd344e053666ee3d28cb58ba2b05
/// CCB exact regionPatternMap label evidence, MIT; https://github.com/Kanda-Akihito-Kun/ccb/blob/main/update.go
/// CCB source sha256: f0052f88c50754b748e6720b6392752f13058f45de1b2bfe270eb79675bd162d
/// Reproduce: Scripts/generate-regional-province-data.py <NE.zip> <ccb-update.go> <output.swift>
/// No POP, host list, device location, IP or physical network prediction.
nonisolated enum RegionalProvinceData {
    struct Province:Sendable { let labels:[String]; let adjacent:[String]; let near:[String] }
    static let provinces:[String:Province] = [
        "ah":.init(labels:["安徽","安徽省"],adjacent:["js","zj","ha","hb","sd","jx"],near:["sh","fj","hn","he","sx","sn","cq","gd"]),
        "bj":.init(labels:["北京","北京市"],adjacent:["tj","he"],near:["sx","sd","nm","ln","ha"]),
        "cq":.init(labels:["重庆","重庆市","重慶","重慶市"],adjacent:["gz","sn","hb","hn","sc"],near:["ha","gx","nx","jx","yn","gd","ah","sx","gs","qh","nm","xz"]),
        "fj":.init(labels:["福建","福建省"],adjacent:["jx","zj","gd"],near:["sh","ah","hn","js","hb","gx"]),
        "gd":.init(labels:["广东","广东省","廣東","廣東省"],adjacent:["hn","jx","gx","fj"],near:["gz","hb","zj","cq","ah","yn"]),
        "gs":.init(labels:["甘肃","甘肃省","甘肅","甘肅省"],adjacent:["nx","qh","sn","sc","nm","xj"],near:["sx","cq","ha","he","hb","xz","gz","yn","ln","jl","hl"]),
        "gx":.init(labels:["广西","广西壮族自治区","廣西","廣西壯族自治區"],adjacent:["gz","gd","hn","yn"],near:["cq","jx","hb","sc","fj","xz"]),
        "gz":.init(labels:["貴州","貴州省","贵州","贵州省"],adjacent:["cq","gx","hn","yn","sc"],near:["hb","gd","sn","jx","qh","gs","xz"]),
        "ha":.init(labels:["河南","河南省"],adjacent:["hb","ah","sx","sn","sd","he"],near:["js","cq","tj","hn","bj","jx","nx","zj","nm","sc","ln","gs"]),
        "hb":.init(labels:["湖北","湖北省"],adjacent:["ha","hn","cq","sn","ah","jx"],near:["gz","sx","js","fj","zj","sd","gd","gx","he","nx","sc","nm","gs"]),
        "he":.init(labels:["河北","河北省"],adjacent:["bj","tj","sx","sd","nm","ha","ln"],near:["js","ah","sn","nx","hb","jl","gs","hl"]),
        "hi":.init(labels:["海南","海南省"],adjacent:[],near:["gx","gd","gz"]),
        "hl":.init(labels:["黑龍江","黑龍江省","黑龙江","黑龙江省"],adjacent:["jl","nm"],near:["ln","he","sx","nx","sn","gs"]),
        "hn":.init(labels:["湖南","湖南省"],adjacent:["hb","jx","cq","gd","gz","gx"],near:["fj","ha","ah","sn","zj","sc","yn"]),
        "jl":.init(labels:["吉林","吉林省"],adjacent:["ln","hl","nm"],near:["he","sx","nx","sn","gs"]),
        "js":.init(labels:["江苏","江苏省","江蘇","江蘇省"],adjacent:["sh","ah","sd","zj"],near:["ha","jx","he","fj","hb"]),
        "jx":.init(labels:["江西","江西省"],adjacent:["fj","zj","hn","gd","ah","hb"],near:["sh","js","ha","gx","cq","gz","sd","sn"]),
        "ln":.init(labels:["辽宁","辽宁省","遼寧","遼寧省"],adjacent:["jl","he","nm"],near:["tj","bj","sd","hl","sx","ha","nx","sn","gs"]),
        "nm":.init(labels:["內蒙古","內蒙古自治區","内蒙古","内蒙古自治区"],adjacent:["sx","he","nx","sn","ln","gs","jl","hl"],near:["bj","tj","sd","ha","hb","cq","sc","qh","xj"]),
        "nx":.init(labels:["宁夏","宁夏回族自治区","寧夏","寧夏回族自治區"],adjacent:["sn","gs","nm"],near:["sx","ha","sc","cq","he","hb","qh","ln","xj","jl","hl"]),
        "qh":.init(labels:["青海","青海省"],adjacent:["gs","sc","xz","xj"],near:["nx","sn","cq","yn","gz","nm"]),
        "sc":.init(labels:["四川","四川省"],adjacent:["cq","gz","sn","yn","qh","gs","xz"],near:["nx","hb","hn","gx","ha","sx","nm","xj"]),
        "sd":.init(labels:["山东","山东省","山東","山東省"],adjacent:["he","js","ah","ha"],near:["tj","bj","sx","sh","ln","hb","nm","zj","sn","jx"]),
        "sh":.init(labels:["上海","上海市"],adjacent:["js","zj"],near:["ah","fj","jx","sd"]),
        "sn":.init(labels:["陕西","陕西省","陝西","陝西省"],adjacent:["cq","nx","ha","hb","sx","sc","gs","nm"],near:["hn","gz","he","ah","sd","jx","qh","yn","ln","xz","jl","xj","hl"]),
        "sx":.init(labels:["山西","山西省"],adjacent:["he","nm","ha","sn"],near:["bj","tj","sd","nx","hb","ah","cq","ln","gs","sc","jl","hl"]),
        "tj":.init(labels:["天津","天津市"],adjacent:["bj","he"],near:["sd","sx","ln","nm","ha"]),
        "xj":.init(labels:["新疆","新疆維吾爾自治區","新疆维吾尔自治区"],adjacent:["xz","qh","gs"],near:["nx","sc","sn","nm","yn"]),
        "xz":.init(labels:["西藏","西藏自治区","西藏自治區"],adjacent:["qh","xj","sc","yn"],near:["gs","gz","cq","sn","gx"]),
        "yn":.init(labels:["云南","云南省","雲南","雲南省"],adjacent:["gz","sc","gx","xz"],near:["cq","hn","sn","gd","qh","gs","xj"]),
        "zj":.init(labels:["浙江","浙江省"],adjacent:["sh","fj","ah","jx","js"],near:["hb","ha","sd","hn","gd"]),
    ]
    static let cdnAliases:[String:String] = [
        "bj":"bj",
        "cq":"cq",
        "fj":"fj",
        "gd":"gd",
        "ha":"ha",
        "hblf":"he",
        "hbsjz":"he",
        "hbwh":"hb",
        "hbyc":"hb",
        "he":"he",
        "hl":"hl",
        "hlj":"hl",
        "hncs":"hn",
        "hnzz":"ha",
        "js":"js",
        "jsnj":"js",
        "jssz":"js",
        "jx":"jx",
        "ln":"ln",
        "nm":"nm",
        "nmg":"nm",
        "sc":"sc",
        "sd":"sd",
        "sh":"sh",
        "sn":"sn",
        "sxty":"sx",
        "sxxa":"sn",
        "tj":"tj",
        "xj":"xj",
        "zj":"zj",
    ]
    static let providerLabels:[String:String] = Dictionary(uniqueKeysWithValues: provinces.flatMap{code,province in province.labels.map{($0,code)}})
    static func provinceCode(providerLabel:String?)->String? { providerLabel.flatMap{providerLabels[$0]} }
    static func geographicRank(origin:String?,regionalLabel:String)->Int? {
        guard let origin,let province=provinces[origin],let destination=cdnAliases[regionalLabel] else{return nil}
        if origin==destination{return 0}
        if let index=province.adjacent.firstIndex(of:destination){return 1+index}
        if let index=province.near.firstIndex(of:destination){return 1+province.adjacent.count+index}
        return nil
    }
}
