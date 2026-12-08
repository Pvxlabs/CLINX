import AppKit
import Combine
import CryptoKit
import Foundation

/// One-click in-app update for the Loop.app bundle.
///
/// The manager silently compares `CFBundleVersion` against the P620 Observer's
/// `/v1/app/latest` manifest. Only a strictly newer build is surfaced. Installing
/// downloads the signed zip, verifies its SHA-256, delegates the atomic swap to a
/// detached `/bin/sh` relay, then terminates the running app.
@MainActor
final class AppUpdateManager: ObservableObject {
    enum Phase: Equatable, Sendable {
        case idle
        case downloading
        case verifying
        case installing
        case failed(String)
    }

    @Published private(set) var availableRelease: AppReleaseInfo?
    @Published private(set) var phase: Phase = .idle

    private let serviceProvider: @MainActor () -> (any AppUpdateServing)?
    private let currentBuild: Int64
    private let currentCommit: String?
    private var pollTask: Task<Void, Never>?
    private var installTask: Task<Void, Never>?
    private let checkInterval: UInt64 = 10 * 60 * 1_000_000_000

    init(serviceProvider: @escaping @MainActor () -> (any AppUpdateServing)?,
         currentBuild: Int64? = nil) {
        self.serviceProvider = serviceProvider
        self.currentBuild = currentBuild ?? Self.bundleBuild()
        self.currentCommit = Bundle.main.object(forInfoDictionaryKey: "CLINXBuildCommit") as? String
    }

    /// Splash-safe start: one immediate silent check, then every 10 minutes.
    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.checkForUpdate()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: self.checkInterval)
                guard !Task.isCancelled else { return }
                await self.checkForUpdate()
            }
        }
    }

    func installUpdate() {
        guard let release = availableRelease else { return }
        switch phase {
        case .downloading, .verifying, .installing: return
        case .idle, .failed: break
        }
        guard installTask == nil else { return }
        phase = .downloading
        installTask = Task { [weak self] in
            guard let self else { return }
            await self.performInstall(release)
            self.installTask = nil
        }
    }

    // MARK: - Polling

    private func checkForUpdate() async {
        switch phase {
        case .downloading, .verifying, .installing: return
        case .idle, .failed: break
        }
        guard let service = serviceProvider() else { return }
        do {
            guard let release = try await service.latestAppRelease(),
                  release.schemaVersion == "1" else { return }
            if release.build > currentBuild {
                availableRelease = release
            } else {
                availableRelease = nil
                if case .failed = phase { phase = .idle }
            }
        } catch {
            // Any 404, transport or schema error stays silent by design.
        }
    }

    // MARK: - Install state machine

    private func performInstall(_ release: AppReleaseInfo) async {
        let manager = FileManager.default
        // Fixed /tmp root per the release contract so the relay can sweep leftovers.
        let workDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("clinx-update-\(UUID().uuidString)", isDirectory: true)
        var keepWorkDir = false
        do {
            try manager.createDirectory(at: workDir, withIntermediateDirectories: true)
            guard let service = serviceProvider() else { throw UpdateError.unavailable }
            let zipURL = workDir.appendingPathComponent("CLINX-Monitor.zip")
            phase = .downloading
            try await service.downloadLatestApp(to: zipURL)

            phase = .verifying
            try Self.verify(zipURL, release: release)

            let extractDir = workDir.appendingPathComponent("extract", isDirectory: true)
            try manager.createDirectory(at: extractDir, withIntermediateDirectories: true)
            try Self.run("/usr/bin/ditto", ["-x", "-k", zipURL.path, extractDir.path])
            let loopApp = extractDir.appendingPathComponent("Loop.app", isDirectory: true)
            let legacyApp = extractDir.appendingPathComponent("CLINX.app", isDirectory: true)
            let newApp = manager.fileExists(atPath: loopApp.path) ? loopApp : legacyApp
            guard manager.fileExists(atPath: newApp.path) else { throw UpdateError.invalidBundle }
            try Self.run("/usr/bin/xattr", ["-cr", newApp.path])

            let identity = Self.signingIdentity()
            var sign = ["--force", "--deep", "--sign", identity]
            if identity != "-" { sign.append("--timestamp=none") }
            sign.append(newApp.path)
            try Self.run("/usr/bin/codesign", sign)

            phase = .installing
            let target = Self.replacementTarget()
            let script = workDir.appendingPathComponent("relay.sh")
            try Self.relayScript.write(to: script, atomically: true, encoding: .utf8)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

            let relay = Process()
            relay.executableURL = URL(fileURLWithPath: "/bin/sh")
            relay.arguments = [
                script.path,
                String(ProcessInfo.processInfo.processIdentifier),
                target,
                newApp.path,
            ]
            relay.standardInput = FileHandle.nullDevice
            relay.standardOutput = FileHandle.nullDevice
            relay.standardError = FileHandle.nullDevice
            try relay.run()
            keepWorkDir = true
            NSApplication.shared.terminate(nil)
        } catch {
            if !keepWorkDir { try? manager.removeItem(at: workDir) }
            phase = .failed(Self.message(for: error))
        }
    }

    // MARK: - Helpers

    private static func bundleBuild() -> Int64 {
        switch Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") {
        case let string as String: return Int64(string) ?? 0
        case let number as NSNumber: return number.int64Value
        default: return 0
        }
    }

    private static func verify(_ zipURL: URL, release: AppReleaseInfo) throws {
        if release.sizeBytes > 0 {
            let attributes = try FileManager.default.attributesOfItem(atPath: zipURL.path)
            if let size = attributes[.size] as? NSNumber, size.int64Value != release.sizeBytes {
                throw UpdateError.checksumMismatch
            }
        }
        let data = try Data(contentsOf: zipURL, options: [.mappedIfSafe])
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let expected = release.sha256.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hex.caseInsensitiveCompare(expected) == .orderedSame else {
            throw UpdateError.checksumMismatch
        }
    }

    private static func signingIdentity() -> String {
        let identity = "CLINX Monitor Local Development"
        if capture("/usr/bin/security", ["find-certificate", "-c", identity]) != nil {
            return identity
        }
        guard let output = capture("/usr/bin/security",
                                   ["find-identity", "-v", "-p", "codesigning"]),
              output.contains(identity) else { return "-" }
        return identity
    }

    private static func capture(_ tool: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError.command(tool, process.terminationStatus)
        }
    }

    private static func replacementTarget() -> String {
        let bundle = Bundle.main.bundlePath
        if bundle.hasSuffix("/CLINX.app") {
            return (bundle as NSString).deletingLastPathComponent + "/Loop.app"
        }
        return bundle.hasSuffix(".app") ? bundle : "/Applications/Loop.app"
    }

    private static func message(for error: Error) -> String {
        if let update = error as? UpdateError {
            return update.errorDescription ?? "更新失败，请重试"
        }
        return "更新失败，请重试"
    }

    private static let relayScript = """
    #!/bin/sh
    set -eu
    pid="$1"
    target="$2"
    new_app="$3"
    legacy="$(dirname "$target")/CLINX.app"
    while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done
    rm -rf "$target" "$legacy"
    mv "$new_app" "$target"
    /usr/bin/open "$target"
    rm -rf /tmp/clinx-update-*
    """
}

private enum UpdateError: LocalizedError {
    case unavailable
    case checksumMismatch
    case invalidBundle
    case command(String, Int32)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "更新通道不可用"
        case .checksumMismatch: return "校验失败，请重试"
        case .invalidBundle: return "更新包不完整"
        case .command: return "安装步骤失败，请重试"
        }
    }
}
