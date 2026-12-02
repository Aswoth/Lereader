import Foundation

struct TXTChapterRecord: Codable {
    var title: String
    var level: Int
    var byteStart: Int
    var byteEnd: Int
    var charCount: Int
    var isContinuation: Bool
}

struct TXTIndex: Codable {
    var version: Int
    var encodingRaw: UInt
    var byteLength: Int
    var totalCharacters: Int
    var chapters: [TXTChapterRecord]
    /// 生成索引时使用的目录规则指纹，规则变化后强制重新索引。
    var ruleVersion: String?

    var encoding: String.Encoding { String.Encoding(rawValue: encodingRaw) }
}

/// 流式索引 TXT：只在内存中保留一个窗口，避免整本书解码常驻内存。
/// 同时完成编码检测、章节切分、超长章节分块。
enum TXTIndexer {
    static let maxChapterCharacters = 12_000
    static let windowSize = 512 * 1024
    static let indexVersion = 1

    static func index(data: Data) throws -> TXTIndex {
        guard !data.isEmpty else { throw BookDocumentError.corruptedFile("文件为空") }
        let encoding = TextEncodingDetector.detect(data)
        let isUTF16 = encoding == .utf16LittleEndian || encoding == .utf16BigEndian
        let newlineWidth = isUTF16 ? 2 : 1
        let bytes = [UInt8](data)
        let total = bytes.count

        var records: [TXTChapterRecord] = []
        var title = "正文 1"
        var level = 1
        var chapterStart = 0
        var charCount = 0
        var hasText = false
        var isVirtual = true
        var sawHeading = false
        var virtualIndex = 1
        var continuation = false

        func closeChapter(upTo end: Int, force: Bool) {
            guard charCount > 0, hasText || force else { return }
            let clampedEnd = min(max(end, chapterStart), total)
            records.append(TXTChapterRecord(title: title,
                                            level: level,
                                            byteStart: chapterStart,
                                            byteEnd: clampedEnd,
                                            charCount: charCount,
                                            isContinuation: continuation))
            charCount = 0
            hasText = false
        }

        var position = 0
        while position < total {
            let proposedEnd = min(position + windowSize, total)
            var decodeEnd = proposedEnd
            if proposedEnd < total {
                decodeEnd = lineBoundaryEnd(bytes: bytes,
                                            from: position,
                                            proposedEnd: proposedEnd,
                                            encoding: encoding)
            }

            var decoded: String?
            var consumedEnd = decodeEnd
            while consumedEnd > position {
                if let text = String(data: Data(bytes[position..<consumedEnd]), encoding: encoding) {
                    decoded = text
                    break
                }
                consumedEnd -= newlineWidth
                if decodeEnd - consumedEnd > 16 { break }
            }
            guard let text = decoded, consumedEnd > position else {
                position = max(proposedEnd, position + 1)
                continue
            }

            let newlineOffsets = self.newlineOffsets(bytes: bytes,
                                                     from: position,
                                                     to: consumedEnd,
                                                     encoding: encoding)
            let lines = text.components(separatedBy: "\n")
            var lineIndex = 0

            for (index, rawLine) in lines.enumerated() {
                let isTrailingEmpty = index == lines.count - 1 && rawLine.isEmpty
                if isTrailingEmpty { break }
                let lineStart: Int
                if index == 0 {
                    lineStart = position
                } else if index - 1 < newlineOffsets.count {
                    lineStart = newlineOffsets[index - 1] + newlineWidth
                } else {
                    lineStart = consumedEnd
                }
                let lineLength = rawLine.utf16.count + 1
                let lineTrimmed = rawLine.trimmed

                if let heading = ChapterDetector.match(lineTrimmed) {
                    if !hasText && charCount <= 2 {
                        title = heading.title
                        level = heading.level
                        chapterStart = lineStart
                        charCount = 0
                        continuation = false
                        isVirtual = false
                        sawHeading = true
                        hasText = true
                        charCount += lineLength
                    } else {
                        closeChapter(upTo: lineStart, force: true)
                        title = heading.title
                        level = heading.level
                        chapterStart = lineStart
                        continuation = false
                        isVirtual = false
                        sawHeading = true
                        hasText = true
                        charCount += lineLength
                    }
                } else {
                    charCount += lineLength
                    if !lineTrimmed.isEmpty { hasText = true }

                    if charCount >= maxChapterCharacters && lineTrimmed.isEmpty {
                        closeChapter(upTo: lineStart, force: false)
                        chapterStart = lineStart
                        if isVirtual {
                            virtualIndex += 1
                            title = "正文 \(virtualIndex)"
                            level = 1
                            continuation = false
                            hasText = false
                            charCount = lineLength
                        } else {
                            title = (sawHeading ? title.replacingOccurrences(of: "（续）", with: "") : title) + "（续）"
                            continuation = true
                            hasText = false
                            charCount = lineLength
                        }
                    }
                }
                lineIndex = index
            }
            _ = lineIndex

            position = consumedEnd
        }

        closeChapter(upTo: total, force: true)

        // 丢弃只包含空白的章节
        records = records.filter { $0.charCount > 3 }
        guard !records.isEmpty else { throw BookDocumentError.corruptedFile("没有解析到可阅读的内容") }

        // 修正最后一个章节的结束位置
        if let last = records.last, last.byteEnd < total {
            records[records.count - 1].byteEnd = total
        }

        let totalCharacters = records.reduce(0) { $0 + $1.charCount }
        return TXTIndex(version: indexVersion,
                        encodingRaw: encoding.rawValue,
                        byteLength: total,
                        totalCharacters: totalCharacters,
                        chapters: records,
                        ruleVersion: DirectoryRuleStore.shared.versionToken)
    }

    private static func lineBoundaryEnd(bytes: [UInt8],
                                        from start: Int,
                                        proposedEnd: Int,
                                        encoding: String.Encoding) -> Int {
        let isUTF16 = encoding == .utf16LittleEndian || encoding == .utf16BigEndian
        if isUTF16 {
            var index = proposedEnd - 2
            index -= (index - start) % 2
            while index >= start {
                if isNewline(bytes: bytes, at: index, encoding: encoding) { return index + 2 }
                index -= 2
            }
        } else {
            var index = proposedEnd - 1
            while index >= start {
                if bytes[index] == 0x0A { return index + 1 }
                index -= 1
            }
        }
        return proposedEnd
    }

    private static func newlineOffsets(bytes: [UInt8],
                                       from start: Int,
                                       to end: Int,
                                       encoding: String.Encoding) -> [Int] {
        let isUTF16 = encoding == .utf16LittleEndian || encoding == .utf16BigEndian
        var offsets: [Int] = []
        var index = start
        while index < end {
            if isNewline(bytes: bytes, at: index, encoding: encoding) {
                offsets.append(index)
                index += isUTF16 ? 2 : 1
            } else {
                index += isUTF16 ? 2 : 1
            }
        }
        return offsets
    }

    private static func isNewline(bytes: [UInt8], at index: Int, encoding: String.Encoding) -> Bool {
        switch encoding {
        case .utf16BigEndian:
            return index + 1 < bytes.count && bytes[index] == 0x00 && bytes[index + 1] == 0x0A
        case .utf16LittleEndian:
            return index + 1 < bytes.count && bytes[index] == 0x0A && bytes[index + 1] == 0x00
        default:
            return bytes[index] == 0x0A
        }
    }
}
