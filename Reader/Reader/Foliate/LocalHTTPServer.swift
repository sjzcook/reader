import Foundation
import Network

/// 只监听回环地址的极简 HTTP/1.1 文件服务器。
///
/// 为什么需要它：foliate-js 用 `fetch` + `Range` 从 EPUB 里按需取字节。
/// WKWebView 对自定义 URL scheme 的 fetch/XHR 支持不可靠（拿不到 206 时会退化成整本下载，
/// OOM 就回来了），所以把资源和书都放在 127.0.0.1 的普通 HTTP 上，Range 语义有保证。
///
/// 安全边界：只绑定 loopback（绑定失败才退回默认绑定）、URL 带一次性 token、
/// 只读注册过的文件/目录、不实现任何写操作。
final class LocalHTTPServer {

    enum ServerError: LocalizedError {
        case failedToStart(String)

        var errorDescription: String? {
            switch self {
            case .failedToStart(let reason):
                return "本地渲染服务启动失败：\(reason)"
            }
        }
    }

    private struct Route {
        let url: URL
        let isDirectory: Bool
    }

    private struct Request {
        let method: String
        let path: String
        let range: String?
    }

    private struct ByteRange {
        let start: Int64
        let end: Int64
    }

    private final class ContinuationBox {
        private var continuation: CheckedContinuation<Void, Error>?

        init(_ continuation: CheckedContinuation<Void, Error>) {
            self.continuation = continuation
        }

        func resume(_ result: Result<Void, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            switch result {
            case .success: continuation.resume()
            case .failure(let error): continuation.resume(throwing: error)
            }
        }
    }

    let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

    private let queue = DispatchQueue(label: "com.sjzcook.modureader.http", qos: .userInitiated)
    private let lock = NSLock()
    private var routes: [String: Route] = [:]
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    // MARK: - 生命周期

    /// 启动服务。优先只绑定 127.0.0.1；`requiredLocalEndpoint` 不可用时退回默认绑定。
    func start() async throws {
        if listener != nil { return }
        do {
            try await startListener(loopback: true)
        } catch {
            DebugLog.error("回环绑定失败，改用默认绑定：\(error.localizedDescription)")
            stopListener()
            try await startListener(loopback: false)
        }
    }

    func stop() {
        stopListener()
        lock.lock()
        let all = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        for connection in all { connection.cancel() }
    }

