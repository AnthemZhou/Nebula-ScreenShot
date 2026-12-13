// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
@testable import NebulaCore

@Test func releaseVersionsAreNumericAndStableOnly() throws {
    let current = try #require(ReleaseVersion("1.1.10"))
    let previous = try #require(ReleaseVersion("v1.1.9"))
    let next = try #require(ReleaseVersion("v1.2.0"))
    #expect(previous < current)
    #expect(current < next)
    #expect(ReleaseVersion("v1.1.10") == current)
    for tag in ["v", "1.2", "1.2.3.4", "1.2.3-rc1", "1.-2.3", "1.2.3/foo", "v01.02.03", "1.2.3\n"] {
        #expect(ReleaseVersion(tag) == nil)
    }
}

@Test func releaseRequiresAnExactVerifiedOfficialAsset() throws {
    let hash = "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let name = "Nebula-ScreenShot-1.2.0-universal.zip"
    let url = "https://github.com/AnthemZhou/Nebula-ScreenShot/releases/download/v1.2.0/\(name)"
    func release(_ url: String, digest: String? = nil, count: Int = 1, draft: Bool = false,
                 preview: Bool = false) throws -> GitHubRelease {
        var asset: [String: Any] = ["name": name, "browser_download_url": url, "state": "uploaded", "size": 3]
        asset["digest"] = digest
        let info: [String: Any] = ["tag_name": "v1.2.0", "draft": draft, "prerelease": preview,
                                   "assets": Array(repeating: asset, count: count)]
        return try GitHubRelease(data: JSONSerialization.data(withJSONObject: info))
    }
    let valid = try release(url, digest: hash)
    let archive = try #require(valid.archive)
    try archive.verify(Data("abc".utf8))
    #expect(throws: UpdateError.self) { try archive.verify(Data("abd".utf8)) }
    #expect(throws: UpdateError.self) { try archive.verify(Data("ab".utf8)) }
    #expect(throws: UpdateError.self) { try release(url, draft: true) }
    #expect(throws: UpdateError.self) { try release(url, preview: true) }
    #expect(try release(url).archive == nil)
    #expect(try release(url, digest: hash, count: 2).archive == nil)
    #expect(try release(url.replacingOccurrences(of: "AnthemZhou", with: "other"), digest: hash).archive == nil)
    #expect(try release(url.replacingOccurrences(of: "v1.2.0", with: "v1.1.9"), digest: hash).archive == nil)
}
