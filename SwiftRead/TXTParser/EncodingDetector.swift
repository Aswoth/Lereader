import Foundation

enum TextEncodingDetector {
    static var gb18030: String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    }

    static var big5: String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
    }

    static func detect(_ data: Data) -> String.Encoding {
        if let bom = bomEncoding(data) { return bom }

        let sample = data.prefix(256 * 1024)
        guard !sample.isEmpty else { return .utf8 }

        if let hint = utf16WithoutBOM(sample) { return hint }

        if isLikelyUTF8(sample) { return .utf8 }

        var best: (encoding: String.Encoding, score: Int) = (gb18030, Int.min)
        for encoding in [gb18030, big5, .utf16LittleEndian] {
            guard let text = decode(sample, encoding, trimmingTail: true) else { continue }
            let score = score(text)
            if score > best.score { best = (encoding, score) }
        }
        if best.score > 0 { return best.encoding }
        if decode(sample, .utf8, trimmingTail: true) != nil { return .utf8 }
        return gb18030
    }

    /// 解码并尽量容忍被截断的末尾多字节字符。
    static func decode(_ data: Data, _ encoding: String.Encoding, trimmingTail: Bool = false) -> String? {
        if let text = String(data: data, encoding: encoding) { return text }
        guard trimmingTail else { return nil }
        let maxTrim = min(8, data.count)
        for trim in 1...max(maxTrim, 1) {
            let end = data.count - trim
            guard end > 0 else { break }
            if let text = String(data: data.prefix(end), encoding: encoding) { return text }
        }
        return nil
    }

    private static func bomEncoding(_ data: Data) -> String.Encoding? {
        if data.count >= 3, data[0] == 0xEF, data[1] == 0xBB, data[2] == 0xBF { return .utf8 }
        if data.count >= 2 {
            if data[0] == 0xFF, data[1] == 0xFE { return .utf16LittleEndian }
            if data[0] == 0xFE, data[1] == 0xFF { return .utf16BigEndian }
        }
        return nil
    }

    private static func utf16WithoutBOM(_ data: Data) -> String.Encoding? {
        let checkLength = min(data.count, 4096)
        guard checkLength > 16 else { return nil }
        var zeroEven = 0
        var zeroOdd = 0
        for index in 0..<checkLength {
            if data[index] == 0 {
                if index % 2 == 0 { zeroEven += 1 } else { zeroOdd += 1 }
            }
        }
        let half = checkLength / 2
        if zeroEven > half / 3, zeroOdd < half / 20 { return .utf16BigEndian }
        if zeroOdd > half / 3, zeroEven < half / 20 { return .utf16LittleEndian }
        return nil
    }

    private static func isLikelyUTF8(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        return !text.contains("\u{FFFD}")
    }

    private static func score(_ text: String) -> Int {
        var score = 0
        var cjk = 0
        var suspicious = 0
        for scalar in text.unicodeScalars {
            let value = scalar.value
            switch value {
            case 0x4E00...0x9FFF, 0x3400...0x4DBF:
                cjk += 1
                score += 3
            case 0x3000...0x303F, 0xFF00...0xFFEF:
                score += 2
            case 0x20...0x7E, 0x0A, 0x0D, 0x09:
                score += 1
            case 0xFFFD:
                suspicious += 1
                score -= 8
            case 0x00...0x1F:
                if value != 0x0A && value != 0x0D && value != 0x09 { suspicious += 1; score -= 6 }
            default:
                score += 0
            }
        }
        if suspicious > cjk / 4 { score -= 20 }
        return score
    }
}
