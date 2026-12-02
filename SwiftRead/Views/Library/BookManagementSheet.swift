import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// 书架「书籍管理」：收藏、重命名、删除与导入，保留原有全部管理能力。
struct BookManagementSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Query(sort: \Book.addedDate, order: .reverse) private var books: [Book]

    @State private var renameTarget: Book?
    @State private var renameText = ""
    @State private var deleteTarget: Book?
    @State private var showImporter = false
    @State private var alertMessage: String?

    private var allowedTypes: [UTType] {
        var types: [UTType] = [.plainText]
        if let txt = UTType(filenameExtension: "txt") { types.append(txt) }
        if let epub = UTType(filenameExtension: "epub") { types.append(epub) }
        return types
    }

    var body: some View {
        NavigationStack {
            Group {
                if books.isEmpty {
                    ContentUnavailableView("书架还是空的",
                                           systemImage: "books.vertical",
                                           description: Text("导入 TXT 或 EPUB 后会显示在这里"))
                } else {
                    List {
                        ForEach(books) { book in
                            row(book)
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("书籍管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showImporter = true
                    } label: {
                        Label("导入书籍", systemImage: "plus")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: allowedTypes,
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    Task {
                        let report = await BookImporter.importFiles(urls, context: context) { _, _ in }
                        var messages: [String] = []
                        if !report.imported.isEmpty { messages.append("已导入 \(report.imported.count) 本") }
                        if !report.reused.isEmpty { messages.append("\(report.reused.count) 本已在书架中") }
                        if !report.failures.isEmpty { messages.append("\(report.failures.count) 本导入失败") }
                        if !messages.isEmpty { alertMessage = messages.joined(separator: "，") }
                    }
                case .failure(let error):
                    alertMessage = error.localizedDescription
                }
            }
            .alert("重命名", isPresented: Binding(get: { renameTarget != nil },
                                               set: { if !$0 { renameTarget = nil } })) {
                TextField("书名", text: $renameText)
                Button("保存") {
                    if let book = renameTarget {
                        LibraryStore.rename(book, to: renameText, context: context)
                    }
                    renameTarget = nil
                }
                Button("取消", role: .cancel) { renameTarget = nil }
            }
            .confirmationDialog(deleteTarget.map { "删除《\($0.title)》？" } ?? "删除",
                                isPresented: Binding(get: { deleteTarget != nil },
                                                     set: { if !$0 { deleteTarget = nil } }),
                                titleVisibility: .visible) {
                Button("删除书籍与阅读记录", role: .destructive) {
                    if let book = deleteTarget {
                        CoverImageCache.clear()
                        LibraryStore.delete(book, context: context)
                    }
                    deleteTarget = nil
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: {
                Text("书籍文件、阅读进度、书签与本书规则会一并删除，且不可撤销。")
            }
            .alert("提示", isPresented: Binding(get: { alertMessage != nil },
                                              set: { if !$0 { alertMessage = nil } })) {
                Button("好") { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    private func row(_ book: Book) -> some View {
        HStack(spacing: 12) {
            BookCoverView(book: book, compact: true)
                .frame(width: 40, height: 58)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(book.title)
                        .font(.system(size: 15, weight: .medium))
                        .lineLimit(1)
                    if book.isFavorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(Color(hex: "#C7A24B"))
                    }
                }
                Text("\(book.displayAuthor) · \(book.format.displayName)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(book.hasStarted ? "阅读进度 \(book.progressLabel)" : "未阅读")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button {
                LibraryStore.toggleFavorite(book, context: context)
            } label: {
                Image(systemName: book.isFavorite ? "star.fill" : "star")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(book.isFavorite ? Color(hex: "#C7A24B") : Color.secondary)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(book.isFavorite ? "取消收藏" : "收藏")
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button {
                renameText = book.title
                renameTarget = book
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            Button {
                LibraryStore.toggleFavorite(book, context: context)
            } label: {
                Label(book.isFavorite ? "取消收藏" : "收藏",
                      systemImage: book.isFavorite ? "star.slash" : "star")
            }
            Divider()
            Button(role: .destructive) {
                deleteTarget = book
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deleteTarget = book
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }
}
