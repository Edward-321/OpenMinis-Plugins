import Combine
import CryptoKit
import Darwin
import Foundation

// A diagnostic protocol, NOT an authentication boundary. Legacy MinisOpenURL
// requests have no request ID and are deliberately never promoted to receipts.
struct MinisPreviewRequest: Codable, Equatable, Sendable {
    static let fixedTarget = "minis://shared/host-preview-receipts-20261129/fixture/index.html"
    static let digest = "227c4da4ce8e17aae27f1ce9a55e52602bcf21eb21bff0b153a00049004fc79b"
    let schema_version: Int
    let request_id: String
    let target: String
    let content_sha256: String

    var canonicalData: Data {
        Data("{\"content_sha256\":\"\(content_sha256)\",\"request_id\":\"\(request_id)\",\"schema_version\":1,\"target\":\"\(target)\"}".utf8)
    }

    static func decode(_ payload: String) -> Self? {
        guard payload.utf8.count <= 2048,
              let data = Data(base64Encoded: payload), data.count <= 1024,
              data.base64EncodedString() == payload,
              let request = try? JSONDecoder().decode(Self.self, from: data),
              request.schema_version == 1,
              UUID(uuidString: request.request_id)?.uuidString.lowercased() == request.request_id,
              request.target == Self.fixedTarget, request.content_sha256 == Self.digest,
              request.canonicalData == data else { return nil }
        // Canonical byte equality also rejects duplicate/extra JSON fields,
        // alternate field ordering, whitespace and escaped-path variants.
        return request
    }
}

enum MinisPreviewRequestMarker {
    static func extract(from text: String) -> (cleaned: String, payloads: [String]) {
        guard text.contains("MinisPreviewRequest="),
              let regex = try? NSRegularExpression(pattern: "\u{1B}\\]1337;MinisPreviewRequest=([^\u{07}\u{1B}]*)(?:\u{07}|\u{1B}\\\\)") else {
            return (text, [])
        }
        let ns = text as NSString
        let cleaned = NSMutableString()
        var payload: String?
        var matchCount = 0
        var cursor = 0
        while cursor < ns.length {
            let searchRange = NSRange(location: cursor, length: ns.length - cursor)
            guard let match = regex.firstMatch(in: text, options: [], range: searchRange) else { break }
            cleaned.append(ns.substring(with: NSRange(
                location: cursor, length: match.range.location - cursor
            )))
            if matchCount == 0 {
                let candidate = ns.substring(with: match.range(at: 1))
                if candidate.utf8.count <= 2048 { payload = candidate }
            }
            matchCount += 1
            cursor = match.range.location + match.range.length
        }
        cleaned.append(ns.substring(from: cursor))
        // A single command may request at most one preview. Strip every marker
        // but fail closed when output tries to fan out into multiple requests.
        let payloads: [String]
        if matchCount == 1, let payload {
            payloads = [payload]
        } else {
            payloads = []
        }
        return (cleaned as String, payloads)
    }
}

struct MinisPreviewReceipt: Encodable, Sendable {
    struct Event: Codable, Sendable {
        let status: String
        let recorded_at_utc: String
    }
    let schema_version = 1
    let request_id: String
    let target: String
    let content_sha256: String
    var status: String
    var events: [Event]
    let visual_verification = "NOT_VERIFIED"
    let retry_allowed = false
    let evidence_kind = "host_self_reported_not_authenticated"
    var error_code: String?

    init(request: MinisPreviewRequest, status: String, error: String? = nil) {
        request_id = request.request_id
        target = request.target
        content_sha256 = request.content_sha256
        self.status = status
        events = [Event(status: status, recorded_at_utc: ISO8601DateFormatter().string(from: Date()))]
        error_code = error
    }

    mutating func advance(to next: String, error: String? = nil) -> Bool {
        let allowed: [String: Set<String>] = [
            "accepted": ["presented", "rejected", "failed", "dismissed"],
            "presented": ["navigation_finished", "failed", "dismissed"]
        ]
        guard allowed[status]?.contains(next) == true else { return false }
        status = next
        events.append(Event(status: next, recorded_at_utc: ISO8601DateFormatter().string(from: Date())))
        error_code = error
        return true
    }
}

private enum PreviewReceiptError: Error, Sendable { case storage, source, capacity }

// Paths are fixed by the host, never provided by stdout. The private O_EXCL
// claim survives a restart and is not removed by dismissal or receipt failure.
// Same-UID mutation of the app/container/runtime is explicitly out of scope.
private struct MinisPreviewReceiptStore: @unchecked Sendable {
    let privateRoot: URL
    let sharedRoot: URL
    var mirrorRoot: URL { sharedRoot.appendingPathComponent("host-preview-receipts-20261129/receipts", isDirectory: true) }

