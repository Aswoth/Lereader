import SwiftUI
import UniformTypeIdentifiers
import os.log

/// UIKit 原生文件选择器封装（`UIDocumentPickerViewController`）。
///
/// 为什么不用 SwiftUI `.fileImporter`：证书签名 IPA 下选择文件后回调不触发
/// （个人 Apple ID 签名正常），迁移到 UIKit 选择器排除 SwiftUI 状态管理差异。
///
/// 接入方式：
/// ```swift
/// .sheet(isPresented: $showPicker) {
///     UIKitDocumentPicker(types: [.json], allowMultiple: false) { urls in
///         ...
///     } onCancel: { ... }
/// }
/// ```
///
/// 选择成功后每个文件会被复制到沙盒内独立的临时导入目录（`asCopy: true` 的
/// 返回 URL 生命周期不可依赖，见 `StagedImportFile`），再交给调用方。
private let pickerLog = Logger(subsystem: "com.swiftread.app", category: "UIKitPicker")

/// 复制进沙盒的导入文件：调用方用完必须调用 `cleanup()`。
struct StagedImportFile {
    let originalName: String
    let url: URL

    /// 删除临时副本。失败只记录日志，不影响业务。
    func cleanup() {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            pickerLog.error("temp cleanup failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// 统一文件选择器：UIKit 实现 + 沙盒复制 + 诊断日志。
struct UIKitDocumentPicker: UIViewControllerRepresentable {
    /// 支持的 UTType。EPUB 在部分系统上没有内置常量，构造时按扩展名兜底。
    static func supportedTypes() -> [UTType] {
        var types: [UTType] = []
        if let txt = UTType(filenameExtension: "txt") { types.append(txt) }
        // 内置 epub 类型（org.idpf.epub-container）缺失时按扩展名创建，
        // 两者都失败才放弃；不得仅凭 UTType 拒绝合法文件（回调里还会做内容嗅探）。
        let epub = UTType("org.idpf.epub-container") ?? UTType(filenameExtension: "epub")
        if let epub { types.append(epub) }
        types.append(.json)
        return types
    }

    let types: [UTType]
    let allowMultiple: Bool
    let onPick: ([StagedImportFile]) -> Void
    var onCancel: (() -> Void)?

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types,
                                                    asCopy: true)
        picker.allowsMultipleSelection = allowMultiple
        picker.delegate = context.coordinator
        pickerLog.info("picker presented")
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {
        picker.allowsMultipleSelection = allowMultiple
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: UIKitDocumentPicker
        init(_ parent: UIKitDocumentPicker) { self.parent = parent }

        // MARK: - UIDocumentPickerDelegate

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            pickerLog.info("selection callback entered")
            pickerLog.info("selected URL count: \(urls.count, privacy: .public)")
            var staged: [StagedImportFile] = []
            for url in urls {
                pickerLog.info("selected file extension: \(url.pathExtension, privacy: .public)")
                if let file = Self.stageFile(at: url) {
                    staged.append(file)
                }
            }
            guard !staged.isEmpty else { return }
            parent.onPick(staged)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            pickerLog.info("picker cancelled")
            parent.onCancel?()
        }

        // MARK: - 沙盒复制

        /// 把选择的文件复制进沙盒临时导入目录。
        ///
        /// `asCopy: true` 返回的是系统生成的临时副本，生命周期不受我们控制；
        /// 在回调的同步流程里立刻复制到自己的临时目录，之后业务只接触沙盒 URL。
        /// 对外部文档读取套一层 NSFileCoordinator；复制失败返回 nil 并记录日志，
        /// 绝不把失败 URL 继续交给解析器。
        private static func stageFile(at url: URL) -> StagedImportFile? {
            let manager = FileManager.default
            pickerLog.info("file access started")
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            guard manager.fileExists(atPath: url.path), manager.isReadableFile(atPath: url.path) else {
                pickerLog.error("selected file missing or unreadable")
                return nil
            }

            do {
                let directory = try Self.stagingDirectory()
                let destination = Self.uniqueDestination(in: directory,
                                                         preferredName: url.lastPathComponent)
                pickerLog.info("sandbox copy started")
                try copyWithCoordinator(from: url, to: destination)
                pickerLog.info("sandbox copy completed")
                return StagedImportFile(originalName: url.lastPathComponent,
                                        url: destination)
            } catch {
                pickerLog.error("sandbox copy failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }

        private static func stagingDirectory() throws -> URL {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("UIKitPickerImports", isDirectory: true)
            try FileManager.default.createDirectory(at: directory,
                                                    withIntermediateDirectories: true)
            return directory
        }

        /// 目标名冲突时追加序号，绝不覆盖已有文件。
        private static func uniqueDestination(in directory: URL, preferredName: String) -> URL {
            let safeName = preferredName.isEmpty ? "import" : preferredName
            let base = (safeName as NSString).deletingPathExtension
            let ext = (safeName as NSString).pathExtension
            var candidate = directory.appendingPathComponent(safeName)
            var index = 1
            while FileManager.default.fileExists(atPath: candidate.path) {
                let name = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
                candidate = directory.appendingPathComponent(name)
                index += 1
            }
            return candidate
        }

        /// 外部文档读取走 NSFileCoordinator；coordinator 之外再兜底一次直接复制
        /// （部分沙盒内临时文件不参与 coordination）。
        private static func copyWithCoordinator(from source: URL, to destination: URL) throws {
            let coordinator = NSFileCoordinator()
            var coordinationError: NSError?
            var copyError: Error?
            var success = false
            coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
                do {
                    try FileManager.default.copyItem(at: readable, to: destination)
                    success = true
                } catch {
                    copyError = error
                }
            }
            if let coordinationError { throw coordinationError }
            if !success {
                if let copyError { throw copyError }
                try FileManager.default.copyItem(at: source, to: destination)
            }
        }
    }
}
