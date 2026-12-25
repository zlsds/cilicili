import Foundation

/// Versioned schema shared by future MBP/mini runners, never fetches a URL itself.
/// A synthetic result is never counted as a true end-to-end first frame.
struct CiliBenchmarkManifest:Codable {
    enum Mode:String,Codable {case synthetic,liveApproved}
    let schemaVersion:Int
    let sourceCommit:String
    let machine:String
    let mode:Mode
    let slots:Int
    let caseIDs:[String]
    var valid:Bool {
        schemaVersion==1 && !sourceCommit.isEmpty && slots==1 && !caseIDs.isEmpty &&
        caseIDs.count<=200 && Set(caseIDs).count==caseIDs.count
    }
}
struct CiliBenchmarkEvent:Codable {
    enum Evidence:String,Codable {case synthetic,api,engineMarker,drawablePresentation}
    let caseID:String
    let representation:String
    let codec:String
    let videoHost:String?
    let audioHost:String?
    let elapsedMilliseconds:Double?
    let evidence:Evidence
    let outcome:String
    var measuredTTFF:Double? {
        guard evidence == .drawablePresentation, outcome=="success",
              let n=elapsedMilliseconds,n.isFinite,n>=0 else{return nil}
        return n
    }
}
struct CiliBenchmarkSummary:Codable {
    let total:Int
    let successfulMeasuredFrames:Int
    let p50Milliseconds:Double?
    let p95Milliseconds:Double?
    init(events:[CiliBenchmarkEvent]){
        let values=events.compactMap(\.measuredTTFF).sorted()
        total=events.count;successfulMeasuredFrames=values.count
        func percentile(_ p:Double)->Double? {
            guard !values.isEmpty else{return nil}
            return values[min(values.count-1,max(0,Int(ceil(Double(values.count)*p))-1))]
        }
        p50Milliseconds=percentile(0.5);p95Milliseconds=percentile(0.95)
    }
}
