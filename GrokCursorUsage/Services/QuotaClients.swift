import Foundation
import Observation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#endif
#if canImport(OSLog)
import os
#endif
#if canImport(Network)
@preconcurrency import Network
#endif
#if canImport(Security)
import Security
#endif
#if os(macOS) && canImport(AppKit)
import AppKit
#endif
#if os(macOS) && canImport(WebKit)
import WebKit
#endif

/// Runs a helper process and kills it if it does not exit. sqlite3 -readonly
/// can block forever without this. The Keychain is read with SecItem, not
/// the `security` command.
enum TimedProcess {
    static let defaultTimeout: TimeInterval = 2
    static let sqlite3URL = URL(fileURLWithPath: "/usr/bin/sqlite3")

    struct Outcome: Sendable, Equatable {
        var output: String?
        var timedOut: Bool
        var terminationStatus: Int32
    }

    static func run(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval = defaultTimeout,
        captureStandardError: Bool = false
    ) -> Outcome {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        do {
            try process.run()
        } catch {
            return Outcome(output: nil, timedOut: false, terminationStatus: -1)
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            forceStop(process)
            _ = exited.wait(timeout: .now() + 1)
            if process.isRunning {
                process.waitUntilExit()
            }
            return Outcome(output: nil, timedOut: true, terminationStatus: process.terminationStatus)
        }

        let output = pipeText(stdout, stderr, captureStandardError: captureStandardError)
        guard process.terminationStatus == 0 || captureStandardError else {
            return Outcome(output: nil, timedOut: false, terminationStatus: process.terminationStatus)
        }
        return Outcome(output: output, timedOut: false, terminationStatus: process.terminationStatus)
    }

    private static func pipeText(_ stdout: Pipe, _ stderr: Pipe, captureStandardError: Bool) -> String? {
        let out = text(stdout.fileHandleForReading.readDataToEndOfFile())
        guard captureStandardError else { return out }
        let err = text(stderr.fileHandleForReading.readDataToEndOfFile())
        let parts = [out, err].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func text(_ data: Data) -> String? {
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty == false) ? text : nil
    }

    private static func forceStop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(0.2)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard process.isRunning else { return }
        #if canImport(Darwin)
        kill(process.processIdentifier, SIGKILL)
        #endif
    }
}

/// Local Cursor `state.vscdb` reads. Never log values — they can be tokens.
enum CursorStateStore {
    /// The only Cursor auth key this app reads. `cursorAuth/refreshToken` is never
    /// read. A `cursor-safe-storage:v1:` value is decrypted with the Keychain
    /// password. A plaintext token does not touch the Keychain.
    static let accessTokenKey = "cursorAuth/accessToken"

    static func stateDatabase(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        let grokBuild = userHome.appendingPathComponent(
            "Library/Application Support/Grok Build/User/globalStorage/state.vscdb"
        )
        if FileManager.default.fileExists(atPath: grokBuild.path) {
            return grokBuild
        }
        return userHome.appendingPathComponent(
            "Library/Application Support/Cursor/User/globalStorage/state.vscdb"
        )
    }

    /// Grok Build / Cursor's electron state file, beside `state.vscdb`. Holds
    /// `telemetry.machineId` and `telemetry.macMachineId`. It is not the
    /// access token and it is not the Keychain.
    static func storageJSON(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        let grokBuild = userHome.appendingPathComponent(
            "Library/Application Support/Grok Build/User/globalStorage/storage.json"
        )
        if FileManager.default.fileExists(atPath: grokBuild.path) {
            return grokBuild
        }
        return userHome.appendingPathComponent(
            "Library/Application Support/Cursor/User/globalStorage/storage.json"
        )
    }

    static func cursorProductJSONFiles(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        [
            URL(fileURLWithPath: "/Applications/Grok Build.app/Contents/Resources/app/product.json"),
            userHome.appendingPathComponent(
                "Applications/Grok Build.app/Contents/Resources/app/product.json"
            ),
            URL(fileURLWithPath: "/Applications/Cursor.app/Contents/Resources/app/product.json"),
            userHome.appendingPathComponent(
                "Applications/Cursor.app/Contents/Resources/app/product.json"
            ),
        ]
    }

    static func modificationDate(of database: URL) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: database.path)
        return attributes?[.modificationDate] as? Date
    }

    static func string(
        forKey key: String,
        database: URL,
        timeout: TimeInterval = TimedProcess.defaultTimeout,
        executable: URL = TimedProcess.sqlite3URL
    ) -> String? {
        let escaped = key.replacingOccurrences(of: "'", with: "''")
        return query(
            sql: "SELECT value FROM ItemTable WHERE key='\(escaped)' LIMIT 1;",
            database: database,
            timeout: timeout,
            executable: executable
        )
    }

    /// `cursorAuth/accessToken` only. A hung read is `.timedOut`, not a missing token.
    static func readAccessToken(
        database: URL,
        timeout: TimeInterval = TimedProcess.defaultTimeout,
        executable: URL = TimedProcess.sqlite3URL
    ) -> CursorTokenRead {
        let escaped = accessTokenKey.replacingOccurrences(of: "'", with: "''")
        let read = readSQL(
            sql: "SELECT value FROM ItemTable WHERE key='\(escaped)' LIMIT 1;",
            database: database,
            timeout: timeout,
            executable: executable
        )
        if read.timedOut {
            return .timedOut
        }
        guard read.terminationStatus == 0, let output = read.output, !output.isEmpty else {
            return .missing
        }
        return .token(output)
    }

    /// `key` / `value` pairs. Values may be secrets — do not log them.
    static func rows(
        sql: String,
        database: URL,
        timeout: TimeInterval = TimedProcess.defaultTimeout,
        executable: URL = TimedProcess.sqlite3URL
    ) -> [(key: String, value: String)] {
        if let json = query(
            sql: sql,
            database: database,
            json: true,
            timeout: timeout,
            executable: executable
        ) {
            let parsed = parseJSONRows(json)
            if !parsed.isEmpty { return parsed }
        }
        guard let raw = query(
            sql: sql,
            database: database,
            json: false,
            timeout: timeout,
            executable: executable
        ) else { return [] }
        return parseJSONRows(raw)
    }

    static func parseJSONRows(_ output: String) -> [(key: String, value: String)] {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8)
        else { return [] }
        if let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            return rows.compactMap { row in
                guard let key = row["key"] as? String else { return nil }
                let value = stringValue(row["value"]) ?? ""
                return (key, value)
            }
        }
        return []
    }

    static func keys(
        sql: String,
        database: URL,
        timeout: TimeInterval = TimedProcess.defaultTimeout,
        executable: URL = TimedProcess.sqlite3URL
    ) -> [String] {
        rows(sql: sql, database: database, timeout: timeout, executable: executable)
            .map(\.key)
            .filter { !$0.isEmpty }
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        if let dict = value as? [String: Any],
           JSONSerialization.isValidJSONObject(dict),
           let data = try? JSONSerialization.data(withJSONObject: dict),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return nil
    }

    /// Never copy a multi-GB `state.vscdb`. Live URI reads are the normal path.
    static let maxCopyByteCount: UInt64 = 32 * 1024 * 1024

    static func shouldCopyDatabase(byteCount: UInt64) -> Bool {
        byteCount > 0 && byteCount <= maxCopyByteCount
    }

    static func shouldCopyDatabase(_ database: URL) -> Bool {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: database.path))?[.size] as? NSNumber else {
            return false
        }
        return shouldCopyDatabase(byteCount: size.uint64Value)
    }

    /// `file:<path>?mode=ro` so sqlite3 opens URI readonly without a 5GB copy.
    static func sqliteFileURI(database: URL, immutable: Bool) -> String {
        let encoded = database.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
            ?? database.path
        var uri = "file:\(encoded)?mode=ro"
        if immutable {
            uri += "&immutable=1"
        }
        return uri
    }

    private struct SQLiteRead {
        var output: String?
        var timedOut: Bool
        var terminationStatus: Int32
        /// True when the value came from a temporary copy. A non-zero status on
        /// that path can still carry output, matching the previous `query` behavior.
        var copied: Bool
    }

    static func query(
        sql: String,
        database: URL,
        json: Bool = false,
        timeout: TimeInterval = TimedProcess.defaultTimeout,
        executable: URL = TimedProcess.sqlite3URL
    ) -> String? {
        let read = readSQL(
            sql: sql,
            database: database,
            json: json,
            timeout: timeout,
            executable: executable
        )
        if read.timedOut { return nil }
        if read.terminationStatus != 0, !read.copied { return nil }
        return read.output
    }

    private static func readSQL(
        sql: String,
        database: URL,
        json: Bool = false,
        timeout: TimeInterval = TimedProcess.defaultTimeout,
        executable: URL = TimedProcess.sqlite3URL
    ) -> SQLiteRead {
        let live = sqliteOutput(
            database: database,
            sql: sql,
            json: json,
            timeout: timeout,
            executable: executable,
            filename: sqliteFileURI(database: database, immutable: false)
        )
        if !live.timedOut, live.terminationStatus == 0 {
            return SQLiteRead(
                output: live.output,
                timedOut: false,
                terminationStatus: 0,
                copied: false
            )
        }
        let frozen = sqliteOutput(
            database: database,
            sql: sql,
            json: json,
            timeout: timeout,
            executable: executable,
            filename: sqliteFileURI(database: database, immutable: true)
        )
        if !frozen.timedOut, frozen.terminationStatus == 0 {
            return SQLiteRead(
                output: frozen.output,
                timedOut: false,
                terminationStatus: 0,
                copied: false
            )
        }
        let timedOut = live.timedOut || frozen.timedOut
        guard shouldCopyDatabase(database),
              let copy = copyDatabaseForRead(database)
        else {
            return SQLiteRead(
                output: nil,
                timedOut: timedOut,
                terminationStatus: frozen.terminationStatus,
                copied: false
            )
        }
        defer { removeCopiedDatabase(copy) }
        let copied = sqliteOutput(
            database: copy,
            sql: sql,
            json: json,
            timeout: timeout,
            executable: executable,
            filename: copy.path
        )
        if copied.timedOut {
            return SQLiteRead(
                output: nil,
                timedOut: true,
                terminationStatus: copied.terminationStatus,
                copied: true
            )
        }
        return SQLiteRead(
            output: copied.output,
            timedOut: false,
            terminationStatus: copied.terminationStatus,
            copied: true
        )
    }

    static func sqliteOutput(
        database: URL,
        sql: String,
        json: Bool = false,
        timeout: TimeInterval = TimedProcess.defaultTimeout,
        executable: URL = TimedProcess.sqlite3URL,
        filename: String? = nil
    ) -> TimedProcess.Outcome {
        guard FileManager.default.fileExists(atPath: database.path) else {
            return TimedProcess.Outcome(output: nil, timedOut: false, terminationStatus: -1)
        }
        let busyMs = max(1, Int((timeout * 1000).rounded()))
        var arguments = ["-readonly", "-cmd", ".timeout \(busyMs)"]
        if json { arguments.append("-json") }
        arguments.append(contentsOf: [filename ?? database.path, sql])
        return TimedProcess.run(
            executable: executable,
            arguments: arguments,
            timeout: timeout
        )
    }

    private static func copyDatabaseForRead(_ database: URL) -> URL? {
        guard shouldCopyDatabase(database) else { return nil }
        let fm = FileManager.default
        let copy = fm.temporaryDirectory
            .appendingPathComponent("hotspot-cursor-state-\(UUID().uuidString).vscdb")
        try? fm.removeItem(at: copy)
        guard (try? fm.copyItem(at: database, to: copy)) != nil else { return nil }
        for suffix in ["-wal", "-shm"] {
            let source = URL(fileURLWithPath: database.path + suffix)
            let dest = URL(fileURLWithPath: copy.path + suffix)
            if fm.fileExists(atPath: source.path) {
                try? fm.copyItem(at: source, to: dest)
            }
        }
        return copy
    }

    private static func removeCopiedDatabase(_ copy: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: copy)
        try? fm.removeItem(at: URL(fileURLWithPath: copy.path + "-wal"))
        try? fm.removeItem(at: URL(fileURLWithPath: copy.path + "-shm"))
    }
}

/// One read of `cursorAuth/accessToken`. A timeout is not a missing key.
enum CursorTokenRead: Sendable, Equatable {
    case token(String)
    case missing
    case timedOut
    /// The user cancelled the Allow sheet, or macOS refused the Keychain prompt.
    case keychainDenied
    /// `Cursor Safe Storage` has neither `Cursor Key` nor the legacy `Cursor` account.
    case keychainMissing
    /// The Keychain item was read, but the envelope did not decrypt.
    case keychainLocked
}

/// Why a Cursor dashboard call did not return usage.
enum CursorDashboardResult: Sendable, Equatable {
    /// `state.vscdb` has no access token.
    case noToken
    /// JWT `exp` has passed, or Cursor returned 401/403. Opaque tokens have no
    /// `exp`, so a 401/403 is what marks them expired. The rejection is present
    /// when Cursor itself answered.
    case expired(CursorServerRejection?)
    case success(Data)
    /// Network failure, a non-auth HTTP status, or the refresh deadline.
    case failed(CursorServerRejection?)
    /// Reading `state.vscdb` timed out.
    case timedOut
    /// The Allow sheet was cancelled or macOS refused it.
    case keychainDenied
    /// Cursor's safe-storage Keychain item is not on this Mac.
    case keychainMissing
    /// The Keychain password did not decrypt the stored access token.
    case keychainLocked
}

enum CursorDecodedBody: Sendable, Equatable {
    case success(Data)
    case failure(String)
}

struct CursorHTTPResponse: Sendable, Equatable {
    var statusCode: Int
    var body: Data
    var contentType: String? = nil
    var contentEncoding: String? = nil
}

/// GetSandUsageStatus, classified so a missing Cursor sign-in is not treated
/// as "this account has no Grok Bot allowance".
enum SandUsageFetch: Sendable, Equatable {
    /// No `cursorAuth/accessToken` on this Mac.
    case noToken
    /// Cursor rejected the sign-in, or the JWT `exp` has passed.
    case expired(CursorServerRejection?)
    /// Signed in. The body is the GetSandUsageStatus payload.
    case payload(Data)
    /// The request failed, or the refresh deadline passed first.
    case failed(CursorServerRejection?)
    /// Reading Cursor's state database timed out.
    case timedOut
    /// The Allow sheet was cancelled or macOS refused it.
    case keychainDenied
    /// Cursor's safe-storage Keychain item is not on this Mac.
    case keychainMissing
    /// The Keychain password did not decrypt the stored access token.
    case keychainLocked

    static func from(_ result: CursorDashboardResult) -> SandUsageFetch {
        switch result {
        case .noToken:
            return .noToken
        case .expired(let rejection):
            return .expired(rejection)
        case .failed(let rejection):
            return .failed(rejection)
        case .timedOut:
            return .timedOut
        case .keychainDenied:
            return .keychainDenied
        case .keychainMissing:
            return .keychainMissing
        case .keychainLocked:
            return .keychainLocked
        case .success(let data):
            if CursorAccessToken.payloadRejectsSignIn(data) {
                return .expired(
                    CursorServerRejection(
                        statusCode: 200,
                        serverMessage: CursorDashboardAuth.serverMessage(from: data, token: "")
                    )
                )
            }
            return .payload(data)
        }
    }
}

enum CursorAccessToken {
    enum State: Equatable, Sendable {
        case missing
        case expired
        case present
    }

    static func state(of token: String?, now: Date = .now) -> State {
        guard let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            return .missing
        }
        if let expiry = jwtExpiry(token), expiry <= now {
            return .expired
        }
        return .present
    }

    /// `exp` from a JWT-shaped Cursor token. Opaque tokens return nil.
    static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - payload.count % 4) % 4
        payload += String(repeating: "=", count: padding)
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = QuotaParsing.number(from: json["exp"]),
              exp > 1_000_000_000
        else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// A 200 body that is an auth failure, not a usage payload.
    static func payloadRejectsSignIn(_ data: Data) -> Bool {
        let markers = [
            "unauthenticated",
            "unauthorized",
            "invalid token",
            "token expired",
            "expired token",
            "not authenticated",
        ]
        var texts: [String] = []
        if let root = QuotaParsing.jsonObject(from: data) {
            for key in ["error", "code", "message", "status"] {
                if let text = root[key] as? String { texts.append(text) }
            }
            if let error = root["error"] as? [String: Any] {
                for key in ["code", "message", "status"] {
                    if let text = error[key] as? String { texts.append(text) }
                }
            }
        } else if let text = String(data: data, encoding: .utf8) {
            texts.append(text)
        }
        let joined = texts.joined(separator: " ").lowercased()
        return markers.contains { joined.contains($0) }
    }
}

/// In-memory access token. `state.vscdb` is not read on every refresh.
/// Re-read when its modification time changes, and once after Cursor rejects
/// the token. A later 401 at that same modification time reuses the
/// confirmation read. A timed-out read is not cached.
actor CursorAccessTokenCache {
    private struct Entry {
        var mtime: Date?
        var read: CursorTokenRead
        /// True after a rejection re-read for this modification time.
        var confirmed: Bool
    }

    private struct Inflight {
        var id: UUID
        var mtime: Date?
        var force: Bool
        var task: Task<CursorTokenRead, Never>
    }

    private var entry: Entry?
    private var inflight: Inflight?
    private var generation = 0

    func read(
        mtime: Date?,
        force: Bool,
        load: @escaping @Sendable () async -> CursorTokenRead
    ) async -> CursorTokenRead {
        if !force, let entry, entry.mtime == mtime {
            return entry.read
        }
        if force, let entry, entry.confirmed, entry.mtime == mtime {
            return entry.read
        }
        if let inflight, inflight.mtime == mtime, inflight.force == force {
            return await inflight.task.value
        }
        generation += 1
        let ticket = generation
        let id = UUID()
        let task = Task { await load() }
        inflight = Inflight(id: id, mtime: mtime, force: force, task: task)
        let read = await task.value
        guard ticket == generation else { return read }
        if self.inflight?.id == id {
            self.inflight = nil
        }
        if case .timedOut = read {
            return read
        }
        entry = Entry(mtime: mtime, read: read, confirmed: force)
        return read
    }
}

/// Unified log for dashboard rejections. `log stream` filters on these.
enum CursorDashboardLog {
    static let subsystem = "com.grokcursorusage.app"
    static let category = "cursor-dashboard"

    #if canImport(OSLog)
    fileprivate static let logger = Logger(subsystem: subsystem, category: category)
    #endif
}

/// Unified log for grok CLI auth and grok.com billing. Same subsystem as the
/// dashboard log. `log stream` filters on the category. Tokens, cookies, and
/// auth-file contents are never written here.
enum GrokBillingLog {
    static let subsystem = CursorDashboardLog.subsystem
    static let category = "grok-billing"

    #if canImport(OSLog)
    private static let logger = Logger(subsystem: subsystem, category: category)
    #endif

    static func recordMissingAuthFile() {
        #if canImport(OSLog)
        logger.log(level: .error, "[grok-billing] grok CLI auth.json is missing")
        #endif
    }

    /// A grok.com billing response that is not usable. The body is not logged:
    /// a challenge page can echo the cookie.
    static func recordWebBillingRejection(statusCode: Int, htmlChallenge: Bool) {
        #if canImport(OSLog)
        if htmlChallenge {
            logger.log(
                level: .error,
                "[grok-billing] web billing HTTP \(statusCode, privacy: .public) HTML challenge"
            )
        } else {
            logger.log(
                level: .error,
                "[grok-billing] web billing HTTP \(statusCode, privacy: .public)"
            )
        }
        #endif
    }

    /// grok.com answers a rejected cookie with a challenge page.
    static func isHTMLChallenge(_ data: Data) -> Bool {
        data.starts(with: Data("<!".utf8)) || data.starts(with: Data("<html".utf8))
    }
}

/// Headers Cursor 3.27.6 attaches to every `DashboardService` call.
///
/// The running IDE sends these from `cursor-always-local`, not from the
/// workbench's startup channel. The backend transport is HTTP/1.1
/// (`useHttp2: false`) to `https://api2.cursor.sh`, with an empty protobuf
/// body (`Content-Type: application/proto`, `Content-Length: 0`) and
/// `User-Agent: connect-es/1.6.1`. `x-cursor-checksum` is still the time
/// cipher from `L8e`: `Math.floor(Date.now() / 1e6)`, JavaScript `>>`, then
/// the machine id. The machine id is sha256 of the IOPlatformUUID, and the
/// mac id is sha256 of the first eligible MAC. `storage.json` is only the
/// fallback. The refresh token is not read. A safe-storage access token is
/// decrypted with the Keychain password; a plaintext token is not.
enum CursorDashboardAuth {
    static let fallbackClientVersion = "3.27.6"
    /// `@connectrpc/connect` 1.6.1, the copy `cursor-always-local` actually sends.
    /// The workbench bundle's literal `CONNECT_ES_USER_AGENT` is only the startup channel.
    static let connectUserAgent = "connect-es/1.6.1"
    static let machineIDKey = "telemetry.machineId"
    static let macMachineIDKey = "telemetry.macMachineId"
    /// 32 random bytes, hex, stable for this process. Same role as `clientKey`.
    static let processClientKey: String = randomHex(32)

