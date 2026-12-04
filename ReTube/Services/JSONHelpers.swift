import Foundation

typealias JSONDict = [String: Any]

enum JSON {
    static func parse(_ data: Data) -> JSONDict? {
        (try? JSONSerialization.jsonObject(with: data)) as? JSONDict
    }

    /// Follow a path of String keys / Int indexes.
    static func dig(_ obj: Any?, _ path: Any...) -> Any? {
        var cur = obj
        for p in path {
            if let k = p as? String { cur = (cur as? JSONDict)?[k] }
            else if let i = p as? Int {
                guard let arr = cur as? [Any], i >= 0, i < arr.count else { return nil }
                cur = arr[i]
            }
        }
        return cur
    }

    /// Collect every dictionary stored under `key`, anywhere in the tree.
    static func findAll(_ key: String, in obj: Any?) -> [JSONDict] {
        var out: [JSONDict] = []
        func walk(_ o: Any?) {
            if let d = o as? JSONDict {
                for (k, v) in d {
                    if k == key, let vd = v as? JSONDict { out.append(vd) }
                    walk(v)
                }
            } else if let a = o as? [Any] {
                for v in a { walk(v) }
            }
        }
        walk(obj)
        return out
    }

    static func findFirst(_ key: String, in obj: Any?) -> Any? {
        if let d = obj as? JSONDict {
            if let v = d[key] { return v }
            for v in d.values { if let r = findFirst(key, in: v) { return r } }
        } else if let a = obj as? [Any] {
            for v in a { if let r = findFirst(key, in: v) { return r } }
        }
        return nil
    }

    /// YouTube text objects come as {simpleText} or {runs:[{text}]} or {content}.
    static func text(_ obj: Any?) -> String? {
        guard let d = obj as? JSONDict else { return obj as? String }
        if let s = d["simpleText"] as? String { return s }
        if let s = d["content"] as? String { return s }
        if let runs = d["runs"] as? [JSONDict] {
            let joined = runs.compactMap { $0["text"] as? String }.joined()
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    static func int(_ obj: Any?) -> Int? {
        if let i = obj as? Int { return i }
        if let s = obj as? String { return Int(s) }
        if let d = obj as? Double { return Int(d) }
        return nil
    }

    static func int64(_ obj: Any?) -> Int64? {
        if let i = obj as? Int { return Int64(i) }
        if let s = obj as? String { return Int64(s) }
        return nil
    }

    static func bestThumbnail(_ obj: Any?) -> String? {
        guard let thumbs = JSON.dig(obj, "thumbnails") as? [JSONDict], let last = thumbs.last,
              var url = last["url"] as? String else { return nil }
        if url.hasPrefix("//") { url = "https:" + url }
        return url
    }
}

extension URLRequest {
    static func jsonPOST(_ url: URL, body: JSONDict, headers: [String: String] = [:]) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        r.timeoutInterval = 20
        return r
    }
}

enum HTTP {
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 25
        c.httpAdditionalHeaders = ["Accept-Language": "en-GB,en;q=0.9"]
        c.urlCache = URLCache(memoryCapacity: 30 << 20, diskCapacity: 200 << 20)
        return URLSession(configuration: c)
    }()

    static func data(_ req: URLRequest) async throws -> Data {
        let (data, resp) = try await session.data(for: req)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            throw ReTubeError.message("HTTP \(h.statusCode) from \(req.url?.host ?? "server")")
        }
        return data
    }

    static func json(_ req: URLRequest) async throws -> JSONDict {
        let d = try await data(req)
        guard let j = JSON.parse(d) else { throw ReTubeError.message("Unreadable response from \(req.url?.host ?? "server")") }
        return j
    }
}
