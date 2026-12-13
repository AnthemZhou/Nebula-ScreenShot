// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Darwin
import NebulaCore
import Security

/// Manual checks only. No cookies, accounts, screenshot data or persistent cache.
enum AppUpdate {
    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            let assetHosts = ["release-assets.githubusercontent.com", "objects.githubusercontent.com"]
            guard task.originalRequest?.url?.host == "github.com",
                  let url = request.url, url.scheme == "https", url.port == nil,
                  assetHosts.contains(url.host ?? "") else { completionHandler(nil); return }
            completionHandler(request)
        }
    }

    private static func fetch(_ url: URL, maximumBytes: Int) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 18
        config.timeoutIntervalForResource = 120
        let session = URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Nebula-ScreenShot", forHTTPHeaderField: "User-Agent")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw UpdateError.unavailable }
            if [403, 429].contains(http.statusCode) { throw UpdateError.rateLimit }
            guard http.statusCode == 200 else { throw UpdateError.unavailable }
            guard response.expectedContentLength <= maximumBytes else { throw UpdateError.integrity }
            var result = Data()
            result.reserveCapacity(min(2_000_000, maximumBytes))
            for try await byte in bytes {
                guard result.count < maximumBytes else { throw UpdateError.integrity }
                result.append(byte)
            }
            try Task.checkCancellation()
            return result
        } catch let error as UpdateError { throw error }
        catch { try Task.checkCancellation(); throw UpdateError.unavailable }
    }

    static func latest() async throws -> GitHubRelease {
        let url = URL(string: "https://api.github.com/repos/\(GitHubRelease.repository)/releases/latest")!
        return try await GitHubRelease(data: fetch(url, maximumBytes: 1_000_000))
    }

    static func download(_ asset: GitHubRelease.Archive) async throws -> Data {
        // StagedUpdate verifies these bytes before writing or extracting them.
        try await fetch(asset.url, maximumBytes: asset.size)
    }

    @MainActor static func launch(_ destination: URL) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--after-update"]
        let successor = try await NSWorkspace.shared.openApplication(at: destination, configuration: configuration)
        guard successor.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              successor.bundleIdentifier == Bundle.main.bundleIdentifier,
              successor.bundleURL?.resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path
        else { throw UpdateError.restart }
        for _ in 0..<100 {
            if successor.isTerminated { throw UpdateError.restart }
            if successor.isFinishedLaunching { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        successor.terminate()
        throw UpdateError.restart
    }
}

/// Stage next to the installed app so a single filesystem exchange can both
/// commit the update and retain the previous app until its successor starts.
struct StagedUpdate {
    private let directory: URL
    private let candidate: URL
    let installed: URL
    private let originalID: UInt64
    private let candidateID: UInt64

    private static func identity(_ app: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: app.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let inode = attributes[.systemFileNumber] as? NSNumber else { throw UpdateError.location }
        return inode.uint64Value
    }