    struct Profile: Sendable, Equatable {
        var version: String
        var machineId: String?
        var macMachineId: String?
        var operatingSystem: String
        var architecture: String
        var timeZone: String?
        /// `os.totalmem()` as a decimal string. Omitted when unknown.
        var deviceMemory: String? = nil
    }

    static var currentArchitecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x64"
        #else
        "x64"
        #endif
    }

    /// Decimal byte count, matching `String(Math.round(os.totalmem()))` when it is 1–16 digits.
    static var currentDeviceMemory: String? {
        let bytes = ProcessInfo.processInfo.physicalMemory
        guard bytes > 0 else { return nil }
        let text = String(bytes)
        guard (1...16).contains(text.count), text.allSatisfy(\.isNumber) else { return nil }
        return text
    }

    static func profile(
        storageFile: URL,
        productFiles: [URL],
        operatingSystem: String = "darwin",
        architecture: String = currentArchitecture,
        timeZone: String? = TimeZone.current.identifier,
        fallbackVersion: String = fallbackClientVersion,
        deviceMemory: String? = currentDeviceMemory,
        liveMachineID: String? = nil,
        liveMacMachineID: String? = nil,
        resolveLiveIDs: Bool = true
    ) -> Profile {
        let stored = machineIDs(from: (try? Data(contentsOf: storageFile)) ?? Data())
        let machineId: String?
        let macMachineId: String?
        if resolveLiveIDs {
            machineId = liveMachineID ?? self.liveMachineID() ?? stored.machineId
            macMachineId = liveMacMachineID ?? self.liveMacMachineID() ?? stored.macMachineId
        } else {
            machineId = stored.machineId
            macMachineId = stored.macMachineId
        }
        return Profile(
            version: productFiles.lazy.compactMap { url in
                (try? Data(contentsOf: url)).flatMap(installedVersion(from:))
            }.first ?? fallbackVersion,
            machineId: machineId,
            macMachineId: macMachineId,
            operatingSystem: operatingSystem,
            architecture: architecture,
            timeZone: timeZone,
            deviceMemory: deviceMemory
        )
    }

    static func machineIDs(from data: Data) -> (machineId: String?, macMachineId: String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil)
        }
        return (text(root[machineIDKey]), text(root[macMachineIDKey]))
    }

    static func installedVersion(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return text(root["version"])
    }

    /// Same bytes as Cursor's `TR_` plus JavaScript `>>` on `Date.now()/1e6`.
    static func checksum(machineId: String, macMachineId: String?, at now: Date) -> String {
        let millis = Int64((now.timeIntervalSince1970 * 1000).rounded(.towardZero))
        let units = millis / 1_000_000
        var bytes = [40, 32, 24, 16, 8, 0].map { shift in
            UInt8(javaScriptRightShift(units, by: shift) & 0xFF)
        }
        var rolling = 165
        for index in bytes.indices {
            let mixed = ((Int(bytes[index]) ^ rolling) + (index % 256)) & 0xFF
            bytes[index] = UInt8(mixed)
            rolling = mixed
        }
        let encoded = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        if let macMachineId, !macMachineId.isEmpty {
            return encoded + machineId + "/" + macMachineId
        }
        return encoded + machineId
    }

    static func urlRequest(
        method: String,
        token: String,
        profile: Profile,
        now: Date = .now,
        requestID: String = UUID().uuidString,
        traceParent: String? = nil,
        clientKey: String? = nil
    ) -> URLRequest {
        let requestID = requestID.lowercased()
        var request = URLRequest(
            url: URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/\(method)")!
        )
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/proto", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(connectUserAgent, forHTTPHeaderField: "User-Agent")
        // connect-es joins the names with a comma and no space: gzip then br.
        request.setValue("gzip,br", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("0", forHTTPHeaderField: "Content-Length")
        request.setValue(profile.version, forHTTPHeaderField: "x-cursor-client-version")
        request.setValue("ide", forHTTPHeaderField: "x-cursor-client-type")
        request.setValue("editor", forHTTPHeaderField: "x-cursor-client-layout")
        request.setValue(profile.operatingSystem, forHTTPHeaderField: "x-cursor-client-os")
        request.setValue(profile.architecture, forHTTPHeaderField: "x-cursor-client-arch")
        request.setValue("desktop", forHTTPHeaderField: "x-cursor-client-device-type")
        if let memory = profile.deviceMemory, (1...16).contains(memory.count), memory.allSatisfy(\.isNumber) {
            request.setValue(memory, forHTTPHeaderField: "x-cursor-client-device-memory")
        }
        request.setValue("implicit-false", forHTTPHeaderField: "x-ghost-mode")
        request.setValue("false", forHTTPHeaderField: "x-new-onboarding-completed")
        request.setValue(clientKey ?? processClientKey, forHTTPHeaderField: "x-client-key")
        request.setValue(requestID, forHTTPHeaderField: "x-request-id")
        request.setValue("Root=\(requestID)", forHTTPHeaderField: "x-amzn-trace-id")
        request.setValue("true", forHTTPHeaderField: "x-cursor-streaming")
        request.setValue(traceParent ?? self.traceParent(), forHTTPHeaderField: "traceparent")
        // The IDE's cookie jar stores a path-scoped cookie and then asks for the
        // origin, so the Cookie header it sets is empty. Do not send a token prefix.
        request.setValue("", forHTTPHeaderField: "Cookie")
        if let timeZone = profile.timeZone, !timeZone.isEmpty {
            request.setValue(timeZone, forHTTPHeaderField: "x-cursor-timezone")
        }
        if let machineId = profile.machineId, !machineId.isEmpty {
            request.setValue(
                checksum(machineId: machineId, macMachineId: profile.macMachineId, at: now),
                forHTTPHeaderField: "x-cursor-checksum"
            )
        }
        request.httpBody = Data()
        request.timeoutInterval = 20
        return request
    }

    /// `00-<32 hex>-<16 hex>-00`. Flags stay `00` when there is no sampled span.
    static func traceParent(traceID: String? = nil, spanID: String? = nil) -> String {
        "00-\(traceID ?? randomHex(16))-\(spanID ?? randomHex(8))-00"
    }

    static func randomHex(_ byteCount: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<byteCount).map { _ in
            String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
        }.joined()
    }

    /// JavaScript `>>`: ToInt32, then an arithmetic shift of `count & 31`.
    private static func javaScriptRightShift(_ value: Int64, by count: Int) -> Int {
        let int32 = Int32(truncatingIfNeeded: value)
        let masked = count & 31
        if masked == 0 { return Int(int32) }
        return Int(int32 >> masked)
    }

    private static func text(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// First line after `IOPlatformUUID`, with `=`, quotes, and whitespace removed, then lowercased.
    /// Dashes in the UUID stay. This matches Cursor's `Let()` on darwin.
    static func platformUUID(from ioregText: String) -> String? {
        guard let marker = ioregText.range(of: "IOPlatformUUID") else { return nil }
        let line = ioregText[marker.upperBound...].split(
            separator: "\n",
            maxSplits: 1,
            omittingEmptySubsequences: false
        ).first ?? ""
        var cleaned = ""
        for character in line {
            if character == "=" || character == "\"" || character.isWhitespace { continue }
            cleaned.append(character)
        }
        let uuid = cleaned.lowercased()
        return uuid.isEmpty ? nil : uuid
    }

    /// Node `os.networkInterfaces()` order, lowercased, dashes turned into colons.
    /// Only `00:00:00:00:00:00`, `ff:ff:ff:ff:ff:ff`, and `ac:de:48:00:11:22` are skipped.
    static func firstEligibleMAC(_ addresses: [String]) -> String? {
        let blocked: Set<String> = [
            "00:00:00:00:00:00",
            "ff:ff:ff:ff:ff:ff",
            "ac:de:48:00:11:22",
        ]
        for raw in addresses {
            let mac = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "-", with: ":")
            if mac.isEmpty || blocked.contains(mac) { continue }
            return mac
        }
        return nil
    }

    static func sha256Hex(_ text: String) -> String {
        CursorSHA256.hex(Data(text.utf8))
    }

    /// sha256 of the cleaned IOPlatformUUID. Nil when `ioreg` does not answer.
    static func liveMachineID() -> String? {
        #if canImport(Darwin)
        let outcome = TimedProcess.run(
            executable: URL(fileURLWithPath: "/usr/sbin/ioreg"),
            arguments: ["-rd1", "-c", "IOPlatformExpertDevice"],
            timeout: 2
        )
        guard let output = outcome.output, let uuid = platformUUID(from: output) else { return nil }
        return sha256Hex(uuid)
        #else
        return nil
        #endif
    }

    /// sha256 of the first eligible MAC, in `getifaddrs` order.
    static func liveMacMachineID() -> String? {
        #if canImport(Darwin)
        guard let mac = firstEligibleMAC(localMACAddresses()) else { return nil }
        return sha256Hex(mac)
        #else
        return nil
        #endif
    }

    #if canImport(Darwin)
    static func localMACAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            if let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_LINK) {
                let dl = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_dl.self).pointee
                if dl.sdl_alen == 6 {
                    // sockaddr_dl: 8 bytes, then the interface name, then the address.
                    let raw = UnsafeRawPointer(sa).advanced(by: 8 + Int(dl.sdl_nlen))
                    let bytes = raw.assumingMemoryBound(to: UInt8.self)
                    let mac = (0..<6).map { String(format: "%02x", bytes[$0]) }.joined(separator: ":")
                    addresses.append(mac)
                }
            }
            cursor = current.pointee.ifa_next
        }
        return addresses
    }
    #endif

    static func serverMessage(from body: Data, token: String) -> String {
        let raw: String
        if let root = QuotaParsing.jsonObject(from: body) {
            if let text = connectErrorText(root) {
                raw = text
            } else if isUsagePayload(root) {
                // A 401 can still carry the previous planUsage body. That is not
                // Cursor's error text.
                return ""
            } else if let text = String(data: body, encoding: .utf8), !text.isEmpty, !looksBinary(text) {
                raw = text
            } else {
                return ""
            }
        } else if let text = String(data: body, encoding: .utf8), !text.isEmpty, !looksBinary(text) {
            raw = text
        } else {
            return ""
        }
        return clip(redact(raw, token: token), limit: 160)
    }

    static func loggedRejection(_ response: CursorHTTPResponse, token: String) -> CursorServerRejection {
        let rejection = CursorServerRejection(
            statusCode: response.statusCode,
            serverMessage: serverMessage(from: response.body, token: token)
        )
        recordRejection(rejection)
        return rejection
    }

    /// Status and server text that `recordRejection` sends to `os.Logger`.
    /// Bearer secrets and long `cursor-` values are replaced here. The token is not logged.
    static func unifiedLogFields(_ rejection: CursorServerRejection) -> (statusCode: Int, message: String) {
        (rejection.statusCode, redact(rejection.serverMessage, token: ""))
    }

    static func recordRejection(_ rejection: CursorServerRejection) {
        #if canImport(OSLog)
        let fields = unifiedLogFields(rejection)
        let status = fields.statusCode
        let message = fields.message
        // `.public` keeps `log stream` from replacing the status and the
        // redacted server text with `<private>`. The token is not in either value.
        CursorDashboardLog.logger.log(
            level: .error,
            "[cursor-dashboard] HTTP \(status, privacy: .public): \(message, privacy: .public)"
        )
        #endif
    }

    /// JSON the existing bar parsers already understand. An empty protobuf is `{}`.
    /// A JSON body is left alone. A protobuf body is decoded. Nil means the body was unreadable.
    static func usageJSON(method: String, body: Data) -> Data? {
        if body.isEmpty { return Data("{}".utf8) }
        if let text = String(data: body, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
                return body
            }
        }
        switch method {
        case "GetCurrentPeriodUsage":
            return periodUsageJSON(from: body)
        case "GetSandUsageStatus":
            return sandUsageJSON(from: body)
        default:
            return nil
        }
    }

    static func decodedBody(_ response: CursorHTTPResponse) -> CursorDecodedBody {
        let encoding = response.contentEncoding?.lowercased() ?? ""
        if encoding.contains("gzip") {
            guard let plain = gunzip(response.body) else {
                return .failure("Cursor's response was gzip and could not be read.")
            }
            return .success(plain)
        }
        if encoding.contains("br") {
            guard let plain = brotliDecode(response.body) else {
                return .failure("Cursor's response was brotli and could not be read.")
            }
            return .success(plain)
        }
        return .success(response.body)
    }

    static func http1Message(for request: URLRequest) -> Data {
        guard let url = request.url, let host = url.host else { return Data() }
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            path += "?\(query)"
        }
        var lines = ["\(request.httpMethod ?? "POST") \(path) HTTP/1.1", "Host: \(host)"]
        let preferred = [
            "Content-Type",
            "Connect-Protocol-Version",
            "User-Agent",
            "Accept-Encoding",
            "Content-Length",
            "Authorization",
            "x-cursor-checksum",
            "x-cursor-client-version",
            "x-cursor-client-type",
            "x-cursor-client-layout",
            "x-cursor-client-os",
            "x-cursor-client-arch",
            "x-cursor-client-device-type",
            "x-cursor-client-device-memory",
            "x-ghost-mode",
            "x-new-onboarding-completed",
            "x-client-key",
            "x-cursor-timezone",
            "x-request-id",
            "x-amzn-trace-id",
            "x-cursor-streaming",
            "traceparent",
        ]
        var seen = Set<String>()
        for name in preferred {
            guard let value = request.value(forHTTPHeaderField: name) else { continue }
            lines.append("\(name): \(value)")
            seen.insert(name.lowercased())
        }
        let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
        lines.append("Cookie: \(cookie)")
        seen.insert("cookie")
        let fields = request.allHTTPHeaderFields ?? [:]
        for name in fields.keys.sorted() {
            let key = name.lowercased()
            if seen.contains(key) || key == "cookie" { continue }
            if let value = request.value(forHTTPHeaderField: name) {
                lines.append("\(name): \(value)")
            }
        }
        if !seen.contains("content-length") {
            lines.append("Content-Length: \(request.httpBody?.count ?? 0)")
        }
        lines.append("Connection: close")
        var data = Data(lines.joined(separator: "\r\n").utf8)
        data.append(Data("\r\n\r\n".utf8))
        if let body = request.httpBody {
            data.append(body)
        }
        return data
    }

    static func http1MessageIsComplete(_ data: Data) -> Bool {
        guard let split = headerSplit(data) else { return false }
        let headers = headerFields(split.header)
        let rest = data[split.bodyStart...]
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            return decodeChunked(Data(rest)) != nil
        }
        if let lengthText = headers["content-length"], let length = Int(lengthText), length >= 0 {
            return rest.count >= length
        }
        return false
    }

    static func parseHTTP1(_ data: Data) -> CursorHTTPResponse? {
        guard let split = headerSplit(data) else { return nil }
        let lines = split.header.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let status = lines.first, status.hasPrefix("HTTP/1.") else { return nil }
        let parts = status.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]) else { return nil }
        let headers = headerFields(split.header)
        let rest = Data(data[split.bodyStart...])
        let body: Data
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            guard let decoded = decodeChunked(rest) else { return nil }
            body = decoded
        } else if let lengthText = headers["content-length"], let length = Int(lengthText), length >= 0 {
            guard rest.count >= length else { return nil }
            body = Data(rest.prefix(length))
        } else {
            body = rest
        }
        return CursorHTTPResponse(
            statusCode: code,
            body: body,
            contentType: headers["content-type"],
            contentEncoding: headers["content-encoding"]
        )
    }

    private static func periodUsageJSON(from data: Data) -> Data? {
        guard let root = protoFields(data) else { return nil }
        var object: [String: Any] = [:]
        if let start = protoInt64(protoFirst(root, 1)) {
            object["billingCycleStart"] = NSNumber(value: start)
        }
        if let end = protoInt64(protoFirst(root, 2)) {
            object["billingCycleEnd"] = NSNumber(value: end)
        }
        if let planBytes = protoFirst(root, 3)?.bytes, let plan = protoFields(planBytes) {
            var planObject: [String: Any] = [:]
            if let auto = protoFirst(plan, 12)?.doubleValue {
                planObject["autoPercentUsed"] = NSNumber(value: auto)
            }
            if let api = protoFirst(plan, 13)?.doubleValue {
                planObject["apiPercentUsed"] = NSNumber(value: api)
            }
            object["planUsage"] = planObject
        }
        if let message = protoString(protoFirst(root, 11)) {
            object["autoModelSelectedDisplayMessage"] = message
        }
        if let message = protoString(protoFirst(root, 12)) {
            object["namedModelSelectedDisplayMessage"] = message
        }
        return jsonData(object)
    }

    private static func sandUsageJSON(from data: Data) -> Data? {
        guard let root = protoFields(data) else { return nil }
        var object: [String: Any] = [:]
        if let start = timestampISO(protoFirst(root, 1)?.bytes) {
            object["currentPeriodStart"] = start
        }
        if let reset = timestampISO(protoFirst(root, 2)?.bytes) {
            object["nextResetTimestampUtc"] = reset
        }
        let limitZero = protoFirst(root, 4)?.varint == 1
        if let percent = protoFirst(root, 3)?.doubleValue {
            object["usagePercent"] = NSNumber(value: percent)
        } else if limitZero {
            object["usagePercent"] = NSNumber(value: 0)
        }
        if limitZero {
            object["enabled"] = NSNumber(value: false)
        }
        if let label = protoString(protoFirst(root, 15)) ?? protoString(protoFirst(root, 17)) {
            object["planName"] = label
        }
        return jsonData(object)
    }

    private struct ProtoField {
        var number: Int
        var varint: UInt64?
        var doubleValue: Double?
        var bytes: Data?
    }

    private static func protoFields(_ data: Data) -> [ProtoField]? {
        let bytes = [UInt8](data)
        var fields: [ProtoField] = []
        var index = 0
        while index < bytes.count {
            guard let key = readVarint(bytes, index: &index), key != 0 else { return nil }
            let field = Int(key >> 3)
            let wire = key & 0x07
            guard field > 0 else { return nil }
            switch wire {
            case 0:
                guard let value = readVarint(bytes, index: &index) else { return nil }
                fields.append(ProtoField(number: field, varint: value, doubleValue: nil, bytes: nil))
            case 1:
                guard index + 8 <= bytes.count else { return nil }
                let bits = bytes[index..<(index + 8)].enumerated().reduce(UInt64(0)) { partial, item in
                    partial | (UInt64(item.element) << (UInt64(item.offset) * 8))
                }
                index += 8
                fields.append(
                    ProtoField(
                        number: field,
                        varint: nil,
                        doubleValue: Double(bitPattern: bits),
                        bytes: nil
                    )
                )
            case 2:
                guard let length = readVarint(bytes, index: &index),
                      length <= UInt64(bytes.count - index)
                else { return nil }
                let end = index + Int(length)
                let payload = Data(bytes[index..<end])
                index = end
                fields.append(ProtoField(number: field, varint: nil, doubleValue: nil, bytes: payload))
            case 5:
                guard index + 4 <= bytes.count else { return nil }
                index += 4
            default:
                return nil
            }
        }
        return fields
    }

    private static func protoFirst(_ fields: [ProtoField], _ number: Int) -> ProtoField? {
        fields.first { $0.number == number }
    }

    private static func protoInt64(_ field: ProtoField?) -> Int64? {
        guard let value = field?.varint else { return nil }
        return Int64(bitPattern: value)
    }

    private static func protoString(_ field: ProtoField?) -> String? {
        guard let bytes = field?.bytes, let text = String(data: bytes, encoding: .utf8), !text.isEmpty else {
            return nil
        }
        return text
    }

    private static func timestampISO(_ data: Data?) -> String? {
        guard let data, let fields = protoFields(data), let seconds = protoInt64(protoFirst(fields, 1)), seconds > 0 else {
            return nil
        }
        let nanos = protoInt64(protoFirst(fields, 2)) ?? 0
        let date = Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanos) / 1_000_000_000)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = nanos > 0
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func readVarint(_ bytes: [UInt8], index: inout Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        var read = 0
        while index < bytes.count, read < 10 {
            let byte = bytes[index]
            index += 1
            read += 1
            if shift == 63, byte > 1 { return nil }
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }

    private static func jsonData(_ object: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        return try? JSONSerialization.data(withJSONObject: object)
    }

    /// GetCurrentPeriodUsage / GetSandUsageStatus success JSON, not a Connect error.
    private static func isUsagePayload(_ root: [String: Any]) -> Bool {
        if root["planUsage"] != nil { return true }
        if root["billingCycleStart"] != nil || root["billingCycleEnd"] != nil { return true }
        if root["autoPercentUsed"] != nil || root["apiPercentUsed"] != nil { return true }
        if root["usagePercent"] != nil { return true }
        if root["currentPeriodStart"] != nil || root["nextResetTimestampUtc"] != nil { return true }
        return false
    }

    private static func connectErrorText(_ root: [String: Any]) -> String? {
        var code: String?
        var message: String?
        func take(_ dict: [String: Any]) {
            if code == nil, let value = dict["code"] as? String, !value.isEmpty { code = value }
            if message == nil, let value = dict["message"] as? String, !value.isEmpty { message = value }
            if message == nil, let value = dict["error"] as? String, !value.isEmpty { message = value }
        }
        take(root)
        if let nested = root["error"] as? [String: Any] { take(nested) }
        switch (code, message) {
        case let (code?, message?) where code != message:
            return "\(code): \(message)"
        case let (_, message?):
            return message
        case let (code?, nil):
            return code
        default:
            return nil
        }
    }

    private static func redact(_ text: String, token: String) -> String {
        var output = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        if token.count >= 8 {
            output = output.replacingOccurrences(of: token, with: "[redacted]")
        }
        output = redactBearer(output)
        output = redactCursorPrefixed(output)
        return output
    }

    private static func redactBearer(_ text: String) -> String {
        var result = ""
        var index = text.startIndex
        let needle = "Bearer "
        while index < text.endIndex {
            if text[index...].hasPrefix(needle) {
                let secretStart = text.index(index, offsetBy: needle.count)
                var cursor = secretStart
                while cursor < text.endIndex, !text[cursor].isWhitespace {
                    cursor = text.index(after: cursor)
                }
                if text[secretStart..<cursor].count >= 8 {
                    result += "Bearer [redacted]"
                    index = cursor
                    continue
                }
            }
            result.append(text[index])
            index = text.index(after: index)
        }
        return result
    }

    private static func redactCursorPrefixed(_ text: String) -> String {
        var result = ""
        var index = text.startIndex
        let needle = "cursor-"
        while index < text.endIndex {
            if text[index...].hasPrefix(needle) {
                var cursor = text.index(index, offsetBy: needle.count)
                var extra = 0
                while cursor < text.endIndex {
                    let character = text[cursor]
                    let allowed = character.isLetter || character.isNumber || character == "_" || character == "-"
                    if !allowed { break }
                    extra += 1
                    cursor = text.index(after: cursor)
                }
                if extra >= 12 {
                    result += "[redacted]"
                    index = cursor
                    continue
                }
            }
            result.append(text[index])
            index = text.index(after: index)
        }
        return result
    }

    private static func looksBinary(_ text: String) -> Bool {
        let controls = text.unicodeScalars.filter { scalar in
            scalar.value < 32 && scalar.value != 9 && scalar.value != 10 && scalar.value != 13
        }
        return !controls.isEmpty
    }

    private static func clip(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit - 3)) + "..."
    }

    private static func gunzip(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        return inflate(data, executable: "/usr/bin/gzip", arguments: ["-dc"])
    }

    private static func brotliDecode(_ data: Data) -> Data? {
        let candidates = ["/usr/bin/brotli", "/opt/homebrew/bin/brotli", "/usr/local/bin/brotli"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            if let decoded = inflate(data, executable: path, arguments: ["-d", "-c"]) {
                return decoded
            }
        }
        return nil
    }

    private static func inflate(_ data: Data, executable: String, arguments: [String]) -> Data? {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            return nil
        }
        stdin.fileHandleForWriting.write(data)
        try? stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        _ = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return output
    }

    private static func headerSplit(_ data: Data) -> (header: String, bodyStart: Data.Index)? {
        let marker = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: marker),
              let header = String(data: data[..<range.lowerBound], encoding: .isoLatin1)
        else { return nil }
        return (header, range.upperBound)
    }

    private static func headerFields(_ header: String) -> [String: String] {
        var fields: [String: String] = [:]
        for line in header.split(separator: "\r\n", omittingEmptySubsequences: false).dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                fields[name] = String(value)
            }
        }
        return fields
    }

    private static func decodeChunked(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        var index = 0
        var body = Data()
        while index < bytes.count {
            guard let lineEnd = crlf(bytes, from: index) else { return nil }
            let line = String(bytes: bytes[index..<lineEnd], encoding: .ascii) ?? ""
            let sizeText = line.split(separator: ";").first.map(String.init) ?? ""
            guard let size = Int(sizeText, radix: 16), size >= 0 else { return nil }
            index = lineEnd + 2
            if size == 0 { return body }
            guard index + size + 2 <= bytes.count else { return nil }
            body.append(contentsOf: bytes[index..<(index + size)])
            index += size
            guard bytes[index] == 13, bytes[index + 1] == 10 else { return nil }
            index += 2
        }
        return nil
    }

    private static func crlf(_ bytes: [UInt8], from index: Int) -> Int? {
        var cursor = index
        while cursor + 1 < bytes.count {
            if bytes[cursor] == 13, bytes[cursor + 1] == 10 { return cursor }
            cursor += 1
        }
        return nil
    }

}

