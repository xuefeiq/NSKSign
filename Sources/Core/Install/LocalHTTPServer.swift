import Foundation
import Network

/// 极简 HTTP/1.1 服务，只为了把签好的 IPA 喂给系统安装器。
///
/// iOS 的 itms-services 安装要求 manifest 与 ipa 都能被 HTTP 拉到，
/// 所以签完包后开一个监听在 127.0.0.1 的小服务，把链接丢给 Safari。
final class LocalHTTPServer: @unchecked Sendable {

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "wysign.http")
    private let lock = NSLock()
    private var routes: [String: () -> (String, Data)] = [:]
    private(set) var port: UInt16 = 0

    enum ServerError: LocalizedError {
        case startTimeout
        case badPort
        var errorDescription: String? {
            switch self {
            case .startTimeout: return "本地安装服务启动超时"
            case .badPort: return "本地安装服务端口异常"
            }
        }
    }

    /// 注册一个 GET 路由。handler 返回 (Content-Type, body)
    func route(_ path: String, handler: @escaping () -> (String, Data)) {
        lock.lock(); defer { lock.unlock() }
        var p = path
        if !p.hasPrefix("/") { p = "/" + p }
        routes[p] = handler
    }

    private func lookup(_ path: String) -> (() -> (String, Data))? {
        lock.lock(); defer { lock.unlock() }
        return routes[path]
    }

    /// 启动并同步等待端口就绪（不阻塞主线程轮询）
    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: .any)
        listener = l

        let ready = DispatchSemaphore(value: 0)

        l.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let p = l.port?.rawValue {
                    self?.port = p
                }
                ready.signal()
            case .failed, .cancelled:
                ready.signal()
            default:
                break
            }
        }

        l.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }

        l.start(queue: queue)

        if ready.wait(timeout: .now() + 5) == .timedOut {
            l.cancel()
            throw ServerError.startTimeout
        }
        guard port != 0 else { throw ServerError.badPort }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        lock.lock(); routes.removeAll(); lock.unlock()
        port = 0
    }

    // MARK: - 请求处理

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        readRequest(conn, buffer: Data())
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }

            var buf = buffer
            if let d = data { buf.append(d) }

            // 请求头结束标志
            if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(data: buf.subdata(in: 0..<range.lowerBound),
                                  encoding: .utf8) ?? ""
                let firstLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
                let parts = firstLine.split(separator: " ")
                let rawPath = parts.count >= 2 ? String(parts[1]) : "/"
                let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath
                self.respond(conn, path: path)
                return
            }

            if isComplete { conn.cancel(); return }
            if buf.count > 32 * 1024 { conn.cancel(); return }
            self.readRequest(conn, buffer: buf)
        }
    }

    private func respond(_ conn: NWConnection, path: String) {
        guard let handler = lookup(path) else {
            send(conn, status: "404 Not Found", contentType: "text/plain", body: Data("not found".utf8))
            return
        }
        let (ctype, body) = handler()
        send(conn, status: "200 OK", contentType: ctype, body: body)
    }

    private func send(_ conn: NWConnection, status: String, contentType: String, body: Data) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        head += "Accept-Ranges: none\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}