    init() throws {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SharedContainerStore.appGroupID) else {
            throw PreviewReceiptError.storage
        }
        privateRoot = root.appendingPathComponent("MinisConfig/HostPreviewReceipts-v1", isDirectory: true)
        sharedRoot = root.appendingPathComponent("MinisFileProvider/shared", isDirectory: true)
        try Self.ensureDirectory(privateRoot)
        try Self.ensureDirectory(mirrorRoot)
    }

    static func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(url.path, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw PreviewReceiptError.storage }
    }

    static func writeAll(_ data: Data, descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw PreviewReceiptError.storage }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw PreviewReceiptError.storage }
                offset += count
            }
        }
        guard fsync(descriptor) == 0 else { throw PreviewReceiptError.storage }
    }

    static func syncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw PreviewReceiptError.storage }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw PreviewReceiptError.storage }
    }

    private static let maxClaims = 128

    func reserve(_ request: MinisPreviewRequest) throws {
        let claims = try FileManager.default.contentsOfDirectory(atPath: privateRoot.path)
            .filter { $0.hasSuffix(".claim") }
        guard claims.count < Self.maxClaims else { throw PreviewReceiptError.capacity }
        let path = privateRoot.appendingPathComponent(request.request_id + ".claim")
        let fd = open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw PreviewReceiptError.storage }
        defer { close(fd) }
        try Self.writeAll(request.canonicalData, descriptor: fd)
        try Self.syncDirectory(privateRoot)
        try Self.syncDirectory(privateRoot.deletingLastPathComponent())
    }

    static func atomicWrite(_ data: Data, to url: URL) throws -> Bool {
        let temporary = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString + ".tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw PreviewReceiptError.storage }
        defer { close(fd); try? FileManager.default.removeItem(at: temporary) }
        try writeAll(data, descriptor: fd)
        guard rename(temporary.path, url.path) == 0 else { throw PreviewReceiptError.storage }
        // rename has committed the current namespace entry. A directory-fsync
        // failure means crash durability is uncertain, not that the old JSON
        // remains authoritative in this process.
        do {
            try syncDirectory(url.deletingLastPathComponent())
            return true
        } catch {
            return false
        }
    }

    /// The app-group private file is the authoritative commit. The shared
    /// FileProvider copy is a best-effort read-only mirror for the CLI; a mirror
    /// failure must never roll back in-memory state or cause an older status to
    /// overwrite a newer private receipt on the next transition.
    func persist(_ receipt: MinisPreviewReceipt) throws -> Bool {
        let data = try JSONEncoder().encode(receipt)
        let privateDurable = try Self.atomicWrite(data, to: privateRoot.appendingPathComponent(receipt.request_id + ".json"))
        do {
            let mirrorDurable = try Self.atomicWrite(data, to: mirrorRoot.appendingPathComponent(receipt.request_id + ".json"))
            return privateDurable && mirrorDurable
        } catch {
            return false
        }
    }

    func verifiedHTML() throws -> String {
        let url = sharedRoot.appendingPathComponent("host-preview-receipts-20261129/fixture/index.html")
        guard url.resolvingSymlinksInPath().standardizedFileURL == url.standardizedFileURL else { throw PreviewReceiptError.source }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw PreviewReceiptError.source }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1, info.st_size <= 65536 else { throw PreviewReceiptError.source }
        var data = Data()
        while data.count <= 65536 {
            let chunk = try handle.read(upToCount: 65537 - data.count) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        guard data.count <= 65536,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == MinisPreviewRequest.digest,
              let html = String(data: data, encoding: .utf8) else { throw PreviewReceiptError.source }
        return html
    }
}

private enum PreparedPreview: Sendable {
    case accepted(store: MinisPreviewReceiptStore, receipt: MinisPreviewReceipt, html: String)
    case finished
}

struct MinisPreviewPresentation: Identifiable, Sendable {
    let request: MinisPreviewRequest
    let html: String
    let sessionID: String?
    var id: String { request.request_id }
}

@MainActor
final class MinisPreviewReceiptBroker: ObservableObject {
    static let shared = MinisPreviewReceiptBroker()
    @Published private(set) var pending: MinisPreviewPresentation?
    private var activeID: String?
    private var receipt: MinisPreviewReceipt?
    private var store: MinisPreviewReceiptStore?
    private var receiveInProgress = false
    private var persistenceInProgress = false
    private var receiveWindowStartedAt = Date()
    private var receivesInWindow = 0
    private var pendingSince: Date?
    private static let maxReceivesPerMinute = 4
    private static let pendingLifetime: TimeInterval = 120
    private init() {}

