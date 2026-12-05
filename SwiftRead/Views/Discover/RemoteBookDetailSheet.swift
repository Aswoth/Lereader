import SwiftUI
import SwiftData

// MARK: - 远程详情

struct RemoteBookDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings

    let book: RemoteBook
    let source: BookSource?

    @State private var detail: RemoteBookDetail?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var shelfBook: Book?
    @State private var readingBook: Book?
    @State private var isPreparing = false
    @State private var notice: String?

    private var accent: Color { Color(hex: appSettings.appAccentHex) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    statusArea
                    actionArea
                    Text(detail?.intro ?? book.intro)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                    chapterPreview
                }
                .padding(18)
            }
            .navigationTitle("书籍详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await load()
                shelfBook = findOnShelf()
            }
            .fullScreenCover(item: $readingBook) { target in
                ReaderContainerView(book: target)
            }
        }
        .tint(accent)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            RemoteCoverView(urlString: detail?.coverURL ?? book.coverURL, compact: true,
                            sourceID: book.sourceID, referer: book.bookURL)
                .frame(width: 92, height: 130)
            VStack(alignment: .leading, spacing: 6) {
                Text(detail?.name ?? book.name)
                    .font(.system(size: 18, weight: .semibold))
                Text(detail?.author ?? book.author)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                if let kind = detail?.kind ?? Optional(book.kind), !kind.isEmpty {
                    Text(kind)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                if let sourceName = source?.name {
                    Text("书源：\(sourceName)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var statusArea: some View {
        if isLoading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取详情…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        } else if let errorMessage {
            VStack(alignment: .leading, spacing: 6) {
                Text("详情加载失败").font(.system(size: 13, weight: .medium))
                Text(errorMessage).font(.system(size: 11.5)).foregroundStyle(.secondary)
                Button("重试") { Task { await load() } }
                    .font(.system(size: 12))
                    .foregroundStyle(accent)
            }
        }
        if let notice {
            Text(notice)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
    }

    private var actionArea: some View {
        HStack(spacing: 10) {
            if shelfBook != nil {
                Label("已在书架", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    Task { await addToShelf(openAfterAdd: false) }
                } label: {
                    Text(isPreparing ? "加入中…" : "加入书架")
                        .font(.system(size: 14, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
                .disabled(isPreparing)
            }

            Button {
                Task { await addToShelf(openAfterAdd: true) }
            } label: {
                Text("开始阅读")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isPreparing || (detail?.chapters.isEmpty ?? true))
        }
    }

    @ViewBuilder
    private var chapterPreview: some View {
        if let chapters = detail?.chapters, !chapters.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("目录（\(chapters.count) 章）")
                    .font(.system(size: 13, weight: .semibold))
                ForEach(chapters.prefix(20)) { chapter in
                    Text(chapter.name)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if chapters.count > 20 {
                    Text("仅展示前 20 章，完整目录请在阅读器中查看")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.top, 4)
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        guard let source else {
            isLoading = false
            return
        }
        do {
            detail = try await BookSourceService.shared.detail(for: book, source: source)
            isLoading = false
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - 书架

    /// 书架里同一书源下的同一本书只保留一条；书源与书籍地址是唯一键。
    private func findOnShelf() -> Book? {
        guard let source else { return nil }
        return RemoteShelfService.existing(source: source, bookURL: book.bookURL, context: context)
    }

    private func addToShelf(openAfterAdd: Bool) async {
        guard !isPreparing else { return }
        if let existing = findOnShelf() {
            shelfBook = existing
            if openAfterAdd { readingBook = existing }
            return
        }
        guard let source else {
            notice = "找不到书源，无法加入书架。"
            return
        }
        isPreparing = true
        notice = nil
        defer { isPreparing = false }

        if let shelf = await RemoteShelfService.add(book: book, detail: detail,
                                                    source: source, context: context) {
            shelfBook = shelf
            if openAfterAdd { readingBook = shelf }
        } else {
            notice = "加入书架失败，请稍后重试。"
        }
    }
}
