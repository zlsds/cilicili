import Combine
import Foundation
import SwiftUI

nonisolated struct LiveTranslationSubtitleEntry: Identifiable, Hashable, Sendable {
    let id: UUID
    let speaker: String?
    let text: String
    let rawText: String
    let timestamp: Date

    init(
        id: UUID = UUID(),
        speaker: String?,
        text: String,
        rawText: String,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.rawText = rawText
        self.timestamp = timestamp
    }
}

nonisolated enum LiveTranslationSubtitleParser {
    private static let bracketPairs: [(open: Character, close: Character)] = [
        ("【", "】"),
        ("〖", "〗"),
    ]

    private static let speakerSeparators: Set<Character> = ["：", ":"]

    static func parse(_ raw: String) -> (speaker: String?, text: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        for pair in bracketPairs {
            guard let openIndex = trimmed.firstIndex(of: pair.open) else { continue }
            let afterOpen = trimmed.index(after: openIndex)
            guard afterOpen < trimmed.endIndex,
                  let closeIndex = trimmed[afterOpen...].firstIndex(of: pair.close) else {
                continue
            }

            let prefix = trimmed[..<openIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = trimmed[trimmed.index(after: closeIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard suffix.isEmpty else { continue }
            let inner = trimmed[afterOpen..<closeIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else { continue }

            let parsed: (speaker: String?, text: String)
            if !prefix.isEmpty {
                parsed = (speaker: sanitizeSpeaker(prefix), text: inner)
            } else if let separatorIndex = inner.firstIndex(where: { speakerSeparators.contains($0) }) {
                let afterSeparator = inner.index(after: separatorIndex)
                let rawSpeaker = inner[..<separatorIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                let rawBody = inner[afterSeparator...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawBody.isEmpty, hasMeaningfulContent(rawBody) else { continue }
                parsed = (speaker: sanitizeSpeaker(rawSpeaker), text: rawBody)
            } else {
                parsed = (speaker: nil, text: inner)
            }

            guard hasMeaningfulContent(parsed.text) else { continue }
            return parsed
        }

        return nil
    }

    private static func sanitizeSpeaker(_ raw: String) -> String? {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "：:"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func hasMeaningfulContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }
}

@MainActor
final class LiveTranslationSubtitleStore: ObservableObject {
    @Published private(set) var entries: [LiveTranslationSubtitleEntry] = []
    @Published var isExpanded: Bool
    @Published var isEnabled: Bool

    let maxEntries: Int

    init(maxEntries: Int = 30, isEnabled: Bool = true, isExpanded: Bool = false) {
        self.maxEntries = max(1, maxEntries)
        self.isEnabled = isEnabled
        self.isExpanded = isExpanded
    }

    @discardableResult
    func appendIfTranslation(rawText: String, timestamp: Date = Date()) -> LiveTranslationSubtitleEntry? {
        guard isEnabled,
              let parsed = LiveTranslationSubtitleParser.parse(rawText) else {
            return nil
        }

        let entry = LiveTranslationSubtitleEntry(
            speaker: parsed.speaker,
            text: parsed.text,
            rawText: rawText,
            timestamp: timestamp
        )
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        return entry
    }

    func clear() {
        entries.removeAll()
    }

    var collapsedEntries: ArraySlice<LiveTranslationSubtitleEntry> {
        entries.suffix(2)
    }
}

struct LiveTranslationSubtitleOverlayView: View {
    @ObservedObject var store: LiveTranslationSubtitleStore

    var body: some View {
        if store.isEnabled && !store.entries.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                header
                if store.isExpanded {
                    expandedList
                } else {
                    collapsedLines
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black.opacity(0.45))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                    }
            }
            .frame(maxWidth: 420, alignment: .leading)
            .animation(.snappy(duration: 0.2), value: store.isExpanded)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Label("同传", systemImage: "captions.bubble.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.9))

            Spacer(minLength: 8)

            Button {
                store.clear()
            } label: {
                Image(systemName: "trash")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("清空同传字幕")

            Button {
                store.isExpanded.toggle()
            } label: {
                Image(systemName: store.isExpanded ? "chevron.down" : "chevron.up")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(store.isExpanded ? "收起同传字幕" : "展开同传字幕")
        }
    }

    private var collapsedLines: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(store.collapsedEntries) { entry in
                entryRow(entry, lineLimit: 1)
            }
        }
    }

    private var expandedList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(store.entries) { entry in
                        entryRow(entry, lineLimit: nil)
                            .id(entry.id)
                    }
                }
            }
            .frame(maxHeight: 160)
            .onAppear {
                if let lastID = store.entries.last?.id {
                    proxy.scrollTo(lastID, anchor: .bottom)
                }
            }
            .onChange(of: store.entries.last?.id) { _, lastID in
                guard let lastID else { return }
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(lastID, anchor: .bottom)
                }
            }
        }
    }

    private func entryRow(_ entry: LiveTranslationSubtitleEntry, lineLimit: Int?) -> some View {
        Group {
            if let speaker = entry.speaker {
                Text("\(Text(speaker).fontWeight(.semibold).foregroundStyle(.yellow.opacity(0.95)))：\(Text(entry.text).foregroundStyle(.white))")
            } else {
                Text(entry.text)
                    .foregroundStyle(.white)
            }
        }
        .font(.footnote.weight(.medium))
        .lineLimit(lineLimit)
        .shadow(color: .black.opacity(0.75), radius: 2, x: 0, y: 1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

nonisolated struct LiveSuperChatDeleteEvent: Decodable, Sendable, Equatable {
    struct Payload: Decodable, Sendable, Equatable {
        let ids: [Int64]

        private enum CodingKeys: String, CodingKey {
            case ids
        }

        init(ids: [Int64]) {
            self.ids = ids
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard var arrayContainer = try? container.nestedUnkeyedContainer(forKey: .ids) else {
                self.ids = []
                return
            }

            var decoded: [Int64] = []
            while !arrayContainer.isAtEnd {
                if (try? arrayContainer.decodeNil()) == true {
                    continue
                }
                if let intID = try? arrayContainer.decode(Int64.self) {
                    decoded.append(intID)
                } else if let stringID = try? arrayContainer.decode(String.self) {
                    if let parsed = Int64(stringID.trimmingCharacters(in: .whitespacesAndNewlines)) {
                        decoded.append(parsed)
                    }
                } else {
                    _ = try? arrayContainer.decode(IgnoredValue.self)
                }
            }
            self.ids = decoded
        }
    }

    private struct IgnoredValue: Decodable {
        init(from decoder: Decoder) throws {
            _ = try? decoder.singleValueContainer()
        }
    }

    let cmd: String?
    let data: Payload

    var ids: [Int64] {
        data.ids
    }
}

nonisolated struct LiveSuperChatItem: Identifiable, Hashable, Sendable {
    let id: Int64
    let username: String
    let message: String
    let price: Int
    let expiresAt: Date

    func remainingTime(at now: Date = Date()) -> TimeInterval {
        max(0, expiresAt.timeIntervalSince(now))
    }

    func isExpired(at now: Date = Date()) -> Bool {
        expiresAt <= now
    }
}

nonisolated struct LiveSuperChatQueue: Sendable, Equatable {
    static let maxCapacity = 200
    private(set) var items: [LiveSuperChatItem]

    init(items: [LiveSuperChatItem] = []) {
        self.items = items
    }

    mutating func insert(_ item: LiveSuperChatItem) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
        } else {
            items.append(item)
            if items.count > Self.maxCapacity {
                items.removeFirst(items.count - Self.maxCapacity)
            }
        }
    }

    @discardableResult
    mutating func applyDeletion(ids: Set<Int64>) -> Int {
        guard !ids.isEmpty else { return 0 }
        let before = items.count
        items.removeAll { ids.contains($0.id) }
        return before - items.count
    }

    @discardableResult
    mutating func pruneExpired(now: Date = Date()) -> Int {
        let before = items.count
        items.removeAll { $0.isExpired(at: now) }
        return before - items.count
    }

    func activeItems(now: Date = Date()) -> [LiveSuperChatItem] {
        items
            .filter { !$0.isExpired(at: now) }
            .sorted { lhs, rhs in
                if lhs.price != rhs.price {
                    return lhs.price > rhs.price
                }
                let lhsRemaining = lhs.remainingTime(at: now)
                let rhsRemaining = rhs.remainingTime(at: now)
                if lhsRemaining != rhsRemaining {
                    return lhsRemaining > rhsRemaining
                }
                return lhs.id < rhs.id
            }
    }
}