    private func stopListener() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
    }

    private func startListener(loopback: Bool) async throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false
        if loopback {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        }

        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let box = ContinuationBox(continuation)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let rawPort = listener.port?.rawValue { self?.port = rawPort }
                    box.resume(.success(()))
                case .failed(let error):
                    box.resume(.failure(ServerError.failedToStart(error.localizedDescription)))
                case .cancelled:
                    box.resume(.failure(ServerError.failedToStart("listener 被取消")))
                default:
                    break
                }
            }
            listener.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 5) {
                box.resume(.failure(ServerError.failedToStart("启动超时")))
            }
        }
    }

    // MARK: - 路由

    func serveFile(at path: String, fileURL: URL) {
        lock.lock()
        routes[path] = Route(url: fileURL, isDirectory: false)
        lock.unlock()
    }

    func serveDirectory(at prefix: String, directory: URL) {
        let normalized = prefix.hasSuffix("/") ? prefix : prefix + "/"
        lock.lock()
        routes[normalized] = Route(url: directory, isDirectory: true)
        lock.unlock()
    }

    func removeRoute(at path: String) {
        lock.lock()
        routes.removeValue(forKey: path)
        lock.unlock()
    }

    private func resolve(_ path: String) -> (URL, String)? {
        lock.lock()
        let snapshot = routes
        lock.unlock()

        if let route = snapshot[path], !route.isDirectory, Self.isFile(route.url) {
            return (route.url, Self.contentType(for: route.url))
        }

        var best: (prefix: String, route: Route)?
        for (prefix, route) in snapshot where route.isDirectory && path.hasPrefix(prefix) {
            if best == nil || prefix.count > best!.prefix.count {
                best = (prefix, route)
            }
        }
        if let best {
            let relative = String(path.dropFirst(best.prefix.count))
            guard !relative.isEmpty, !relative.contains(".."), !relative.hasPrefix("/") else { return nil }
            let candidate = best.route.url.appendingPathComponent(relative)
            if Self.isFile(candidate) {
                return (candidate, Self.contentType(for: candidate))
            }
        }
        return nil
    }

    // MARK: - 连接与请求

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let connection else { return }
            switch state {
            case .failed, .cancelled:
                self?.forget(connection)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func forget(_ connection: NWConnection) {
        lock.lock()
        connections.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if let headerEnd = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let header = accumulated.subdata(in: 0..<headerEnd.lowerBound)
                self.handle(header, on: connection)
                return
            }
            if error != nil || isComplete || accumulated.count > 32 * 1024 {
                connection.cancel()
                return
            }
            self.receive(on: connection, buffer: accumulated)
        }
    }

    private func handle(_ data: Data, on connection: NWConnection) {
        guard let request = Self.parseRequest(data) else {
            respond(status: "400 Bad Request", body: "Bad Request", on: connection)
            return
        }
        guard let (fileURL, contentType) = resolve(request.path) else {
            respond(status: "404 Not Found", body: "Not Found", on: connection)
            return
        }
        let size = Self.fileSize(fileURL)
        guard size > 0 else {
            respond(status: "404 Not Found", body: "Not Found", on: connection)
            return
        }

        if request.method == "HEAD" {
            sendHead(status: "200 OK", contentType: contentType, length: size,
                     contentRange: nil, completes: true, on: connection)
            return
        }

        if let rangeHeader = request.range {
            guard let range = Self.parseRange(rangeHeader, size: size) else {
                sendHead(status: "416 Range Not Satisfiable", contentType: contentType, length: 0,
                         contentRange: "bytes */\(size)", completes: true, on: connection)
                return
            }
            sendHead(status: "206 Partial Content", contentType: contentType,
                     length: range.end - range.start + 1,
                     contentRange: "bytes \(range.start)-\(range.end)/\(size)",
                     completes: false, on: connection)
            stream(fileURL, range: range, on: connection)
            return
        }

        sendHead(status: "200 OK", contentType: contentType, length: size,
                 contentRange: nil, completes: false, on: connection)
        stream(fileURL, range: ByteRange(start: 0, end: size - 1), on: connection)
    }

    // MARK: - 响应

    private func respond(status: String, body: String, on connection: NWConnection) {
        let payload = Data(body.utf8)
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: text/plain; charset=utf-8\r\n"
        head += "Content-Length: \(payload.count)\r\n"
        head += "Connection: close\r\n\r\n"
        send(connection, Data(head.utf8))
        send(connection, payload)
        complete(connection)
    }

    private func sendHead(
        status: String,
        contentType: String,
        length: Int64,
        contentRange: String?,
        completes: Bool,
        on connection: NWConnection
    ) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(max(0, length))\r\n"
        head += "Accept-Ranges: bytes\r\n"
        if let contentRange { head += "Content-Range: \(contentRange)\r\n" }
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        send(connection, Data(head.utf8))
        if completes { complete(connection) }
    }

    private func stream(_ fileURL: URL, range: ByteRange, on connection: NWConnection) {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            connection.cancel()
            return
        }
        do {
            try handle.seek(toOffset: UInt64(range.start))
        } catch {
            try? handle.close()
            connection.cancel()
            return
        }

        var remaining = range.end - range.start + 1

        func pump() {
            guard remaining > 0 else {
                try? handle.close()
                complete(connection)
                return
            }
            let wanted = Int(min(remaining, 256 * 1024))
            let chunk = try? handle.read(upToCount: wanted)
            guard let chunk, !chunk.isEmpty else {
                try? handle.close()
                connection.cancel()
                return
            }
            remaining -= Int64(chunk.count)
            connection.send(content: chunk, completion: .contentProcessed { error in
                if error != nil {
                    try? handle.close()
                    connection.cancel()
                } else {
                    pump()
                }
            })
        }
        pump()
    }

    private func send(_ connection: NWConnection, _ data: Data) {
        guard !data.isEmpty else { return }
        connection.send(content: data, completion: .contentProcessed { error in
            if error != nil { connection.cancel() }
        })
    }

    private func complete(_ connection: NWConnection) {
        connection.send(content: nil, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - 解析工具

    private static func parseRequest(_ data: Data) -> Request? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        guard method == "GET" || method == "HEAD" else { return nil }

        var target = String(parts[1])
        if let queryIndex = target.firstIndex(of: "?") {
            target = String(target[..<queryIndex])
        }
        let path = target.removingPercentEncoding ?? target

        var range: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "range" {
                range = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return Request(method: method, path: path, range: range)
    }

    private static func parseRange(_ value: String, size: Int64) -> ByteRange? {
        guard value.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(value.dropFirst("bytes=".count)).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]), suffix > 0 else { return nil }
            return ByteRange(start: max(0, size - suffix), end: size - 1)
        }
        guard let start = Int64(parts[0]), start >= 0, start < size else { return nil }
        let requestedEnd = parts[1].isEmpty ? size - 1 : (Int64(parts[1]) ?? size - 1)
        let end = min(requestedEnd, size - 1)
        guard end >= start else { return nil }
        return ByteRange(start: start, end: end)
    }

    private static func fileSize(_ url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int64 else { return 0 }
        return size
    }

    private static func isFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        return exists && !isDirectory.boolValue
    }

    private static func contentType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "epub": return "application/epub+zip"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        default: return "application/octet-stream"
        }
    }
}
