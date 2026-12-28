import Foundation
import HappyClawCore
import HappyClawKit

extension DemoHub {
    func attachmentRoute(_ request: URLRequest, method: String, url: URL, parts: [String],
                         query: [String: String]) -> (Data, HTTPURLResponse)? {
        if method == "GET", parts.count == 6, parts.starts(with: ["api", "groups"]),
           parts[3] == "files", ["preview", "download"].contains(parts[4]) {
            let path = decodeBase64URLPath(parts[5])
            let agent = query["agentId"] ?? ""
            if let stored = lock.withLock({ state.workspaceBytes["\(parts[2])::\(agent)::\(path)"] }) {
                return conditionalBytes(request, url, stored.0, stored.1)
            }
            let result = handleFilesSubroute(method: method, jid: parts[2], tail: ["download", parts[5]],
                url: url, query: query, rawBody: nil)
            guard result.1.statusCode == 200 else { return result }
            return conditionalBytes(request, url, result.0, result.1.value(forHTTPHeaderField: "Content-Type"))
        }
        guard parts.starts(with: ["api", "attachments"]) else { return nil }
        if method == "GET", parts.count == 3 {
            guard let item = lock.withLock({ state.attachmentBytes[parts[2]] }) else {
                return jsonError(url, status: 404, message: "Unknown ref")
            }
            return conditionalBytes(request, url, item.0, item.1)
        }
        guard method == "POST", let bytes = request.httpBody else { return nil }
        guard bytes.count <= 16 * 1024 * 1024 else { return jsonError(url, status: 413, message: "Too large") }
        switch Array(parts.dropFirst(2)) {
        case ["upload"]:
            let name = request.value(forHTTPHeaderField: "X-Filename")?.removingPercentEncoding ?? "attachment"
            let mime = request.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
            return storeRef(url, name, mime, bytes)
        case ["chunk"]:
            guard let id = request.value(forHTTPHeaderField: "X-Upload-Id"),
                  id.range(of: "^[A-Za-z0-9_-]{8,64}$", options: .regularExpression) != nil,
                  let offset = request.value(forHTTPHeaderField: "X-Offset").flatMap(Int.init),
                  offset >= 0, !bytes.isEmpty else { return jsonError(url, status: 400, message: "Invalid chunk") }
            return lock.withLock {
                if offset == 0 { state.uploadChunks[id] = Data() }
                let size = state.uploadChunks[id]?.count ?? 0
                guard size == offset else { return conflict(url, size) }
                state.uploadChunks[id, default: Data()].append(bytes)
                return jsonOK(url, ["size": size + bytes.count])
            }
        case ["chunk", "finish"]:
            let body = decodeJSONBody(bytes)
            guard let id = body["uploadId"] as? String, let size = body["size"] as? Int,
                  let filename = body["filename"] as? String, let mime = body["mimeType"] as? String else {
                return jsonError(url, status: 400, message: "Invalid finish")
            }
            let (data, received) = lock.withLock { () -> (Data?, Int) in
                let count = state.uploadChunks[id]?.count ?? 0
                guard count == size else { return (nil, count) }
                return (state.uploadChunks.removeValue(forKey: id), count)
            }
            guard let data else { return conflict(url, received) }
            guard let jid = body["workspaceJid"] as? String else { return storeRef(url, filename, mime, data) }
            let folder = body["targetPath"] as? String ?? ""
            let agent = body["agentId"] as? String ?? ""
            let path = folder.isEmpty ? filename : "\(folder)/\(filename)"
            lock.withLock {
                state.workspaceBytes["\(jid)::\(agent)::\(path)"] = (data, mime)
                let key = agent.isEmpty ? "\(jid)::\(folder)" : "\(jid)::\(agent)::\(folder)"
                var files = state.filesByWorkspaceAndSubpath[key]
                    ?? state.filesByWorkspaceAndSubpath["\(jid)::\(folder)"]
                    ?? (folder.isEmpty ? HappyClawFixtures.files : [])
                files.removeAll { $0.path == path }
                files.append(WorkspaceFileEntry(name: filename, path: path, type: "file", size: size))
                state.filesByWorkspaceAndSubpath[key] = files
            }
            return jsonOK(url, ["file": ["name": filename, "path": path, "size": size]])
        default: return nil
        }
    }

    private func storeRef(_ url: URL, _ name: String, _ mime: String, _ data: Data) -> (Data, HTTPURLResponse) {
        let sha = FileETagDiskCache.digest(data)
        let ext = (name as NSString).pathExtension
        let ref = String(sha.prefix(16)) + "." + (ext.isEmpty ? "bin" : ext)
        lock.withLock { state.attachmentBytes[ref] = (data, mime) }
        return jsonOK(url, ["ref": ref, "sha256": sha, "name": name, "mimeType": mime,
                            "size": data.count, "url": "/api/attachments/" + ref])
    }

    private func conflict(_ url: URL, _ size: Int) -> (Data, HTTPURLResponse) {
        guard let response = HTTPURLResponse(url: url, statusCode: 409, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            return jsonError(url, status: 409, message: "Offset mismatch")
        }
        return (jsonOK(url, ["error": "Offset mismatch", "size": size]).0, response)
    }

    private func conditionalBytes(_ request: URLRequest, _ url: URL, _ data: Data,
                                  _ mime: String?) -> (Data, HTTPURLResponse) {
        let tag = "W/\"\(FileETagDiskCache.digest(data))\""
        let hit = request.value(forHTTPHeaderField: "If-None-Match")?.split(separator: ",").contains {
            let candidate = $0.trimmingCharacters(in: .whitespaces)
            return candidate == "*" || candidate == tag || candidate == tag.dropFirst(2)
        } ?? false
        let headers = ["ETag": tag, "Cache-Control": "private, no-cache",
                       "Content-Type": mime ?? "application/octet-stream", "Content-Length": String(data.count)]
        guard let response = HTTPURLResponse(url: url, statusCode: hit ? 304 : 200, httpVersion: nil, headerFields: headers) else {
            return jsonError(url, status: 500, message: "Invalid response")
        }
        return (hit ? Data() : data, response)
    }
}
