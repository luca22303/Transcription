import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Minimal HTTP/1.1 server on BSD sockets (one thread per connection, keep-alive,
// streaming bodies). Only bound to the loopback interface; the web UI in the
// app's WKWebView is its only client.

private func sysClose(_ fd: Int32) {
    #if canImport(Darwin)
    _ = Darwin.close(fd)
    #else
    _ = Glibc.close(fd)
    #endif
}

private func sysShutdown(_ fd: Int32) {
    #if canImport(Darwin)
    _ = Darwin.shutdown(fd, SHUT_RDWR)
    #else
    _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
    #endif
}

private func sysSend(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Int {
    #if canImport(Darwin)
    return Darwin.send(fd, p, n, 0)
    #else
    return Glibc.send(fd, p, n, Int32(MSG_NOSIGNAL))
    #endif
}

private func sysRecv(_ fd: Int32, _ p: UnsafeMutableRawPointer, _ n: Int) -> Int {
    #if canImport(Darwin)
    return Darwin.recv(fd, p, n, 0)
    #else
    return Glibc.recv(fd, p, n, 0)
    #endif
}

private func makeSocket() -> Int32 {
    #if canImport(Darwin)
    return Darwin.socket(AF_INET, SOCK_STREAM, 0)
    #else
    return Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #endif
}

private func loopbackAddress(_ port: UInt16) -> sockaddr_in {
    var addr = sockaddr_in()
    #if canImport(Darwin)
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port.bigEndian)
    addr.sin_addr.s_addr = in_addr_t(UInt32(0x7F00_0001).bigEndian)  // 127.0.0.1
    return addr
}

private let statusText: [Int: String] = [
    200: "OK", 206: "Partial Content", 400: "Bad Request", 403: "Forbidden", 404: "Not Found",
    409: "Conflict", 413: "Payload Too Large", 416: "Range Not Satisfiable", 500: "Internal Server Error",
    501: "Not Implemented",
]

/// One client connection: buffered reading, writing, response helpers.
public final class HTTPConnection {
    let fd: Int32
    private var buffer = [UInt8]()
    private var start = 0
    /// Set to close the connection after the current request.
    public var closeAfterResponse = false

    init(fd: Int32) { self.fd = fd }

    private func fill() -> Bool {
        if start > 0 && start == buffer.count { buffer.removeAll(keepingCapacity: true); start = 0 }
        var chunk = [UInt8](repeating: 0, count: 65536)
        let n = chunk.withUnsafeMutableBytes { sysRecv(fd, $0.baseAddress!, $0.count) }
        if n <= 0 { return false }
        buffer.append(contentsOf: chunk[0..<n])
        return true
    }

    /// One line without CRLF, nil if the connection closed. Lines are limited to 16 KB.
    func readLine() -> String? {
        while true {
            if let nl = buffer[start...].firstIndex(of: 10) {
                var end = nl
                if end > start && buffer[end - 1] == 13 { end -= 1 }
                let line = String(decoding: buffer[start..<end], as: UTF8.self)
                start = nl + 1
                return line
            }
            if buffer.count - start > 16384 || !fill() { return nil }
        }
    }

    /// Up to `count` bytes (fewer only if the connection closed).
    func read(_ count: Int) -> Data {
        var out = Data()
        while out.count < count {
            if start >= buffer.count && !fill() { break }
            let n = min(count - out.count, buffer.count - start)
            out.append(contentsOf: buffer[start..<(start + n)])
            start += n
        }
        return out
    }

    /// Writes everything; false if the client went away.
    @discardableResult
    public func write(_ data: Data) -> Bool {
        if data.isEmpty { return true }
        return data.withUnsafeBytes { raw -> Bool in
            var sent = 0
            while sent < raw.count {
                let n = sysSend(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
    }

    @discardableResult
    public func sendHead(_ status: Int, _ headers: [(String, String)]) -> Bool {
        var head = "HTTP/1.1 \(status) \(statusText[status] ?? "OK")\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        if closeAfterResponse { head += "Connection: close\r\n" }
        head += "\r\n"
        return write(Data(head.utf8))
    }

    @discardableResult
    public func send(_ status: Int, _ headers: [(String, String)], _ body: Data) -> Bool {
        sendHead(status, headers + [("Content-Length", String(body.count))]) && write(body)
    }

    public func json(_ value: Any, status: Int = 200) {
        send(status, [("Content-Type", "application/json; charset=utf-8"), ("Cache-Control", "no-store")],
             JSON.data(value))
    }

    public func error(_ message: String, status: Int = 400) {
        json(["error": message], status: status)
    }
}

public final class HTTPRequest {
    public let method: String
    /// Path without the query, still percent-encoded.
    public let path: String
    public let query: [String: String]
    /// Header names in lower case.
    public let headers: [String: String]
    public let connection: HTTPConnection
    public let contentLength: Int
    private(set) var bodyRead = 0

    init(method: String, target: String, headers: [String: String], connection: HTTPConnection) {
        self.method = method
        self.headers = headers
        self.connection = connection
        contentLength = max(0, Int(headers["content-length"] ?? "") ?? 0)
        if let q = target.firstIndex(of: "?") {
            path = String(target[..<q])
            query = parseQuery(String(target[target.index(after: q)...]))
        } else {
            path = target
            query = [:]
        }
    }

    public func header(_ name: String) -> String? { headers[name.lowercased()] }

    /// The whole body (at most `limit` bytes are accepted).
    public func body(limit: Int = 50 << 20) -> Data? {
        if contentLength > limit { return nil }
        let data = connection.read(contentLength - bodyRead)
        bodyRead = contentLength
        return data
    }

    /// Streams the body into a file. Returns the number of bytes written.
    public func saveBody(to url: URL) throws -> Int {
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        while bodyRead < contentLength {
            let piece = connection.read(min(1 << 20, contentLength - bodyRead))
            if piece.isEmpty { break }
            try handle.write(contentsOf: piece)
            bodyRead += piece.count
        }
        return bodyRead
    }

    /// Reads and discards what's left of the body (keeps the connection usable).
    func drain() {
        while bodyRead < contentLength {
            let piece = connection.read(min(1 << 20, contentLength - bodyRead))
            if piece.isEmpty { break }
            bodyRead += piece.count
        }
    }
}

/// Python's parse_qs (last value wins): "+" is a space, %XX decoded.
func parseQuery(_ query: String) -> [String: String] {
    var out: [String: String] = [:]
    for pair in query.split(separator: "&") {
        let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        func decode(_ s: Substring) -> String {
            let plus = s.replacingOccurrences(of: "+", with: " ")
            return plus.removingPercentEncoding ?? plus
        }
        out[decode(kv[0])] = kv.count > 1 ? decode(kv[1]) : ""
    }
    return out
}

func percentDecode(_ s: String) -> String { s.removingPercentEncoding ?? s }

public final class HTTPServer {
    public typealias Handler = (HTTPRequest) -> Void

    public private(set) var port: UInt16 = 0
    private var listenFD: Int32 = -1
    private let handler: Handler
    private let lock = NSLock()

    /// Binds to 127.0.0.1:`port`, or any free port if that one is taken.
    public init(port: UInt16, handler: @escaping Handler) throws {
        self.handler = handler
        signal(SIGPIPE, SIG_IGN)  // a closed client connection must not kill the app
        try bind(preferred: port)
    }

    private func bind(preferred: UInt16) throws {
        for candidate in [preferred, 0] {
            let fd = makeSocket()
            if fd < 0 { continue }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = loopbackAddress(candidate)
            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    #if canImport(Darwin)
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                    #else
                    Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                    #endif
                }
            }
            if !ok || listen(fd, 64) != 0 { sysClose(fd); continue }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            port = UInt16(bigEndian: bound.sin_port)
            listenFD = fd
            return
        }
        throw VorlesungError.conflict("Der App-Server konnte nicht gestartet werden.")
    }

    public func start() {
        let fd = listenFD
        spawn("http-accept") { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    return  // listening socket closed
                }
                #if canImport(Darwin)
                var yes: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                #endif
                guard let self else { sysClose(client); return }
                spawn("http-conn") { self.serve(client) }
            }
        }
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        if listenFD >= 0 {
            sysShutdown(listenFD)
            sysClose(listenFD)
            listenFD = -1
        }
    }

    /// Restarts on the same port (iOS can invalidate listening sockets while
    /// the app is suspended). Returns true if it had to restart.
    public func restartIfNeeded() -> Bool {
        if isReachable() { return false }
        stop()
        guard (try? bind(preferred: port)) != nil else { return true }
        start()
        return true
    }

    /// True if a connection to the server can be opened.
    public func isReachable() -> Bool {
        let fd = makeSocket()
        if fd < 0 { return false }
        defer { sysClose(fd) }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = loopbackAddress(port)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    private func serve(_ fd: Int32) {
        let conn = HTTPConnection(fd: fd)
        defer { sysShutdown(fd); sysClose(fd) }
        while true {
            guard let requestLine = conn.readLine() else { return }
            if requestLine.isEmpty { continue }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else { return }
            var headers: [String: String] = [:]
            while let line = conn.readLine(), !line.isEmpty {
                if let colon = line.firstIndex(of: ":") {
                    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
            }
            let request = HTTPRequest(method: String(parts[0]), target: String(parts[1]), headers: headers, connection: conn)
            let version = parts.count > 2 ? String(parts[2]) : "HTTP/1.0"
            if headers["connection"]?.lowercased() == "close" || version == "HTTP/1.0" {
                conn.closeAfterResponse = true
            }
            handler(request)
            if conn.closeAfterResponse { return }
            if request.bodyRead < request.contentLength {
                if request.contentLength - request.bodyRead > 1 << 20 { return }
                request.drain()
            }
        }
    }
}