    private func permitReceive(now: Date = Date()) -> Bool {
        if now.timeIntervalSince(receiveWindowStartedAt) >= 60 {
            receiveWindowStartedAt = now
            receivesInWindow = 0
        }
        guard receivesInWindow < Self.maxReceivesPerMinute else { return false }
        receivesInWindow += 1
        return true
    }

    private func waitForIdle() async {
        while receiveInProgress || persistenceInProgress {
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func expirePendingIfNeeded(now: Date = Date()) async {
        guard let item = pending, let since = pendingSince,
              now.timeIntervalSince(since) >= Self.pendingLifetime else { return }
        guard await advance(item.id, to: "rejected", error: "host_request_expired") else { return }
        pending = nil
        pendingSince = nil
        receipt = nil
        store = nil
    }

    private func expirePending(_ id: String) async {
        guard pending?.id == id else { return }
        await expirePendingIfNeeded(now: Date().addingTimeInterval(Self.pendingLifetime))
    }

    func receive(_ payload: String, sessionID: String?) async {
        guard let request = MinisPreviewRequest.decode(payload),
              let sessionID, !sessionID.isEmpty, permitReceive() else { return }
        await waitForIdle()
        guard !Task.isCancelled else { return }
        receiveInProgress = true
        defer { receiveInProgress = false }
        await expirePendingIfNeeded()
        let wasBusy = pending != nil || activeID != nil
        let prepared = await Task.detached(priority: .utility) { () -> PreparedPreview? in
            do {
                let storage = try MinisPreviewReceiptStore()
                try storage.reserve(request)
                if wasBusy {
                    _ = try? storage.persist(MinisPreviewReceipt(
                        request: request, status: "rejected", error: "host_busy"
                    ))
                    return .finished
                }
                let html: String
                do {
                    html = try storage.verifiedHTML()
                } catch {
                    _ = try? storage.persist(MinisPreviewReceipt(
                        request: request, status: "rejected", error: "fixture_rejected"
                    ))
                    return .finished
                }
                let initial = MinisPreviewReceipt(request: request, status: "accepted")
                try storage.persist(initial)
                return .accepted(store: storage, receipt: initial, html: html)
            } catch {
                // Keep any O_EXCL claim. Never regenerate the ID or retry it.
                return nil
            }
        }.value
        guard case let .accepted(store: storage, receipt: initial, html: html)? = prepared else { return }
        store = storage
        receipt = initial
        pendingSince = Date()
        pending = MinisPreviewPresentation(request: request, html: html, sessionID: sessionID)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.pendingLifetime * 1_000_000_000))
            await self?.expirePending(request.request_id)
        }
    }

    // Atomically claimed by the matching, visible chat only. Other sessions
    // cannot consume a background chat's pending preview.
    func claim(_ id: String, sessionID: String?) async -> MinisPreviewPresentation? {
        await waitForIdle()
        guard !Task.isCancelled else { return nil }
        await expirePendingIfNeeded()
        await waitForIdle()
        guard !Task.isCancelled,
              let item = pending, item.id == id, item.sessionID == sessionID, activeID == nil else { return nil }
        activeID = id
        pendingSince = nil
        pending = nil
        return item
    }

    func rejectPending(_ id: String) async {
        await waitForIdle()
        guard !Task.isCancelled, pending?.id == id,
              await advance(id, to: "rejected", error: "host_ui_unavailable") else { return }
        pending = nil
        pendingSince = nil
        receipt = nil
        store = nil
    }

    func rejectClaimed(_ id: String) async {
        await waitForIdle()
        guard !Task.isCancelled, activeID == id else { return }
        _ = await advance(id, to: "rejected", error: "host_ui_unavailable")
        activeID = nil
        receipt = nil
        store = nil
    }

    @discardableResult
    func advance(_ id: String, to status: String, error: String? = nil) async -> Bool {
        guard !persistenceInProgress,
              var next = receipt, next.request_id == id,
              next.advance(to: status, error: error), let storage = store else { return false }
        let committed = next
        persistenceInProgress = true
        defer { persistenceInProgress = false }
        do {
            // Private rename is the in-process commit. Mirror/fsync problems
            // are reported by persist's Bool but never roll memory backwards.
            _ = try await Task.detached(priority: .utility) {
                try storage.persist(committed)
            }.value
            receipt = committed
            return true
        } catch {
            return false
        }
    }

    func dismissed(_ id: String) async {
        while persistenceInProgress, activeID == id {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard activeID == id else { return }
        _ = await advance(id, to: "dismissed") // A completed result is terminal.
        activeID = nil
        receipt = nil
        store = nil
    }
}
