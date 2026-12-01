import Foundation

nonisolated struct ImportedJobDescription: Sendable, Equatable {
    let url: URL
    let title: String
    let company: String
    let text: String
    /// True when title and company come from a JSON-LD JobPosting rather than page headings.
    var titleIsStructured = false
}

nonisolated enum JobDescriptionImportError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL
    case unsafeURL
    case blockedPage
    case insufficientContent
    case tooLarge
    case timedOut
    case unsupportedContent
    case httpStatus(Int)
    case networkUnavailable
    case insecureConnection

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Enter a complete job posting web address, such as https://careers.example.com/jobs/123, or paste the job description."
        case .unsafeURL:
            return "Use a public job website without sign-in details or a custom port. Local and private addresses cannot be imported."
        case .blockedPage:
            return "This site requires sign-in, JavaScript, or a verification check. Open the posting in your browser and paste its job description."
        case .insufficientContent:
            return "A complete job description could not be found on this page. Open the specific posting and paste its description."
        case .tooLarge:
            return "This page is too large to import safely. Copy and paste the relevant job description instead."
        case .timedOut:
            return "The job website did not respond within 15 seconds. Try again or paste the job description."
        case .unsupportedContent:
            return "This link does not contain a readable web page. Open the job posting and paste its description."
        case .httpStatus(let status):
            return "The job website returned HTTP \(status). Open the posting in your browser and paste its description."
        case .networkUnavailable:
            return "The job website could not be reached. Check your connection, try again, or paste the job description."
        case .insecureConnection:
            return "This site does not offer a secure connection, so it cannot be imported. Open the posting in your browser and paste its description."
        }
    }
}

