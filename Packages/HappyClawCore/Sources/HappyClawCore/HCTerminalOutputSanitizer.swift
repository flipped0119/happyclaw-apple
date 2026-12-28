import CryptoKit
import Foundation

public struct HCTerminalSanitizedOutput: Equatable, Sendable {
    public let text: String
    public let lineCount: Int

    public init(text: String, lineCount: Int) {
        self.text = text
        self.lineCount = lineCount
    }
}

public enum HCTerminalOutputSanitizer {
    private enum State {
        case normal
        case esc
        case escIntermediate
        case charset
        case csi
        case osc
        case oscEsc
        case stringControl
        case stringControlEsc
    }

    public static func boundedSuffix(
        _ raw: String,
        maxInputBytes: Int = HCTerminalOutputPolicy.maxSanitizedInputBytes
    ) -> Substring {
        let utf8 = raw.utf8
        guard maxInputBytes > 0, utf8.count > maxInputBytes else {
            return raw[...]
        }
        var start = utf8.index(utf8.endIndex, offsetBy: -maxInputBytes)
        // Advance past any UTF-8 continuation bytes so multi-byte characters are not split.
        while start < utf8.endIndex, (utf8[start] & 0xC0) == 0x80 {
            start = utf8.index(after: start)
        }
        return raw[start...]
    }

    public static func fingerprint(
        _ raw: String,
        maxInputBytes: Int = HCTerminalOutputPolicy.maxSanitizedInputBytes
    ) -> String {
        let suffix = boundedSuffix(raw, maxInputBytes: maxInputBytes)
        var hasher = SHA256()
        let hashedContiguous = suffix.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
            return true
        } ?? false
        if !hashedContiguous {
            hasher.update(data: Data(suffix.utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Single-pass O(n) sanitizer that bounds oversized inputs, removes complete and truncated
    /// ANSI/VT escape sequences (7-bit ESC and UTF-8 C1 controls) plus residual C0/C1 control
    /// characters while preserving tabs, newlines, and terminal CR overwrite semantics.
    public static func sanitize(
        _ raw: String,
        maxInputBytes: Int = HCTerminalOutputPolicy.maxSanitizedInputBytes
    ) -> HCTerminalSanitizedOutput {
        let slice = boundedSuffix(raw, maxInputBytes: maxInputBytes).utf8

        var cleaned: [UInt8] = []
        cleaned.reserveCapacity(slice.count)
        var state = State.normal
        var hasCR = false

        var idx = slice.startIndex
        while idx < slice.endIndex {
            let byte = slice[idx]
            let nextIdx = slice.index(after: idx)

            switch state {
            case .normal:
                if byte == 0x1B {
                    state = .esc
                } else if byte == 0xC2, nextIdx < slice.endIndex {
                    let c1 = slice[nextIdx]
                    if (0x80...0x9F).contains(c1) {
                        idx = slice.index(after: nextIdx)
                        switch c1 {
                        case 0x9B: state = .csi
                        case 0x9D: state = .osc
                        case 0x90, 0x98, 0x9E, 0x9F: state = .stringControl
                        default: break
                        }
                        continue
                    }
                    cleaned.append(byte)
                } else if byte == 0x09 || byte == 0x0A {
                    cleaned.append(byte)
                } else if byte == 0x0D {
                    hasCR = true
                    cleaned.append(byte)
                } else if byte < 0x20 || byte == 0x7F {
                    // Drop residual C0 controls (NUL, BEL, BS, VT, FF, etc.) and DEL.
                } else {
                    cleaned.append(byte)
                }

            case .esc:
                switch byte {
                case 0x5B: state = .csi
                case 0x5D: state = .osc
                case 0x50, 0x58, 0x5E, 0x5F: state = .stringControl
                case 0x28, 0x29, 0x2A, 0x2B: state = .charset
                case 0x20...0x2F: state = .escIntermediate
                case 0x30...0x7E: state = .normal
                case 0x1B: state = .esc
                default:
                    state = .normal
                    if byte == 0x09 || byte == 0x0A || byte == 0x0D || byte >= 0x80 { continue }
                }

            case .escIntermediate:
                if (0x20...0x2F).contains(byte) {
                    state = .escIntermediate
                } else if (0x30...0x7E).contains(byte) {
                    state = .normal
                } else if byte == 0x1B {
                    state = .esc
                } else {
                    state = .normal
                    if byte == 0x09 || byte == 0x0A || byte == 0x0D || byte >= 0x80 { continue }
                }

            case .charset:
                if byte == 0x1B {
                    state = .esc
                } else if (0x20...0x7E).contains(byte) {
                    state = .normal
                } else {
                    state = .normal
                    if byte == 0x09 || byte == 0x0A || byte == 0x0D || byte >= 0x80 { continue }
                }

            case .csi:
                if (0x30...0x3F).contains(byte) || (0x20...0x2F).contains(byte) {
                    state = .csi
                } else if (0x40...0x7E).contains(byte) {
                    state = .normal
                } else if byte == 0x1B {
                    state = .esc
                } else {
                    state = .normal
                    if byte == 0x09 || byte == 0x0A || byte == 0x0D || byte >= 0x80 { continue }
                }

            case .osc:
                if byte == 0x07 {
                    state = .normal
                } else if byte == 0x1B {
                    state = .oscEsc
                } else if byte == 0xC2, nextIdx < slice.endIndex, slice[nextIdx] == 0x9C {
                    state = .normal
                    idx = slice.index(after: nextIdx)
                    continue
                }

            case .oscEsc:
                if byte == 0x5C {
                    state = .normal
                } else if byte == 0x1B {
                    state = .oscEsc
                } else {
                    state = .esc
                    continue
                }

            case .stringControl:
                if byte == 0x1B {
                    state = .stringControlEsc
                } else if byte == 0xC2, nextIdx < slice.endIndex, slice[nextIdx] == 0x9C {
                    state = .normal
                    idx = slice.index(after: nextIdx)
                    continue
                }

            case .stringControlEsc:
                if byte == 0x5C {
                    state = .normal
                } else if byte == 0x1B {
                    state = .stringControlEsc
                } else {
                    state = .esc
                    continue
                }
            }

            idx = nextIdx
        }

        let text: String
        if hasCR {
            var resolved: [UInt8] = []
            resolved.reserveCapacity(cleaned.count)
            var lineStart = cleaned.startIndex
            while lineStart <= cleaned.endIndex {
                let lineEnd = cleaned[lineStart...].firstIndex(of: 0x0A) ?? cleaned.endIndex
                var line = cleaned[lineStart..<lineEnd]
                while line.last == 0x0D { line = line.dropLast() }
                if let cr = line.lastIndex(of: 0x0D) {
                    line = line[line.index(after: cr)...]
                }
                resolved.append(contentsOf: line)
                if lineEnd < cleaned.endIndex {
                    resolved.append(0x0A)
                    lineStart = cleaned.index(after: lineEnd)
                } else {
                    break
                }
            }
            text = String(decoding: resolved, as: UTF8.self)
        } else {
            text = String(decoding: cleaned, as: UTF8.self)
        }

        let breaks = text.utf8.reduce(0) { $1 == 10 ? $0 + 1 : $0 }
        let count = text.isEmpty || text.hasSuffix("\n") ? breaks : breaks + 1
        return HCTerminalSanitizedOutput(text: text, lineCount: count)
    }
}
