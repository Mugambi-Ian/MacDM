import Darwin
import Foundation
import Synchronization

/// A web server on 127.0.0.1 that records what is posted to it and answers from a script.
final class LoopbackHook: Sendable {
    struct Request: Sendable {
        var head: String
        var body: Data
        var path: String { String(head.split(separator: " ").dropFirst().first ?? "") }
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }
    }

    private struct State {
        var statuses: [Int]
        var requests: [Request] = []
    }

    let port: UInt16
    private let listener: Int32
    private let state: Mutex<State>

    var requests: [Request] { state.withLock { $0.requests } }
    var address: String { "http://127.0.0.1:\(port)/hook?token=hook-s3cret" }

    /// `statuses` answer the requests in turn; after that every answer is 200.
    init(_ statuses: [Int] = []) throws {
        state = Mutex(State(statuses: statuses))
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        listener = descriptor
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 8) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound else { throw CocoaError(.featureUnsupported) }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [listener, weak self] in
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { return }
                guard let self else {
                    close(client)
                    return
                }
                self.serve(client)
            }
        }
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: data[..<end.lowerBound], as: UTF8.self)
                let length = head.split(separator: "\r\n").compactMap { line -> Int? in
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
                    return Int(parts[1].trimmingCharacters(in: .whitespaces))
                }.first ?? 0
                if data.distance(from: end.upperBound, to: data.endIndex) >= length {
                    let request = Request(head: head, body: Data(data[end.upperBound...]))
                    let status = state.withLock { state in
                        state.requests.append(request)
                        return state.statuses.isEmpty ? 200 : state.statuses.removeFirst()
                    }
                    let extra = status / 100 == 3 ? "Location: http://127.0.0.1:\(port)/elsewhere\r\n" : ""
                    let reply = "HTTP/1.1 \(status) X\r\n\(extra)Content-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = reply.withCString { write(client, $0, strlen($0)) }
                    return
                }
            }
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { return }
            data.append(contentsOf: buffer[0..<count])
        }
    }
}
