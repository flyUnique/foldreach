#if os(macOS)
import Darwin
import Foundation
import ReachCore
import ReachStorage

/// Each download owns one ephemeral session. The URLSession serial delegate
/// queue owns the byte count and file handle until the final callback.
private final class UpdateDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let endpoint: URL
    private let limit: Int
    private let file: FileHandle?
    private let result = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private var body = Data()
    private var received = 0
    private var valid = false

    init(endpoint: URL, limit: Int, file: FileHandle? = nil) {
        self.endpoint = endpoint
        self.limit = limit
        self.file = file
    }

    func receive() async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = file == nil ? 20 : 600
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: endpoint)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        session.dataTask(with: request).resume()
        for try await bytes in result.stream { return bytes }
        throw CancellationError()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let reply = response as? HTTPURLResponse, reply.statusCode == 200, reply.url == endpoint,
              (reply.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
              reply.expectedContentLength == -1 || (1...Int64(limit)).contains(reply.expectedContentLength) else {
            completionHandler(.cancel)
            return
        }
        valid = true
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            guard valid, data.count <= limit - received else { throw ReachError.invalid }
            if let file { try file.write(contentsOf: data) }
            else { body.append(data) }
            received += data.count
        } catch {
            valid = false
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do {
            try file?.synchronize()
            try file?.close()
            guard valid, error == nil, received > 0, file == nil || received == limit else {
                throw ReachError.unavailable
            }
            result.continuation.yield(body)
            result.continuation.finish()
        } catch {
            try? file?.close()
            result.continuation.finish(throwing: ReachError.unavailable)
        }
    }
}

/// Only a bundled trust pin can enable release checks. No automatic install,
/// executable launch or replacement of the currently running application.
actor MacUpdate {
    private let config: UpdateConfiguration
    private let installed: UpdateStamp
    private let store = DeviceStore()
    private var pending: VerifiedUpdate?
    private var busy = false

    init?(bundle: Bundle = .main) {
        guard let url = bundle.url(forResource: "update-config", withExtension: "json"),
              let data = try? Data(contentsOf: url), let config = try? UpdateConfiguration(json: data),
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let number = Int(build) else { return nil }
        installed = UpdateStamp(version: version, build: number, sha256: "")
        self.config = config
    }

    func check() async throws -> VerifiedUpdate? {
        guard !busy else { throw ReachError.unavailable }
        busy = true
        defer { busy = false }
        pending = nil
        let bytes = try await UpdateDownload(endpoint: config.feed, limit: VerifiedUpdate.feedLimit).receive()
        try Task.checkCancellation()
        let release = try VerifiedUpdate(envelope: bytes, configuration: config)
        let newer = try release.stamp.newer(than: installed, compareDigest: false)
        try await store.pinUpdate(release.stamp)
        if newer { pending = release }
        return pending
    }

    func download(_ release: VerifiedUpdate) async throws -> URL {
        guard !busy, release == pending else { throw ReachError.invalid }
        busy = true
        pending = nil
        defer { busy = false }
        try release.validateTime()
        try await store.pinUpdate(release.stamp)
        try Task.checkCancellation()
        let directory = URL.cachesDirectory.appending(path: "Foldreach-update-\(UUID().uuidString)", directoryHint: .isDirectory)
        let temporary = directory.appending(path: ".partial")
        let output = directory.appending(path: release.filename)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw ReachError.storage }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            _ = try await UpdateDownload(endpoint: release.packageURL, limit: release.size, file: handle).receive()
            try Task.checkCancellation()
            try release.validateFile(temporary)
            try release.validateTime()
            try await store.pinUpdate(release.stamp)
            try Task.checkCancellation()
            try files.moveItem(at: temporary, to: output)
            return output
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
    }
}
#endif
