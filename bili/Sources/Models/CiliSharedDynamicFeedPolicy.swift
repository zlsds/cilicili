import Foundation
import CoreGraphics

// Shared content filtering/pagination policy; the iOS lifecycle retains its
// account, generation, loading and image warmup coordination.
nonisolated enum DynamicFeedSharedPolicy {
    static let maximumFilteredEmptyPageRequests=3
    static func isDisplayable(_ item:DynamicFeedItem)->Bool {
        item.displayText?.isEmpty == false || item.archive != nil || item.live != nil || item.paidContent != nil
            || !item.imageItems.isEmpty || item.original?.hasDisplayableContent == true || item.pgc != nil
            || item.article != nil
    }
    static func filtered(_ items:[DynamicFeedItem],blocksAds:Bool,blocksGoods:Bool,blocksCharging:Bool,
        blockedKeywords:[String])->[DynamicFeedItem] {
        let keywordMatcher=DynamicKeywordMatcher(keywords:blockedKeywords)
        let checksKeywords = !keywordMatcher.isEmpty
        guard blocksAds || blocksGoods || blocksCharging || checksKeywords else { return items }
        return items.filter { item in
            if blocksAds && item.containsDynamicAdPromotion { return false }
            if blocksGoods && item.containsGoodsPromotion { return false }
            if blocksCharging && item.isChargingVideo { return false }
            if checksKeywords && item.matchesBlockedDynamicKeywords(using: keywordMatcher) { return false }
            return true
        }
    }
    static func uniqueAppendItems(_ more:[DynamicFeedItem],to items:[DynamicFeedItem])->[DynamicFeedItem] {
        var existing=Set(items.map(\.id))
        return items+more.filter{existing.insert($0.id).inserted}
    }
    static func advanceCursor(_ page:DynamicFeedData,visited:inout Set<String>)->(cursor:String,hasMore:Bool){
        let next=page.offset ?? ""
        let more=page.hasMore==true && !next.isEmpty && visited.insert(next).inserted
        return (next,more)
    }
}

// Same iPad stable assignment algorithm. Resize/reset remains a caller decision.
nonisolated struct DynamicFeedColumnAssignment {
    private var assignedColumnByID:[String:Int]=[:]
    private var columnHeights:[CGFloat]=[]
    var assignedCount:Int{assignedColumnByID.count}
    mutating func reset(columnCount:Int){
        assignedColumnByID.removeAll(keepingCapacity:true)
        columnHeights=Array(repeating:0,count:max(1,columnCount))
    }
    mutating func columns<Entry>(entries:[Entry],columnCount:Int,rowSpacing:CGFloat,
        id:(Entry)->String,height:(Entry)->CGFloat)->[[Entry]] {
        let count=max(1,columnCount)
        var buckets = Array(repeating: [Entry](), count: count)
        if columnHeights.count != count { columnHeights = Array(repeating: 0, count: count) }
        var activeIDs = Set<String>(minimumCapacity: entries.count)
        for entry in entries {
            let entryID = id(entry)
            activeIDs.insert(entryID)
            let columnIndex: Int
            if let existing = assignedColumnByID[entryID], existing >= 0, existing < count {
                columnIndex = existing
            } else {
                columnIndex = columnHeights.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
                assignedColumnByID[entryID] = columnIndex
                columnHeights[columnIndex] += height(entry) + rowSpacing
            }
            buckets[columnIndex].append(entry)
        }
        if assignedColumnByID.count > activeIDs.count {
            assignedColumnByID = assignedColumnByID.filter { activeIDs.contains($0.key) }
        }
        return buckets
    }
}

// Desktop-specific layout limits, independent from its window/SwiftUI chrome.
// Width is the actual feed area after sidebar, not hardware display width.
nonisolated enum MacDynamicFeedLayoutPolicy {
    static let minimumCardWidth:CGFloat=360
    static let columnSpacing:CGFloat=16
    static let horizontalInset:CGFloat=24
    static let maxSingleWidth:CGFloat=660
    static let maxDoubleWidth:CGFloat=1040
    static let visiblePageSize=12
    nonisolated struct Metrics:Equatable,Sendable{
        let columns:Int
        let contentWidth,cardWidth:CGFloat
    }
    static func resolve(containerWidth:CGFloat,isAccessibilitySize:Bool=false)->Metrics{
        let safeWidth=containerWidth.isFinite ? max(0,containerWidth) : 0
        let available=max(1,safeWidth-2*horizontalInset)
        let columns = !isAccessibilitySize && available>=2*minimumCardWidth+columnSpacing ? 2:1
        let width=min(available,columns==2 ? maxDoubleWidth:maxSingleWidth)
        return .init(columns:columns,contentWidth:width,cardWidth:max(1,(width-CGFloat(columns-1)*columnSpacing)/CGFloat(columns)))
    }
}

// Page *presentation*, not a new API. Preserve server cursor and already fetched
// entries; a resize does not advance or refetch a page. Consume backlog before network.
nonisolated struct DynamicFeedVisibleWindow<Entry> {
    private(set) var visible:[Entry]=[]
    private(set) var backlog:[Entry]=[]
    var hasBacklog:Bool{!backlog.isEmpty}
    mutating func reset(){visible.removeAll();backlog.removeAll()}
    mutating func appendFetched(_ entries:[Entry]){backlog.append(contentsOf:entries)}
    @discardableResult mutating func revealNext(limit:Int=MacDynamicFeedLayoutPolicy.visiblePageSize)->Int{
        let count=min(backlog.count,max(0,limit))
        guard count>0 else{return 0}
        visible.append(contentsOf:backlog.prefix(count));backlog.removeFirst(count)
        return count
    }
}
