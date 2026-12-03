import Foundation

// MARK: - Antigravity

/// Runs the Antigravity CLI's `agy usage --json` and reads its quota groups.
///
/// The CLI owns the sign-in and keeps it under `~/.gemini/antigravity-cli`;
/// it has no setting for another home, so LLimit tracks one Antigravity
/// account: whichever the CLI is signed in to.
struct AntigravityUsageAPI: UsageAPI {
    static var defaultHome: String { NSHomeDirectory() + "/.gemini/antigravity-cli" }
    static let binaryName = "agy"
    static let timeout: TimeInterval = 30

    enum AntigravityError: LocalizedError {
        case cliMissing
        case notSignedIn
        case timedOut
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .cliMissing: return "Antigravity CLI (agy) not found"
            case .notSignedIn: return "Not signed in — run `agy` in Terminal"
            case .timedOut: return "Antigravity usage timed out"
            case .failed(let message): return "Antigravity: \(message)"
            }
        }
    }

    func fetch(account: Account) async throws -> UsageSnapshot {
        guard let binary = await CLILoginRunner.resolveBinary(Self.binaryName) else {
            throw AntigravityError.cliMissing
        }
        let output = try await Self.run(binary: binary)
        return try Self.parse(output)
    }

    // MARK: CLI

    static func run(binary: String) async throws -> Data {
        let environment = CLIEnvironment.make(binaryPath: binary)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: binary)
                process.arguments = ["usage", "--json"]
                process.environment = environment
                process.standardInput = FileHandle.nullDevice
                let outPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: AntigravityError.cliMissing)
                    return
                }
                let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                deadline.cancel()
                if process.terminationReason == .uncaughtSignal {
                    continuation.resume(throwing: AntigravityError.timedOut)
                } else {
                    continuation.resume(returning: data)
                }
            }
        }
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
        let firstLine = message.split(separator: "\n").first.map(String.init) ?? ""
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
