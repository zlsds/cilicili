import Foundation
import SwiftUI
import UIKit

nonisolated struct VideoAISummaryPart: Identifiable, Equatable, Sendable {
    let id: String
    let timestamp: Int
    let content: String

    var timeInterval: TimeInterval { TimeInterval(max(0, timestamp)) }
    var formattedTimestamp: String { VideoAISummary.formattedTimestamp(for: timestamp) }
}

nonisolated struct VideoAISummaryOutline: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let timestamp: Int
    let parts: [VideoAISummaryPart]

    var timeInterval: TimeInterval { TimeInterval(max(0, timestamp)) }
    var formattedTimestamp: String { VideoAISummary.formattedTimestamp(for: timestamp) }
}

nonisolated struct VideoAISummary: Equatable, Sendable {
    let resultType: Int
    let summary: String
    let outline: [VideoAISummaryOutline]
    let stid: String?
    let status: Int?
    let likeCount: Int?
    let dislikeCount: Int?

    var hasOutline: Bool { !outline.isEmpty }

    static func formattedTimestamp(for seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%02d:%02d", minutes, secs)
    }
}

nonisolated enum VideoAISummaryState: Equatable, Sendable {
    case idle
    case loading
    case loaded(VideoAISummary)
    case unavailable(String)
    case failed(String)
}

nonisolated struct BiliAISummaryPayload: Decodable, Sendable {
    let code: Int
    let modelResult: BiliAISummaryModelResult?
    let stid: String?
    let status: Int?
    let likeNum: Int?
    let dislikeNum: Int?

    enum CodingKeys: String, CodingKey {
        case code
        case modelResult = "model_result"
        case stid
        case status
        case likeNum = "like_num"
        case dislikeNum = "dislike_num"
    }

    func toDomainModel() -> VideoAISummary? {
        guard code == 0, let result = modelResult, result.resultType != 0 else { return nil }
        let trimmedSummary = (result.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sections: [VideoAISummaryOutline] = (result.outline ?? []).enumerated().compactMap { sectionIndex, section in
            let title = (section.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let parts: [VideoAISummaryPart] = (section.partOutline ?? []).enumerated().compactMap { partIndex, part in
                let content = (part.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !content.isEmpty else { return nil }
                return VideoAISummaryPart(
                    id: "\(sectionIndex)-\(partIndex)-\(part.timestamp)",
                    timestamp: max(0, part.timestamp),
                    content: content)
            }
            guard !title.isEmpty || !parts.isEmpty else { return nil }
            return VideoAISummaryOutline(
                id: "\(sectionIndex)-\(section.timestamp)",
                title: title,
                timestamp: max(0, section.timestamp),
                parts: parts)
        }
        guard !trimmedSummary.isEmpty || !sections.isEmpty else { return nil }
        return VideoAISummary(
            resultType: result.resultType,
            summary: trimmedSummary,
            outline: sections,
            stid: stid,
            status: status,
            likeCount: likeNum,
            dislikeCount: dislikeNum)
    }
}

nonisolated struct BiliAISummaryModelResult: Decodable, Sendable {
    let resultType: Int
    let summary: String?
    let outline: [BiliAISummaryOutlineSection]?

    enum CodingKeys: String, CodingKey {
        case resultType = "result_type"
        case summary
        case outline
    }
}

nonisolated struct BiliAISummaryOutlineSection: Decodable, Sendable {
    let title: String?
    let timestamp: Int
    let partOutline: [BiliAISummaryOutlinePart]?

    enum CodingKeys: String, CodingKey {
        case title
        case timestamp
        case partOutline = "part_outline"
    }
}

nonisolated struct BiliAISummaryOutlinePart: Decodable, Sendable {
    let timestamp: Int
    let content: String?
}

extension BiliAPIClient {
    func fetchVideoAISummary(
        bvid: String,
        cid: Int,
        upMID: Int?,
        cookieHeader: String? = nil
    ) async throws -> VideoAISummary? {
        var query: [String: String] = [
            "bvid": bvid,
            "cid": String(cid),
        ]
        if let upMID, upMID > 0 { query["up_mid"] = String(upMID) }
        let signedQuery = try await signedWBIQuery(query)
        let payload: BiliAISummaryPayload = try await getPayload(
            path: "/x/web-interface/view/conclusion/get",
            query: signedQuery,
            cookieHeader: cookieHeader)
        return payload.toDomainModel()
    }
}

@MainActor
struct VideoAISummarySheetView: View {
    let state: VideoAISummaryState
    let onSeek: (TimeInterval) -> Void
    let onRetry: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var didCopySummary = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("AI总结")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .idle, .loading:
            loadingView
        case .loaded(let summary):
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !summary.summary.isEmpty { summaryCard(summary.summary) }
                    if summary.hasOutline { outlineSection(summary.outline) }
                }
                .padding()
            }
        case .unavailable(let message):
            ContentUnavailableView(
                message.isEmpty ? "该视频暂无AI总结" : message,
                systemImage: "sparkles.rectangle.stack")
        case .failed(let message):
            ContentUnavailableView {
                Label("加载失败", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("重试", action: onRetry)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var loadingView: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                ProgressView()
                Text("正在获取AI总结…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.quaternary)
                .frame(height: 112)
            ForEach(0..<3, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(.quaternary)
                        .frame(width: 140, height: 18)
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(.quaternary)
                        .frame(height: 14)
                }
            }
            Spacer()
        }
        .padding()
        .redacted(reason: .placeholder)
    }

    private func summaryCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("内容摘要", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Button {
                    UIPasteboard.general.string = text
                    didCopySummary = true
                    copyResetTask?.cancel()
                    copyResetTask = Task {
                        try? await Task.sleep(for: .seconds(2))
                        guard !Task.isCancelled else { return }
                        didCopySummary = false
                    }
                } label: {
                    Label(
                        didCopySummary ? "已复制" : "复制",
                        systemImage: didCopySummary ? "checkmark" : "doc.on.doc"
                    )
                    .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(didCopySummary ? .green : .accentColor)
            }
            Text(text)
                .font(.body)
                .foregroundStyle(.primary)
                .lineSpacing(4)
                .textSelection(.enabled)
        }
        .padding(16)
        .background(.regularMaterial, in: .rect(cornerRadius: 16, style: .continuous))
    }

    private func outlineSection(_ sections: [VideoAISummaryOutline]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("视频大纲").font(.headline)
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 10) {
                    Button {
                        onSeek(section.timeInterval)
                        dismiss()
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            timestampPill(section.formattedTimestamp, prominent: true)
                            Text(section.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(.plain)

                    if !section.parts.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(section.parts) { part in
                                Button {
                                    onSeek(part.timeInterval)
                                    dismiss()
                                } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        timestampPill(part.formattedTimestamp, prominent: false)
                                        Text(part.content)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.leading, 8)
                    }
                }
                .padding(14)
                .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func timestampPill(_ label: String, prominent: Bool) -> some View {
        Text(label)
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(prominent ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                prominent ? Color.accentColor.opacity(0.14) : Color(.tertiarySystemFill),
                in: .capsule)
    }
}
