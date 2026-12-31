import BullpenProtocol
import CryptoKit
import Foundation
import Security

/// A version of Bullpen that can be downloaded.
public struct Release: Hashable, Sendable {
    public var version: ReleaseVersion
    public var changes: [String]
    public var page: String
    var archive: URL
    var bytes: Int64
    /// SHA-256, if GitHub names it. The signature is what counts, and this only finds a broken download sooner.
    var digest: String?
}

/// Asks GitHub which releases there are. The question says nothing about this Mac or its owner.
public struct ReleaseFeed: Sendable {
    public struct Failure: Error, Hashable, Sendable, CustomStringConvertible {
        public var description: String
        /// GitHub never heard the question, so it may be asked again soon.
        public var wasOffline = false
    }

    private let folder: URL
    var load: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }

    /// Downloads what a release names into a new file, and says how much of it is there.
    var fetch: @Sendable (Release, URL, @escaping @Sendable (Double) -> Void) async throws -> Void = {
        try await Self.download($0, to: $1, progress: $2)
    }

    public init() {
        folder = Rehearsal.feed ?? URL(string: "https://api.github.com/repos/kdeggs/bullpen/releases")!
    }

    /// The newest one that is meant for everybody. `nil` if there is none yet.
    public func newest() async throws -> Release? { try await release("latest") }

    /// The one with this number, even if there is a newer one by now.
    public func release(_ version: ReleaseVersion) async throws -> Release? {
        try await release("tags/v\(version)")
    }

    private func release(_ name: String) async throws -> Release? {
        var request = Self.request(folder.appending(path: name), timeout: 8)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await load(request) } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            let wasOffline = (error as? URLError).map { Self.neverSent.contains($0.code) } ?? false
            throw Failure(
                description: "The update check failed: \(error.localizedDescription)", wasOffline: wasOffline)
        }
        switch (response as? HTTPURLResponse)?.statusCode ?? 200 {
        case 200: break
        case 404: return nil
        case 403, 429:
            throw Failure(description: "GitHub declined the update check. Try again in an hour")
        case let code: throw Failure(description: "GitHub answered with error \(code)")
        }
        return try Self.read(data)
    }

    /// Without these headers, macOS adds its own version and the languages of the owner.
    static func request(_ url: URL, timeout: Double) -> URLRequest {
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("Bullpen", forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        return request
    }
    /// After any other failure, GitHub may have heard the question.
    private static let neverSent: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed,
        .internationalRoamingOff,
    ]

    static func read(_ data: Data) throws -> Release {
        struct Answer: Decodable {
            struct Asset: Decodable {
                var name: String
                var size: Int64
                var browserDownloadUrl: String
                var digest: String?
            }
            var tagName: String
            var htmlUrl: String
            var body: String?
            var assets: [Asset]
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let answer = try? decoder.decode(Answer.self, from: data),
            let version = ReleaseVersion(answer.tagName)
        else { throw Failure(description: "GitHub's answer can't be read") }
        guard let asset = answer.assets.first(where: { $0.name == "Bullpen-\(version).zip" }),
            let archive = URL(string: asset.browserDownloadUrl), isAllowed(archive), asset.size > 0
        else { throw Failure(description: "Version \(version) has no download for this Mac") }
        return Release(
            version: version, changes: changes(in: answer.body ?? ""), page: answer.htmlUrl,
            archive: archive,
            bytes: asset.size,
            digest: asset.digest.flatMap {
                $0.hasPrefix("sha256:") ? String($0.dropFirst(7)).lowercased() : nil
            })
    }

    private static func isAllowed(_ url: URL) -> Bool {
        Rehearsal.feed != nil && url.isFileURL
            || url.scheme == "https" && url.host() == "github.com" && url.path().hasPrefix("/kdeggs/bullpen/")
    }

    /// The points of a release's text, as plain words. The page has the rest.
    static func changes(in text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("- ") || line.hasPrefix("* ") else { return nil }
            let plain = line.dropFirst(2)
                // A link keeps its words.
                .replacing(/\[([^\]]*)\]\([^)]*\)/) { $0.1 }
                .replacing("**", with: "").replacing("`", with: "")
            let clean = String(
                plain.unicodeScalars.filter { $0.properties.generalCategory != .control }.map(Character.init))
            return clean.isEmpty ? nil : String(clean.prefix(200))
        }.prefix(5).map(\.self)
    }

    /// Downloads a release into a new file.
    ///
    /// - Parameter progress: How much of it is there, from 0 to 1.
    private static func download(
        _ release: Release, to file: URL, progress: @escaping @Sendable (Double) -> Void
    )
        async throws
    {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = Self.request(release.archive, timeout: 60)
        let watcher = Watcher(bytes: release.bytes, progress)
        let (new, response): (URL, URLResponse)
        do {
            (new, response) = try await session.download(for: request, delegate: watcher)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Failure(
                description: "The download was interrupted: \(error.localizedDescription)", wasOffline: true)
        }
        defer { try? FileManager.default.removeItem(at: new) }
        guard (response as? HTTPURLResponse)?.statusCode ?? 200 == 200 else {
            throw Failure(description: "The download isn't there right now. Try again later")
        }
        let size = (try? new.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard Int64(size) == release.bytes else {
            throw Failure(description: "The download size doesn't match. Try again")
        }
        if let digest = release.digest {
            let data = try Data(contentsOf: new, options: .alwaysMapped)
            guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
                throw Failure(
                    description: "The download doesn't match its checksum, so nothing was installed")
            }
        }
        try FileManager.default.moveItem(at: new, to: file)
    }

    private final class Watcher: NSObject, URLSessionDownloadDelegate {
        private let bytes: Int64
        private let progress: @Sendable (Double) -> Void
        init(bytes: Int64, _ progress: @escaping @Sendable (Double) -> Void) {
            (self.bytes, self.progress) = (bytes, progress)
        }
        func urlSession(
            _: URLSession, downloadTask task: URLSessionDownloadTask, didFinishDownloadingTo _: URL
        ) {}
        func urlSession(
            _: URLSession, downloadTask task: URLSessionDownloadTask, didWriteData _: Int64,
            totalBytesWritten written: Int64, totalBytesExpectedToWrite _: Int64
        ) {
            // More than was announced can only be something else.
            if written > bytes { return task.cancel() }
            progress(Double(written) / Double(max(1, bytes)))
        }
    }
}

