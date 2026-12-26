import Foundation

#if os(macOS)
typealias SharedTreeReply = MacCommentPreview
#else
typealias SharedTreeReply = Comment
#endif

nonisolated enum CommentTreePlaceholderReason: Equatable, Hashable, Sendable {
    case deleted
    case blocked
    var localizedTitle: String {
        switch self {
        case .deleted: return "原评论已删除"
        case .blocked: return "原评论已屏蔽"
        }
    }
}

nonisolated struct CommentReplyTreeNode: Identifiable, Equatable, Sendable {
    let id: Int
    let comment: SharedTreeReply
    let depth: Int
    let parentID: Int?
    let placeholderReason: CommentTreePlaceholderReason?
    let hasChildren: Bool
    let collapsedChildCount: Int
}

nonisolated enum CommentReplyTreeBuilder {
    static func buildVisibleNodes(
        replies: [SharedTreeReply], rootID: Int, collapsedNodeIDs: Set<Int> = [], blockedMIDs: Set<Int> = []
    ) -> [CommentReplyTreeNode] {
        guard !replies.isEmpty else { return [] }
        var byID: [Int: SharedTreeReply] = [:]
        var orderedUnique: [SharedTreeReply] = []
        for reply in replies {
            guard reply.rpid > 0, reply.rpid != rootID, byID[reply.rpid] == nil else { continue }
            byID[reply.rpid] = reply
            orderedUnique.append(reply)
        }
        var childrenByParent: [Int: [SharedTreeReply]] = [:]
        var placeholders: [Int: CommentTreePlaceholderReason] = [:]
        for reply in orderedUnique {
            let directParent: Int = {
                guard let pid = reply.parentID, pid > 0 else { return rootID }
                return pid
            }()
            childrenByParent[directParent, default: []].append(reply)
            if let dialogID = reply.dialogID, dialogID > 0, dialogID != reply.rpid, dialogID != rootID,
                byID[dialogID] == nil, placeholders[dialogID] == nil
            {
                placeholders[dialogID] = .deleted
            }
            if directParent != rootID, byID[directParent] == nil, placeholders[directParent] == nil {
                placeholders[directParent] = .deleted
            }
        }
        for (missingID, reason) in placeholders.sorted(by: { $0.key < $1.key }) {
            let children = childrenByParent[missingID] ?? []
            guard !children.isEmpty else { continue }
            let synthesized = synthesizePlaceholder(id: missingID, rootID: rootID, children: children, byID: byID)
            byID[missingID] = synthesized
            let attachParent = synthesized.parentID ?? rootID
            childrenByParent[attachParent, default: []].append(synthesized)
            if let rawMID = synthesized.member?.mid, let mid = Int(rawMID), blockedMIDs.contains(mid) {
                placeholders[missingID] = .blocked
            } else {
                placeholders[missingID] = reason
            }
        }
        for key in childrenByParent.keys {
            childrenByParent[key]?.sort { lhs, rhs in
                let lhsTime = lhs.ctime ?? 0
                let rhsTime = rhs.ctime ?? 0
                if lhsTime != rhsTime { return lhsTime < rhsTime }
                return lhs.rpid < rhs.rpid
            }
        }
        func countDescendants(of nodeID: Int, visited: inout Set<Int>) -> Int {
            guard let children = childrenByParent[nodeID], !children.isEmpty else { return 0 }
            var total = 0
            for child in children where visited.insert(child.rpid).inserted {
                total += 1 + countDescendants(of: child.rpid, visited: &visited)
            }
            return total
        }
        var result: [CommentReplyTreeNode] = []
        var visited: Set<Int> = []
        var hiddenByCollapse: Set<Int> = []
        func walk(comment: SharedTreeReply, depth: Int, parentID: Int?) {
            guard visited.insert(comment.rpid).inserted else { return }
            let children = childrenByParent[comment.rpid] ?? []
            let isCollapsed = !children.isEmpty && collapsedNodeIDs.contains(comment.rpid)
            let collapsedCount: Int
            if isCollapsed {
                var descendantVisited = visited
                collapsedCount = countDescendants(of: comment.rpid, visited: &descendantVisited)
                hiddenByCollapse.formUnion(descendantVisited)
            } else {
                collapsedCount = 0
            }
            result.append(
                CommentReplyTreeNode(
                    id: comment.rpid, comment: comment, depth: depth, parentID: parentID,
                    placeholderReason: placeholders[comment.rpid], hasChildren: !children.isEmpty,
                    collapsedChildCount: collapsedCount))
            guard !isCollapsed else { return }
            for child in children { walk(comment: child, depth: depth + 1, parentID: comment.rpid) }
        }
        for rootChild in childrenByParent[rootID] ?? [] { walk(comment: rootChild, depth: 0, parentID: nil) }
        for reply in orderedUnique where !visited.contains(reply.rpid) && !hiddenByCollapse.contains(reply.rpid) {
            walk(comment: reply, depth: 0, parentID: nil)
        }
        return result
    }
    static func replyChain(endingAt target: SharedTreeReply, in replies: [SharedTreeReply], rootComment: SharedTreeReply) -> [SharedTreeReply] {
        guard target.rpid != rootComment.rpid else { return [rootComment] }
        var byID: [Int: SharedTreeReply] = [rootComment.rpid: rootComment]
        for reply in replies where reply.rpid > 0 { byID[reply.rpid] = reply }
        var chain: [SharedTreeReply] = [target]
        var seen: Set<Int> = [target.rpid]
        var currentParentID = target.parentID
        var steps = 0
        while let pid = currentParentID, pid > 0, steps < 256 {
            steps += 1
            if pid == rootComment.rpid { break }
            guard seen.insert(pid).inserted, let parent = byID[pid] else { break }
            chain.append(parent)
            currentParentID = parent.parentID
        }
        if !seen.contains(rootComment.rpid) { chain.append(rootComment) }
        return chain.reversed()
    }
    private static func synthesizePlaceholder(id: Int, rootID: Int, children: [SharedTreeReply], byID: [Int: SharedTreeReply])
        -> SharedTreeReply
    {
        let minTime = children.compactMap(\.ctime).min() ?? 0
        var targetName: String?
        var targetMID: Int?
        var anchorID: Int?
        for child in children {
            #if !os(macOS)
            if let mention = child.content?.mentions.first {
                targetName = mention.name
                targetMID = mention.mid
            } else if let message = child.content?.message, let extracted = extractReplyMentionName(from: message) {
                targetName = extracted
            }
            #else
            if let message = child.content?.message { targetName = extractReplyMentionName(from: message) }
            #endif
            if let dialogID = child.dialogID, dialogID > 0, dialogID != id, byID[dialogID] != nil {
                anchorID = dialogID
            }
            if targetName != nil, anchorID != nil { break }
        }
        #if os(macOS)
        return MacCommentPreview(placeholderID: id, rootID: rootID, parentID: anchorID ?? rootID,
            dialogID: anchorID ?? id, author: targetName, time: minTime)
        #else
        let member = targetName.map { CommentMember(mid: targetMID.map(String.init), uname: $0, avatar: nil) }
        return SharedTreeReply(
            rpid: id, rootID: rootID, parentID: anchorID ?? rootID, dialogID: anchorID ?? id, member: member,
            content: CommentContent(message: nil), ctime: minTime)
        #endif
    }
    private static func extractReplyMentionName(from message: String) -> String? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("回复"), let atIndex = trimmed.firstIndex(of: "@") else { return nil }
        let afterAt = trimmed[trimmed.index(after: atIndex)...]
        guard let end = afterAt.firstIndex(where: { $0 == ":" || $0 == "：" || $0.isWhitespace }) else { return nil }
        let candidate = String(afterAt[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate.isEmpty ? nil : candidate
    }
}
