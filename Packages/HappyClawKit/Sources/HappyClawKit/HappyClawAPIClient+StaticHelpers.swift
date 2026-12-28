import Foundation
extension HappyClawAPIClient {
    static func extractSessionCookieToken(from response: HTTPURLResponse, url: URL) -> String? {
        var stringHeaders: [String: String] = [:]
        var rawSetCookieValues: [String] = []
        for (key, value) in response.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                stringHeaders[k] = v
                if k.caseInsensitiveCompare("Set-Cookie") == .orderedSame {
                    rawSetCookieValues.append(v)
                }
            }
        }

        let isHTTPS = url.scheme?.lowercased() == "https"
        // Enforce RFC 6265 __Host- Secure prefix semantics: never accept __Host- cookies over plaintext HTTP.
        let preferredNames = isHTTPS
            ? ["__Host-happyclaw_session", "happyclaw_session"]
            : ["happyclaw_session"]

        // 1. Try Foundation's parser first, skipping expired or plaintext-Secure cookies.
        let nowReference = Date().timeIntervalSinceReferenceDate
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: stringHeaders, for: url)
        for name in preferredNames {
            if let cookie = cookies.first(where: {
                $0.name == name
                    && !$0.value.isEmpty
                    && (isHTTPS || !$0.isSecure)
                    && ($0.expiresDate.map { $0.timeIntervalSinceReferenceDate > nowReference } ?? true)
            }) {
                return "cookie:\(cookie.name)=\(cookie.value)"
            }
        }

        // 2. Fallback raw Set-Cookie parsing for dual Set-Cookie headers where one clears
        //    the alternate cookie with Max-Age=0, or HTTP/2 comma-joined headers with Expires dates.
        for name in preferredNames {
            for headerValue in rawSetCookieValues {
                if let value = extractNonEmptyCookieValue(named: name, from: headerValue, isHTTPS: isHTTPS) {
                    return "cookie:\(name)=\(value)"
                }
            }
        }

        if let first = cookies.first(where: {
            $0.name.lowercased().contains("session")
                && !$0.value.isEmpty
                && (isHTTPS || (!$0.isSecure && !$0.name.hasPrefix("__Host-")))
                && ($0.expiresDate.map { $0.timeIntervalSinceReferenceDate > nowReference } ?? true)
        }) {
            return "cookie:\(first.name)=\(first.value)"
        }
        return nil
    }

    private static func splitSetCookieHeader(_ rawHeader: String) -> [String] {
        var directives: [String] = []
        var segmentStart = rawHeader.startIndex
        var inQuotes = false
        var index = rawHeader.startIndex

        while index < rawHeader.endIndex {
            let ch = rawHeader[index]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                let nextStart = rawHeader.index(after: index)
                if startsNewCookieDirective(rawHeader[nextStart...]) {
                    directives.append(String(rawHeader[segmentStart..<index]))
                    segmentStart = nextStart
                }
            }
            index = rawHeader.index(after: index)
        }
        if segmentStart <= rawHeader.endIndex {
            directives.append(String(rawHeader[segmentStart..<rawHeader.endIndex]))
        }
        return directives
    }

    private static func startsNewCookieDirective(_ remainder: Substring) -> Bool {
        let trimmed = remainder.drop { $0 == " " || $0 == "\t" }
        guard !trimmed.isEmpty else { return false }
        let firstToken = trimmed.prefix { $0 != ";" && $0 != "," }
        guard let eqIndex = firstToken.firstIndex(of: "=") else { return false }
        let namePart = firstToken[..<eqIndex]
        guard !namePart.isEmpty else { return false }
        return !namePart.contains { $0.isWhitespace }
    }

    private static func extractNonEmptyCookieValue(named name: String, from rawHeader: String, isHTTPS: Bool) -> String? {
        for directive in splitSetCookieHeader(rawHeader) {
            let parts = directive.split(separator: ";", omittingEmptySubsequences: false)
            guard let nameValue = parts.first,
                  let eqIndex = nameValue.firstIndex(of: "=") else { continue }
            let cookieName = nameValue[..<eqIndex].trimmingCharacters(in: .whitespaces)
            guard cookieName == name else { continue }
            let valueStart = nameValue.index(after: eqIndex)
            let value = nameValue[valueStart...].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            guard !value.isEmpty else { continue }

            var isSecure = false
            var isExpired = false
            for rawAttr in parts.dropFirst() {
                let attr = rawAttr.trimmingCharacters(in: .whitespaces)
                guard !attr.isEmpty else { continue }
                if attr.caseInsensitiveCompare("Secure") == .orderedSame {
                    isSecure = true
                    continue
                }
                if let attrEq = attr.firstIndex(of: "=") {
                    let attrName = attr[..<attrEq].trimmingCharacters(in: .whitespaces)
                    if attrName.caseInsensitiveCompare("Max-Age") == .orderedSame {
                        let valStart = attr.index(after: attrEq)
                        let attrValue = attr[valStart...].trimmingCharacters(in: .whitespaces)
                        if let seconds = Int(attrValue), seconds <= 0 {
                            isExpired = true
                        }
                    }
                }
            }
            if (!isHTTPS && isSecure) || isExpired {
                continue
            }
            return value
        }
        return nil
    }
}
