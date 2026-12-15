import CryptoKit
import Foundation

/// A minimal read-only Postgres client over TCP: password or MD5 login, then one simple query whose first cell it returns.
struct PostgresReader: Sendable {
    var host = "127.0.0.1"
    var port: UInt16
    var user: String
    var password: String
    var database: String
    var timeout: TimeInterval = 5

    /// Runs `sql` in a read-only session and returns the first column of the first row.
    func firstCell(_ sql: String) throws -> String? {
        let socket = try Socket(host: host, port: port, timeout: timeout)
        defer { socket.close() }
        var startup = Data()
        startup.appendInt32(196_608)
        for (key, value) in [("user", user), ("database", database), ("default_transaction_read_only", "on"),
                             ("application_name", "Docket")] {
            startup.appendCString(key)
            startup.appendCString(value)
        }
        startup.append(0)
        try socket.send(Self.length(of: startup) + startup)

        var cell: String?
        var queried = false
        while true {
            let (type, body) = try socket.readMessage()
            switch type {
            case UInt8(ascii: "R"):
                try authenticate(code: body.int32(at: 0), body: body, socket: socket)
            case UInt8(ascii: "Z") where !queried:
                queried = true
                var query = Data()
                query.appendCString(sql)
                try socket.send(Self.message("Q", query))
            case UInt8(ascii: "Z"):
                try? socket.send(Self.message("X", Data()))
                return cell
            case UInt8(ascii: "D") where cell == nil && body.count >= 6:
                let length = body.int32(at: 2)
                if length >= 0 { cell = String(decoding: body.subdata(in: 6..<(6 + Int(length))), as: UTF8.self) }
            case UInt8(ascii: "E"):
                throw SourceError.message(Self.errorMessage(body))
            default:
                continue
            }
        }
    }

    private func authenticate(code: Int32, body: Data, socket: Socket) throws {
        var answer = Data()
        switch code {
        case 0:
            return
        case 3:
            answer.appendCString(password)
        case 5:
            let inner = Self.md5Hex(Data((password + user).utf8))
            answer.appendCString("md5" + Self.md5Hex(Data(inner.utf8) + body.subdata(in: 4..<8)))
        default:
            throw SourceError.message("Unsupported Postgres login method \(code)")
        }
        try socket.send(Self.message("p", answer))
    }

    static func message(_ type: Character, _ body: Data) -> Data {
        Data([type.asciiValue!]) + length(of: body) + body
    }

    static func length(of body: Data) -> Data {
        var data = Data()
        data.appendInt32(Int32(body.count + 4))
        return data
    }

    static func md5Hex(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func errorMessage(_ body: Data) -> String {
        for field in body.split(separator: 0) where field.first == UInt8(ascii: "M") {
            return String(decoding: field.dropFirst(), as: UTF8.self)
        }
        return "Postgres error"
    }
}

/// A blocking TCP socket with send and receive timeouts.
private final class Socket {
    private let fd: Int32

    init(host: String, port: UInt16, timeout: TimeInterval) throws {
        fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SourceError.message("Could not open a socket") }
        var limit = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &address.sin_addr)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else {
            Darwin.close(fd)
            throw SourceError.message("Could not connect to \(host):\(port)")
        }
    }

    func send(_ data: Data) throws {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + sent, data.count - sent, 0) }
            guard n > 0 else { throw SourceError.message("Postgres connection closed") }
            sent += n
        }
    }

    func read(_ count: Int) throws -> Data {
        var data = Data(count: count)
        var got = 0
        while got < count {
            let n = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, count - got, 0) }
            guard n > 0 else { throw SourceError.message("Postgres connection closed") }
            got += n
        }
        return data
    }

    func readMessage() throws -> (UInt8, Data) {
        let header = try read(5)
        return (header[0], try read(Int(header.int32(at: 1)) - 4))
    }

    func close() { Darwin.close(fd) }
}

private extension Data {
    mutating func appendInt32(_ value: Int32) { Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) } }
    mutating func appendCString(_ string: String) { append(contentsOf: Array(string.utf8) + [0]) }
    func int32(at offset: Int) -> Int32 {
        let start = startIndex + offset
        return self[start..<start + 4].reduce(0) { $0 << 8 | Int32($1) }
    }
}