/// Foundation-only parsing. It never fetches linked resources or executes page scripts.
nonisolated enum JobDescriptionExtractor {
    static let maximumPageBytes = 2 * 1_024 * 1_024
    static let maximumTextCharacters = 50_000

    static func validatedURL(from rawURL: String) throws -> URL {
        let raw = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.count <= 4_096,
              var parts = URLComponents(string: raw),
              let scheme = parts.scheme?.lowercased(),
              ["https", "http"].contains(scheme),
              let originalHost = parts.host?.lowercased(),
              !originalHost.isEmpty else {
            throw JobDescriptionImportError.invalidURL
        }
        let host = originalHost.hasSuffix(".") ? String(originalHost.dropLast()) : originalHost
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let blockedSuffixes = [
            "localhost", "local", "localdomain", "internal", "intranet",
            "lan", "home", "test", "invalid", "example", "onion"
        ]
        guard parts.user == nil, parts.password == nil,
              parts.port == nil || (scheme == "https" && parts.port == 443)
                || (scheme == "http" && parts.port == 80),
              labels.count >= 2,
              labels.allSatisfy({ label in
                  !label.isEmpty && label.count <= 63
                    && !label.hasPrefix("-") && !label.hasSuffix("-")
                    && label.unicodeScalars.allSatisfy {
                        CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-").contains($0)
                    }
              }),
              let last = labels.last,
              last.count >= 2,
              last.contains(where: { $0.isLetter }),
              !blockedSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }),
              !host.contains(":"),
              !host.hasPrefix("0x"),
              !host.hasSuffix(".arpa")
        else { throw JobDescriptionImportError.unsafeURL }
        // App Transport Security blocks cleartext, so upgrade http the way browsers do.
        if scheme == "http" { parts.port = nil }
        parts.scheme = "https"
        parts.host = host
        parts.fragment = nil
        guard let result = parts.url else { throw JobDescriptionImportError.invalidURL }
        return result
    }

    static func extract(html: String, sourceURL: URL) throws -> ImportedJobDescription {
        let safeURL = try validatedURL(from: sourceURL.absoluteString)
        guard html.utf8.count <= maximumPageBytes else { throw JobDescriptionImportError.tooLarge }
        // A JSON-LD JobPosting is more precise than the surrounding board/navigation.
        let scriptPattern = #"<script\b(?=[^>]*\btype\s*=\s*["']application/ld\+json["'])[^>]*>([\s\S]*?)</script\s*>"#
        for script in captures(scriptPattern, in: html, group: 1) {
            let source = script
                .replacingOccurrences(of: "<!--", with: "")
                .replacingOccurrences(of: "-->", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let candidates = [source, decodeEntities(source)]
            for candidate in candidates {
                guard let data = candidate.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) else { continue }
                for posting in jobPostings(in: object) {
                    guard let description = posting["description"] as? String else { continue }
                    let text = structuredText(description)
                    guard hasEnoughContent(text, structured: true) else { continue }
                    guard text.count <= maximumTextCharacters else { throw JobDescriptionImportError.tooLarge }
                    let title = structuredText(posting["title"] as? String ?? "")
                    let organization = posting["hiringOrganization"] as? [String: Any]
                    let company = structuredText(organization?["name"] as? String ?? "")
                    return .init(url: safeURL, title: title, company: company, text: text, titleIsStructured: true)
                }
            }
        }

        let title = readableText(captures(#"<title\b[^>]*>([\s\S]*?)</title\s*>"#, in: html, group: 1).first ?? "")
        let visible = readableText(html)
        let lowerTitle = title.lowercased()
        let start = String(visible.prefix(3_000)).lowercased()
        let blockedTitles = ["access denied", "just a moment", "captcha", "sign in", "log in", "login", "page not found", "404 not found", "403 forbidden", "something went wrong"]
        let blockedMessages = ["verify you are human", "verify that you are human", "enable javascript and cookies", "checking your browser", "unusual traffic from your", "complete the security check", "you have been blocked", "please enable javascript to continue"]
        if blockedTitles.contains(where: { lowerTitle.contains($0) })
            || blockedMessages.contains(where: { start.contains($0) }) {
            throw JobDescriptionImportError.blockedPage
        }

        // Prefer a dedicated content region, then a main/article, before considering the page body.
        let dedicated = captures(#"<(?:div|section|article)\b[^>]*(?:id|class)\s*=\s*["'][^"']*(?:job-description|job_description|jobdescription|description__text)[^"']*["'][^>]*>([\s\S]*?)</(?:div|section|article)\s*>"#, in: html, group: 1)
        let main = captures(#"<(?:main|article)\b[^>]*>([\s\S]*?)</(?:main|article)\s*>"#, in: html, group: 1)
        let choices = (dedicated + main).map(readableText) + [visible]
        guard let text = choices.first(where: { hasEnoughContent($0, structured: false) }) else {
            throw JobDescriptionImportError.insufficientContent
        }
        guard text.count <= maximumTextCharacters else { throw JobDescriptionImportError.tooLarge }
        let heading = readableText(captures(#"<h1\b[^>]*>([\s\S]*?)</h1\s*>"#, in: html, group: 1).first ?? "")
        return .init(url: safeURL, title: heading.isEmpty ? title : heading, company: "", text: text)
    }

    static func readableText(_ html: String) -> String {
        var text = replace(#"<!--[\s\S]*?-->"#, in: html, with: "")
        text = replace(#"<(script|style|noscript|template|svg|nav|footer|header|aside|form)\b[^>]*>[\s\S]*?</\1\s*>"#, in: text, with: "")
        text = removingHiddenElements(text)
        text = replace(#"<li\b[^>]*>"#, in: text, with: "\n• ")
        text = replace(#"<br\s*/?>|</(?:p|div|li|h[1-6]|section|article|tr|ul|ol)\s*>"#, in: text, with: "\n")
        text = replace(#"<[^>]+>"#, in: text, with: " ")
        text = decodeEntities(text)
        let lines = text.components(separatedBy: .newlines).map {
            replace(#"[\t \u00A0]+"#, in: $0, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var cleaned: [String] = []
        for line in lines where !line.isEmpty {
            cleaned.append(line)
        }
        return cleaned.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeEntities(_ input: String) -> String {
        let entities: [String: String] = [
            "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
            "ndash": "–", "mdash": "—", "lsquo": "‘", "rsquo": "’",
            "ldquo": "“", "rdquo": "”", "hellip": "…", "bull": "•",
            "middot": "·", "copy": "©", "reg": "®", "trade": "™",
            "euro": "€", "pound": "£", "yen": "¥", "cent": "¢",
            "times": "×", "divide": "÷", "plusmn": "±", "laquo": "«", "raquo": "»",
            "aacute": "á", "eacute": "é", "iacute": "í", "oacute": "ó", "uacute": "ú",
            "Aacute": "Á", "Eacute": "É", "ntilde": "ñ", "Ntilde": "Ñ",
            "uuml": "ü", "ouml": "ö", "auml": "ä", "szlig": "ß"
        ]
        guard let regex = try? NSRegularExpression(pattern: #"&(#(?:[xX][0-9a-fA-F]+|[0-9]+)|[A-Za-z]+);"#) else { return input }
        var result = input
        let matches = regex.matches(in: input, range: NSRange(input.startIndex..., in: input))
        for match in matches.reversed() {
            guard let whole = Range(match.range, in: result),
                  let tokenRange = Range(match.range(at: 1), in: input) else { continue }
            let token = String(input[tokenRange])
            var replacement = entities[token]
            if token.hasPrefix("#") {
                let hex = token.lowercased().hasPrefix("#x")
                let digits = token.dropFirst(hex ? 2 : 1)
                if let number = UInt32(digits, radix: hex ? 16 : 10),
                   let scalar = UnicodeScalar(number), number >= 32 || number == 10 || number == 9 {
                    replacement = String(scalar)
                }
            }
            if let replacement { result.replaceSubrange(whole, with: replacement) }
        }
        return result
    }

    /// JSON-LD descriptions are often entity-escaped HTML, which is literal
    /// markup after one pass. Strip it once more only in that case, so a real
    /// HTML description that mentions "<div>" as text keeps it.
    private static func structuredText(_ value: String) -> String {
        let text = readableText(value)
        guard !containsMarkup(value), containsMarkup(text) else { return text }
        return readableText(text)
    }

    private static func containsMarkup(_ text: String) -> Bool {
        text.range(of: #"</?(?:p|br|li|ul|ol|strong|em|b|i|div|span|h[1-6])\b[^>]*>"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: Hidden content

    private static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"
    ]
    private static let hiddenClasses: Set<String> = ["sr-only", "visually-hidden", "visuallyhidden", "screen-reader-text"]

    /// Removes whole elements that sighted readers cannot see: a `hidden`
    /// attribute, aria-hidden="true", an inline style with display:none,
    /// visibility:hidden or font-size:0, or a screen-reader-only class.
    /// Depth is counted per tag name so nested content goes with its element.
    /// An element that is never closed is kept, so malformed markup cannot
    /// delete the rest of the page.
    private static func removingHiddenElements(_ html: String) -> String {
        guard let tagPattern = try? NSRegularExpression(pattern: #"<(/?)([A-Za-z][A-Za-z0-9:-]*)([^>]*)>"#),
              let attributePattern = try? NSRegularExpression(
                pattern: #"([^\s"'>/=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?"#) else { return html }
        struct Tag {
            let range: Range<String.Index>
            let name: String
            let closing: Bool
            let selfClosing: Bool
            let opensHidden: Bool
        }
        let tags: [Tag] = tagPattern.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match in
            guard let whole = Range(match.range, in: html),
                  let nameRange = Range(match.range(at: 2), in: html),
                  let attributeRange = Range(match.range(at: 3), in: html) else { return nil }
            let closing = match.range(at: 1).length > 0
            let name = html[nameRange].lowercased()
            let attributes = String(html[attributeRange])
            let selfClosing = attributes.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/")
            let opensHidden = !closing && !selfClosing && !voidElements.contains(name)
                && isHidden(attributes: attributes, attributePattern: attributePattern)
            return Tag(range: whole, name: name, closing: closing, selfClosing: selfClosing, opensHidden: opensHidden)
        }
        var removals: [Range<String.Index>] = []
        var index = 0
        var unclosed = 0
        while index < tags.count {
            let tag = tags[index]
            guard tag.opensHidden else { index += 1; continue }
            var depth = 1
            var end = index + 1
            while end < tags.count, depth > 0 {
                let next = tags[end]
                if next.name == tag.name, !next.selfClosing { depth += next.closing ? -1 : 1 }
                end += 1
            }
            if depth == 0 {
                removals.append(tag.range.lowerBound..<tags[end - 1].range.upperBound)
                index = end
            } else {
                // Each unclosed element costs a scan to the end; bound the work.
                unclosed += 1
                guard unclosed < 32 else { break }
                index += 1
            }
        }
        guard !removals.isEmpty else { return html }
        var kept = ""
        var cursor = html.startIndex
        for range in removals {
            kept += html[cursor..<range.lowerBound]
            kept += " "
            cursor = range.upperBound
        }
        kept += html[cursor...]
        return kept
    }

    /// `attributePattern` matches one attribute: a name, then an optional
    /// double-quoted, single-quoted or bare value.
    private static func isHidden(attributes: String, attributePattern: NSRegularExpression) -> Bool {
        let lower = attributes.lowercased()
        // Cheap filter before parsing; most tags carry none of these words.
        guard ["hidden", "display", "visibility", "font-size", "sr-only", "visually", "screen-reader"]
                .contains(where: { lower.contains($0) }) else { return false }
        for match in attributePattern.matches(in: lower, range: NSRange(lower.startIndex..., in: lower)) {
            guard let nameRange = Range(match.range(at: 1), in: lower) else { continue }
            let value = (2...4).lazy.compactMap { Range(match.range(at: $0), in: lower) }.first.map { String(lower[$0]) } ?? ""
            switch lower[nameRange] {
            case "hidden":
                return true
            case "aria-hidden":
                if value.trimmingCharacters(in: .whitespaces) == "true" { return true }
            case "style":
                if hidesContent(style: value) { return true }
            case "class":
                if value.split(whereSeparator: { $0.isWhitespace }).contains(where: { hiddenClasses.contains(String($0)) }) {
                    return true
                }
            default:
                continue
            }
        }
        return false
    }

    private static func hidesContent(style: String) -> Bool {
        let compact = style.filter { !$0.isWhitespace }
        if compact.contains("display:none") || compact.contains("visibility:hidden") { return true }
        // font-size:0 hides text; font-size:0.9em does not.
        for declaration in compact.split(separator: ";") where declaration.hasPrefix("font-size:") {
            let value = declaration.dropFirst("font-size:".count).replacingOccurrences(of: "!important", with: "")
            if ["0", "0px", "0em", "0rem", "0pt", "0%"].contains(value) { return true }
        }
        return false
    }

    private static func hasEnoughContent(_ text: String, structured: Bool) -> Bool {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard text.count >= (structured ? 180 : 300), words.count >= (structured ? 25 : 45) else { return false }
        if structured { return true }
        let normalized = text.lowercased()
        let signals = ["responsibilities", "qualifications", "requirements", "experience", "skills", "benefits", "salary", "employment", "duties", "position", "this role", "apply"]
        return signals.filter { normalized.contains($0) }.count >= 2
    }

    private static func jobPostings(in object: Any, depth: Int = 0) -> [[String: Any]] {
        guard depth < 20 else { return [] }
        if let list = object as? [Any] {
            return list.flatMap { jobPostings(in: $0, depth: depth + 1) }
        }
        guard let dictionary = object as? [String: Any] else { return [] }
        let types = (dictionary["@type"] as? [String]) ?? [dictionary["@type"] as? String ?? ""]
        if types.contains(where: { $0 == "JobPosting" || $0.hasSuffix("/JobPosting") }) { return [dictionary] }
        return dictionary.values.flatMap { jobPostings(in: $0, depth: depth + 1) }
    }

    private static func captures(_ pattern: String, in source: String, group: Int) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return regex.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap {
            guard let range = Range($0.range(at: group), in: source) else { return nil }
            return String(source[range])
        }
    }

    private static func replace(_ pattern: String, in source: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return source }
        return regex.stringByReplacingMatches(in: source, range: NSRange(source.startIndex..., in: source), withTemplate: replacement)
    }
}


/// Destination rules for job imports: public unicast addresses only. Shared by
/// the check before connecting and the check of the address actually used.
nonisolated enum PublicNetworkAddress {
    /// `address` is in host byte order.
    static func isPublic(ipv4 address: UInt32) -> Bool {
        let a = (address >> 24) & 255
        let b = (address >> 16) & 255
        let c = (address >> 8) & 255
        let reserved = a == 0 || a == 10 || a == 127 || a >= 224
            || (a == 100 && (64...127).contains(b))
            || (a == 169 && b == 254)
            || (a == 172 && (16...31).contains(b))
            || (a == 192 && b == 168)
            || (a == 192 && b == 0 && (c == 0 || c == 2))
            || (a == 198 && (b == 18 || b == 19))
            || (a == 198 && b == 51 && c == 100)
            || (a == 203 && b == 0 && c == 113)
        return !reserved
    }

    /// `bytes` is the 16-byte address in network order.
    static func isPublic(ipv6 bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        // NAT64 (64:ff9b::/96, RFC 6052) and IPv4-mapped (::ffff:0:0/96)
        // addresses carry an IPv4 address that decides the result.
        let prefix = bytes[0..<12]
        if prefix.elementsEqual([0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0])
            || prefix.elementsEqual([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff]) {
            return isPublic(ipv4: bytes[12..<16].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        }
        let globalUnicast = bytes[0] & 0xe0 == 0x20
        let documentation = bytes[0...3].elementsEqual([0x20, 0x01, 0x0d, 0xb8])
        let transition = (bytes[0] == 0x20 && bytes[1] == 0x02)
            || bytes[0...3].elementsEqual([0x20, 0x01, 0x00, 0x00])
        return globalUnicast && !documentation && !transition
    }

    /// A textual IPv4 or IPv6 address. Anything else, including a zone ID, is not public.
    static func isPublic(_ address: String) -> Bool {
        var text = address.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        if let ipv4 = parseIPv4(text) { return isPublic(ipv4: ipv4) }
        if let ipv6 = parseIPv6(text) { return isPublic(ipv6: ipv6) }
        return false
    }

    /// Strict dotted quad; leading zeros are refused because some parsers read them as octal.
    static func parseIPv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard (1...3).contains(part.count),
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  part.count == 1 || part.first != "0",
                  let octet = UInt32(part), octet <= 255 else { return nil }
            value = value << 8 | octet
        }
        return value
    }

    static func parseIPv6(_ text: String) -> [UInt8]? {
        guard !text.isEmpty, !text.contains("%") else { return nil }
        func groups(_ part: String, allowIPv4: Bool) -> [UInt16]? {
            guard !part.isEmpty else { return [] }
            let pieces = part.split(separator: ":", omittingEmptySubsequences: false)
            var result: [UInt16] = []
            for (index, piece) in pieces.enumerated() {
                if allowIPv4, index == pieces.count - 1, piece.contains(".") {
                    guard let ipv4 = parseIPv4(String(piece)) else { return nil }
                    result += [UInt16(ipv4 >> 16), UInt16(ipv4 & 0xffff)]
                } else {
                    guard (1...4).contains(piece.count), piece.allSatisfy({ $0.isHexDigit }),
                          let value = UInt16(piece, radix: 16) else { return nil }
                    result.append(value)
                }
            }
            return result
        }
        let halves = text.components(separatedBy: "::")
        let all: [UInt16]
        switch halves.count {
        case 1:
            guard let full = groups(text, allowIPv4: true), full.count == 8 else { return nil }
            all = full
        case 2:
            guard let head = groups(halves[0], allowIPv4: false),
                  let tail = groups(halves[1], allowIPv4: true),
                  head.count + tail.count <= 7 else { return nil }
            all = head + Array(repeating: 0, count: 8 - head.count - tail.count) + tail
        default:
            return nil
        }
        return all.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xff)] }
    }
}