/// SHA-256 of the IOPlatformUUID and the MAC address. Cursor stores those digests as hex.
enum CursorSHA256 {
    static func hex(_ data: Data) -> String {
        digest(data).map { String(format: "%02x", $0) }.joined()
    }

    static func digest(_ message: Data) -> [UInt8] {
        var hash: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ]
        let table: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
        ]
        var bytes = [UInt8](message)
        let bitLength = UInt64(bytes.count) &* 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLength >> UInt64(shift)) & 0xff))
        }
        for offset in stride(from: 0, to: bytes.count, by: 64) {
            var words = [UInt32](repeating: 0, count: 64)
            for index in 0..<16 {
                let start = offset + index * 4
                words[index] = (UInt32(bytes[start]) << 24)
                    | (UInt32(bytes[start + 1]) << 16)
                    | (UInt32(bytes[start + 2]) << 8)
                    | UInt32(bytes[start + 3])
            }
            for index in 16..<64 {
                let s0 = rotate(words[index - 15], 7) ^ rotate(words[index - 15], 18) ^ (words[index - 15] >> 3)
                let s1 = rotate(words[index - 2], 17) ^ rotate(words[index - 2], 19) ^ (words[index - 2] >> 10)
                words[index] = words[index - 16] &+ s0 &+ words[index - 7] &+ s1
            }
            var a = hash[0], b = hash[1], c = hash[2], d = hash[3]
            var e = hash[4], f = hash[5], g = hash[6], h = hash[7]
            for index in 0..<64 {
                let s1 = rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)
                let choose = (e & f) ^ (~e & g)
                let temp1 = h &+ s1 &+ choose &+ table[index] &+ words[index]
                let s0 = rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ majority
                h = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }
            hash[0] = hash[0] &+ a
            hash[1] = hash[1] &+ b
            hash[2] = hash[2] &+ c
            hash[3] = hash[3] &+ d
            hash[4] = hash[4] &+ e
            hash[5] = hash[5] &+ f
            hash[6] = hash[6] &+ g
            hash[7] = hash[7] &+ h
        }
        var out: [UInt8] = []
        out.reserveCapacity(32)
        for word in hash {
            out.append(UInt8((word >> 24) & 0xff))
            out.append(UInt8((word >> 16) & 0xff))
            out.append(UInt8((word >> 8) & 0xff))
            out.append(UInt8(word & 0xff))
        }
        return out
    }

    private static func rotate(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value >> count) | (value << (32 - count))
    }
}

enum CursorQuotaClient {
    /// Shared by period usage and Grok Bot so one refresh reads the database once.
    private static let tokenCache = CursorAccessTokenCache()

    static func fetchPeriodUsage() async -> CursorDashboardResult {
        await fetchDashboard(method: "GetCurrentPeriodUsage", cache: tokenCache)
    }

    static func fetchSandUsage() async -> SandUsageFetch {
        SandUsageFetch.from(
            await fetchDashboard(method: "GetSandUsageStatus", cache: tokenCache)
        )
    }

    /// Lets the next Refresh show the Allow sheet after a denial. The cached
    /// password is kept, so an Allow that already succeeded is not asked again.
    static func allowKeychainPrompt() async {
        await CursorSafeStorageSecrets.shared.allowPromptAgain()
    }

    static func fetchDashboard(
        method: String,
        cache: CursorAccessTokenCache,
        database: URL = CursorStateStore.stateDatabase(),
        now: Date = .now,
        readToken: (@Sendable (URL) async -> CursorTokenRead)? = nil,
        perform: (@Sendable (String) async -> CursorHTTPResponse?)? = nil,
        keychainPassword: (@Sendable () async -> CursorKeychainPasswordResult)? = nil,
        secrets: CursorSafeStorageSecrets = .shared
    ) async -> CursorDashboardResult {
        let loadToken = readToken ?? { url in
            await Task.detached {
                CursorStateStore.readAccessToken(database: url)
            }.value
        }
        let send = perform ?? { token in
            await dashboardHTTP(method: method, token: token)
        }
        let lookup: @Sendable () async -> CursorKeychainPasswordResult = keychainPassword ?? {
            await CursorSafeStorage.copyPassword()
        }

        func load(force: Bool) async -> CursorTokenRead {
            let mtime = CursorStateStore.modificationDate(of: database)
            return await cache.read(mtime: mtime, force: force) {
                await loadToken(database)
            }
        }

        func opened(_ read: CursorTokenRead) async -> CursorTokenRead {
            guard case .token(let stored) = read, CursorSafeStorage.isEnvelope(stored) else {
                return read
            }
            return await secrets.unlock(read, lookup: lookup)
        }

        func finish(_ read: CursorTokenRead, allowReread: Bool) async -> CursorDashboardResult {
            switch read {
            case .timedOut:
                return .timedOut
            case .missing:
                return .noToken
            case .keychainDenied:
                return .keychainDenied
            case .keychainMissing:
                return .keychainMissing
            case .keychainLocked:
                return .keychainLocked
            case .token(let token):
                switch CursorAccessToken.state(of: token, now: now) {
                case .missing:
                    return .noToken
                case .expired:
                    if allowReread {
                        let refreshed = await opened(await load(force: true))
                        switch refreshed {
                        case .timedOut:
                            return .expired(nil)
                        case .missing:
                            return .noToken
                        case .keychainDenied:
                            return .keychainDenied
                        case .keychainMissing:
                            return .keychainMissing
                        case .keychainLocked:
                            return .keychainLocked
                        case .token(let newToken):
                            if newToken != token {
                                return await finish(.token(newToken), allowReread: false)
                            }
                        }
                    }
                    return .expired(nil)
                case .present:
                    guard let response = await send(token) else { return .failed(nil) }
                    let plain: Data
                    switch CursorDashboardAuth.decodedBody(response) {
                    case .failure(let message):
                        let rejection = CursorServerRejection(
                            statusCode: response.statusCode,
                            serverMessage: message
                        )
                        CursorDashboardAuth.recordRejection(rejection)
                        if response.statusCode == 401 || response.statusCode == 403 {
                            return .expired(rejection)
                        }
                        return .failed(rejection)
                    case .success(let data):
                        plain = data
                    }
                    let visible = CursorHTTPResponse(
                        statusCode: response.statusCode,
                        body: plain,
                        contentType: response.contentType
                    )
                    if visible.statusCode == 401 || visible.statusCode == 403 {
                        let rejection = CursorDashboardAuth.loggedRejection(visible, token: token)
                        guard allowReread else { return .expired(rejection) }
                        let refreshed = await opened(await load(force: true))
                        switch refreshed {
                        case .timedOut:
                            // The server already rejected the token we sent.
                            return .expired(rejection)
                        case .missing:
                            return .noToken
                        case .keychainDenied:
                            return .keychainDenied
                        case .keychainMissing:
                            return .keychainMissing
                        case .keychainLocked:
                            return .keychainLocked
                        case .token(let newToken):
                            if newToken == token {
                                return .expired(rejection)
                            }
                            return await finish(.token(newToken), allowReread: false)
                        }
                    }
                    guard (200..<300).contains(visible.statusCode) else {
                        return .failed(CursorDashboardAuth.loggedRejection(visible, token: token))
                    }
                    guard let json = CursorDashboardAuth.usageJSON(method: method, body: visible.body) else {
                        let rejection = CursorServerRejection(
                            statusCode: visible.statusCode,
                            serverMessage: "Cursor returned a usage body this app could not read."
                        )
                        CursorDashboardAuth.recordRejection(rejection)
                        return .failed(rejection)
                    }
                    if CursorAccessToken.payloadRejectsSignIn(json) {
                        let rejection = CursorServerRejection(
                            statusCode: visible.statusCode,
                            serverMessage: CursorDashboardAuth.serverMessage(from: json, token: token)
                        )
                        CursorDashboardAuth.recordRejection(rejection)
                        return .expired(rejection)
                    }
                    return .success(json)
                }
            }
        }

        return await finish(await opened(await load(force: false)), allowReread: true)
    }

    private static func dashboardHTTP(method: String, token: String) async -> CursorHTTPResponse? {
        let profile = CursorDashboardAuth.profile(
            storageFile: CursorStateStore.storageJSON(),
            productFiles: CursorStateStore.cursorProductJSONFiles()
        )
        let request = CursorDashboardAuth.urlRequest(
            method: method,
            token: token,
            profile: profile
        )
        #if canImport(Network)
        if let response = await CursorHTTP1Transport.send(request) {
            return response
        }
        try? await Task.sleep(for: .milliseconds(1500))
        return await CursorHTTP1Transport.send(request)
        #else
        for attempt in 0..<2 {
            if let (data, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse {
                return CursorHTTPResponse(
                    statusCode: http.statusCode,
                    body: data,
                    contentType: http.value(forHTTPHeaderField: "Content-Type"),
                    contentEncoding: http.value(forHTTPHeaderField: "Content-Encoding")
                )
            }
            if attempt == 0 {
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
        return nil
        #endif
    }
}

#if canImport(Network)
/// DashboardService in Cursor 3.27.6 uses Node `https.request` (HTTP/1.1).
/// URLSession negotiates HTTP/2, so this speaks TLS with ALPN `http/1.1` only.
private enum CursorHTTP1Transport {
    static func send(_ request: URLRequest) async -> CursorHTTPResponse? {
        guard let url = request.url, let host = url.host else { return nil }
        let payload = CursorDashboardAuth.http1Message(for: request)
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        guard let port = NWEndpoint.Port(rawValue: 443) else { return nil }
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: port,
            using: NWParameters(tls: tls)
        )
        let timeout = request.timeoutInterval > 0 ? request.timeoutInterval : 20
        let box = HTTP1Box()
        return await withCheckedContinuation { continuation in
            box.continuation = continuation
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: payload, completion: .contentProcessed { error in
                        if error != nil {
                            box.finish(nil, connection)
                            return
                        }
                        receive(connection, Data(), box)
                    })
                case .failed, .cancelled:
                    box.finish(nil, connection)
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                box.finish(nil, connection)
            }
        }
    }

    private static func receive(_ connection: NWConnection, _ accumulated: Data, _ box: HTTP1Box) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
            var next = accumulated
            if let data { next.append(data) }
            if next.count > 2_000_000 {
                box.finish(nil, connection)
                return
            }
            if CursorDashboardAuth.http1MessageIsComplete(next) {
                box.finish(CursorDashboardAuth.parseHTTP1(next), connection)
                return
            }
            if isComplete || error != nil {
                box.finish(CursorDashboardAuth.parseHTTP1(next), connection)
                return
            }
            receive(connection, next, box)
        }
    }
}

private final class HTTP1Box: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    var continuation: CheckedContinuation<CursorHTTPResponse?, Never>?

    func finish(_ value: CursorHTTPResponse?, _ connection: NWConnection) {
        lock.lock()
        if resumed {
            lock.unlock()
            return
        }
        resumed = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        connection.cancel()
        continuation?.resume(returning: value)
    }
}
#endif

/// Official grok CLI OAuth lives in `$GROK_HOME/auth.json` (default `~/.grok/auth.json`).
/// `GROK_AUTH_JSON` is an optional explicit file override. `auth.json.lock` is not a
/// credential. Grok Bot cookies and "Grok Bot Safe Storage" are never read.
enum GrokCLIAuth {
    struct SessionEntry: Sendable, Equatable {
        var token: String?
        var refresh: String?
        var clientID: String?
        var issuer: String?
        var userID: String?
        var expiresAt: Date?
        var scopeKey: String?
        var usesAccessTokenKey: Bool
    }

    static func homeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let raw = environment["GROK_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        }
        return userHome.appendingPathComponent(".grok", isDirectory: true)
    }

    static func authFileURLs(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        var urls: [URL] = []
        if let explicit = environment["GROK_AUTH_JSON"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            urls.append(URL(fileURLWithPath: (explicit as NSString).expandingTildeInPath))
        }
        urls.append(homeDirectory(environment: environment, userHome: userHome).appendingPathComponent("auth.json"))
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    static func lockFileURL(for authURL: URL) -> URL {
        authURL.deletingLastPathComponent().appendingPathComponent(authURL.lastPathComponent + ".lock")
    }

    static func tokenEndpointURL(issuer: String?) -> URL {
        let fallback = URL(string: "https://auth.x.ai/oauth2/token")!
        guard var raw = issuer?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallback
        }
        while raw.hasSuffix("/") {
            raw.removeLast()
        }
        guard let base = URL(string: raw),
              base.scheme?.lowercased() == "https",
              base.host != nil
        else { return fallback }
        return base.appendingPathComponent("oauth2").appendingPathComponent("token")
    }

