// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import CryptoKit
import NebulaCore

@MainActor func check() async throws {
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent("Nebula-Update-Test-\(UUID().uuidString)")
    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: directory) }
    let installed = directory.appendingPathComponent("Nebula ScreenShot.app")
    let info = installed.appendingPathComponent("Contents/Info.plist")
    func version() throws -> String {
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as! [String: Any]
        return plist["CFBundleShortVersionString"] as! String
    }
    func run(_ executable: String, _ arguments: [String]) async throws {
        let result = try await PermissionResetProcess().run(executable: URL(fileURLWithPath: executable), arguments: arguments)
        guard result.status == 0 else { throw UpdateError.invalidBundle }
    }
    let zip = URL(fileURLWithPath: CommandLine.arguments[1])
    try await run("/usr/bin/ditto", ["-x", "-k", zip.path, directory.path])
    let target = try version()
    let data = try Data(contentsOf: zip)
    let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let name = "Nebula-ScreenShot-\(target)-universal.zip"
    let json = """
    {"tag_name":"v\(target)","draft":false,"prerelease":false,"assets":[{"state":"uploaded",
    "name":"\(name)","size":\(data.count),"digest":"sha256:\(sha)",
    "browser_download_url":"https://github.com/\(GitHubRelease.repository)/releases/download/v\(target)/\(name)"}]}
    """
    let release = try GitHubRelease(data: Data(json.utf8))
    func stage() async throws -> StagedUpdate {
        try await StagedUpdate.prepare(data: data, release: release, installed: installed)
    }

    do { _ = try await stage(); fatalError("Reinstalled the same version") }
    catch UpdateError.invalidRelease {}
    try await run("/usr/bin/plutil", ["-replace", "CFBundleShortVersionString", "-string", "0.0.1", info.path])
    try await run("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", installed.path])
    let old = try Data(contentsOf: info)
    var corrupt = data
    corrupt[0] ^= 1
    do {
        _ = try await StagedUpdate.prepare(data: corrupt, release: release, installed: installed)
        fatalError("Bad checksum accepted")
    } catch UpdateError.integrity {}
    var launched = false
    do {
        let update = try await stage()
        try await update.install { app in
            let v = try version()
            precondition(v == target && app.path == installed.path)
            launched = true
            throw UpdateError.restart
        }
        fatalError("Launch failure ignored")
    } catch UpdateError.restart {}
    let restored = try Data(contentsOf: info)
    precondition(launched && restored == old)
    // A separate installation can arrive while Launch Services is busy.
    // A failed launch must not exchange or delete this third copy.
    let concurrent = try await stage()
    let replacement = directory.appendingPathComponent("replacement.app")
    try fm.copyItem(at: installed, to: replacement)
    let marker = replacement.appendingPathComponent("replacement")
    try Data().write(to: marker)
    do {
        try await concurrent.install { app in
            try fm.moveItem(at: app, to: directory.appendingPathComponent("moved.app"))
            try fm.moveItem(at: replacement, to: app)
            throw UpdateError.restart
        }
        fatalError("Launch failure ignored")
    } catch UpdateError.rollback(let backup) {
        precondition(fm.fileExists(atPath: installed.appendingPathComponent("replacement").path))
        let retained = try Data(contentsOf: backup.appendingPathComponent("Contents/Info.plist"))
        precondition(retained == old)
        try fm.removeItem(at: installed)
        try fm.moveItem(at: backup, to: installed)
        try fm.removeItem(at: backup.deletingLastPathComponent())
    }
    let update = try await stage()
    try await update.install { app in
        try await run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "--all-architectures", app.path])
    }
    let finalVersion = try version()
    let leftovers = try fm.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(".nebula-update-") }
    precondition(finalVersion == target && leftovers.isEmpty)
    print("PASS: blocked identical and corrupt updates, restored failed launch, installed \(target), cleaned staging")
}

Task { @MainActor in
    do { try await check(); exit(0) }
    catch { print("Update check failed:", error); exit(1) }
}
RunLoop.main.run()
