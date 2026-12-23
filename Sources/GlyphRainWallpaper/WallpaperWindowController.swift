import AppKit

@MainActor
final class WallpaperWindowController: NSWindowController {
    private var screenID: String
    private let rendererView: NativeMetalRendererView
    private var isSystemSuspended = false
    private var isWindowOccluded = false

    init(screen: NSScreen, settings: WallpaperSettings) {
        screenID = ScreenIdentity.id(for: screen)
        rendererView = NativeMetalRendererView(settings: settings)

        let window = WallpaperWindow(screen: screen)
        window.contentView = rendererView
        super.init(window: window)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(occlusionStateDidChange(_:)),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: window
        )

        apply(settings: settings)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(screen: NSScreen, settings: WallpaperSettings) {
        screenID = ScreenIdentity.id(for: screen)
        guard let window else { return }
        if window.frame != screen.frame {
            window.setFrame(screen.frame, display: true)
        }
        apply(settings: settings)
    }

    func show() {
        window?.orderFrontRegardless()
    }

    func apply(settings: WallpaperSettings) {
        rendererView.apply(settings: settings)
    }

    func setSystemSuspended(_ suspended: Bool) {
        guard isSystemSuspended != suspended else { return }
        isSystemSuspended = suspended
        updateSuspensionState()
    }

    func setMaxFps(_ fps: Int) {
        rendererView.setMaxFps(fps)
    }

    func shutdown() {
        NotificationCenter.default.removeObserver(self)
        rendererView.shutdown()
        close()
    }

    @objc private func occlusionStateDidChange(_ notification: Notification) {
        guard let window else { return }
        let occluded = !window.occlusionState.contains(.visible)
        guard isWindowOccluded != occluded else { return }
        isWindowOccluded = occluded
        updateSuspensionState()
    }

    private func updateSuspensionState() {
        rendererView.setSuspended(isSystemSuspended || isWindowOccluded)
    }
}

final class WallpaperWindow: NSWindow {
    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        isReleasedWhenClosed = false
        backgroundColor = .black
        isOpaque = true
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) - 1)
        animationBehavior = .none
        title = "Glyph Rain Wallpaper"
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
