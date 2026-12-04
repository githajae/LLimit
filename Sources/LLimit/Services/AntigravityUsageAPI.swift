import Foundation

// MARK: - Antigravity

/// Runs the Antigravity CLI's `agy usage --json` and reads its quota groups.
///
/// The CLI owns the sign-in. Normally it keeps the token in the login
/// keychain under one fixed item, so only one account fits. With HOME
/// pointed elsewhere the CLI finds no login keychain and stores the token
/// in files under that HOME instead, so every extra Antigravity account
/// gets its own private HOME and never touches the CLI's own sign-in.
struct AntigravityUsageAPI: UsageAPI {
    static var defaultHome: String { NSHomeDirectory() + "/.gemini/antigravity-cli" }
    static var privateRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LLimit/antigravity", isDirectory: true)
    }
    static let binaryName = "agy"
    static let timeout: TimeInterval = 30

    /// The account that reads the CLI's own sign-in (the login keychain).
    static func usesDefaultHome(_ account: Account) -> Bool {
        standardized(account.configDir) == standardized(defaultHome)
    }

    /// The HOME to run agy with, or nil for the CLI's own sign-in.
    static func homeOverride(for account: Account) -> String? {
        usesDefaultHome(account) ? nil : account.configDir
    }

    static func privateHome(for id: UUID) -> String {
        privateRoot.appendingPathComponent(id.uuidString, isDirectory: true).path
    }

    /// Whether LLimit created this directory and may delete it.
    static func isPrivateHome(_ path: String) -> Bool {
        standardized(path).hasPrefix(standardized(privateRoot.path) + "/")
    }

    static func preparePrivateHome(_ path: String) throws {
        let fm = FileManager.default
        for dir in [privateRoot.path, path] {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        }
        preparePrivateKeychain(home: path)
    }

    /// agy saves a refreshed token with `/usr/bin/security` first. Under a
    /// private HOME there is no login keychain, so macOS asks "A keychain
    /// cannot be found to store …" on every refresh. Give that HOME its own
    /// keychain (empty password, never auto-locks) and make it the default,
    /// so the save succeeds quietly. With HOME set, `security` reads and
    /// writes that HOME's keychain list only; the user's own keychains are
    /// untouched. Repeated on every run because the default-keychain choice
    /// for a non-standard HOME may not survive a restart, and the keychain
    /// is locked again after one.
    static func preparePrivateKeychain(home: String) {
        let keychains = URL(fileURLWithPath: home).appendingPathComponent("Library/Keychains", isDirectory: true)
        let keychain = keychains.appendingPathComponent("login.keychain-db").path
        try? FileManager.default.createDirectory(at: keychains, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        if !FileManager.default.fileExists(atPath: keychain) {
            security(["create-keychain", "-p", "", keychain], home: home)
            security(["set-keychain-settings", keychain], home: home)
        }
        security(["list-keychains", "-d", "user", "-s", keychain], home: home)
        security(["default-keychain", "-d", "user", "-s", keychain], home: home)
        security(["unlock-keychain", "-p", "", keychain], home: home)
    }

    private static func security(_ arguments: [String], home: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return }
        process.waitUntilExit()
    }

    /// What to run in Terminal to sign this account in.
    static func signInCommand(for account: Account) -> String {
        guard let home = homeOverride(for: account) else { return "agy" }
        return "HOME='\(home.replacingOccurrences(of: "'", with: "'\\''"))' agy"
    }

    private static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    enum AntigravityError: LocalizedError {
        case cliMissing
        case notSignedIn
        case timedOut
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .cliMissing: return "Antigravity CLI (agy) not found"
            case .notSignedIn: return "Not signed in — see Settings → Sign in"
            case .timedOut: return "Antigravity usage timed out"
            case .failed(let message): return "Antigravity: \(message)"
            }
        }
    }

    func fetch(account: Account) async throws -> UsageSnapshot {
        guard let binary = await CLILoginRunner.resolveBinary(Self.binaryName) else {
            throw AntigravityError.cliMissing
        }
        let home = Self.homeOverride(for: account)
        if let home { try? Self.preparePrivateHome(home) }
        let output = try await Self.run(binary: binary, home: home)
        var snapshot = try Self.parse(output)
        snapshot.email = Self.signedInEmail(home: home ?? NSHomeDirectory())
        return snapshot
    }

    // MARK: CLI

    static func run(binary: String, home: String?) async throws -> Data {
        var environment = CLIEnvironment.make(binaryPath: binary)
        if let home { environment["HOME"] = home }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: binary)
                process.arguments = ["usage", "--json"]
                process.environment = environment
                process.standardInput = FileHandle.nullDevice
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: AntigravityError.cliMissing)
                    return
                }
                let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                // Drain stderr alongside stdout so neither pipe fills and stalls agy.
                var errData = Data()
                let errDone = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    errDone.signal()
                }
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                errDone.wait()
                process.waitUntilExit()
                deadline.cancel()
                if process.terminationReason == .uncaughtSignal {
                    continuation.resume(throwing: AntigravityError.timedOut)
                } else if data.isEmpty {
                    // Failures such as "Please sign in…" go to stderr only.
                    continuation.resume(returning: errData)
                } else {
                    continuation.resume(returning: data)
                }
            }
        }
    }

    /// agy prints no account in `usage`, but its log for that run records
    /// "applyAuthResult: email=<address>, …".
    static func signedInEmail(home: String) -> String? {
        let log = URL(fileURLWithPath: home).appendingPathComponent(".gemini/antigravity-cli/cli.log")
        guard let handle = try? FileHandle(forReadingFrom: log) else { return nil }
        defer { try? handle.close() }
        guard let text = String(data: handle.readData(ofLength: 64 * 1024), encoding: .utf8) else { return nil }
        return email(fromLog: text)
    }

    static func email(fromLog text: String) -> String? {
        guard let range = text.range(of: #"applyAuthResult: email=[^,\s]+"#, options: .regularExpression) else { return nil }
        let email = String(text[range].dropFirst("applyAuthResult: email=".count))
        return email.contains("@") ? email : nil
    }

    // MARK: Parsing

    struct Response: Decodable {
        let status: String?
        let response: String?
        let command: Command?

        struct Command: Decodable {
            let data: Payload?
        }

        struct Payload: Decodable {
            let groups: [Group]?
        }

        struct Group: Decodable {
            let name: String
            let buckets: [Bucket]?
        }

        struct Bucket: Decodable {
            let id: String?
            let name: String?
            let window: String?
            let remaining_fraction: Double?
            let reset_time: String?
        }
    }

    static func parse(_ data: Data, fetchedAt: Date = Date()) throws -> UsageSnapshot {
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw error(fromMessage: text)
        }
        guard response.status == "SUCCESS", let groups = response.command?.data?.groups else {
            throw error(fromMessage: response.response ?? response.status ?? "")
        }

        var windows: [UsageWindow] = []
        for group in groups {
            let name = shortGroupName(group.name)
            for bucket in group.buckets ?? [] {
                guard let remaining = bucket.remaining_fraction else { continue }
                let label = "\(name) \(windowLabel(bucket.window ?? bucket.name ?? ""))"
                // Keep SwiftUI rows keyed by label unique.
                guard !windows.contains(where: { $0.label == label }) else { continue }
                windows.append(UsageWindow(
                    label: label,
                    usedPercent: max(0, min(1, 1 - remaining)),
                    resetsAt: bucket.reset_time.flatMap(parseResetTime)
                ))
            }
        }
        return UsageSnapshot(
            fetchedAt: fetchedAt,
            windows: windows,
            note: nil,
            email: nil,
            planLabel: nil,
            organization: nil
        )
    }

    static func error(fromMessage message: String) -> AntigravityError {
        let lower = message.lowercased()
        if lower.contains("sign in") || lower.contains("sign-in") || lower.contains("log in")
            || lower.contains("login") || lower.contains("unauthenticated") || lower.contains("auth") {
            return .notSignedIn
        }
        var firstLine = message.split(separator: "\n").first.map(String.init) ?? ""
        if firstLine.hasPrefix("Error: ") { firstLine = String(firstLine.dropFirst("Error: ".count)) }
        return .failed(firstLine.isEmpty ? "usage request failed" : firstLine)
    }

    /// "Gemini Models" → "Gemini", "Claude and GPT models" → "Claude/GPT".
    static func shortGroupName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespaces)
        for suffix in [" Models", " models"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        name = name.replacingOccurrences(of: " and ", with: "/")
        return name.isEmpty ? raw : name
    }

    /// The CLI's `window` is "5h" or "weekly"; the rest of LLimit keys
    /// window lengths off "5h" / "7d".
    static func windowLabel(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower == "weekly" || lower.contains("week") { return "7d" }
        if lower == "5h" || lower.contains("five hour") { return "5h" }
        return raw
    }

    /// The CLI reports the Unix epoch for a window that has not started.
    static func parseResetTime(_ string: String) -> Date? {
        guard let date = GrokUsageAPI.parseDate(string), date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }
}
