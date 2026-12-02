import SwiftUI

struct TOCSheet: View {
    @ObservedObject var vm: ReaderViewModel
    let theme: ReadingTheme
    let onSelect: (TOCItem) -> Void

    @State private var query = ""

    private var items: [TOCItem] {
        if let epub = vm.document as? EPUBDocument, !epub.toc.isEmpty {
            return epub.toc
        }
        return vm.chapters
            .filter { !$0.isContinuation }
            .map { TOCItem(title: $0.title, href: $0.href ?? "", level: $0.level, chapterIndex: $0.index) }
    }

    private var filteredItems: [TOCItem] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return items }
        return items.filter { $0.title.localizedCaseInsensitiveContains(keyword) }
    }

    var body: some View {
        NavigationStack {
            List {
                if filteredItems.isEmpty {
                    Text(items.isEmpty ? "这本书没有可用的目录" : "没有匹配的章节")
                        .foregroundStyle(.secondary)
                }
                ForEach(filteredItems) { item in
                    Button {
                        onSelect(item)
                    } label: {
                        HStack(spacing: 8) {
                            if item.chapterIndex == vm.currentChapter {
                                Capsule()
                                    .fill(theme.accent)
                                    .frame(width: 3, height: 14)
                            }
                            Text(item.title)
                                .font(.system(size: 14, weight: item.chapterIndex == vm.currentChapter ? .semibold : .regular))
                                .foregroundStyle(item.chapterIndex == vm.currentChapter ? theme.accent : .primary)
                                .lineLimit(2)
                                .padding(.leading, CGFloat(min(item.level, 3)) * 14)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.plain)
            .searchable(text: $query,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "搜索章节")
            .autocorrectionDisabled()
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
