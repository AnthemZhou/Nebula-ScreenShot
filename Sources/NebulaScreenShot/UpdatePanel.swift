// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import NebulaCore

/// A child of the active editor. Closing the panel only dismisses the check.
@MainActor final class UpdatePanel: NSPanel {
    private let heading = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private let backButton = NSButton(title: "", target: nil, action: nil)
    private let current: String
    private let latest: () async throws -> GitHubRelease
    private let install: (StagedUpdate) async throws -> Void
    private var onClose: (() -> Void)?
    private var operation: Task<Void, Never>?
    private var available: GitHubRelease?
    private var installing = false

    init(onClose: @escaping () -> Void, install: @escaping (StagedUpdate) async throws -> Void,
         current: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
         latest: @escaping () async throws -> GitHubRelease = AppUpdate.latest) {
        self.current = current
        self.latest = latest
        self.install = install
        self.onClose = onClose
        super.init(contentRect: NSRect(x: 0, y: 0, width: 404, height: 146),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "Nebula ScreenShot"
        appearance = NSAppearance(named: .darkAqua)
        isReleasedWhenClosed = false
        isMovable = false
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [.fullScreenAuxiliary, .stationary]
        let content = NSVisualEffectView()
        content.material = .hudWindow
        content.state = .active
        contentView = content

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        heading.font = .systemFont(ofSize: 16, weight: .semibold)
        detail.font = .systemFont(ofSize: 13)
        detail.textColor = .secondaryLabelColor
        detail.preferredMaxLayoutWidth = 292
        detail.lineBreakMode = .byWordWrapping
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        actionButton.target = self
        actionButton.action = #selector(performAction)
        backButton.target = self
        backButton.action = #selector(goBack)
        backButton.keyEquivalent = "\u{1b}"
        backButton.keyEquivalentModifierMask = []
        let buttons = NSStackView(views: [backButton, actionButton])
        buttons.spacing = 8
        for view in [icon, heading, detail, progress, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            icon.topAnchor.constraint(equalTo: content.topAnchor, constant: 19),
            icon.widthAnchor.constraint(equalToConstant: 52),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            heading.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            heading.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -44),
            progress.leadingAnchor.constraint(equalTo: heading.trailingAnchor, constant: 9),
            progress.centerYAnchor.constraint(equalTo: heading.centerYAnchor),
            detail.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            detail.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 7),
            detail.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            detail.bottomAnchor.constraint(lessThanOrEqualTo: buttons.topAnchor, constant: -10),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18)
        ])
        check()
    }

    private func show(_ title: String, _ message: String, action: String? = nil, busy: Bool = false) {
        heading.stringValue = title
        detail.stringValue = message
        if busy { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        actionButton.title = action ?? ""
        actionButton.isHidden = action == nil
        backButton.title = busy ? L10n.text("取消", "Cancel") : L10n.text("返回截图", "Back to Capture")
        backButton.isHidden = installing
        standardWindowButton(.closeButton)?.isEnabled = !installing
    }

    private func check() {
        available = nil
        show(L10n.text("正在检查更新…", "Checking for updates…"),
             L10n.text("当前版本 v\(current)", "Current version v\(current)"), busy: true)
        operation = Task { [weak self, latest] in
            do {
                let release = try await latest()
                guard let self, !Task.isCancelled else { return }
                guard let local = ReleaseVersion(current) else { throw UpdateError.invalidBundle }
                let versions = L10n.text("当前 v\(current) · GitHub 正式版 v\(release.version)",
                                         "Installed v\(current) · GitHub release v\(release.version)")
                if release.version == local {
                    show(L10n.text("已是最新版本", "You’re up to date"), "Nebula ScreenShot v\(current)")
                } else if release.version < local {
                    show(L10n.text("当前版本比正式版新", "You’re ahead of the latest release"), versions)
                } else if release.archive == nil {
                    show(L10n.text("发现新版本 v\(release.version)", "New version v\(release.version)"),
                         versions + L10n.text("\n暂无可验证的安装包，请稍后重试。", "\nNo verified package yet. Try again later."),
                         action: L10n.text("重试", "Retry"))
                } else {
                    available = release
                    show(L10n.text("发现新版本 v\(release.version)", "New version v\(release.version)"),
                         L10n.text("当前版本 v\(current)。更新将关闭截图并丢弃未保存的标注。升级后可能需要重新授权录屏。",
                                   "Installed v\(current). Updating closes this capture and discards unsaved edits. macOS may ask for screen recording access again."),
                         action: L10n.text("更新并重新启动", "Update and Restart"))
                }
            } catch { self?.failed(error, checking: true) }
        }
    }

    private func failed(_ error: Error, checking: Bool) {
        guard !Task.isCancelled else { return }
        installing = false
        available = nil
        if case UpdateError.rollback = error {
            // The old app is in a hidden staging folder. Keep its path
            // selectable and do not offer to overwrite the installation again.
            detail.isSelectable = true
            show(L10n.text("需要手动恢复", "Manual recovery needed"), error.localizedDescription)
            return
        }
        let title = checking ? L10n.text("无法检查更新", "Couldn’t check for updates")
                             : L10n.text("未能完成更新", "Update unsuccessful")
        show(title, error.localizedDescription,
             action: L10n.text("重试", "Retry"))
    }

    @objc private func performAction() {
        guard !actionButton.isHidden else { return }
        guard let release = available, let archive = release.archive else { check(); return }
        show(L10n.text("正在下载并校验…", "Downloading and verifying…"),
             "Nebula ScreenShot v\(release.version)", busy: true)
        operation = Task { [weak self] in
            do {
                let data = try await AppUpdate.download(archive)
                try Task.checkCancellation()
                let staged = try await StagedUpdate.prepare(data: data, release: release, installed: Bundle.main.bundleURL)
                guard let self, !Task.isCancelled else { staged.discard(); return }
                installing = true
                show(L10n.text("正在重新启动…", "Restarting…"), "Nebula ScreenShot v\(release.version)", busy: true)
                try await install(staged)
            } catch { self?.failed(error, checking: false) }
        }
    }

    @objc private func goBack() { if !installing { close() } }
    override func cancelOperation(_ sender: Any?) { goBack() }

    override func close() {
        if !installing { operation?.cancel() }
        operation = nil
        parent?.removeChildWindow(self)
        super.close()
        onClose?()
        onClose = nil
    }
}
