import Foundation

/// Reads subscription exports: Google Takeout CSV, NewPipe JSON, OPML (FreeTube etc.)
/// or a ReTube backup.
enum SubscriptionImporter {
    enum Result {
        case channels([Channel])
        case backup(Data)
    }

    static func parse(data: Data, filename: String) throws -> Result {
        let lower = filename.lowercased()
        if let j = (try? JSONSerialization.jsonObject(with: data)) as? JSONDict {
            if j["settings"] != nil && j["subscriptions"] != nil && j["progress"] != nil {
                return .backup(data)
            }
            if let subs = j["subscriptions"] as? [JSONDict] {     // NewPipe
                let list = subs.compactMap { s -> Channel? in
                    guard let url = s["url"] as? String, let id = channelId(in: url) else { return nil }
                    return Channel(id: id, name: s["name"] as? String ?? id)
                }
                if !list.isEmpty { return .channels(list) }
            }
        }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ReTubeError.message("Couldn't read that file.")
        }
        if lower.hasSuffix(".opml") || lower.hasSuffix(".xml") || text.contains("<opml") {
            let list = parseOPML(text)
            if !list.isEmpty { return .channels(list) }
        }
        let list = parseCSV(text)
        if !list.isEmpty { return .channels(list) }
        throw ReTubeError.message("No YouTube channels found in \(filename). Use subscriptions.csv from Google Takeout, a NewPipe .json export, an .opml file or a ReTube backup.")
    }

    static func channelId(in s: String) -> String? {
        guard let r = s.range(of: #"UC[A-Za-z0-9_-]{22}"#, options: .regularExpression) else { return nil }
        return String(s[r])
    }

    /// Takeout: "Channel Id,Channel Url,Channel Title" — header may be translated, titles may be quoted.
    static func parseCSV(_ text: String) -> [Channel] {
        var out: [Channel] = []
        var seen = Set<String>()
        for line in text.components(separatedBy: .newlines) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let fields = csvFields(line)
            guard let idField = fields.first(where: { channelId(in: $0) != nil }), let id = channelId(in: idField),
                  seen.insert(id).inserted else { continue }
            let name = fields.last { channelId(in: $0) == nil && !$0.lowercased().hasPrefix("http") } ?? id
            out.append(Channel(id: id, name: name.trimmingCharacters(in: .whitespaces)))
        }
        return out
    }

    static func csvFields(_ line: String) -> [String] {
        var fields: [String] = []
        var cur = ""
        var inQuotes = false
        var chars = Array(line)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\"" {
                if inQuotes && i + 1 < chars.count && chars[i + 1] == "\"" { cur.append("\""); i += 1 }
                else { inQuotes.toggle() }
            } else if ch == "," && !inQuotes {
                fields.append(cur); cur = ""
            } else {
                cur.append(ch)
            }
            i += 1
        }
        fields.append(cur)
        chars.removeAll()
        return fields
    }

    static func parseOPML(_ text: String) -> [Channel] {
        var out: [Channel] = []
        var seen = Set<String>()
        let pattern = #"<outline[^>]*>"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: m.range)
            guard let id = channelId(in: tag), seen.insert(id).inserted else { continue }
            var name = id
            for attr in ["title", "text"] {
                if let r = tag.range(of: attr + #"="([^"]*)""#, options: .regularExpression) {
                    let v = tag[r].dropFirst(attr.count + 2).dropLast()
                    if !v.isEmpty { name = String(v); break }
                }
            }
            out.append(Channel(id: id, name: decodeEntities(name)))
        }
        return out
    }

    static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
    }
}