/// Lets a debug build update itself from releases that were made for a test. A release knows nothing of it.
public enum Rehearsal {
    #if DEBUG
        private static func value(_ name: String) -> String? { ProcessInfo.processInfo.environment[name] }
        /// The address in place of GitHub's.
        static var feed: URL? { value("BULLPEN_TEST_FEED").flatMap(URL.init(string:)) }
        /// What counts as signed by Bullpen's developer, in Apple's language for that.
        static var signer: String? { value("BULLPEN_TEST_SIGNER") }
        /// One program stands for every version in a test. Its signature says which one it is, as in `v0.2.0.x`.
        public static let version: String? = {
            guard feed != nil, let own = Bundle.main.executableURL else { return nil }
            var (code, facts): (SecStaticCode?, CFDictionary?)
            guard SecStaticCodeCreateWithPath(own as CFURL, [], &code) == errSecSuccess, let code,
                SecCodeCopySigningInformation(code, [], &facts) == errSecSuccess,
                let name = (facts as? [String: Any])?[kSecCodeInfoIdentifier as String] as? String,
                name.hasPrefix("v"), name.hasSuffix(".x")
            else { return nil }
            return ReleaseVersion(String(name.dropFirst().dropLast(2)))?.description
        }()
        /// What a service that is installed for a test has to know as well.
        static var variables: [String: String] {
            ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("BULLPEN_TEST_") }
        }
    #else
        static let feed: URL? = nil
        static let signer: String? = nil
        public static let version: String? = nil
        static let variables: [String: String] = [:]
    #endif
}
