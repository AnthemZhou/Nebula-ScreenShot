// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit

/// Published Nebula versions use numeric major.minor.patch tags. Never infer a
/// version from a release title, build counter, branch name or download URL.
public struct ReleaseVersion: Comparable, Sendable, CustomStringConvertible {
    private let components: [Int]
    public var description: String { components.map(String.init).joined(separator: ".") }

    public init?(_ string: String) {
        let raw = string.hasPrefix("v") ? string.dropFirst() : string[...]
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.count <= 9 &&
            ($0 == "0" || !$0.hasPrefix("0")) && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }) else { return nil }
        components = parts.compactMap { Int($0) }
        guard components.count == 3 else { return nil }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components)
    }
}

public enum UpdateError: LocalizedError {
    case invalidRelease, unavailable, rateLimit, integrity, location, invalidBundle, incompatible, restart, rollback(URL)

    public var errorDescription: String? {
        switch self {
        case .invalidRelease: return L10n.text("未能识别正式版信息，请查看 GitHub 发行页。", "Could not verify the release information. Check GitHub Releases.")
        case .unavailable: return L10n.text("无法连接 GitHub，请检查网络后重试。", "Could not reach GitHub. Check your connection and try again.")
        case .rateLimit: return L10n.text("GitHub 暂时限制了请求次数，请稍后重试。", "GitHub is limiting requests. Please try again later.")
        case .integrity: return L10n.text("安装包校验失败，已停止更新。", "The downloaded archive failed verification. Update stopped.")
        case .location: return L10n.text("无法在当前位置更新。请把应用移到可写的「应用程序」文件夹后重新打开。", "Move Nebula to a writable Applications folder and reopen it to update.")
        case .invalidBundle: return L10n.text("安装包的应用身份、版本或签名不匹配。", "The application identity, version or signature does not match.")
        case .incompatible: return L10n.text("这个版本需要更新的 macOS。", "This version requires a newer macOS release.")
        case .restart: return L10n.text("新版无法启动，已恢复原版本。", "The new version could not start. The previous version was restored.")
        case .rollback(let backup): return L10n.text("自动恢复失败，原应用保存在 ", "Automatic recovery failed. The original app is at ") + backup.path
        }
    }
}

public struct GitHubRelease: Sendable {
    public static let repository = "AnthemZhou/Nebula-ScreenShot"
    public static let latestPage = URL(string: "https://github.com/\(repository)/releases/latest")!
    public let version: ReleaseVersion
    public let page: URL
    public let archive: Archive?

    public struct Archive: Sendable {
        public let url: URL
        public let size: Int
        private let sha256: String

        fileprivate init?(asset: Asset, url: URL) {
            guard asset.state == "uploaded", asset.browser_download_url == url.absoluteString,
                  let size = asset.size, (1...64 * 1024 * 1024).contains(size),
                  let digest = asset.digest, digest.hasPrefix("sha256:"), digest.count == 71,
                  digest.dropFirst(7).allSatisfy(\.isHexDigit) else { return nil }
            self.url = url
            self.size = size
            self.sha256 = String(digest.dropFirst(7)).lowercased()
        }

        public func verify(_ data: Data) throws {
            guard data.count == size,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256
            else { throw UpdateError.integrity }
        }
    }

    fileprivate struct Asset: Decodable {
        let name, state, browser_download_url, digest: String?
        let size: Int?
    }

    private struct Response: Decodable {
        let tag_name: String
        let draft, prerelease: Bool
        let assets: [Asset]
    }

    public init(data: Data) throws {
        guard let release = try? JSONDecoder().decode(Response.self, from: data),
              !release.draft, !release.prerelease,
              let version = ReleaseVersion(release.tag_name) else { throw UpdateError.invalidRelease }
        self.version = version
        let base = "https://github.com/\(Self.repository)/releases"
        page = URL(string: "\(base)/tag/\(release.tag_name)")!
        let name = "Nebula-ScreenShot-\(version)-universal.zip"
        let matches = release.assets.filter { $0.name == name }
        // The digest comes from the release API over TLS, not from a mutable
        // checksum file next to the ZIP. Missing metadata permits manual review only.
        if matches.count == 1, let asset = matches.first {
            archive = Archive(asset: asset, url: URL(string: "\(base)/download/\(release.tag_name)/\(name)")!)
        } else { archive = nil }
    }
}
