import CefBridge
import Foundation
import Testing

@Suite("SEC-09 CefBridge JS String Literal Escaping Tests")
struct CefJsEscapeTests {
    // MARK: - Helper

    private func escapeBytes(_ bytes: [UInt8]) -> String {
        let required: Int = bytes.withUnsafeBytes { rawBuf in
            let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: CChar.self)
            return prism_cef_js_escape_string_literal(ptr, bytes.count, nil, 0)
        }
        var outBuf = [CChar](repeating: 0, count: required + 1)
        let written: Int = bytes.withUnsafeBytes { rawBuf in
            let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: CChar.self)
            return outBuf.withUnsafeMutableBufferPointer { dst in
                prism_cef_js_escape_string_literal(ptr, bytes.count, dst.baseAddress, dst.count)
            }
        }
        #expect(written == required)
        #expect(outBuf[written] == 0)
        return String(decoding: outBuf.prefix(written).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func escapeString(_ input: String) -> String {
        escapeBytes(Array(input.utf8))
    }

    /// Minimal JavaScript string literal unescaper used to verify escaped output parses cleanly
    /// and round-trips to the exact original UTF-8 scalars (supports `\\`, `\"`, `\'`, `\/`, `\b`,
    /// `\f`, `\n`, `\r`, `\t`, and `\uXXXX`).
    private func decodeJsStringLiteralBody(_ escaped: String) throws -> String {
        var result = ""
        var idx = escaped.startIndex
        while idx < escaped.endIndex {
            let ch = escaped[idx]
            // A properly escaped JS string literal must never contain raw unescaped quotes,
            // line terminators, or ASCII control characters.
            #expect(ch != "\"")
            #expect(ch != "'")
            #expect(ch != "\n")
            #expect(ch != "\r")
            #expect(ch != "\u{2028}")
            #expect(ch != "\u{2029}")

            if ch == "\\" {
                let nextIdx = escaped.index(after: idx)
                try #require(nextIdx < escaped.endIndex)
                let esc = escaped[nextIdx]
                switch esc {
                case "\\":
                    result.append("\\")
                    idx = escaped.index(after: nextIdx)
                case "\"":
                    result.append("\"")
                    idx = escaped.index(after: nextIdx)
                case "'":
                    result.append("'")
                    idx = escaped.index(after: nextIdx)
                case "/":
                    result.append("/")
                    idx = escaped.index(after: nextIdx)
                case "b":
                    result.append("\u{0008}")
                    idx = escaped.index(after: nextIdx)
                case "f":
                    result.append("\u{000C}")
                    idx = escaped.index(after: nextIdx)
                case "n":
                    result.append("\n")
                    idx = escaped.index(after: nextIdx)
                case "r":
                    result.append("\r")
                    idx = escaped.index(after: nextIdx)
                case "t":
                    result.append("\t")
                    idx = escaped.index(after: nextIdx)
                case "u":
                    let hexStart = escaped.index(after: nextIdx)
                    let hexEnd = escaped.index(hexStart, offsetBy: 4)
                    let hexStr = String(escaped[hexStart..<hexEnd])
                    let codePoint = try #require(UInt32(hexStr, radix: 16))
                    let scalar = try #require(Unicode.Scalar(codePoint))
                    result.append(Character(scalar))
                    idx = hexEnd
                default:
                    Issue.record("Unexpected JS escape sequence: \\\(esc)")
                    idx = escaped.index(after: nextIdx)
                }
            } else {
                result.append(ch)
                idx = escaped.index(after: idx)
            }
        }
        return result
    }

    // MARK: - Core Security Cases

    @Test("Escapes embedded NUL (0x00) bytes without C-string truncation")
    func escapesEmbeddedNulBytes() throws {
        let bytes: [UInt8] = [0x61, 0x00, 0x62, 0x00, 0x00, 0x63] // "a\0b\0\0c"
        let escaped = escapeBytes(bytes)
        #expect(escaped == #"a\u0000b\u0000\u0000c"#)
        #expect(!escaped.utf8.contains(0x00))

        let decoded = try decodeJsStringLiteralBody(escaped)
        #expect(Array(decoded.utf8) == bytes)
    }

    @Test("Escapes full ASCII control character range 0x00..0x1F and 0x7F")
    func escapesAllAsciiControlCharacters() throws {
        let expectedSpecial: [UInt8: String] = [
            0x08: #"\b"#,
            0x09: #"\t"#,
            0x0A: #"\n"#,
            0x0C: #"\f"#,
            0x0D: #"\r"#,
        ]

        var allControlBytes: [UInt8] = Array(0x00...0x1F)
        allControlBytes.append(0x7F)

        for byte in allControlBytes {
            let escaped = escapeBytes([byte])
            let expected = expectedSpecial[byte] ?? String(format: "\\u%04x", byte)
            #expect(escaped == expected, "Byte 0x\(String(byte, radix: 16)) expected \(expected) got \(escaped)")
            #expect(!escaped.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }))

            let decoded = try decodeJsStringLiteralBody(escaped)
            #expect(Array(decoded.utf8) == [byte])
        }

        // Combined payload containing every control byte in sequence
        let combinedEscaped = escapeBytes(allControlBytes)
        #expect(!combinedEscaped.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }))
        let combinedDecoded = try decodeJsStringLiteralBody(combinedEscaped)
        #expect(Array(combinedDecoded.utf8) == allControlBytes)
    }

    @Test("Escapes UTF-8 U+2028 Line Separator and U+2029 Paragraph Separator")
    func escapesUnicodeLineAndParagraphSeparators() throws {
        let payload = "before\u{2028}middle\u{2029}after"
        let escaped = escapeString(payload)
        #expect(escaped == #"before\u2028middle\u2029after"#)
        #expect(!escaped.contains("\u{2028}"))
        #expect(!escaped.contains("\u{2029}"))

        // Also test raw UTF-8 byte sequence directly (E2 80 A8 and E2 80 A9)
        let rawBytes: [UInt8] = [0xE2, 0x80, 0xA8, 0xE2, 0x80, 0xA9]
        #expect(escapeBytes(rawBytes) == #"\u2028\u2029"#)

        let decoded = try decodeJsStringLiteralBody(escaped)
        #expect(decoded == payload)
    }

    @Test("Escapes backslash, single quotes, and double quotes cleanly")
    func escapesQuotesAndBackslashes() throws {
        let payload = #"a\b"c'd\"e\'f\\"#
        let escaped = escapeString(payload)
        #expect(escaped == #"a\\b\"c\'d\\\"e\\\'f\\\\"#)

        let decoded = try decodeJsStringLiteralBody(escaped)
        #expect(decoded == payload)
    }

    @Test("Defends against inline HTML </script> closing tags while keeping ordinary slashes intact")
    func defendsAgainstClosingScriptTag() throws {
        let payload = "</script><script>alert('xss')</script>https://example.com/a/b"
        let escaped = escapeString(payload)
        #expect(!escaped.contains("</"))
        #expect(!escaped.contains("<"))
        #expect(!escaped.contains(">"))
        #expect(escaped == #"\u003c\/script\u003e\u003cscript\u003ealert(\'xss\')\u003c\/script\u003ehttps://example.com/a/b"#)

        let decoded = try decodeJsStringLiteralBody(escaped)
        #expect(decoded == payload)
    }

    @Test("Preserves Traditional Chinese, Emoji, and adjacent E2 80 xx UTF-8 punctuation losslessly")
    func preservesMultibyteUtf8Losslessly() throws {
        let payload = "繁體中文測試 — 專案稜鏡…「安全防護」🚀🛡️👨‍👩‍👧‍👦 café naïve"
        let escaped = escapeString(payload)
        #expect(escaped == payload)

        let decoded = try decodeJsStringLiteralBody(escaped)
        #expect(decoded == payload)
    }

    @Test("Handles truncated E2 / E2 80 tail bytes without out-of-bounds read")
    func handlesTruncatedUtf8TailSafely() {
        // Single 0xE2 byte at end of buffer
        let tailOne: [UInt8] = [0x41, 0xE2]
        let reqOne = tailOne.withUnsafeBytes { raw in
            prism_cef_js_escape_string_literal(
                raw.baseAddress?.assumingMemoryBound(to: CChar.self),
                tailOne.count,
                nil,
                0
            )
        }
        #expect(reqOne == 2)

        // Two-byte 0xE2 0x80 at end of buffer (missing third byte)
        let tailTwo: [UInt8] = [0x41, 0xE2, 0x80]
        let reqTwo = tailTwo.withUnsafeBytes { raw in
            prism_cef_js_escape_string_literal(
                raw.baseAddress?.assumingMemoryBound(to: CChar.self),
                tailTwo.count,
                nil,
                0
            )
        }
        #expect(reqTwo == 3)
    }

    @Test("Bounded output buffer never overflows and always NUL-terminates safely")
    func boundedBufferSafetyAndNoOverflow() {
        let input = "hello\u{2028}</script>\0\n\"'"
        let inputBytes = Array(input.utf8)
        let fullRequired = inputBytes.withUnsafeBytes { raw in
            prism_cef_js_escape_string_literal(
                raw.baseAddress?.assumingMemoryBound(to: CChar.self),
                inputBytes.count,
                nil,
                0
            )
        }
        #expect(fullRequired > 10)

        let sentinel = CChar(bitPattern: 0xAA)
        let guardLen = 8

        // Test out_buf_size == 0: must not write any bytes at all.
        var zeroBuf = [CChar](repeating: sentinel, count: guardLen)
        let zeroWritten = inputBytes.withUnsafeBytes { raw in
            zeroBuf.withUnsafeMutableBufferPointer { dst in
                prism_cef_js_escape_string_literal(
                    raw.baseAddress?.assumingMemoryBound(to: CChar.self),
                    inputBytes.count,
                    dst.baseAddress,
                    0
                )
            }
        }
        #expect(zeroWritten == 0)
        #expect(zeroBuf.allSatisfy { $0 == sentinel })

        // Test capacities 1 ... (fullRequired + 2) with trailing guard bytes.
        for cap in 1...(fullRequired + 2) {
            var buf = [CChar](repeating: sentinel, count: cap + guardLen)
            let written = inputBytes.withUnsafeBytes { raw in
                buf.withUnsafeMutableBufferPointer { dst in
                    prism_cef_js_escape_string_literal(
                        raw.baseAddress?.assumingMemoryBound(to: CChar.self),
                        inputBytes.count,
                        dst.baseAddress,
                        cap
                    )
                }
            }
            let expectedWritten = min(fullRequired, cap - 1)
            #expect(written == expectedWritten)
            #expect(buf[written] == 0, "Buffer of capacity \(cap) must be NUL-terminated at index \(written)")
            for guardIndex in cap..<(cap + guardLen) {
                #expect(buf[guardIndex] == sentinel, "Out-of-bounds write detected at index \(guardIndex) for cap \(cap)")
            }
        }

        // NULL input with non-null buffer sets empty C-string and returns 0.
        var nullInputBuf = [CChar](repeating: sentinel, count: 4)
        let nullWritten = nullInputBuf.withUnsafeMutableBufferPointer { dst in
            prism_cef_js_escape_string_literal(nil, 42, dst.baseAddress, dst.count)
        }
        #expect(nullWritten == 0)
        #expect(nullInputBuf[0] == 0)

        // NULL out_buf with non-zero out_buf_size returns 0 safely without dereference.
        let nullDstWritten = inputBytes.withUnsafeBytes { raw in
            prism_cef_js_escape_string_literal(
                raw.baseAddress?.assumingMemoryBound(to: CChar.self),
                inputBytes.count,
                nil,
                64
            )
        }
        #expect(nullDstWritten == 0)

        // Empty input (input_len == 0) writes empty NUL-terminated string and returns 0.
        var emptyOut = [CChar](repeating: sentinel, count: 4)
        let emptyWritten = "".withCString { src in
            emptyOut.withUnsafeMutableBufferPointer { dst in
                prism_cef_js_escape_string_literal(src, 0, dst.baseAddress, dst.count)
            }
        }
        #expect(emptyWritten == 0)
        #expect(emptyOut[0] == 0)
    }
}
