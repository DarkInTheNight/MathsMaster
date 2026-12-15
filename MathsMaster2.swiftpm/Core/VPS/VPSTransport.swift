import Foundation

/// What a request carries. Files stream from disk (a 300 MB PDF never sits in memory).
enum VPSRequestBody: Sendable {
    case none
    case data(Data)
    case file(URL)
}

struct VPSResponse: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// The only thing `VPSClient` needs from the network. Tests and previews inject their own.
protocol VPSTransport: Sendable {
    func send(_ request: URLRequest, body: VPSRequestBody) async throws -> VPSResponse
    /// Uploads a file and reports (bytes sent, bytes in total) as it goes. Transports without progress just `send` it.
    func upload(_ request: URLRequest, file: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> VPSResponse
    /// For server-sent events: the status and headers, then raw lines as they arrive (blank lines kept).
    func stream(_ request: URLRequest) async throws -> (status: Int, headers: [String: String], lines: AsyncThrowingStream<String, Error>)
}

extension VPSTransport {
    func upload(_ request: URLRequest, file: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> VPSResponse {
        try await send(request, body: .file(file))
    }
}

/// Reports upload progress at most four times a second.
final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private var lastReport = Date.distantPast

    init(_ onProgress: @escaping @Sendable (Int64, Int64) -> Void) { self.onProgress = onProgress }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        let now = Date()
        if now.timeIntervalSince(lastReport) >= 0.25 || totalBytesSent >= totalBytesExpectedToSend {
            lastReport = now
            onProgress(totalBytesSent, totalBytesExpectedToSend)
        }
    }
}

/// `URLSession`-backed transport. Never touches the main actor; errors are thrown as raw `URLError`s
/// and mapped by `VPSClient`.
struct URLSessionTransport: VPSTransport {
    /// Shared transport reusing one ephemeral `URLSession` across clients (avoids leaking sessions during polling
    /// and lets connections reuse TLS/HTTP-2).
    static let shared = URLSessionTransport()

    let session: URLSession

    /// - Parameters: `protocolClasses` lets tests route traffic into a `URLProtocol` mock.
    init(configuration: URLSessionConfiguration? = nil, protocolClasses: [AnyClass]? = nil) {
        let config = configuration ?? {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 300      // idle time (also bounds waits for a slow reply); per-request timeouts may be shorter
            c.timeoutIntervalForResource = 6 * 3600
            c.waitsForConnectivity = false         // fail fast: the UI shows "not connected"
            c.httpCookieStorage = nil
            c.urlCache = nil
            return c
        }()
        if let protocolClasses { config.protocolClasses = protocolClasses }
        self.session = URLSession(configuration: config)
    }

    func send(_ request: URLRequest, body: VPSRequestBody) async throws -> VPSResponse {
        let result: (Data, URLResponse)
        switch body {
        case .none: result = try await session.data(for: request)
        case .data(let bytes): result = try await session.upload(for: request, from: bytes)
        case .file(let url): result = try await session.upload(for: request, fromFile: url)
        }
        let (data, response) = result
        guard let http = response as? HTTPURLResponse else { throw VPSError.badResponse("not an HTTP response") }
        return VPSResponse(status: http.statusCode, headers: Self.headers(http), body: data)
    }

    func upload(_ request: URLRequest, file: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> VPSResponse {
        let (data, response) = try await session.upload(for: request, fromFile: file, delegate: UploadProgressDelegate(progress))
        guard let http = response as? HTTPURLResponse else { throw VPSError.badResponse("not an HTTP response") }
        return VPSResponse(status: http.statusCode, headers: Self.headers(http), body: data)
    }

    func stream(_ request: URLRequest) async throws -> (status: Int, headers: [String: String], lines: AsyncThrowingStream<String, Error>) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw VPSError.badResponse("not an HTTP response") }
        let lines = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    var buffer = [UInt8]()
                    for try await byte in bytes {
                        if byte == 0x0A {
                            if buffer.last == 0x0D { buffer.removeLast() }
                            continuation.yield(String(decoding: buffer, as: UTF8.self))
                            buffer.removeAll(keepingCapacity: true)
                        } else {
                            buffer.append(byte)
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(String(decoding: buffer, as: UTF8.self)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (http.statusCode, Self.headers(http), lines)
    }

    private static func headers(_ http: HTTPURLResponse) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let key = key as? String, let value = value as? String { result[key] = value }
        }
        return result
    }
}

/// Parses `text/event-stream` lines into thread events (a blank line ends an event; `: ping` heartbeats are ignored).
struct SSEParser {
    private var event = ""
    private var data = [String]()

    /// Feeds one line; returns a finished event when the line is the blank separator.
    mutating func feed(_ line: String) -> (event: String, data: String)? {
        if line.isEmpty {
            defer { event = ""; data = [] }
            guard !event.isEmpty || !data.isEmpty else { return nil }
            return (event.isEmpty ? "message" : event, data.joined(separator: "\n"))
        }
        if line.hasPrefix(":") { return nil }
        let name: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            name = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            name = Substring(line)
            value = ""
        }
        switch name {
        case "event": event = String(value)
        case "data": data.append(String(value))
        default: break   // id: / retry: not needed
        }
        return nil
    }

    /// Maps an event of the thread-reply stream onto `VPSThreadEvent` (unknown events are skipped).
    static func threadEvent(name: String, data: String) -> VPSThreadEvent? {
        guard let json = try? JSONCoding.decode(JSONValue.self, from: Data(data.utf8)) else { return nil }
        switch name {
        case "run":
            guard let runId = json["runId"]?.stringValue else { return nil }
            return .run(runId: runId, threadId: json["threadId"]?.stringValue)
        case "status": return json["text"]?.stringValue.map { .status($0) }
        case "delta": return json["text"]?.stringValue.map { .delta($0) }
        case "done":
            guard let message = json["message"], let entry = try? message.decode(VPSThreadEntry.self) else { return nil }
            return .done(entry)
        case "error":
            return .error(code: json["code"]?.stringValue ?? "error", message: json["message"]?.stringValue ?? "")
        default: return nil
        }
    }
}