    static func sessionEntry(from root: [String: Any]) -> SessionEntry {
        func parseDict(_ dict: [String: Any], scopeKey: String?) -> SessionEntry {
            let rawKey = (dict["key"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let rawAccess = (dict["access_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let token = rawKey ?? rawAccess
            let refresh = (dict["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let clientID = (dict["oidc_client_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let issuer = (dict["oidc_issuer"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let userID = ((dict["user_id"] as? String) ?? (dict["userId"] as? String))
                .flatMap { $0.isEmpty ? nil : $0 }
            let expiresAt = (dict["expires_at"] as? String).flatMap { QuotaParsing.parseISODate($0) }
            return SessionEntry(
                token: token,
                refresh: refresh,
                clientID: clientID,
                issuer: issuer,
                userID: userID,
                expiresAt: expiresAt,
                scopeKey: scopeKey,
                usesAccessTokenKey: rawKey == nil && rawAccess != nil
            )
        }

        var result = parseDict(root, scopeKey: nil)
        if result.token == nil && result.refresh == nil {
            for key in root.keys.sorted() {
                guard let child = root[key] as? [String: Any] else { continue }
                let candidate = parseDict(child, scopeKey: key)
                if candidate.token != nil || candidate.refresh != nil {
                    result.token = candidate.token
                    result.refresh = candidate.refresh
                    if result.clientID == nil { result.clientID = candidate.clientID }
                    if result.issuer == nil { result.issuer = candidate.issuer }
                    if result.userID == nil { result.userID = candidate.userID }
                    if result.expiresAt == nil { result.expiresAt = candidate.expiresAt }
                    result.scopeKey = candidate.scopeKey
                    result.usesAccessTokenKey = candidate.usesAccessTokenKey
                    break
                }
            }
        }
        return result
    }

    static func sessionFields(from root: [String: Any]) -> (token: String?, refresh: String?, clientID: String?, userID: String?) {
        let entry = sessionEntry(from: root)
        return (entry.token, entry.refresh, entry.clientID, entry.userID)
    }

    static func hasSessionLogin(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        for url in authFileURLs(environment: environment, userHome: userHome) {
            guard let raw = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
            else { continue }
            let fields = sessionFields(from: root)
            if fields.token != nil || fields.refresh != nil {
                return true
            }
        }
        return false
    }

    /// Coordinates with `grok` CLI's `flock` on `auth.json.lock`. Never unlinks the lock file.
    static func withFileLock<T: Sendable>(
        for authURL: URL,
        timeout: TimeInterval = 10,
        body: @Sendable () async -> T
    ) async -> T {
        #if canImport(Darwin)
        let lockURL = lockFileURL(for: authURL)
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, mode_t(0o600))
        guard fd >= 0 else {
            return await body()
        }
        var locked = false
        let deadline = Date.now.addingTimeInterval(max(0.1, timeout))
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                locked = true
                break
            }
            if Darwin.errno == EINTR {
                continue
            }
            if Darwin.errno != EWOULDBLOCK || Date.now >= deadline {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        if locked {
            defer {
                _ = flock(fd, LOCK_UN)
                _ = Darwin.close(fd)
            }
            return await body()
        }
        _ = Darwin.close(fd)
        return await body()
        #else
        return await body()
        #endif
    }

    /// Writes a newly refreshed access + rotated refresh token back into `auth.json`
    /// atomically with mode `0600`, preserving every sibling scope and field.
    @discardableResult
    static func persistRefreshedToken(
        _ refreshed: GrokQuotaClient.RefreshedToken,
        to authURL: URL,
        matchingScope scopeKey: String?,
        matchingRefreshToken oldRefresh: String
    ) -> Bool {
        guard let raw = try? Data(contentsOf: authURL),
              var root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
        else { return false }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let formattedExpiry = iso.string(from: refreshed.expiresAt)

        func apply(to entry: inout [String: Any]) {
            if entry["key"] != nil || entry["access_token"] == nil {
                entry["key"] = refreshed.accessToken
            } else {
                entry["access_token"] = refreshed.accessToken
            }
            entry["refresh_token"] = refreshed.refreshToken
            entry["expires_at"] = formattedExpiry
        }

        if let scopeKey, var scoped = root[scopeKey] as? [String: Any] {
            apply(to: &scoped)
            root[scopeKey] = scoped
        } else if (root["refresh_token"] as? String) == oldRefresh
                    || root["key"] != nil
                    || root["access_token"] != nil {
            apply(to: &root)
        } else if let matchedKey = root.keys.sorted().first(where: { key in
            (root[key] as? [String: Any])?["refresh_token"] as? String == oldRefresh
        }), var scoped = root[matchedKey] as? [String: Any] {
            apply(to: &scoped)
            root[matchedKey] = scoped
        } else {
            return false
        }

        guard let encoded = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys]
        ) else { return false }

        #if canImport(Darwin)
        let dir = authURL.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".auth.json.tmp.\(UUID().uuidString)")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_TRUNC, mode_t(0o600))
        guard fd >= 0 else { return false }

        var writeOK = false
        defer {
            if !writeOK {
                _ = Darwin.unlink(tempURL.path)
            }
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        let wroteBytes = encoded.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return true }
            var offset = 0
            while offset < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && Darwin.errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard wroteBytes, Darwin.fsync(fd) == 0 else {
            _ = Darwin.close(fd)
            return false
        }
        guard Darwin.close(fd) == 0 else { return false }
        guard Darwin.rename(tempURL.path, authURL.path) == 0 else { return false }
        writeOK = true
        return true
        #else
        do {
            try encoded.write(to: authURL, options: .atomic)
            return true
        } catch {
            return false
        }
        #endif
    }
}

/// Where Grok usage is read from. Grok.app's cookie file sits in another app's
/// container, so it is only opened when the user opts in (it needs Full Disk Access).
enum GrokSignInSource: String, CaseIterable, Identifiable, Sendable {
    case cli
    case cliAndGrokApp

    static let defaultsKey = "com.grokcursorusage.grokSource"

    static func current(_ defaults: UserDefaults = .standard) -> GrokSignInSource {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .cli
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cli: "grok CLI"
        case .cliAndGrokApp: "CLI + Grok.app"
        }
    }

    var usesGrokApp: Bool { self == .cliAndGrokApp }
}

@MainActor
@Observable
final class GrokSignInSourceStore {
    var source: GrokSignInSource {
        didSet { defaults.set(source.rawValue, forKey: GrokSignInSource.defaultsKey) }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        source = GrokSignInSource.current(defaults)
    }
}

/// cli-chat-proxy billing. `.outdatedClient` is a version rejection after one retry.
enum GrokBillingFetch: Sendable, Equatable {
    case usage(Data)
    case outdatedClient
    case unavailable
}

struct GrokBillingHTTPResult: Sendable, Equatable {
    var statusCode: Int
    var body: Data
}

/// The `x-grok-client-version` header. Prefer the installed grok CLI, then
/// `cliClientVersion`. One newer retry when the proxy says the client is outdated.
enum GrokCLIVersion {
    static func headerValue(detected: String?) -> String {
        if let detected, let parsed = parse(detected) { return parsed }
        return GrokQuotaClient.cliClientVersion
    }

    static func parse(_ text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"\d+\.\d+\.\d+"#) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let slice = Range(match.range, in: text)
        else { return nil }
        return String(text[slice])
    }

    static func version(inPackageJSON data: Data) -> String? {
        guard let root = QuotaParsing.jsonObject(from: data),
              let raw = root["version"] as? String
        else { return nil }
        return parse(raw)
    }

    /// Installer metadata. `version` wins over `stable_version`.
    static func version(inVersionJSON data: Data) -> String? {
        guard let root = QuotaParsing.jsonObject(from: data) else { return nil }
        for key in ["version", "stable_version"] {
            if let raw = root[key] as? String, let parsed = parse(raw) {
                return parsed
            }
        }
        return nil
    }

    static func versionFileModificationDate(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Date? {
        let url = versionFileURL(environment: environment, userHome: userHome)
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    static func isNewer(_ lhs: String, than rhs: String) -> Bool {
        guard let left = parts(lhs), let right = parts(rhs) else { return false }
        return left > right
    }

    static func isOutdatedClient(statusCode: Int, body: Data) -> Bool {
        if statusCode == 426 { return true }
        let text = String(data: body, encoding: .utf8)?.lowercased() ?? ""
        return text.contains("outdated") && (text.contains("version") || text.contains("client"))
    }

    /// The minimum the server named, such as "update to version 1.0.41 or later".
    static func requiredVersion(in body: Data) -> String? {
        guard let text = String(data: body, encoding: .utf8) else { return nil }
        let patterns = [
            #"update to version\s+(\d+\.\d+\.\d+)"#,
            #"version\s+(\d+\.\d+\.\d+)\s+or later"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }
            let range = NSRange(text.startIndex..., in: text)
            guard let match = regex.firstMatch(in: text, options: [], range: range),
                  match.numberOfRanges > 1,
                  let slice = Range(match.range(at: 1), in: text)
            else { continue }
            return String(text[slice])
        }
        return nil
    }

    /// One retry version, newer than `sent`. The greater of the server minimum
    /// and a detected install wins. Nil when there is nothing newer to try.
    static func retryVersion(sent: String, detected: String?, serverRequired: String?) -> String? {
        let candidates = [serverRequired, detected.flatMap { parse($0) }].compactMap { $0 }
        let newer = candidates.filter { isNewer($0, than: sent) }
        return newer.reduce(String?.none) { best, next in
            guard let best else { return next }
            return isNewer(next, than: best) ? next : best
        }
    }

    static func versionFileURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        GrokCLIAuth.homeDirectory(environment: environment, userHome: userHome)
            .appendingPathComponent("version.json")
    }

    static func packageJSONURLs(for executable: URL) -> [URL] {
        let resolved = executable.resolvingSymlinksInPath()
        let bin = resolved.deletingLastPathComponent()
        let parent = bin.deletingLastPathComponent()
        return [
            parent.appendingPathComponent("package.json"),
            bin.appendingPathComponent("package.json"),
            parent.appendingPathComponent("lib/node_modules/@xai-official/grok/package.json"),
        ]
    }

    /// Version from `~/.grok/version.json` (or `$GROK_HOME`), then package.json
    /// beside the grok binary, then `grok --version`. Nil when none of those exist.
    static func installedVersion(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        executables: [URL]? = nil,
        fileManager: FileManager = .default,
        run: @escaping @Sendable (URL, [String]) -> String? = { url, args in
            TimedProcess.run(
                executable: url,
                arguments: args,
                timeout: 3,
                captureStandardError: true
            ).output
        }
    ) -> String? {
        let versionFile = versionFileURL(environment: environment, userHome: userHome)
        if let data = try? Data(contentsOf: versionFile), let version = version(inVersionJSON: data) {
            return version
        }
        let binaries = executables ?? executableURLs(environment: environment, userHome: userHome)
        var commandOutput: String?
        for binary in binaries {
            let resolvedPath = binary.resolvingSymlinksInPath().path
            let exists = fileManager.fileExists(atPath: binary.path)
                || fileManager.fileExists(atPath: resolvedPath)
            guard exists else { continue }
            for packageURL in packageJSONURLs(for: binary) {
                if let data = try? Data(contentsOf: packageURL),
                   let version = version(inPackageJSON: data) {
                    return version
                }
            }
            let canRun = fileManager.isExecutableFile(atPath: binary.path)
                || fileManager.isExecutableFile(atPath: resolvedPath)
            if commandOutput == nil, canRun, let output = run(binary, ["--version"]), parse(output) != nil {
                commandOutput = output
            }
        }
        if let commandOutput, let version = parse(commandOutput) {
            return version
        }
        return nil
    }

    static func executableURLs(
        environment: [String: String],
        userHome: URL
    ) -> [URL] {
        var urls: [URL] = []
        if let path = environment["PATH"] {
            for directory in path.split(separator: ":") where !directory.isEmpty {
                urls.append(URL(fileURLWithPath: String(directory), isDirectory: true).appendingPathComponent("grok"))
            }
        }
        urls.append(userHome.appendingPathComponent(".local/bin/grok"))
        urls.append(userHome.appendingPathComponent(".grok/bin/grok"))
        urls.append(URL(fileURLWithPath: "/opt/homebrew/bin/grok"))
        urls.append(URL(fileURLWithPath: "/usr/local/bin/grok"))
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    private struct Parts: Comparable {
        var major: Int
        var minor: Int
        var patch: Int

        static func == (lhs: Parts, rhs: Parts) -> Bool {
            lhs.major == rhs.major && lhs.minor == rhs.minor && lhs.patch == rhs.patch
        }

        static func < (lhs: Parts, rhs: Parts) -> Bool {
            if lhs.major != rhs.major { return lhs.major < rhs.major }
            if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
            return lhs.patch < rhs.patch
        }
    }

    private static func parts(_ text: String) -> Parts? {
        guard let parsed = parse(text) else { return nil }
        let numbers = parsed.split(separator: ".").compactMap { Int($0) }
        guard numbers.count == 3 else { return nil }
        return Parts(major: numbers[0], minor: numbers[1], patch: numbers[2])
    }
}

actor GrokCLIVersionCache {
    private var header: String?
    private var lastVersionFileMtime: Date?

    func current(versionFileModificationDate: Date? = nil) -> String? {
        guard lastVersionFileMtime == versionFileModificationDate else { return nil }
        return header
    }

    func set(_ version: String, versionFileModificationDate: Date? = nil) {
        header = version
        lastVersionFileMtime = versionFileModificationDate
    }

    /// Remembers the resolved header until `version.json` changes on disk.
    func resolved(
        versionFileModificationDate: Date? = nil,
        _ resolve: @Sendable () -> String
    ) -> String {
        if let header, lastVersionFileMtime == versionFileModificationDate {
            return header
        }
        let value = resolve()
        header = value
        lastVersionFileMtime = versionFileModificationDate
        return value
    }
}

private actor GrokAuthRefreshCoordinator {
    private var lockedKeys: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func run(
        for authURL: URL,
        operation: @escaping @Sendable () async -> GrokQuotaClient.CLISession?
    ) async -> GrokQuotaClient.CLISession? {
        let key = authURL.standardizedFileURL.path
        if lockedKeys.contains(key) {
            await withCheckedContinuation { continuation in
                waiters[key, default: []].append(continuation)
            }
        } else {
            lockedKeys.insert(key)
        }
        defer { release(key) }
        return await operation()
    }

    private func release(_ key: String) {
        if var queue = waiters[key], !queue.isEmpty {
            let next = queue.removeFirst()
            if queue.isEmpty {
                waiters.removeValue(forKey: key)
            } else {
                waiters[key] = queue
            }
            next.resume()
        } else {
            lockedKeys.remove(key)
        }
    }
}

enum GrokQuotaClient {
    /// Fallback `x-grok-client-version` when the installed grok CLI can't be read.
    static let cliClientVersion = "1.0.112"

    private static let versionCache = GrokCLIVersionCache()
    private static let refreshCoordinator = GrokAuthRefreshCoordinator()

    static func hasSessionLogin() -> Bool {
        GrokCLIAuth.hasSessionLogin()
    }

    static func hasSignedInSession(source: GrokSignInSource = .current()) -> Bool {
        if GrokCLIAuth.hasSessionLogin() { return true }
        return source.usesGrokApp && GrokAppSession.hasSignedInCookies()
    }

    static func fetchBilling(source: GrokSignInSource = .current()) async -> GrokBillingFetch {
        let cli = await fetchCLIBilling()
        if case .usage = cli { return cli }
        if source.usesGrokApp {
            let cookies = GrokAppSession.cookies()
            if !cookies.isEmpty, let web = await GrokWebBillingClient.fetchBilling(cookies: cookies) {
                return .usage(web)
            }
        }
        return cli
    }

    /// Sends `headerVersion`, and on an outdated-client rejection retries once
    /// with a detected or server-required newer version.
    static func billingFetch(
        headerVersion: String,
        redetect: @Sendable () -> String?,
        perform: @Sendable (String) async -> GrokBillingHTTPResult?,
        remember: @Sendable (String) async -> Void = { _ in }
    ) async -> GrokBillingFetch {
        guard let first = await perform(headerVersion) else { return .unavailable }
        if (200..<300).contains(first.statusCode) {
            return .usage(first.body)
        }
        guard GrokCLIVersion.isOutdatedClient(statusCode: first.statusCode, body: first.body) else {
            return .unavailable
        }
        let detected = redetect()
        guard let retry = GrokCLIVersion.retryVersion(
            sent: headerVersion,
            detected: detected,
            serverRequired: GrokCLIVersion.requiredVersion(in: first.body)
        ) else {
            return .outdatedClient
        }
        guard let second = await perform(retry) else { return .outdatedClient }
        if (200..<300).contains(second.statusCode) {
            await remember(retry)
            return .usage(second.body)
        }
        return .outdatedClient
    }

    private final class AuthRejectionFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var rejected = false
        func markRejected() {
            lock.lock()
            rejected = true
            lock.unlock()
        }
        var didReject: Bool {
            lock.lock()
            defer { lock.unlock() }
            return rejected
        }
    }

    static func billingFetchWithAuthRetry(
        initialSession: CLISession,
        headerVersion: String,
        redetect: @Sendable () -> String?,
        loadFreshSession: @Sendable (String) async -> CLISession?,
        perform: @Sendable (CLISession, String) async -> GrokBillingHTTPResult?,
        remember: @Sendable (String) async -> Void = { _ in }
    ) async -> GrokBillingFetch {
        let authFlag = AuthRejectionFlag()
        let first = await billingFetch(
            headerVersion: headerVersion,
            redetect: redetect,
            perform: { version in
                let response = await perform(initialSession, version)
                if let response, response.statusCode == 401 || response.statusCode == 403 {
                    authFlag.markRejected()
                }
                return response
            },
            remember: remember
        )
        if case .usage = first { return first }
        if case .outdatedClient = first { return first }
        guard authFlag.didReject,
              let refreshedSession = await loadFreshSession(initialSession.token),
              refreshedSession.token != initialSession.token
        else { return first }
        return await billingFetch(
            headerVersion: headerVersion,
            redetect: redetect,
            perform: { version in
                await perform(refreshedSession, version)
            },
            remember: remember
        )
    }

    private static func fetchCLIBilling() async -> GrokBillingFetch {
        guard let session = await cliSession() else { return .unavailable }
        let header = await headerVersion()
        return await billingFetchWithAuthRetry(
            initialSession: session,
            headerVersion: header,
            redetect: { GrokCLIVersion.installedVersion() },
            loadFreshSession: { rejectedToken in
                await cliSession(forceRefreshRejecting: rejectedToken)
            },
            perform: { activeSession, version in
                await billingHTTP(session: activeSession, version: version)
            },
            remember: { version in
                let mtime = GrokCLIVersion.versionFileModificationDate()
                await versionCache.set(version, versionFileModificationDate: mtime)
            }
        )
    }

    private static func headerVersion() async -> String {
        let mtime = GrokCLIVersion.versionFileModificationDate()
        return await versionCache.resolved(versionFileModificationDate: mtime) {
            GrokCLIVersion.headerValue(detected: GrokCLIVersion.installedVersion())
        }
    }

    private static func billingHTTP(session: CLISession, version: String) async -> GrokBillingHTTPResult? {
        var request = URLRequest(
            url: URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits")!
        )
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        request.setValue("xai-grok-cli", forHTTPHeaderField: "X-XAI-Token-Auth")
        request.setValue(version, forHTTPHeaderField: "x-grok-client-version")
        request.setValue("headless", forHTTPHeaderField: "x-grok-client-mode")
        request.setValue("grok-build", forHTTPHeaderField: "x-grok-client-surface")
        if let userID = session.userID, !userID.isEmpty {
            request.setValue(userID, forHTTPHeaderField: "x-userid")
        }
        request.timeoutInterval = 20
        for attempt in 0..<2 {
            if let (data, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse {
                if (500...599).contains(http.statusCode), attempt == 0 {
                    try? await Task.sleep(for: .milliseconds(1500))
                    continue
                }
                return GrokBillingHTTPResult(statusCode: http.statusCode, body: data)
            }
            if attempt == 0 {
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
        return nil
    }

    /// Fallback in-memory cache used only if disk write-back to `auth.json` fails
    /// (for example, on a read-only filesystem). Normal refreshes persist back into
    /// `auth.json` under `auth.json.lock` so rotated refresh tokens stay in sync with `grok` CLI.
    private static let refreshedTokens = RefreshedTokenCache()

    struct CLISession: Sendable, Equatable {
        var token: String
        var userID: String?
    }

    private static func cliSession(forceRefreshRejecting: String? = nil) async -> CLISession? {
        await resolveSession(
            authURLs: GrokCLIAuth.authFileURLs(),
            forceRefreshRejecting: forceRefreshRejecting,
            now: .now,
            refreshToken: { refreshToken, clientID, tokenURL in
                await refreshAccessToken(refreshToken: refreshToken, clientID: clientID, tokenURL: tokenURL)
            }
        )
    }

    static func resolveSession(
        authURLs: [URL],
        forceRefreshRejecting: String? = nil,
        now: Date = .now,
        refreshToken: @escaping @Sendable (String, String, URL) async -> RefreshedToken?
    ) async -> CLISession? {
        var sawAuthFile = false
        for authURL in authURLs {
            guard FileManager.default.fileExists(atPath: authURL.path) else { continue }
            sawAuthFile = true
            guard let raw = try? Data(contentsOf: authURL),
                  let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
            else { continue }

            let entry = GrokCLIAuth.sessionEntry(from: root)
            let tokenRejected = entry.token != nil && entry.token == forceRefreshRejecting
            let needsRefresh = shouldRefresh(root: root, now: now) || tokenRejected || entry.token == nil

            if let token = entry.token, !token.isEmpty, !needsRefresh {
                return CLISession(token: token, userID: entry.userID)
            }

            if entry.refresh != nil, entry.clientID != nil, needsRefresh {
                let lockedSession = await refreshCoordinator.run(for: authURL) {
                    await GrokCLIAuth.withFileLock(for: authURL) {
                        guard let latestRaw = try? Data(contentsOf: authURL),
                              let latestRoot = try? JSONSerialization.jsonObject(with: latestRaw) as? [String: Any]
                        else { return nil }
                        let latest = GrokCLIAuth.sessionEntry(from: latestRoot)
                        let latestRejected = latest.token != nil && latest.token == forceRefreshRejecting
                        let latestNeedsRefresh = shouldRefresh(root: latestRoot, now: now)
                            || latestRejected
                            || latest.token == nil

                        if let freshToken = latest.token, !freshToken.isEmpty, !latestNeedsRefresh {
                            return CLISession(token: freshToken, userID: latest.userID)
                        }

                        guard let latestRefresh = latest.refresh,
                              let latestClientID = latest.clientID
                        else {
                            if let freshToken = latest.token, !freshToken.isEmpty, !latestRejected {
                                return CLISession(token: freshToken, userID: latest.userID)
                            }
                            return nil
                        }

                        if let cached = await refreshedTokens.entry(for: latestRefresh),
                           cached.expiresAt.timeIntervalSince(now) > 120,
                           cached.accessToken != forceRefreshRejecting {
                            _ = GrokCLIAuth.persistRefreshedToken(
                                cached,
                                to: authURL,
                                matchingScope: latest.scopeKey,
                                matchingRefreshToken: latestRefresh
                            )
                            return CLISession(token: cached.accessToken, userID: latest.userID)
                        }

                        let sentRefresh = (await refreshedTokens.entry(for: latestRefresh))?.refreshToken ?? latestRefresh
                        let endpoint = GrokCLIAuth.tokenEndpointURL(issuer: latest.issuer)
                        if let refreshed = await refreshToken(sentRefresh, latestClientID, endpoint) {
                            let persisted = GrokCLIAuth.persistRefreshedToken(
                                refreshed,
                                to: authURL,
                                matchingScope: latest.scopeKey,
                                matchingRefreshToken: latestRefresh
                            )
                            await refreshedTokens.store(refreshed, for: refreshed.refreshToken)
                            if !persisted {
                                await refreshedTokens.store(refreshed, for: latestRefresh)
                            }
                            return CLISession(token: refreshed.accessToken, userID: latest.userID)
                        }
                        return nil
                    }
                }
                if let lockedSession {
                    return lockedSession
                }
            }

            if let token = entry.token, !token.isEmpty, !tokenRejected {
                return CLISession(token: token, userID: entry.userID)
            }
        }
        if !sawAuthFile {
            GrokBillingLog.recordMissingAuthFile()
        }
        return nil
    }

    /// `expires_at` may sit at the root (flat auth.json) or inside a named entry.
    static func shouldRefresh(root: [String: Any], now: Date = .now) -> Bool {
        var candidates: [[String: Any]] = [root]
        candidates.append(contentsOf: root.values.compactMap { $0 as? [String: Any] })
        for entry in candidates {
            guard let expires = entry["expires_at"] as? String,
                  let date = QuotaParsing.parseISODate(expires)
            else { continue }
            if date.timeIntervalSince(now) < 120 {
                return true
            }
        }
        return false
    }

    struct RefreshedToken: Sendable, Equatable {
        var accessToken: String
        var refreshToken: String
        var expiresAt: Date

        static let defaultLifetime: TimeInterval = 3600

        /// `refresh_token` in the response replaces the one we sent (rotation);
        /// `expires_in` missing means the usual one-hour token.
        static func parse(_ json: [String: Any], sentRefreshToken: String, now: Date = .now) -> RefreshedToken? {
            guard let token = json["access_token"] as? String, !token.isEmpty else { return nil }
            let lifetime = QuotaParsing.number(from: json["expires_in"]) ?? defaultLifetime
            return RefreshedToken(
                accessToken: token,
                refreshToken: (json["refresh_token"] as? String) ?? sentRefreshToken,
                expiresAt: now.addingTimeInterval(max(60, lifetime))
            )
        }
    }

    private actor RefreshedTokenCache {
        private var entries: [String: RefreshedToken] = [:]

        func entry(for fileRefreshToken: String) -> RefreshedToken? {
            entries[fileRefreshToken]
        }

        func store(_ token: RefreshedToken, for fileRefreshToken: String) {
            entries[fileRefreshToken] = token
        }
    }

    private static func refreshAccessToken(
        refreshToken: String,
        clientID: String,
        tokenURL: URL = URL(string: "https://auth.x.ai/oauth2/token")!
    ) async -> RefreshedToken? {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = "grant_type=refresh_token&refresh_token=\(urlEncode(refreshToken))&client_id=\(urlEncode(clientID))"
        request.httpBody = Data(body.utf8)
        request.timeoutInterval = 15
        for attempt in 0..<2 {
            if let (data, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse {
                if (500...599).contains(http.statusCode), attempt == 0 {
                    try? await Task.sleep(for: .milliseconds(1500))
                    continue
                }
                guard (200..<300).contains(http.statusCode),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { return nil }
                return RefreshedToken.parse(json, sentRefreshToken: refreshToken)
            }
            if attempt == 0 {
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
        return nil
    }

    private static func urlEncode(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

// MARK: - Claude Client (Claude.app + Claude Code CLI)

enum ClaudeUsageFetch: Sendable {
    case payload(Data, plan: String? = nil)
    case unavailable(String)
}

enum ClaudeTokenLookup: Equatable, Sendable {
    case token(String, plan: String?)
    case expired
    case missing
}

enum ClaudeQuotaClient {
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let betaHeader = "oauth-2025-04-20"
    static let claudeCodeScope = "user:sessions:claude_code"

    static func allowKeychainPrompt() async {
        await ClaudeSafeStorageSecrets.shared.allowPromptAgain()
    }

    static func hasLocalSession(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        if tokenCache(at: defaultConfigURL(userHome: userHome)) != nil {
            return true
        }
        return claudeCodeCLIToken(userHome: userHome) != nil
    }

    static func fetchUsage(
        configURL: URL? = nil,
        now: Date = .now,
        secrets: ClaudeSafeStorageSecrets = .shared,
        perform: (@Sendable (String) async -> (Data, Int)?)? = nil
    ) async -> ClaudeUsageFetch {
        let url = configURL ?? Self.defaultConfigURL()
        if let encoded = tokenCache(at: url) {
            let password = await secrets.password {
                await MainActor.run { copyPassword() }
            }
            switch password {
            case .denied:
                if let cli = claudeCodeCLIToken(), case .token(let value, let named) = cli {
                    return await execute(token: value, plan: named, perform: perform)
                }
                return .unavailable(ClaudeUsageCopy.keychainDenied)
            case .notFound:
                if let cli = claudeCodeCLIToken(), case .token(let value, let named) = cli {
                    return await execute(token: value, plan: named, perform: perform)
                }
                return .unavailable(ClaudeUsageCopy.keychainMissing)
            case .password(let secret):
                guard let plain = decryptTokenCache(encoded, password: secret) else {
                    if let cli = claudeCodeCLIToken(), case .token(let value, let named) = cli {
                        return await execute(token: value, plan: named, perform: perform)
                    }
                    return .unavailable(ClaudeUsageCopy.locked)
                }
                switch claudeCodeToken(in: plain, now: now) {
                case .token(let value, let named):
                    return await execute(token: value, plan: named, perform: perform)
                case .expired:
                    if let cli = claudeCodeCLIToken(now: now), case .token(let value, let named) = cli {
                        return await execute(token: value, plan: named, perform: perform)
                    }
                    return .unavailable(ClaudeUsageCopy.expired)
                case .missing:
                    break
                }
            }
        }
        if let cli = claudeCodeCLIToken(now: now) {
            switch cli {
            case .token(let value, let named):
                return await execute(token: value, plan: named, perform: perform)
            case .expired:
                return .unavailable(ClaudeUsageCopy.expired)
            case .missing:
                break
            }
        }
        return .unavailable(ClaudeUsageCopy.signIn)
    }

    private static func execute(
        token: String,
        plan: String?,
        perform: (@Sendable (String) async -> (Data, Int)?)?
    ) async -> ClaudeUsageFetch {
        if let perform {
            guard let (data, status) = await perform(token) else {
                return .unavailable(ClaudeUsageCopy.unreachable)
            }
            return outcome(data: data, status: status, plan: plan)
        }
        return await requestUsage(token: token, plan: plan)
    }

    static func timedOutMessage(secrets: ClaudeSafeStorageSecrets = .shared) async -> String {
        await secrets.isPrompting ? ClaudeUsageCopy.keychainWaiting : ClaudeUsageCopy.unreachable
    }

    static func defaultConfigURL(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        userHome.appendingPathComponent("Library/Application Support/Claude/config.json")
    }

    static func claudeCodeCredentialsURL(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        userHome.appendingPathComponent(".claude/.credentials.json")
    }

    static func claudeCodeCLIToken(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = .now
    ) -> ClaudeTokenLookup? {
        let url = claudeCodeCredentialsURL(userHome: userHome)
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String,
              !token.isEmpty
        else { return nil }
        if let expires = QuotaParsing.number(from: oauth["expiresAt"]),
           expires > 1_000_000_000_000,
           Date(timeIntervalSince1970: expires / 1000) <= now {
            return .expired
        }
        let plan = planKeys.lazy
            .compactMap { ClaudeUsageCopy.planTitle(from: oauth[$0] as? String) }
            .first
        return .token(token, plan: plan)
    }

    static func tokenCache(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let encoded = root["oauth:tokenCacheV2"] as? String,
              !encoded.isEmpty
        else { return nil }
        return encoded
    }

    static func decryptTokenCache(_ encoded: String, password: Data) -> Data? {
        guard let blob = Data(base64Encoded: encoded) else { return nil }
        return CursorSafeStorage.decrypt(ciphertext: blob, password: password)
    }

    static let planKeys = ["subscriptionType", "subscription_type", "planType", "plan"]

    static func claudeCodeToken(in plain: Data, now: Date) -> ClaudeTokenLookup {
        guard let root = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
            return .missing
        }
        let keys = root.keys.filter { $0.contains(claudeCodeScope) }.sorted()
        var sawExpired = false
        for key in keys {
            guard let entry = root[key] as? [String: Any],
                  let token = entry["token"] as? String,
                  !token.isEmpty
            else { continue }
            if let expires = QuotaParsing.number(from: entry["expiresAt"]),
               expires > 1_000_000_000_000,
               Date(timeIntervalSince1970: expires / 1000) <= now
            {
                sawExpired = true
                continue
            }
            let plan = planKeys.lazy
                .compactMap { ClaudeUsageCopy.planTitle(from: entry[$0] as? String) }
                .first
            return .token(token, plan: plan)
        }
        return sawExpired ? .expired : .missing
    }

    private static func requestUsage(token: String, plan: String?) async -> ClaudeUsageFetch {
        var request = URLRequest(url: usageURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse
        else {
            return .unavailable(ClaudeUsageCopy.unreachable)
        }
        return outcome(data: data, status: http.statusCode, plan: plan)
    }

    private static func outcome(data: Data, status: Int, plan: String?) -> ClaudeUsageFetch {
        if status == 401 || status == 403 {
            return .unavailable(ClaudeUsageCopy.expired)
        }
        guard (200..<300).contains(status) else {
            return .unavailable(ClaudeUsageCopy.unreachable)
        }
        return .payload(data, plan: plan)
    }

    #if os(macOS)
    private static func copyPassword() -> CursorKeychainPasswordResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Claude Safe Storage",
            kSecAttrAccount as String: "Claude Key",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIAllow,
            kSecUseOperationPrompt as String: ClaudeUsageCopy.keychainDenied,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return CursorKeychainAccess.result(status: status, data: item as? Data)
    }
    #else
    private static func copyPassword() -> CursorKeychainPasswordResult {
        .notFound
    }
    #endif
}

actor ClaudeSafeStorageSecrets {
    static let shared = ClaudeSafeStorageSecrets()

    private var password: Data?
    private var promptsSuppressed = false
    private var inFlight: Task<CursorKeychainPasswordResult, Never>?

    var isPrompting: Bool { inFlight != nil }

    func allowPromptAgain() {
        promptsSuppressed = false
    }

    func password(
        lookup: @escaping @Sendable () async -> CursorKeychainPasswordResult
    ) async -> CursorKeychainPasswordResult {
        if let password {
            return .password(password)
        }
        if promptsSuppressed {
            return .denied
        }
        if let inFlight {
            return await inFlight.value
        }
        let task = Task { await lookup() }
        inFlight = task
        let result = lookupResult(await task.value)
        inFlight = nil
        switch result {
        case .password(let data):
            password = data
        case .denied:
            promptsSuppressed = true
        case .notFound:
            break
        }
        return result
    }

    private func lookupResult(_ result: CursorKeychainPasswordResult) -> CursorKeychainPasswordResult {
        if case .password(let data) = result, data.isEmpty {
            return .notFound
        }
        return result
    }
}

// MARK: - Google Gemini / Antigravity Client (`agy` CLI)

enum GeminiUsageFetch: Sendable, Equatable {
    case payload(Data)
    case unavailable(String)
}

enum GeminiQuotaClient {
    struct ProcessResult: Sendable, Equatable {
        var stdout: Data
        var stderr: String
        var terminationStatus: Int32
        var timedOut: Bool
        var launchFailed: Bool
    }

    static let maxOutputBytes = 1_048_576
    static let maxStderrBytes = 65_536

    static func executableURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        if let explicit = environment["ANTIGRAVITY_CLI_PATH"] {
            let trimmed = explicit.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let expanded = (trimmed as NSString).expandingTildeInPath
            return isExecutable(expanded) ? URL(fileURLWithPath: expanded) : nil
        }

        var candidates: [String] = [
            userHome.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/Applications/Antigravity.app/Contents/MacOS/agy",
            "/Applications/Gemini.app/Contents/MacOS/agy",
            userHome.appendingPathComponent("Applications/Antigravity.app/Contents/MacOS/agy").path,
            userHome.appendingPathComponent("Applications/Gemini.app/Contents/MacOS/agy").path,
        ]
        if let pathEnv = environment["PATH"] {
            for component in pathEnv.split(separator: ":") where !component.isEmpty {
                let dir = (String(component) as NSString).expandingTildeInPath
                candidates.append(URL(fileURLWithPath: dir).appendingPathComponent("agy").path)
            }
        }
        var seen = Set<String>()
        for path in candidates {
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            guard seen.insert(standardized).inserted else { continue }
            if isExecutable(standardized) {
                return URL(fileURLWithPath: standardized)
            }
        }
        return nil
    }

    static func fetchUsage(
        executable: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 20,
        runner: (@Sendable (URL, [String], TimeInterval) -> ProcessResult)? = nil
    ) async -> GeminiUsageFetch {
        guard let binary = executable ?? executableURL(environment: environment) else {
            return .unavailable(GeminiUsageCopy.cliNotInstalled)
        }
        let arguments = ["-p", "/usage", "--output-format", "json"]
        let result: ProcessResult
        if let runner {
            result = runner(binary, arguments, timeout)
        } else {
            result = runGuarded(executable: binary, arguments: arguments, environment: environment, timeout: timeout)
        }
        return classify(result)
    }

    static func classify(_ result: ProcessResult) -> GeminiUsageFetch {
        if result.timedOut || result.launchFailed {
            return .unavailable(GeminiUsageCopy.unreachable)
        }
        if result.terminationStatus == 0 {
            let trimmed = String(data: result.stdout, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let trimmed, !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
                return .unavailable(GeminiUsageCopy.unreadable)
            }
            return .payload(data)
        }
        let lowered = result.stderr.lowercased()
        if lowered.contains("gemini_api_key")
            || (result.terminationStatus == 2 && lowered.contains("api key")) {
            return .unavailable(GeminiUsageCopy.apiKeyMode)
        }
        if signInMarkers.contains(where: { lowered.contains($0) }) {
            return .unavailable(GeminiUsageCopy.signIn)
        }
        return .unavailable(GeminiUsageCopy.unreachable)
    }

    private static let signInMarkers = [
        "not logged in",
        "not signed in",
        "unauthenticated",
        "authentication required",
        "login required",
        "please sign in",
        "please log in",
    ]

    private static func runGuarded(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) -> ProcessResult {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("aiusagemeter-gemini-\(UUID().uuidString)", isDirectory: true)
        let binDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        do {
            try fm.createDirectory(at: binDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let openStub = binDir.appendingPathComponent("open")
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: openStub)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: openStub.path)
        } catch {
            try? fm.removeItem(at: tempRoot)
            return ProcessResult(stdout: Data(), stderr: "", terminationStatus: -1, timedOut: false, launchFailed: true)
        }
        defer { try? fm.removeItem(at: tempRoot) }

        var childEnv = environment
        childEnv["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        childEnv["BROWSER"] = "/usr/bin/false"
        let basePath = childEnv["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        childEnv["PATH"] = "\(binDir.path):\(basePath)"

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = tempRoot
        process.environment = childEnv
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutCollector = BoundedDataCollector(limit: maxOutputBytes)
        let stderrCollector = BoundedDataCollector(limit: maxStderrBytes)
        let ioGroup = DispatchGroup()

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        do {
            try process.run()
        } catch {
            return ProcessResult(stdout: Data(), stderr: "", terminationStatus: -1, timedOut: false, launchFailed: true)
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stdoutCollector.drain(stdoutPipe.fileHandleForReading)
            ioGroup.leave()
        }
        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrCollector.drain(stderrPipe.fileHandleForReading)
            ioGroup.leave()
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            forceStop(process)
            _ = exited.wait(timeout: .now() + 1)
            if process.isRunning {
                process.waitUntilExit()
            }
            _ = ioGroup.wait(timeout: .now() + 0.5)
            return ProcessResult(
                stdout: Data(),
                stderr: "",
                terminationStatus: process.terminationStatus,
                timedOut: true,
                launchFailed: false
            )
        }

        _ = ioGroup.wait(timeout: .now() + 1)
        let stdoutData = stdoutCollector.snapshot()
        let stderrText = String(data: stderrCollector.snapshot(), encoding: .utf8) ?? ""
        return ProcessResult(
            stdout: stdoutData,
            stderr: stderrText,
            terminationStatus: process.terminationStatus,
            timedOut: false,
            launchFailed: false
        )
    }

    private static func forceStop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(0.2)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard process.isRunning else { return }
        #if canImport(Darwin)
        kill(process.processIdentifier, SIGKILL)
        #endif
    }

    private final class BoundedDataCollector: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var buffer = Data()

        init(limit: Int) {
            self.limit = limit
        }

        func drain(_ handle: FileHandle) {
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                lock.lock()
                let remaining = limit - buffer.count
                if remaining > 0 {
                    buffer.append(chunk.prefix(remaining))
                }
                lock.unlock()
            }
        }

        func snapshot() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return buffer
        }
    }
}

// MARK: - OpenAI / ChatGPT Codex Client (`~/.codex/auth.json`)

enum OpenAIUsageFetch: Sendable, Equatable {
    case payload(Data)
    case unavailable(String)
}

enum OpenAIQuotaClient {
    static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    static func authFileURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let raw = environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent("auth.json")
        }
        return userHome.appendingPathComponent(".codex/auth.json")
    }

    static func session(
        authURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> (accessToken: String, accountID: String?)? {
        let url = authURL ?? authFileURL(environment: environment, userHome: userHome)
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let tokens = root["tokens"] as? [String: Any]
        let accessToken = (tokens?["access_token"] as? String)
            ?? (root["access_token"] as? String)
        guard let accessToken, !accessToken.isEmpty else { return nil }
        let accountID = (tokens?["account_id"] as? String)
            ?? (root["account_id"] as? String)
        return (accessToken, accountID)
    }

    static func hasLocalSession(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        session(environment: environment, userHome: userHome) != nil
    }

    static func fetchUsage(
        authURL: URL? = nil,
        perform: (@Sendable (String, String?) async -> (Data, Int)?)? = nil
    ) async -> OpenAIUsageFetch {
        guard let creds = session(authURL: authURL) else {
            return .unavailable(OpenAIUsageCopy.signIn)
        }
        let response: (Data, Int)?
        if let perform {
            response = await perform(creds.accessToken, creds.accountID)
        } else {
            response = await requestUsage(token: creds.accessToken, accountID: creds.accountID)
        }
        guard let (data, status) = response else {
            return .unavailable(OpenAIUsageCopy.unreachable)
        }
        if status == 401 || status == 403 {
            return .unavailable(OpenAIUsageCopy.expired)
        }
        guard (200..<300).contains(status) else {
            return .unavailable(OpenAIUsageCopy.unreachable)
        }
        return .payload(data)
    }

    private static func requestUsage(token: String, accountID: String?) async -> (Data, Int)? {
        var request = URLRequest(url: usageURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
        if let accountID, !accountID.isEmpty {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse
        else { return nil }
        return (data, http.statusCode)
    }
}

// MARK: - GitHub Copilot Client (`gh` CLI / Copilot local auth)

enum CopilotUsageFetch: Sendable, Equatable {
    case payload(Data)
    case unavailable(String)
}

enum CopilotQuotaClient {
    static let usageURL = URL(string: "https://api.github.com/copilot_internal/user")!

    static func ghExecutableURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        var candidates = [
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
            "/usr/bin/gh",
        ]
        if let pathEnv = environment["PATH"] {
            for component in pathEnv.split(separator: ":") where !component.isEmpty {
                let dir = (String(component) as NSString).expandingTildeInPath
                candidates.append(URL(fileURLWithPath: dir).appendingPathComponent("gh").path)
            }
        }
        for path in candidates where isExecutable(path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    static func copilotAppsURL(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        userHome.appendingPathComponent(".config/github-copilot/apps.json")
    }

    static func ghHostsURL(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        userHome.appendingPathComponent(".config/gh/hosts.yml")
    }

    static func hasLocalSession(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        if copilotAppsToken(userHome: userHome) != nil {
            return true
        }
        return FileManager.default.fileExists(atPath: ghHostsURL(userHome: userHome).path)
    }

    static func copilotAppsToken(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        guard let data = try? Data(contentsOf: copilotAppsURL(userHome: userHome)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        for value in root.values {
            if let entry = value as? [String: Any],
               let token = entry["oauth_token"] as? String,
               !token.isEmpty {
                return token
            }
        }
        return nil
    }

    static func resolveToken(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let token = copilotAppsToken(userHome: userHome) {
            return token
        }
        if let gh = ghExecutableURL(environment: environment) {
            let outcome = TimedProcess.run(executable: gh, arguments: ["auth", "token"], timeout: 3)
            if !outcome.timedOut, outcome.terminationStatus == 0, let token = outcome.output, !token.isEmpty {
                return token
            }
        }
        return nil
    }

    static func fetchUsage(
        tokenOverride: String? = nil,
        perform: (@Sendable (String) async -> (Data, Int)?)? = nil
    ) async -> CopilotUsageFetch {
        guard let token = tokenOverride ?? resolveToken() else {
            return .unavailable(CopilotUsageCopy.signIn)
        }
        let response: (Data, Int)?
        if let perform {
            response = await perform(token)
        } else {
            response = await requestUsage(token: token)
        }
        guard let (data, status) = response else {
            return .unavailable(CopilotUsageCopy.unreachable)
        }
        if status == 401 || status == 403 {
            return .unavailable(CopilotUsageCopy.expired)
        }
        if status == 404 {
            return .unavailable(CopilotUsageCopy.noSubscription)
        }
        guard (200..<300).contains(status) else {
            return .unavailable(CopilotUsageCopy.unreachable)
        }
        return .payload(data)
    }

    private static func requestUsage(token: String) async -> (Data, Int)? {
        var request = URLRequest(url: usageURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("vscode/1.99.0", forHTTPHeaderField: "Editor-Version")
        request.setValue("GitHubCopilotChat/0.26.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse
        else { return nil }
        return (data, http.statusCode)
    }
}

// MARK: - Gemini App Client (gemini.google.com/usage)

enum GeminiAppSettings {
    static let accountIndexKey = "com.grokcursorusage.geminiApp.accountIndex"
    static let hasManualCookieKey = "com.grokcursorusage.geminiApp.hasManualCookie"
    static let hasWebSessionKey = "com.grokcursorusage.geminiApp.hasWebSession"
    static let webSessionSyncedAtKey = "com.grokcursorusage.geminiApp.webSessionSyncedAt"
    static let keychainService = "com.grokcursorusage.geminiApp.cookie"
    static let keychainAccount = "gemini.google.com"

    static func hasWebSession(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: hasWebSessionKey)
    }

    static func setHasWebSession(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: hasWebSessionKey)
    }

    static func webSessionSyncedAt(defaults: UserDefaults = .standard) -> Date? {
        defaults.object(forKey: webSessionSyncedAtKey) as? Date
    }

    static func setWebSessionSyncedAt(_ date: Date?, defaults: UserDefaults = .standard) {
        if let date {
            defaults.set(date, forKey: webSessionSyncedAtKey)
        } else {
            defaults.removeObject(forKey: webSessionSyncedAtKey)
        }
    }

    static func accountIndex(defaults: UserDefaults = .standard) -> String {
        let raw = defaults.string(forKey: accountIndexKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.count == 1, let ch = raw.first, ch >= "0", ch <= "9" {
            return raw
        }
        return ""
    }

    static func setAccountIndex(_ value: String, defaults: UserDefaults = .standard) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count == 1, let ch = trimmed.first, ch >= "0", ch <= "9" {
            defaults.set(trimmed, forKey: accountIndexKey)
        } else {
            defaults.removeObject(forKey: accountIndexKey)
        }
    }

    static func accountPrefixes(accountIndex: String) -> [String] {
        let trimmed = accountIndex.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count == 1, let ch = trimmed.first, ch >= "0", ch <= "9" {
            return ["/u/\(trimmed)"]
        }
        return ["", "/u/1", "/u/2", "/u/3"]
    }

    static func normalizedCookieHeader(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("cookie:") {
            trimmed = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    static func hasManualCookie(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: hasManualCookieKey)
    }

    @discardableResult
    static func saveManualCookieHeader(_ raw: String, defaults: UserDefaults = .standard) -> Bool {
        guard let normalized = normalizedCookieHeader(raw) else {
            clearManualCookieHeader(defaults: defaults)
            return false
        }
        #if os(macOS)
        let data = Data(normalized.utf8)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        let saved: Bool
        if updateStatus == errSecSuccess {
            saved = true
        } else if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            saved = SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        } else {
            saved = false
        }
        if saved {
            defaults.set(true, forKey: hasManualCookieKey)
        }
        return saved
        #else
        return false
        #endif
    }

    static func clearManualCookieHeader(defaults: UserDefaults = .standard) {
        defaults.set(false, forKey: hasManualCookieKey)
        #if os(macOS)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
        #endif
    }

    static func loadManualCookieHeader(defaults: UserDefaults = .standard) -> String? {
        guard hasManualCookie(defaults: defaults) else { return nil }
        #if os(macOS)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let raw = String(data: data, encoding: .utf8)
        else { return nil }
        return normalizedCookieHeader(raw)
        #else
        return nil
        #endif
    }
}

enum ChromeSafeStorage {
    static let service = "Chrome Safe Storage"
    static let account = "Chrome"

    /// Decrypts a Chrome macOS cookie value.
    /// Chromium DB `meta.version >= 24` prepends SHA256(host_key) (32 bytes) to the plaintext.
    static func decryptCookieValue(
        _ encrypted: Data,
        hostKey: String,
        dbVersion: Int,
        password: Data
    ) -> String? {
        guard !encrypted.isEmpty,
              let plain = CursorSafeStorage.decrypt(ciphertext: encrypted, password: password),
              !plain.isEmpty
        else { return nil }

        let payload: Data
        #if canImport(CryptoKit)
        if dbVersion >= 24, plain.count >= 32 {
            let expectedDigest = Data(SHA256.hash(data: Data(hostKey.utf8)))
            if plain.prefix(32) == expectedDigest {
                payload = Data(plain.dropFirst(32))
            } else if String(data: plain, encoding: .utf8) != nil {
                payload = plain
            } else {
                payload = Data(plain.dropFirst(32))
            }
        } else {
            payload = plain
        }
        #else
        payload = plain
        #endif

        guard let text = String(data: payload, encoding: .utf8) else { return nil }
        let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        return cleaned.isEmpty ? nil : cleaned
    }

    #if os(macOS)
    static func copyPassword() -> CursorKeychainPasswordResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIAllow,
            kSecUseOperationPrompt as String: GeminiAppUsageCopy.keychainDenied,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return CursorKeychainAccess.result(status: status, data: item as? Data)
    }
    #else
    static func copyPassword() -> CursorKeychainPasswordResult {
        .notFound
    }
    #endif
}

actor ChromeSafeStorageSecrets {
    static let shared = ChromeSafeStorageSecrets()

    private var password: Data?
    private var promptsSuppressed = false
    private var inFlight: Task<CursorKeychainPasswordResult, Never>?

    var isPrompting: Bool { inFlight != nil }

    func allowPromptAgain() {
        promptsSuppressed = false
    }

    func password(
        lookup: @escaping @Sendable () async -> CursorKeychainPasswordResult
    ) async -> CursorKeychainPasswordResult {
        if let password {
            return .password(password)
        }
        if promptsSuppressed {
            return .denied
        }
        if let inFlight {
            return await inFlight.value
        }
        let task = Task { await lookup() }
        inFlight = task
        let result = lookupResult(await task.value)
        inFlight = nil
        switch result {
        case .password(let data):
            password = data
        case .denied:
            promptsSuppressed = true
        case .notFound:
            break
        }
        return result
    }

    private func lookupResult(_ result: CursorKeychainPasswordResult) -> CursorKeychainPasswordResult {
        if case .password(let data) = result, data.isEmpty {
            return .notFound
        }
        return result
    }
}

enum GeminiAppCookieHeader {
    static let rotatableCookieNames: Set<String> = [
        "__Secure-1PSIDTS",
        "__Secure-3PSIDTS",
        "__Secure-1PSIDCC",
        "__Secure-3PSIDCC",
        "SIDCC",
    ]

    static func parseHeader(_ header: String) -> [(name: String, value: String)] {
        header.split(separator: ";").compactMap { rawPart in
            let part = rawPart.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = part.firstIndex(of: "=") else { return nil }
            let name = part[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = part[part.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !value.isEmpty else { return nil }
            return (name, value)
        }
    }

    static func value(named name: String, in header: String) -> String? {
        parseHeader(header).first { $0.name == name }?.value
    }

    static func sha256Hex(_ text: String) -> String {
        CursorSHA256.hex(Data(text.utf8))
    }

    static func applyingOverlay(_ overlay: [String: String], to header: String) -> String {
        let filtered = overlay.filter { rotatableCookieNames.contains($0.key) && !$0.value.isEmpty }
        guard !filtered.isEmpty else { return header }

        var appliedNames = Set<String>()
        var pairs = parseHeader(header).map { pair -> (name: String, value: String) in
            if let replacement = filtered[pair.name] {
                appliedNames.insert(pair.name)
                return (pair.name, replacement)
            }
            return pair
        }
        for name in filtered.keys.sorted() where !appliedNames.contains(name) {
            if let value = filtered[name] {
                pairs.append((name, value))
            }
        }
        return pairs.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    static func parseSetCookies(_ setCookieHeaders: [String]) -> [String: String] {
        var result: [String: String] = [:]
        for header in setCookieHeaders {
            let segments = header.split(separator: ";").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard let first = segments.first,
                  let eq = first.firstIndex(of: "=")
            else { continue }
            let isCleared = segments.dropFirst().contains { segment in
                let lower = segment.lowercased()
                if lower.hasPrefix("max-age="),
                   let seconds = Int(lower.dropFirst(8).trimmingCharacters(in: .whitespacesAndNewlines)) {
                    return seconds <= 0
                }
                return false
            }
            guard !isCleared else { continue }
            let name = first[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = first[first.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard rotatableCookieNames.contains(name), !value.isEmpty else { continue }
            result[name] = value
        }
        return result
    }

    static func rotateRequestHeader(from header: String) -> String? {
        guard let psid = value(named: "__Secure-1PSID", in: header), !psid.isEmpty,
              let psidts = value(named: "__Secure-1PSIDTS", in: header), !psidts.isEmpty
        else { return nil }
        return "__Secure-1PSID=\(psid); __Secure-1PSIDTS=\(psidts)"
    }

    static func responseSetCookies(from http: HTTPURLResponse, url: URL, now: Date = .now) -> [String] {
        var stringHeaders: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                stringHeaders[k] = v
            }
        }
        return HTTPCookie.cookies(withResponseHeaderFields: stringHeaders, for: url)
            .filter { cookie in
                guard rotatableCookieNames.contains(cookie.name), !cookie.value.isEmpty else {
                    return false
                }
                if let expiresDate = cookie.expiresDate, expiresDate <= now {
                    return false
                }
                return true
            }
            .map { "\($0.name)=\($0.value)" }
    }
}

actor GeminiAppRotatedCookieStore {
    static let keychainService = "com.grokcursorusage.geminiApp.rotatedCookies"
    static let keychainAccount = "v1"
    static let proactiveRotationInterval: TimeInterval = 10 * 60
    static let minimumRetryInterval: TimeInterval = 65
    static let unsupportedRotationBackoff: TimeInterval = 30 * 60
    static let maxEntries = 8

    struct Entry: Codable, Sendable, Equatable {
        var sourcePsidtsHash: String
        var rotatedAt: Date
        var lastRotateAttemptAt: Date?
        var rotationUnsupportedUntil: Date? = nil
        var cookies: [String: String]
    }

    static let shared = GeminiAppRotatedCookieStore(persistToKeychain: true)

    private let persistToKeychain: Bool
    private var loadedFromKeychain = false
    private var entries: [String: Entry] = [:]

    init(persistToKeychain: Bool = false) {
        self.persistToKeychain = persistToKeychain
    }

    func entry(for psidHash: String) -> Entry? {
        ensureLoaded()
        return entries[psidHash]
    }

    func recordRotateAttempt(
        for psidHash: String,
        sourcePsidtsHash: String,
        fallbackRotatedAt: Date,
        at now: Date
    ) {
        ensureLoaded()
        if var existing = entries[psidHash], existing.sourcePsidtsHash == sourcePsidtsHash {
            existing.lastRotateAttemptAt = now
            entries[psidHash] = existing
        } else {
            entries[psidHash] = Entry(
                sourcePsidtsHash: sourcePsidtsHash,
                rotatedAt: fallbackRotatedAt,
                lastRotateAttemptAt: now,
                cookies: [:]
            )
        }
        trimAndSave()
    }

    func markRotationUnsupported(
        for psidHash: String,
        sourcePsidtsHash: String,
        fallbackRotatedAt: Date,
        until: Date,
        at now: Date
    ) {
        ensureLoaded()
        if var existing = entries[psidHash], existing.sourcePsidtsHash == sourcePsidtsHash {
            existing.lastRotateAttemptAt = now
            existing.rotationUnsupportedUntil = until
            entries[psidHash] = existing
        } else {
            entries[psidHash] = Entry(
                sourcePsidtsHash: sourcePsidtsHash,
                rotatedAt: fallbackRotatedAt,
                lastRotateAttemptAt: now,
                rotationUnsupportedUntil: until,
                cookies: [:]
            )
        }
        trimAndSave()
    }

    func upsert(
        psidHash: String,
        sourcePsidtsHash: String,
        newCookies: [String: String],
        psidtsWasRotated: Bool,
        initialRotatedAt: Date,
        now: Date
    ) {
        ensureLoaded()
        let filtered = newCookies.filter {
            GeminiAppCookieHeader.rotatableCookieNames.contains($0.key) && !$0.value.isEmpty
        }
        guard !filtered.isEmpty else { return }

        if var existing = entries[psidHash], existing.sourcePsidtsHash == sourcePsidtsHash {
            for (key, value) in filtered {
                existing.cookies[key] = value
            }
            if psidtsWasRotated {
                existing.rotatedAt = now
                existing.rotationUnsupportedUntil = nil
            }
            entries[psidHash] = existing
        } else {
            entries[psidHash] = Entry(
                sourcePsidtsHash: sourcePsidtsHash,
                rotatedAt: psidtsWasRotated ? now : initialRotatedAt,
                lastRotateAttemptAt: nil,
                rotationUnsupportedUntil: nil,
                cookies: filtered
            )
        }
        trimAndSave()
    }

    func remove(for psidHash: String) {
        ensureLoaded()
        guard entries.removeValue(forKey: psidHash) != nil else { return }
        saveToKeychainIfNeeded()
    }

    private func ensureLoaded() {
        guard !loadedFromKeychain else { return }
        loadedFromKeychain = true
        guard persistToKeychain else { return }
        #if canImport(Security) && os(macOS)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return }
        entries = decoded
        #endif
    }

    private func trimAndSave() {
        if entries.count > Self.maxEntries {
            let keptKeys = entries
                .sorted { $0.value.rotatedAt > $1.value.rotatedAt }
                .prefix(Self.maxEntries)
                .map(\.key)
            let kept = Set(keptKeys)
            entries = entries.filter { kept.contains($0.key) }
        }
        saveToKeychainIfNeeded()
    }

    private func saveToKeychainIfNeeded() {
        guard persistToKeychain else { return }
        #if canImport(Security) && os(macOS)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.keychainAccount,
        ]
        if entries.isEmpty {
            SecItemDelete(baseQuery as CFDictionary)
            return
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        let attributes: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            SecItemAdd(addQuery as CFDictionary, nil)
        }
        #endif
    }
}

enum GeminiAppBrowserCookies {
    static let authCookieNames: Set<String> = ["__Secure-1PSID", "__Secure-3PSID", "SID", "SAPISID"]

    static func isAllowedHost(_ domain: String) -> Bool {
        var host = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix(".") {
            host.removeFirst()
        }
        return host == "gemini.google.com" || host == "google.com"
    }

    static func isAllowedPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "/" || trimmed.hasPrefix("/u/")
    }

    static func safariCookieFiles(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        var urls: [URL] = [
            userHome.appendingPathComponent(
                "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"
            ),
        ]
        urls.append(contentsOf: GrokAppSession.cookieFiles(userHome: userHome))
        var seen = Set<String>()
        return urls.filter { url in
            let standardized = url.standardizedFileURL.path
            guard seen.insert(standardized).inserted else { return false }
            return FileManager.default.isReadableFile(atPath: standardized)
        }
    }

    static func isSafariPermissionBlocked(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let safariCookies = userHome.appendingPathComponent(
            "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"
        )
        if FileManager.default.isReadableFile(atPath: safariCookies.path) {
            return (try? Data(contentsOf: safariCookies)) == nil
        }
        let safariData = userHome.appendingPathComponent(
            "Library/Containers/com.apple.Safari/Data",
            isDirectory: true
        )
        return FileManager.default.fileExists(atPath: safariCookies.path)
            || !FileManager.default.isReadableFile(atPath: safariData.path)
    }

    struct Session: Sendable, Equatable {
        var source: String
        var header: String
        var psidtsUpdatedAt: Date?
    }

    static func safariCookieHeaders(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = .now
    ) -> [String] {
        safariSessions(userHome: userHome, now: now).map(\.header)
    }

    static func safariSessions(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = .now
    ) -> [Session] {
        safariCookieFiles(userHome: userHome).compactMap { url -> Session? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            let cookies = SafariBinaryCookies.parse(data).filter {
                isAllowedHost($0.domain) && isAllowedPath($0.path) && GrokAppSession.isLive($0, now: now)
            }
            let deduped = deduplicatedSafariCookies(cookies)
            guard deduped.contains(where: { authCookieNames.contains($0.name) }) else {
                return nil
            }
            guard let header = GrokAppSession.cookieHeader(from: deduped), !header.isEmpty else {
                return nil
            }
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return Session(source: "safari", header: header, psidtsUpdatedAt: mtime)
        }
    }

    private static func deduplicatedSafariCookies(_ cookies: [SafariCookie]) -> [SafariCookie] {
        let ordered = cookies.sorted { lhs, rhs in
            let leftGemini = lhs.domain.lowercased().contains("gemini.google.com")
            let rightGemini = rhs.domain.lowercased().contains("gemini.google.com")
            if leftGemini != rightGemini { return leftGemini }
            if lhs.path.count != rhs.path.count { return lhs.path.count > rhs.path.count }
            return lhs.name < rhs.name
        }
        var seen = Set<String>()
        return ordered.filter { cookie in
            !cookie.name.isEmpty && !cookie.value.isEmpty && seen.insert(cookie.name).inserted
        }
    }

    static func chromeCookieDatabases(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        let chromeRoot = userHome.appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: chromeRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let profiles = children.filter { child in
            let name = child.lastPathComponent
            return name == "Default" || name.hasPrefix("Profile ")
        }.sorted { lhs, rhs in
            let left = lhs.lastPathComponent
            let right = rhs.lastPathComponent
            if left == "Default" { return true }
            if right == "Default" { return false }
            return left.localizedStandardCompare(right) == .orderedAscending
        }
        return profiles.compactMap { dir in
            let candidates = [
                dir.appendingPathComponent("Cookies"),
                dir.appendingPathComponent("Network/Cookies"),
            ]
            return candidates.first { FileManager.default.isReadableFile(atPath: $0.path) }
        }
    }

    static func isChromePermissionBlocked(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let chromeRoot = userHome.appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: chromeRoot.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: chromeRoot.path)
            return false
        } catch {
            return true
        }
    }

    struct ChromeCookieRow {
        var hostKey: String
        var name: String
        var path: String
        var value: String
        var encryptedHex: String
        var lastUpdateUTC: Int64
    }

    struct ChromeProfileCookies {
        var dbVersion: Int
        var rows: [ChromeCookieRow]
    }

    static func hasLocalChromeSession(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = .now
    ) -> Bool {
        let databases = chromeCookieDatabases(userHome: userHome)
        guard !databases.isEmpty else { return false }
        let cutoff = chromeMicros(from: now)
        for db in databases {
            let sql = "SELECT 1 FROM cookies WHERE host_key IN ('gemini.google.com', '.gemini.google.com', 'google.com', '.google.com') AND (path = '' OR path = '/' OR path LIKE '/u/%') AND name IN ('__Secure-1PSID', '__Secure-3PSID', 'SID', 'SAPISID') AND (expires_utc = 0 OR expires_utc > \(cutoff)) LIMIT 1;"
            if let output = CursorStateStore.query(sql: sql, database: db),
               !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
        }
        return false
    }

    static func chromeCookieHeaders(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = .now,
        secrets: ChromeSafeStorageSecrets = .shared
    ) async -> (headers: [String], keychainDenied: Bool, dbCount: Int) {
        let result = await chromeSessions(userHome: userHome, now: now, secrets: secrets)
        return (result.sessions.map(\.header), result.keychainDenied, result.dbCount)
    }

    static func chromeSessions(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = .now,
        secrets: ChromeSafeStorageSecrets = .shared
    ) async -> (sessions: [Session], keychainDenied: Bool, dbCount: Int) {
        let databases = chromeCookieDatabases(userHome: userHome)
        guard !databases.isEmpty else { return ([], false, 0) }

        var profiles: [ChromeProfileCookies] = []
        var needsKeychain = false
        for db in databases {
            guard let profile = readChromeProfile(at: db, now: now) else { continue }
            guard profile.rows.contains(where: { authCookieNames.contains($0.name) }) else { continue }
            if profile.rows.contains(where: { $0.value.isEmpty && !$0.encryptedHex.isEmpty }) {
                needsKeychain = true
            }
            profiles.append(profile)
        }
        guard !profiles.isEmpty else { return ([], false, databases.count) }

        var secretPassword: Data?
        var keychainDenied = false
        if needsKeychain {
            let lookup = await secrets.password {
                await MainActor.run { ChromeSafeStorage.copyPassword() }
            }
            switch lookup {
            case .password(let data):
                secretPassword = data
            case .denied:
                keychainDenied = true
            case .notFound:
                break
            }
        }

        let sessions = profiles.compactMap { profile -> Session? in
            var pairs: [(String, String)] = []
            var seenNames = Set<String>()
            var psidtsUpdatedAt: Date?
            let ordered = profile.rows.sorted { lhs, rhs in
                let leftGemini = lhs.hostKey.lowercased().contains("gemini.google.com")
                let rightGemini = rhs.hostKey.lowercased().contains("gemini.google.com")
                if leftGemini != rightGemini { return leftGemini }
                if lhs.path.count != rhs.path.count { return lhs.path.count > rhs.path.count }
                return lhs.name < rhs.name
            }
            for row in ordered {
                guard isAllowedHost(row.hostKey), isAllowedPath(row.path), !row.name.isEmpty else { continue }
                let value: String?
                if !row.value.isEmpty {
                    value = row.value
                } else if let secretPassword,
                          let encrypted = dataFromHex(row.encryptedHex) {
                    value = ChromeSafeStorage.decryptCookieValue(
                        encrypted,
                        hostKey: row.hostKey,
                        dbVersion: profile.dbVersion,
                        password: secretPassword
                    )
                } else {
                    value = nil
                }
                guard let value, !value.isEmpty else { continue }
                if seenNames.insert(row.name).inserted {
                    pairs.append((row.name, value))
                    if row.name == "__Secure-1PSIDTS" {
                        psidtsUpdatedAt = chromeDate(fromMicros: row.lastUpdateUTC)
                    }
                }
            }
            guard pairs.contains(where: { authCookieNames.contains($0.0) }) else {
                return nil
            }
            let header = pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
            return Session(source: "chrome", header: header, psidtsUpdatedAt: psidtsUpdatedAt)
        }
        return (sessions, keychainDenied && sessions.isEmpty, databases.count)
    }

    private static func readChromeProfile(at database: URL, now: Date) -> ChromeProfileCookies? {
        let cutoff = chromeMicros(from: now)
        let fullSQL = "SELECT host_key, name, path, value, hex(encrypted_value) AS encrypted_hex, last_update_utc FROM cookies WHERE host_key IN ('gemini.google.com', '.gemini.google.com', 'google.com', '.google.com') AND (path = '' OR path = '/' OR path LIKE '/u/%') AND (expires_utc = 0 OR expires_utc > \(cutoff));"
        let legacySQL = "SELECT host_key, name, path, value, hex(encrypted_value) AS encrypted_hex FROM cookies WHERE host_key IN ('gemini.google.com', '.gemini.google.com', 'google.com', '.google.com') AND (path = '' OR path = '/' OR path LIKE '/u/%') AND (expires_utc = 0 OR expires_utc > \(cutoff));"
        guard let rowsOutput = CursorStateStore.query(sql: fullSQL, database: database, json: true)
                ?? CursorStateStore.query(sql: legacySQL, database: database, json: true),
              let rowsData = rowsOutput.data(using: .utf8),
              let jsonRows = try? JSONSerialization.jsonObject(with: rowsData) as? [[String: Any]]
        else { return nil }

        let versionSQL = "SELECT value FROM meta WHERE key = 'version' LIMIT 1;"
        let versionText = CursorStateStore.query(sql: versionSQL, database: database)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dbVersion = Int(versionText) ?? 24

        let rows = jsonRows.compactMap { entry -> ChromeCookieRow? in
            guard let hostKey = entry["host_key"] as? String,
                  let name = entry["name"] as? String
            else { return nil }
            let path = (entry["path"] as? String) ?? "/"
            guard isAllowedPath(path) else { return nil }
            let lastUpdateUTC: Int64
            if let num = entry["last_update_utc"] as? NSNumber {
                lastUpdateUTC = num.int64Value
            } else if let text = entry["last_update_utc"] as? String, let parsed = Int64(text) {
                lastUpdateUTC = parsed
            } else {
                lastUpdateUTC = 0
            }
            return ChromeCookieRow(
                hostKey: hostKey,
                name: name,
                path: path,
                value: (entry["value"] as? String) ?? "",
                encryptedHex: (entry["encrypted_hex"] as? String) ?? "",
                lastUpdateUTC: lastUpdateUTC
            )
        }
        return ChromeProfileCookies(dbVersion: dbVersion, rows: rows)
    }

    private static func chromeMicros(from date: Date) -> Int64 {
        let chromeEpochOffset: TimeInterval = 11_644_473_600
        return Int64((date.timeIntervalSince1970 + chromeEpochOffset) * 1_000_000)
    }

    private static func chromeDate(fromMicros micros: Int64) -> Date? {
        guard micros > 0 else { return nil }
        let chromeEpochOffset: TimeInterval = 11_644_473_600
        let seconds = (Double(micros) / 1_000_000.0) - chromeEpochOffset
        guard seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func dataFromHex(_ hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard !chars.isEmpty, chars.count.isMultiple(of: 2) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        var index = 0
        while index < chars.count {
            guard let hi = hexNibble(chars[index]),
                  let lo = hexNibble(chars[index + 1])
            else { return nil }
            bytes.append((hi << 4) | lo)
            index += 2
        }
        return Data(bytes)
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 55
        case 97...102: return byte - 87
        default: return nil
        }
    }
}

enum GeminiAppHTTPCookieFilter {
    static func cookieHeader(from cookies: [HTTPCookie], now: Date = .now) -> String? {
        let live = cookies.filter { cookie in
            guard GeminiAppBrowserCookies.isAllowedHost(cookie.domain),
                  GeminiAppBrowserCookies.isAllowedPath(cookie.path),
                  !cookie.name.isEmpty,
                  !cookie.value.isEmpty
            else { return false }
            if let expiresDate = cookie.expiresDate, expiresDate <= now {
                return false
            }
            return true
        }
        let ordered = live.sorted { lhs, rhs in
            let leftGemini = lhs.domain.lowercased().contains("gemini.google.com")
            let rightGemini = rhs.domain.lowercased().contains("gemini.google.com")
            if leftGemini != rightGemini { return leftGemini }
            if lhs.path.count != rhs.path.count { return lhs.path.count > rhs.path.count }
            return lhs.name < rhs.name
        }
        var seen = Set<String>()
        let deduped = ordered.filter { seen.insert($0.name).inserted }
        guard deduped.contains(where: { GeminiAppBrowserCookies.authCookieNames.contains($0.name) }) else {
            return nil
        }
        return deduped.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }
}

#if os(macOS) && canImport(WebKit) && canImport(AppKit)
@MainActor
final class GeminiAppWebSession {
    static let shared = GeminiAppWebSession()
    static let safariUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"
    static let usageURL = URL(string: "https://gemini.google.com/usage")!
    static let silentRefreshCooldown: TimeInterval = 15 * 60

    private var signInController: GeminiAppSignInWindowController?
    private var lastSilentRefreshAt: Date?
    private var silentRefreshInFlight = false

    func currentSession(
        syncedAt: Date?,
        now: Date = .now
    ) async -> GeminiAppBrowserCookies.Session? {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        guard let header = GeminiAppHTTPCookieFilter.cookieHeader(from: cookies, now: now) else {
            return nil
        }
        return GeminiAppBrowserCookies.Session(
            source: "webkit",
            header: header,
            psidtsUpdatedAt: syncedAt
        )
    }

    func presentSignInWindow(onSignedIn: @escaping @MainActor () -> Void) {
        if let existing = signInController {
            NSApp.activate(ignoringOtherApps: true)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = GeminiAppSignInWindowController(
            onSignedIn: onSignedIn,
            onClosed: { [weak self] in
                self?.signInController = nil
            }
        )
        signInController = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    func signOut(defaults: UserDefaults = .standard) async {
        GeminiAppSettings.setHasWebSession(false, defaults: defaults)
        GeminiAppSettings.setWebSessionSyncedAt(nil, defaults: defaults)
        let store = WKWebsiteDataStore.default().httpCookieStore
        let cookies = await store.allCookies()
        for cookie in cookies where cookie.domain.lowercased().contains("google.com") {
            await store.deleteCookie(cookie)
        }
    }

    func refreshSilentlyIfNeeded(
        previousPsidts: String?,
        now: Date = .now
    ) async -> GeminiAppBrowserCookies.Session? {
        guard signInController == nil,
              !silentRefreshInFlight
        else { return nil }
        if let lastSilentRefreshAt,
           now.timeIntervalSince(lastSilentRefreshAt) < Self.silentRefreshCooldown {
            return nil
        }

        silentRefreshInFlight = true
        lastSilentRefreshAt = now
        defer { silentRefreshInFlight = false }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        webView.customUserAgent = Self.safariUserAgent
        defer {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
        }

        webView.load(URLRequest(url: Self.usageURL))

        for _ in 0..<24 {
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled { break }

            let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            if let header = GeminiAppHTTPCookieFilter.cookieHeader(from: cookies, now: .now),
               let newTs = GeminiAppCookieHeader.value(named: "__Secure-1PSIDTS", in: header),
               !newTs.isEmpty,
               newTs != previousPsidts {
                return GeminiAppBrowserCookies.Session(
                    source: "webkit",
                    header: header,
                    psidtsUpdatedAt: .now
                )
            }

            if !webView.isLoading,
               let url = webView.url,
               let host = url.host?.lowercased(),
               host == "accounts.google.com" {
                let path = url.path.lowercased()
                if path.contains("/signin") || path.contains("/accountchooser") || path.contains("/servicelogin") {
                    break
                }
            }
        }
        return nil
    }
}

@MainActor
final class GeminiAppSignInWindowController: NSWindowController, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    private let webView: WKWebView
    private let onSignedIn: @MainActor () -> Void
    private let onClosed: @MainActor () -> Void
    private var didComplete = false
    private var verifying = false

    init(
        onSignedIn: @escaping @MainActor () -> Void,
        onClosed: @escaping @MainActor () -> Void
    ) {
        self.onSignedIn = onSignedIn
        self.onClosed = onClosed

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.customUserAgent = GeminiAppWebSession.safariUserAgent
        self.webView = webView

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Sign in to Gemini App"
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)

        window.delegate = self
        webView.navigationDelegate = self
        webView.uiDelegate = self

        let contentView = NSView()
        contentView.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = contentView

        let label = NSTextField(labelWithString: "Sign in to Google to connect Gemini App (stays active when browsers are closed).")
        label.font = NSFont.systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 2
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let doneButton = NSButton(title: "Done", target: self, action: #selector(handleDoneClicked))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"

        let headerBar = NSStackView(views: [label, doneButton])
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.orientation = .horizontal
        headerBar.alignment = .centerY
        headerBar.spacing = 10
        headerBar.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)

        let divider = NSBox()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.boxType = .separator

        contentView.addSubview(headerBar)
        contentView.addSubview(divider)
        contentView.addSubview(webView)

        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: contentView.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            divider.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            webView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])

        webView.load(URLRequest(url: GeminiAppWebSession.usageURL))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleDoneClicked() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let cookies = await self.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            if GeminiAppHTTPCookieFilter.cookieHeader(from: cookies) != nil, !self.didComplete {
                self.didComplete = true
                GeminiAppSettings.setHasWebSession(true)
                GeminiAppSettings.setWebSessionSyncedAt(.now)
                self.onSignedIn()
            }
            self.window?.close()
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !didComplete,
              !verifying,
              webView.url?.host?.lowercased() == "gemini.google.com"
        else { return }
        verifying = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let cookies = await self.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            guard let header = GeminiAppHTTPCookieFilter.cookieHeader(from: cookies),
                  GeminiAppCookieHeader.value(named: "__Secure-1PSID", in: header) != nil,
                  GeminiAppCookieHeader.value(named: "__Secure-1PSIDTS", in: header) != nil
            else {
                self.verifying = false
                return
            }
            let check = await GeminiAppQuotaClient.fetchUsage(sessionsOverride: [header])
            if case .payload = check, !self.didComplete {
                self.didComplete = true
                GeminiAppSettings.setHasWebSession(true)
                GeminiAppSettings.setWebSessionSyncedAt(.now)
                self.onSignedIn()
                self.window?.close()
            } else {
                self.verifying = false
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        onClosed()
    }
}
#endif

enum GeminiAppUsageFetch: Sendable, Equatable {
    case payload(windows: [ServiceWindowReading], plan: String?)
    case unavailable(String)
}

enum GeminiAppQuotaClient {
    struct Response: Sendable, Equatable {
        var statusCode: Int
        var data: Data
        var locationHeader: String? = nil
        var setCookies: [String] = []
    }

    static let querySignature = "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg="
    static let variablesJSON = "{\"g1Request\":{\"entrypoints\":[\"GEMINI_USAGE_SETTINGS_UPGRADE_BANNER\"]},\"workspaceRequest\":{\"recommendationsForSurfaceRequests\":[]},\"includeUsageLimits\":true}"
    static let rotateCookiesURL = URL(string: "https://accounts.google.com/RotateCookies")!
    static let rotateCookiesBody = Data("[000,\"-0000000000000000000\"]".utf8)
    static let permissionBlockedMessage = "Allow AI Usage Meter in Full Disk Access (for Safari), allow Chrome access, or paste a Cookie header in Services"

    #if canImport(OSLog)
    private static let log = Logger(subsystem: "com.grokcursorusage", category: "gemini-app")
    #endif

    private static let uriComponentAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~"
    )

    private static func encodeURIComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: uriComponentAllowed) ?? value
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let redirectDelegate = NoRedirectDelegate()

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
    }()

    static func allowKeychainPrompt() async {
        await ChromeSafeStorageSecrets.shared.allowPromptAgain()
    }

    static func timedOutMessage(secrets: ChromeSafeStorageSecrets = .shared) async -> String {
        await secrets.isPrompting ? GeminiAppUsageCopy.keychainWaiting : GeminiAppUsageCopy.unreachable
    }

    static func hasLocalSession(
        defaults: UserDefaults = .standard,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = .now
    ) -> Bool {
        if GeminiAppSettings.hasManualCookie(defaults: defaults) {
            return true
        }
        if GeminiAppSettings.hasWebSession(defaults: defaults) {
            return true
        }
        if !GeminiAppBrowserCookies.safariCookieHeaders(userHome: userHome, now: now).isEmpty {
            return true
        }
        return GeminiAppBrowserCookies.hasLocalChromeSession(userHome: userHome, now: now)
    }

    static func requestURL(prefix: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "gemini.google.com"
        components.path = "\(prefix)/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery"
        components.percentEncodedQuery =
            "query_signature=\(encodeURIComponent(querySignature))&variables=\(encodeURIComponent(variablesJSON))"
        return components.url
    }

    private enum PrefixAttemptOutcome {
        case payload(windows: [ServiceWindowReading], plan: String?, setCookies: [String])
        case terminalUnavailable(GeminiAppUsageFetch)
        case nonAuthFailure(GeminiAppUsageFetch)
        case authRejected
    }

    static func fetchUsage(
        defaults: UserDefaults = .standard,
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = .now,
        secrets: ChromeSafeStorageSecrets = .shared,
        sessionsOverride: [String]? = nil,
        candidateSessionsOverride: [GeminiAppBrowserCookies.Session]? = nil,
        rotationStore: GeminiAppRotatedCookieStore? = nil,
        perform: (@Sendable (URL, String) async -> Response?)? = nil,
        rotate: (@Sendable (String) async -> Response?)? = nil,
        silentWebRefresh: (@Sendable (String?) async -> GeminiAppBrowserCookies.Session?)? = nil
    ) async -> GeminiAppUsageFetch {
        let prefixes = GeminiAppSettings.accountPrefixes(
            accountIndex: GeminiAppSettings.accountIndex(defaults: defaults)
        )

        let candidateSessions: [GeminiAppBrowserCookies.Session]
        let chromeKeychainDenied: Bool
        let permissionsBlocked: Bool
        if let candidateSessionsOverride {
            candidateSessions = candidateSessionsOverride
            chromeKeychainDenied = false
            permissionsBlocked = false
        } else if let sessionsOverride {
            candidateSessions = sessionsOverride.map {
                GeminiAppBrowserCookies.Session(source: "override", header: $0, psidtsUpdatedAt: nil)
            }
            chromeKeychainDenied = false
            permissionsBlocked = false
        } else {
            var collected: [GeminiAppBrowserCookies.Session] = []
            let manual = GeminiAppSettings.loadManualCookieHeader(defaults: defaults)
            if let manual {
                collected.append(GeminiAppBrowserCookies.Session(source: "manual", header: manual, psidtsUpdatedAt: nil))
            }
            let webkitSession: GeminiAppBrowserCookies.Session?
            #if os(macOS) && canImport(WebKit) && canImport(AppKit)
            if GeminiAppSettings.hasWebSession(defaults: defaults) {
                let syncedAt = GeminiAppSettings.webSessionSyncedAt(defaults: defaults)
                webkitSession = await GeminiAppWebSession.shared.currentSession(syncedAt: syncedAt, now: now)
            } else {
                webkitSession = nil
            }
            #else
            webkitSession = nil
            #endif
            if let webkitSession {
                collected.append(webkitSession)
            }
            let safariFiles = GeminiAppBrowserCookies.safariCookieFiles(userHome: userHome)
            let safariSessions = GeminiAppBrowserCookies.safariSessions(userHome: userHome, now: now)
            collected.append(contentsOf: safariSessions)
            let chrome = await GeminiAppBrowserCookies.chromeSessions(
                userHome: userHome,
                now: now,
                secrets: secrets
            )
            collected.append(contentsOf: chrome.sessions)
            chromeKeychainDenied = chrome.keychainDenied
            let safariBlocked = GeminiAppBrowserCookies.isSafariPermissionBlocked(userHome: userHome)
            let chromeBlocked = GeminiAppBrowserCookies.isChromePermissionBlocked(userHome: userHome)
            permissionsBlocked = collected.isEmpty && !chromeKeychainDenied && (safariBlocked || chromeBlocked)
            candidateSessions = collected

            #if canImport(OSLog)
            log.notice(
                "sources manual=\(manual != nil, privacy: .public) webkit=\(webkitSession != nil, privacy: .public) safariFiles=\(safariFiles.count, privacy: .public) safariHeaders=\(safariSessions.count, privacy: .public) safariBlocked=\(safariBlocked, privacy: .public) chromeDBs=\(chrome.dbCount, privacy: .public) chromeHeaders=\(chrome.sessions.count, privacy: .public) chromeBlocked=\(chromeBlocked, privacy: .public) chromeKeychainDenied=\(chrome.keychainDenied, privacy: .public)"
            )
            #endif
        }

        let isCustomOverride = (sessionsOverride != nil || candidateSessionsOverride != nil)
        let activeStore: GeminiAppRotatedCookieStore? = rotationStore ?? (isCustomOverride ? nil : .shared)

        let onlyChromeSource = !candidateSessions.isEmpty && candidateSessions.allSatisfy { $0.source == "chrome" }
        var chromeDBSCRefusedRotation = false
        var attempted = false
        var fallbackFailure: GeminiAppUsageFetch?

        func recordFallbackIfNeeded(_ failure: GeminiAppUsageFetch) {
            if fallbackFailure == nil {
                fallbackFailure = failure
            }
        }

        func seedStoreOnReady(
            headerUsed: String,
            responseSetCookies: [String],
            psidHash: String?,
            diskPsidtsHash: String,
            baselineRotatedAt: Date
        ) async {
            guard let activeStore, let psidHash else { return }
            var seedCookies = GeminiAppCookieHeader.parseSetCookies(responseSetCookies)
            let respRotatedPsidts = seedCookies["__Secure-1PSIDTS"] != nil
            if seedCookies["__Secure-1PSIDTS"] == nil,
               let current1 = GeminiAppCookieHeader.value(named: "__Secure-1PSIDTS", in: headerUsed) {
                seedCookies["__Secure-1PSIDTS"] = current1
            }
            if seedCookies["__Secure-3PSIDTS"] == nil,
               let current3 = GeminiAppCookieHeader.value(named: "__Secure-3PSIDTS", in: headerUsed) {
                seedCookies["__Secure-3PSIDTS"] = current3
            }
            await activeStore.upsert(
                psidHash: psidHash,
                sourcePsidtsHash: diskPsidtsHash,
                newCookies: seedCookies,
                psidtsWasRotated: respRotatedPsidts,
                initialRotatedAt: baselineRotatedAt,
                now: now
            )
        }

        for candidate in candidateSessions {
            attempted = true
            let psid = GeminiAppCookieHeader.value(named: "__Secure-1PSID", in: candidate.header)
            let diskPsidts = GeminiAppCookieHeader.value(named: "__Secure-1PSIDTS", in: candidate.header)
            let psidHash = psid.map(GeminiAppCookieHeader.sha256Hex)
            let diskPsidtsHash = diskPsidts.map(GeminiAppCookieHeader.sha256Hex) ?? ""

            let cached: GeminiAppRotatedCookieStore.Entry? = if let activeStore, let psidHash {
                await activeStore.entry(for: psidHash)
            } else {
                nil
            }
            let sameDiskSource = (cached != nil && cached?.sourcePsidtsHash == diskPsidtsHash)
            var workingHeader = sameDiskSource
                ? GeminiAppCookieHeader.applyingOverlay(cached!.cookies, to: candidate.header)
                : candidate.header
            let baselineRotatedAt = sameDiskSource ? cached!.rotatedAt : (candidate.psidtsUpdatedAt ?? now)
            let lastAttempt = sameDiskSource ? cached?.lastRotateAttemptAt : nil
            let canAttemptRotate = lastAttempt == nil
                || now.timeIntervalSince(lastAttempt!) >= GeminiAppRotatedCookieStore.minimumRetryInterval
            var rotationUnsupported = sameDiskSource && (cached?.rotationUnsupportedUntil.map { $0 > now } ?? false)
            if rotationUnsupported, candidate.source == "chrome" {
                chromeDBSCRefusedRotation = true
            }
            var didAttemptRotateThisFetch = false

            if let activeStore,
               let psidHash,
               !rotationUnsupported,
               now.timeIntervalSince(baselineRotatedAt) >= GeminiAppRotatedCookieStore.proactiveRotationInterval,
               canAttemptRotate,
               GeminiAppCookieHeader.rotateRequestHeader(from: workingHeader) != nil {
                didAttemptRotateThisFetch = true
                await activeStore.recordRotateAttempt(
                    for: psidHash,
                    sourcePsidtsHash: diskPsidtsHash,
                    fallbackRotatedAt: baselineRotatedAt,
                    at: now
                )
                let rotResp = await rotateHTTP(cookieHeader: workingHeader, rotate: rotate)
                let rotated = GeminiAppCookieHeader.parseSetCookies(rotResp?.setCookies ?? [])
                let gotPsidts = rotated["__Secure-1PSIDTS"] != nil
                #if canImport(OSLog)
                let rotStatus = rotResp.map { String($0.statusCode) } ?? "nil"
                log.notice(
                    "rotate stage=proactive source=\(candidate.source, privacy: .public) status=\(rotStatus, privacy: .public) gotPsidts=\(gotPsidts, privacy: .public)"
                )
                #endif
                if rotResp?.statusCode == 200 {
                    if !rotated.isEmpty {
                        await activeStore.upsert(
                            psidHash: psidHash,
                            sourcePsidtsHash: diskPsidtsHash,
                            newCookies: rotated,
                            psidtsWasRotated: gotPsidts,
                            initialRotatedAt: baselineRotatedAt,
                            now: now
                        )
                        workingHeader = GeminiAppCookieHeader.applyingOverlay(rotated, to: workingHeader)
                    }
                    if !gotPsidts {
                        rotationUnsupported = true
                        await activeStore.markRotationUnsupported(
                            for: psidHash,
                            sourcePsidtsHash: diskPsidtsHash,
                            fallbackRotatedAt: baselineRotatedAt,
                            until: now.addingTimeInterval(GeminiAppRotatedCookieStore.unsupportedRotationBackoff),
                            at: now
                        )
                        if candidate.source == "chrome" {
                            chromeDBSCRefusedRotation = true
                        }
                    }
                } else if rotResp?.statusCode == 401 || rotResp?.statusCode == 403, sameDiskSource {
                    await activeStore.remove(for: psidHash)
                    workingHeader = candidate.header
                }
            }

            let firstAttemptHeader = workingHeader
            let outcome = await attemptPrefixes(
                prefixes: prefixes,
                header: workingHeader,
                source: candidate.source,
                now: now,
                perform: perform
            )

            switch outcome {
            case .payload(let windows, let plan, let setCookies):
                await seedStoreOnReady(
                    headerUsed: workingHeader,
                    responseSetCookies: setCookies,
                    psidHash: psidHash,
                    diskPsidtsHash: diskPsidtsHash,
                    baselineRotatedAt: baselineRotatedAt
                )
                return .payload(windows: windows, plan: plan)
            case .terminalUnavailable(let fetch):
                return fetch
            case .nonAuthFailure(let fetch):
                recordFallbackIfNeeded(fetch)
                continue
            case .authRejected:
                var stillAuthRejected = true
                if !didAttemptRotateThisFetch,
                   !rotationUnsupported,
                   let activeStore,
                   let psidHash,
                   canAttemptRotate,
                   GeminiAppCookieHeader.rotateRequestHeader(from: workingHeader) != nil {
                    didAttemptRotateThisFetch = true
                    await activeStore.recordRotateAttempt(
                        for: psidHash,
                        sourcePsidtsHash: diskPsidtsHash,
                        fallbackRotatedAt: baselineRotatedAt,
                        at: now
                    )
                    let rotResp = await rotateHTTP(cookieHeader: workingHeader, rotate: rotate)
                    let rotated = GeminiAppCookieHeader.parseSetCookies(rotResp?.setCookies ?? [])
                    let newTs = rotated["__Secure-1PSIDTS"]
                    let currentTs = GeminiAppCookieHeader.value(named: "__Secure-1PSIDTS", in: workingHeader)
                    let gotFreshPsidts = newTs != nil && newTs != currentTs
                    #if canImport(OSLog)
                    let rotStatus = rotResp.map { String($0.statusCode) } ?? "nil"
                    log.notice(
                        "rotate stage=reactive source=\(candidate.source, privacy: .public) status=\(rotStatus, privacy: .public) gotPsidts=\(gotFreshPsidts, privacy: .public)"
                    )
                    #endif
                    if rotResp?.statusCode == 200, newTs == nil {
                        rotationUnsupported = true
                        await activeStore.markRotationUnsupported(
                            for: psidHash,
                            sourcePsidtsHash: diskPsidtsHash,
                            fallbackRotatedAt: baselineRotatedAt,
                            until: now.addingTimeInterval(GeminiAppRotatedCookieStore.unsupportedRotationBackoff),
                            at: now
                        )
                        if candidate.source == "chrome" {
                            chromeDBSCRefusedRotation = true
                        }
                    } else if rotResp?.statusCode == 200, gotFreshPsidts {
                        await activeStore.upsert(
                            psidHash: psidHash,
                            sourcePsidtsHash: diskPsidtsHash,
                            newCookies: rotated,
                            psidtsWasRotated: true,
                            initialRotatedAt: baselineRotatedAt,
                            now: now
                        )
                        workingHeader = GeminiAppCookieHeader.applyingOverlay(rotated, to: workingHeader)
                        let retryOutcome = await attemptPrefixes(
                            prefixes: prefixes,
                            header: workingHeader,
                            source: candidate.source,
                            now: now,
                            perform: perform
                        )
                        switch retryOutcome {
                        case .payload(let windows, let plan, let setCookies):
                            await seedStoreOnReady(
                                headerUsed: workingHeader,
                                responseSetCookies: setCookies,
                                psidHash: psidHash,
                                diskPsidtsHash: diskPsidtsHash,
                                baselineRotatedAt: now
                            )
                            return .payload(windows: windows, plan: plan)
                        case .terminalUnavailable(let fetch):
                            return fetch
                        case .nonAuthFailure(let fetch):
                            recordFallbackIfNeeded(fetch)
                            stillAuthRejected = false
                        case .authRejected:
                            stillAuthRejected = true
                        }
                    }
                }

                if stillAuthRejected, candidate.source == "webkit" {
                    let currentPsidts = GeminiAppCookieHeader.value(named: "__Secure-1PSIDTS", in: workingHeader) ?? diskPsidts
                    let refreshed: GeminiAppBrowserCookies.Session?
                    if let silentWebRefresh {
                        refreshed = await silentWebRefresh(currentPsidts)
                    } else if !isCustomOverride, GeminiAppSettings.hasWebSession(defaults: defaults) {
                        #if os(macOS) && canImport(WebKit) && canImport(AppKit)
                        if let updated = await GeminiAppWebSession.shared.refreshSilentlyIfNeeded(
                            previousPsidts: currentPsidts,
                            now: now
                        ) {
                            GeminiAppSettings.setWebSessionSyncedAt(updated.psidtsUpdatedAt, defaults: defaults)
                            refreshed = updated
                        } else {
                            refreshed = nil
                        }
                        #else
                        refreshed = nil
                        #endif
                    } else {
                        refreshed = nil
                    }
                    if let refreshed, refreshed.header != workingHeader {
                        #if canImport(OSLog)
                        log.notice("webkit-refresh source=webkit recovered=true")
                        #endif
                        let refreshedOutcome = await attemptPrefixes(
                            prefixes: prefixes,
                            header: refreshed.header,
                            source: "webkit",
                            now: now,
                            perform: perform
                        )
                        switch refreshedOutcome {
                        case .payload(let windows, let plan, let setCookies):
                            let refreshedPsidHash = GeminiAppCookieHeader.value(named: "__Secure-1PSID", in: refreshed.header)
                                .map(GeminiAppCookieHeader.sha256Hex) ?? psidHash
                            let refreshedDiskHash = GeminiAppCookieHeader.value(named: "__Secure-1PSIDTS", in: refreshed.header)
                                .map(GeminiAppCookieHeader.sha256Hex) ?? ""
                            await seedStoreOnReady(
                                headerUsed: refreshed.header,
                                responseSetCookies: setCookies,
                                psidHash: refreshedPsidHash,
                                diskPsidtsHash: refreshedDiskHash,
                                baselineRotatedAt: refreshed.psidtsUpdatedAt ?? now
                            )
                            return .payload(windows: windows, plan: plan)
                        case .terminalUnavailable(let fetch):
                            return fetch
                        case .nonAuthFailure(let fetch):
                            recordFallbackIfNeeded(fetch)
                            stillAuthRejected = false
                        case .authRejected:
                            break
                        }
                    } else {
                        #if canImport(OSLog)
                        log.notice("webkit-refresh source=webkit recovered=false")
                        #endif
                    }
                }

                if stillAuthRejected, sameDiskSource, let activeStore, let psidHash {
                    await activeStore.remove(for: psidHash)
                    if firstAttemptHeader != candidate.header {
                        let rawOutcome = await attemptPrefixes(
                            prefixes: prefixes,
                            header: candidate.header,
                            source: candidate.source,
                            now: now,
                            perform: perform
                        )
                        switch rawOutcome {
                        case .payload(let windows, let plan, let setCookies):
                            await seedStoreOnReady(
                                headerUsed: candidate.header,
                                responseSetCookies: setCookies,
                                psidHash: psidHash,
                                diskPsidtsHash: diskPsidtsHash,
                                baselineRotatedAt: candidate.psidtsUpdatedAt ?? now
                            )
                            return .payload(windows: windows, plan: plan)
                        case .terminalUnavailable(let fetch):
                            return fetch
                        case .nonAuthFailure(let fetch):
                            recordFallbackIfNeeded(fetch)
                        case .authRejected:
                            break
                        }
                    }
                }
            }
        }

        if let fallbackFailure {
            return fallbackFailure
        }
        if attempted {
            if onlyChromeSource && chromeDBSCRefusedRotation {
                return .unavailable(GeminiAppUsageCopy.chromeDBSCExpired)
            }
            return .unavailable(GeminiAppUsageCopy.expired)
        }
        if chromeKeychainDenied {
            return .unavailable(GeminiAppUsageCopy.keychainDenied)
        }
        if permissionsBlocked {
            return .unavailable(permissionBlockedMessage)
        }
        return .unavailable(GeminiAppUsageCopy.signIn)
    }

    private static func attemptPrefixes(
        prefixes: [String],
        header: String,
        source: String,
        now: Date,
        perform: (@Sendable (URL, String) async -> Response?)?
    ) async -> PrefixAttemptOutcome {
        for prefix in prefixes {
            guard let url = requestURL(prefix: prefix) else { continue }
            guard let response = await sendWithTransientRetry(url: url, cookieHeader: header, perform: perform) else {
                #if canImport(OSLog)
                log.notice("attempt source=\(source, privacy: .public) prefix=\(prefix, privacy: .public) status=nil")
                #endif
                return .nonAuthFailure(.unavailable(GeminiAppUsageCopy.unreachable))
            }

            if [301, 302, 303, 307, 308].contains(response.statusCode) {
                let location = response.locationHeader ?? ""
                let redirectHost = URL(string: location)?.host ?? "none"
                #if canImport(OSLog)
                log.notice("attempt source=\(source, privacy: .public) prefix=\(prefix, privacy: .public) status=\(response.statusCode, privacy: .public) redirectHost=\(redirectHost, privacy: .public)")
                #endif
                if isSorryVerificationRedirect(location) {
                    return .terminalUnavailable(.unavailable(GeminiAppUsageCopy.verificationRequired))
                }
                if isGoogleAccountsRedirect(location) {
                    return .authRejected
                }
                return .nonAuthFailure(.unavailable(GeminiAppUsageCopy.unreachable))
            }

            if response.statusCode == 401 || response.statusCode == 403 {
                #if canImport(OSLog)
                log.notice("attempt source=\(source, privacy: .public) prefix=\(prefix, privacy: .public) status=\(response.statusCode, privacy: .public)")
                #endif
                return .authRejected
            }
            if response.statusCode == 429 {
                #if canImport(OSLog)
                log.notice("attempt source=\(source, privacy: .public) prefix=\(prefix, privacy: .public) status=429")
                #endif
                return .terminalUnavailable(.unavailable(GeminiAppUsageCopy.rateLimited))
            }
            if response.statusCode != 200 {
                #if canImport(OSLog)
                log.notice("attempt source=\(source, privacy: .public) prefix=\(prefix, privacy: .public) status=\(response.statusCode, privacy: .public)")
                #endif
                return .nonAuthFailure(.unavailable(GeminiAppUsageCopy.unreachable))
            }

            if let text = String(data: response.data, encoding: .utf8),
               text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
                #if canImport(OSLog)
                log.notice("attempt source=\(source, privacy: .public) prefix=\(prefix, privacy: .public) status=200 htmlBody=true")
                #endif
                return .authRejected
            }

            let outcome = GeminiAppUsageParsing.parse(from: response.data, now: now)
            #if canImport(OSLog)
            let outcomeLabel: String = switch outcome {
            case .ready(let windows, let plan): "ready(windows=\(windows.count),plan=\(plan ?? "nil"))"
            case .deniedAccount: "deniedAccount"
            case .signedOut: "signedOut"
            case .noWindows: "noWindows"
            case .parseFailure: "parseFailure(bytes=\(response.data.count))"
            }
            log.notice("attempt source=\(source, privacy: .public) prefix=\(prefix, privacy: .public) status=200 parse=\(outcomeLabel, privacy: .public)")
            #endif

            switch outcome {
            case .ready(let windows, let plan):
                return .payload(windows: windows, plan: plan, setCookies: response.setCookies)
            case .deniedAccount:
                continue
            case .signedOut:
                return .authRejected
            case .noWindows:
                return .terminalUnavailable(.unavailable(GeminiAppUsageCopy.noWindows))
            case .parseFailure:
                return .nonAuthFailure(.unavailable(GeminiAppUsageCopy.unreadable))
            }
        }
        return .authRejected
    }

    private static func rotateHTTP(
        cookieHeader: String,
        rotate: (@Sendable (String) async -> Response?)?
    ) async -> Response? {
        guard let pair = GeminiAppCookieHeader.rotateRequestHeader(from: cookieHeader) else {
            return nil
        }
        if let rotate {
            return await rotate(pair)
        }
        var request = URLRequest(url: rotateCookiesURL)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.httpShouldHandleCookies = false
        request.httpBody = rotateCookiesBody
        request.setValue(pair, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://accounts.google.com", forHTTPHeaderField: "Origin")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse
        else { return nil }
        return Response(
            statusCode: http.statusCode,
            data: data,
            locationHeader: http.value(forHTTPHeaderField: "Location"),
            setCookies: GeminiAppCookieHeader.responseSetCookies(from: http, url: rotateCookiesURL)
        )
    }

    private static func sendWithTransientRetry(
        url: URL,
        cookieHeader: String,
        perform: (@Sendable (URL, String) async -> Response?)?
    ) async -> Response? {
        let first = await execute(url: url, cookieHeader: cookieHeader, perform: perform)
        if let first, !(500..<600).contains(first.statusCode) {
            return first
        }
        try? await Task.sleep(for: .seconds(1))
        if Task.isCancelled { return first }
        return await execute(url: url, cookieHeader: cookieHeader, perform: perform) ?? first
    }

    private static func execute(
        url: URL,
        cookieHeader: String,
        perform: (@Sendable (URL, String) async -> Response?)?
    ) async -> Response? {
        if let perform {
            return await perform(url, cookieHeader)
        }
        return await send(url: url, cookieHeader: cookieHeader)
    }

    private static func send(url: URL, cookieHeader: String) async -> Response? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.httpShouldHandleCookies = false
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("https://gemini.google.com/usage", forHTTPHeaderField: "Referer")
        request.setValue(GrokWebBillingClient.browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse
        else { return nil }
        return Response(
            statusCode: http.statusCode,
            data: data,
            locationHeader: http.value(forHTTPHeaderField: "Location"),
            setCookies: GeminiAppCookieHeader.responseSetCookies(from: http, url: url)
        )
    }

    private static func isSorryVerificationRedirect(_ location: String) -> Bool {
        guard let url = URL(string: location),
              let host = url.host?.lowercased()
        else { return false }
        return (host == "google.com" || host == "www.google.com")
            && url.path.lowercased().hasPrefix("/sorry")
    }

    private static func isGoogleAccountsRedirect(_ location: String) -> Bool {
        guard let url = URL(string: location),
              let host = url.host?.lowercased()
        else { return false }
        return host == "accounts.google.com"
    }
}

// MARK: - Local Service Detection & Guided Connect Helpers

enum ServiceConnectionState: Equatable, Sendable {
    case connected
    case needsSignIn
    case notInstalled
}

enum AIServiceDetection {
    /// Fast, non-prompting detection of which AI services already have a local
    /// sign-in on this Mac. Never triggers a Keychain sheet or subprocess.
    static func detectSignedInServices() -> Set<AIService> {
        var found: Set<AIService> = []
        if GrokQuotaClient.hasSignedInSession() {
            found.insert(.grok)
        }
        if FileManager.default.fileExists(atPath: CursorStateStore.stateDatabase().path) {
            found.insert(.cursor)
        }
        if ClaudeQuotaClient.hasLocalSession() {
            found.insert(.claude)
        }
        if GeminiQuotaClient.executableURL() != nil {
            found.insert(.gemini)
        }
        if GeminiAppQuotaClient.hasLocalSession() {
            found.insert(.geminiApp)
        }
        if OpenAIQuotaClient.hasLocalSession() {
            found.insert(.openai)
        }
        if CopilotQuotaClient.hasLocalSession() {
            found.insert(.copilot)
        }
        return found
    }

    static func installedAppURL(for service: AIService) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        for path in service.appPaths {
            if fm.fileExists(atPath: path) {
                return URL(fileURLWithPath: path)
            }
            if path.hasPrefix("/Applications/") {
                let userPath = home + path
                if fm.fileExists(atPath: userPath) {
                    return URL(fileURLWithPath: userPath)
                }
            }
        }
        return nil
    }

    static func localState(for service: AIService) -> ServiceConnectionState {
        switch service {
        case .grok:
            if GrokQuotaClient.hasSignedInSession() { return .connected }
            if installedAppURL(for: .grok) != nil || GrokCLIVersion.installedVersion() != nil {
                return .needsSignIn
            }
            return .notInstalled
        case .cursor:
            if FileManager.default.fileExists(atPath: CursorStateStore.stateDatabase().path) {
                return .connected
            }
            return installedAppURL(for: .cursor) != nil ? .needsSignIn : .notInstalled
        case .claude:
            if ClaudeQuotaClient.hasLocalSession() { return .connected }
            return installedAppURL(for: .claude) != nil ? .needsSignIn : .notInstalled
        case .gemini:
            if GeminiQuotaClient.executableURL() != nil { return .connected }
            return installedAppURL(for: .gemini) != nil ? .needsSignIn : .notInstalled
        case .geminiApp:
            if GeminiAppQuotaClient.hasLocalSession() { return .connected }
            return installedAppURL(for: .geminiApp) != nil ? .needsSignIn : .notInstalled
        case .openai:
            if OpenAIQuotaClient.hasLocalSession() { return .connected }
            return installedAppURL(for: .openai) != nil ? .needsSignIn : .notInstalled
        case .copilot:
            if CopilotQuotaClient.hasLocalSession() { return .connected }
            if CopilotQuotaClient.ghExecutableURL() != nil || installedAppURL(for: .copilot) != nil {
                return .needsSignIn
            }
            return .notInstalled
        }
    }
}

#if os(macOS)
import AppKit

@MainActor
enum ServiceConnectHelper {
    static func openApp(for service: AIService) {
        if let appURL = AIServiceDetection.installedAppURL(for: service) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(service.installURL)
        }
    }

    static func openInstallPage(for service: AIService) {
        NSWorkspace.shared.open(service.installURL)
    }

    static func copyCommand(_ command: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(command, forType: .string)
    }

    /// Opens macOS Terminal and runs the sign-in command cleanly for the user.
    static func runInTerminal(_ command: String) {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        if let appleScript = NSAppleScript(source: script) {
            var error: NSDictionary?
            appleScript.executeAndReturnError(&error)
            if error == nil { return }
        }
        // Fallback: copy command and open Terminal.
        copyCommand(command)
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
            configuration: NSWorkspace.OpenConfiguration()
        )
    }
}
#endif