    static func prepare(data: Data, release: GitHubRelease, installed: URL) async throws -> Self {
        guard let asset = release.archive else { throw UpdateError.invalidRelease }
        try asset.verify(data)
        let fm = FileManager.default
        let parent = installed.deletingLastPathComponent()
        guard installed.pathExtension == "app", fm.isWritableFile(atPath: parent.path),
              !installed.pathComponents.contains("AppTranslocation") else { throw UpdateError.location }
        let originalID = try identity(installed)
        let current = try metadata(installed)
        guard let version = ReleaseVersion(current.version), release.version > version else { throw UpdateError.invalidRelease }
        let directory = parent.appendingPathComponent(".nebula-update-\(UUID().uuidString)", isDirectory: true)
        do { try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { throw UpdateError.location }
        do {
            let zip = directory.appendingPathComponent("download.zip")
            try data.write(to: zip, options: .withoutOverwriting)
            try Task.checkCancellation()
            // macOS bsdtar rejects path traversal and writes through symlinks
            // by default. Extract only this bundle into the private directory.
            let result = try await PermissionResetProcess().run(executable: URL(fileURLWithPath: "/usr/bin/tar"),
                arguments: ["-xkf", zip.path, "-C", directory.path, "--no-same-owner", "Nebula ScreenShot.app"], timeout: 30)
            guard result.status == 0, !result.wasSignaled else { throw UpdateError.invalidBundle }
            try fm.removeItem(at: zip)
            let candidate = directory.appendingPathComponent("Nebula ScreenShot.app", isDirectory: true)
            try validate(candidate, installed: installed, expected: release.version)
            try Task.checkCancellation()
            return Self(directory: directory, candidate: candidate, installed: installed,
                        originalID: originalID, candidateID: try identity(candidate))
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    private static func metadata(_ app: URL) throws -> (version: String, minimum: String) {
        let file = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: file),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == "io.github.anthemzhou.NebulaScreenShot",
              info["CFBundleExecutable"] as? String == "NebulaScreenShot",
              info["CFBundlePackageType"] as? String == "APPL",
              let version = info["CFBundleShortVersionString"] as? String,
              let minimum = info["LSMinimumSystemVersion"] as? String else { throw UpdateError.invalidBundle }
        return (version, minimum)
    }

    private static func validate(_ app: URL, installed: URL, expected: ReleaseVersion) throws {
        let fm = FileManager.default
        guard let entries = fm.enumerator(at: app, includingPropertiesForKeys: [.fileResourceTypeKey]),
              (try app.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true
        else { throw UpdateError.invalidBundle }
        for case let entry as URL in entries {
            let type = try entry.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType
            guard type == .regular || type == .directory else { throw UpdateError.invalidBundle }
        }
        let info = try metadata(app)
        guard info.version == expected.description,
              fm.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/NebulaScreenShot").path)
        else { throw UpdateError.invalidBundle }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let system = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        guard system.compare(info.minimum, options: .numeric) != .orderedAscending else { throw UpdateError.incompatible }

        // Current public builds are ad hoc. A Mac using a stable signing identity
        // must never silently switch publishers or downgrade to ad hoc.
        var oldCode: SecStaticCode?, newCode: SecStaticCode?, signing: CFDictionary?
        guard SecStaticCodeCreateWithPath(installed as CFURL, [], &oldCode) == errSecSuccess, let oldCode,
              SecStaticCodeCreateWithPath(app as CFURL, [], &newCode) == errSecSuccess, let newCode,
              SecCodeCopySigningInformation(oldCode, SecCSFlags(rawValue: kSecCSSigningInformation), &signing) == errSecSuccess,
              let flags = (signing as? [String: Any])?[kSecCodeInfoFlags as String] as? NSNumber
        else { throw UpdateError.invalidBundle }
        var requirement: SecRequirement?
        if flags.uint32Value & SecCodeSignatureFlags.adhoc.rawValue == 0 {
            guard SecCodeCopyDesignatedRequirement(oldCode, [], &requirement) == errSecSuccess,
                  requirement != nil else { throw UpdateError.invalidBundle }
        }
        let checks = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(newCode, checks, requirement) == errSecSuccess else { throw UpdateError.invalidBundle }
    }

    func discard() { try? FileManager.default.removeItem(at: directory) }

    @MainActor func install(launch: (URL) async throws -> Void) async throws {
        func swap() -> Bool { renamex_np(installed.path, candidate.path, UInt32(RENAME_SWAP)) == 0 }
        var keepBackup = false
        defer { if !keepBackup { discard() } }
        try Task.checkCancellation()
        guard try Self.identity(installed) == originalID, try Self.identity(candidate) == candidateID,
              swap() else { throw UpdateError.location }
        do { try await launch(installed) }
        catch {
            // Launch Services may have taken seconds. Never roll back over a
            // different app installed at this path during the handoff.
            guard (try? Self.identity(installed)) == candidateID,
                  (try? Self.identity(candidate)) == originalID, swap() else {
                keepBackup = true
                throw UpdateError.rollback(candidate)
            }
            throw UpdateError.restart
        }
    }
}
