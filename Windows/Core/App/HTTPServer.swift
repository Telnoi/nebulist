// Nebulist for Windows — a minimal HTTP/1.1 server on 127.0.0.1 for the app's own window (one request per
// connection). Only the local machine can connect.
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

struct HTTPRequest {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String]
    var body: Data

    func json() -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    }
}

struct HTTPResponse {
    var status = 200
    var type = "application/json; charset=utf-8"
    var body = Data()
    var headers: [String: String] = [:]

    static func json(_ object: Any, status: Int = 200) -> HTTPResponse {
        let d = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        return HTTPResponse(status: status, body: d)
    }
    static func text(_ s: String, status: Int = 200, type: String = "text/plain; charset=utf-8") -> HTTPResponse {
        HTTPResponse(status: status, type: type, body: Data(s.utf8))
    }
    static let ok = HTTPResponse.json(["ok": true])
    static func error(_ message: String, status: Int = 400) -> HTTPResponse { .json(["error": message], status: status) }
}

final class HTTPServer {
    typealias Handler = (HTTPRequest) -> HTTPResponse

    #if os(Windows)
    typealias Socket = SOCKET
    static let invalid: Socket = Socket.max          // INVALID_SOCKET (~0)
    #else
    typealias Socket = Int32
    static let invalid: Socket = -1
    #endif

    private var listener: Socket = HTTPServer.invalid
    private let handler: Handler
    private(set) var port: UInt16 = 0

    init(handler: @escaping Handler) { self.handler = handler }

    /// Starts listening on 127.0.0.1 (port 0: any free port) and returns the port.
    func start(port wanted: UInt16 = 0) throws -> UInt16 {
        #if os(Windows)
        var wsa = WSADATA()
        guard WSAStartup(0x0202, &wsa) == 0 else { throw ServerError("WSAStartup failed") }
        let s = socket(AF_INET, SOCK_STREAM, 0)
        #elseif canImport(Glibc)
        signal(SIGPIPE, SIG_IGN)
        let s = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        signal(SIGPIPE, SIG_IGN)
        let s = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard s != HTTPServer.invalid else { throw ServerError("Cannot open a socket") }

        var addr = sockaddr_in()
        #if os(Windows)
        addr.sin_family = ADDRESS_FAMILY(AF_INET)
        addr.sin_addr.S_un.S_addr = UInt32(0x7F00_0001).bigEndian
        #else
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        #endif
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_port = wanted.bigEndian
        let size = MemoryLayout<sockaddr_in>.size
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, .init(size)) }
        }
        guard bound == 0 else { close(s); throw ServerError("Cannot use port \(wanted)") }
        guard listen(s, 64) == 0 else { close(s); throw ServerError("Cannot listen") }

        var got = sockaddr_in()
        #if os(Windows)
        var len = Int32(size)
        #else
        var len = socklen_t(size)
        #endif
        _ = withUnsafeMutablePointer(to: &got) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) }
        }
        port = UInt16(bigEndian: got.sin_port)
        listener = s

        let t = Thread { [weak self] in self?.acceptLoop() }
        t.name = "Nebulist server"
        t.start()
        return port
    }

    private func acceptLoop() {
        while true {
            let c = accept(listener, nil, nil)
            if c == HTTPServer.invalid { continue }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.serve(c) }
        }
    }

    private func serve(_ c: Socket) {
        defer { close(c) }
        guard let req = read(c) else { return }
        var res: HTTPResponse
        res = handler(req)
        write(c, res)
    }

    private func read(_ c: Socket) -> HTTPRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            let n = receive(c, &chunk)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            headerEnd = buffer.range(of: Data("\r\n\r\n".utf8))
            if buffer.count > 1 << 20 && headerEnd == nil { return nil }
        }
        guard let he = headerEnd,
              let head = String(data: buffer[buffer.startIndex..<he.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            if let i = l.firstIndex(of: ":") {
                headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        var body = Data(buffer[he.upperBound...])
        let length = Int(headers["content-length"] ?? "0") ?? 0
        while body.count < length {
            let n = receive(c, &chunk)
            if n <= 0 { break }
            body.append(contentsOf: chunk[0..<n])
        }
        let target = String(first[1])
        var path = target, query: [String: String] = [:]
        if let q = target.firstIndex(of: "?") {
            path = String(target[..<q])
            for pair in target[target.index(after: q)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                let k = kv[0].removingPercentEncoding ?? kv[0]
                let v = kv.count > 1 ? (kv[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? kv[1]) : ""
                query[k] = v
            }
        }
        return HTTPRequest(method: String(first[0]), path: path.removingPercentEncoding ?? path,
                           query: query, headers: headers, body: body)
    }

    private func write(_ c: Socket, _ r: HTTPResponse) {
        let reason = [200: "OK", 204: "No Content", 400: "Bad Request", 404: "Not Found", 409: "Conflict",
                      500: "Internal Server Error"][r.status] ?? "OK"
        var head = "HTTP/1.1 \(r.status) \(reason)\r\nContent-Type: \(r.type)\r\nContent-Length: \(r.body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n"
        for (k, v) in r.headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        sendAll(c, Data(head.utf8))
        sendAll(c, r.body)
    }

    private func sendAll(_ c: Socket, _ d: Data) {
        d.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < d.count {
                let n = transmit(c, base + off, d.count - off)
                if n <= 0 { return }
                off += n
            }
        }
    }

    // MARK: platform calls

    private func receive(_ c: Socket, _ buf: inout [UInt8]) -> Int {
        let cap = buf.count
        return buf.withUnsafeMutableBytes { p -> Int in
            #if os(Windows)
            return Int(recv(c, p.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(cap), 0))
            #else
            return recv(c, p.baseAddress!, cap, 0)
            #endif
        }
    }

    private func transmit(_ c: Socket, _ p: UnsafeRawPointer, _ n: Int) -> Int {
        #if os(Windows)
        return Int(send(c, p.assumingMemoryBound(to: CChar.self), Int32(min(n, 1 << 20)), 0))
        #elseif canImport(Glibc)
        return send(c, p, n, Int32(MSG_NOSIGNAL))
        #else
        return send(c, p, n, 0)
        #endif
    }

    private func close(_ s: Socket) {
        #if os(Windows)
        closesocket(s)
        #elseif canImport(Glibc)
        Glibc.close(s)
        #else
        Darwin.close(s)
        #endif
    }
}

struct ServerError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
