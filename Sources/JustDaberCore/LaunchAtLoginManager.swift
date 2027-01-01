import Foundation
import ServiceManagement

/// Manages macOS Launch-at-Login reliably for both signed bundles (`SMAppService`)
/// and ad-hoc signed `/Applications/JustDaber.app` (`~/Library/LaunchAgents/local.justdaber.JustDaber.plist` via `/usr/bin/open -a`).
public struct LaunchAtLoginManager: Sendable {
    public static let agentLabel = "local.justdaber.JustDaber"
    public static let shared = LaunchAtLoginManager()

    private let launchAgentsDirectory: URL
    private let appBundlePath: String
    private let allowSMAppService: Bool

    public init(
        launchAgentsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true),
        appBundlePath: String = "/Applications/JustDaber.app",
        allowSMAppService: Bool = true
    ) {
        self.launchAgentsDirectory = launchAgentsDirectory
        self.appBundlePath = appBundlePath
        self.allowSMAppService = allowSMAppService
    }

    private var plistURL: URL {
        launchAgentsDirectory.appendingPathComponent("\(Self.agentLabel).plist")
    }

    public func isEnabled() -> Bool {
        if allowSMAppService && Bundle.main.bundleURL.pathExtension == "app" {
            if SMAppService.mainApp.status == .enabled {
                return true
            }
        }
        return FileManager.default.fileExists(atPath: plistURL.path)
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool) -> Bool {
        if enabled {
            // Try native SMAppService first when running from an installed .app bundle
            if allowSMAppService && Bundle.main.bundleURL.pathExtension == "app" {
                do {
                    try SMAppService.mainApp.register()
                    if SMAppService.mainApp.status == .enabled {
                        // Remove fallback LaunchAgent plist so the app is never launched twice
                        try? FileManager.default.removeItem(at: plistURL)
                        return true
                    }
                } catch {
                    // Fall through cleanly to LaunchAgent plist for ad-hoc signed bundles
                }
            }

            do {
                try FileManager.default.createDirectory(at: launchAgentsDirectory, withIntermediateDirectories: true)
                let plistDict: [String: Any] = [
                    "Label": Self.agentLabel,
                    "ProgramArguments": ["/usr/bin/open", "-a", appBundlePath],
                    "RunAtLoad": true,
                    "KeepAlive": false
                ]
                let data = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
                try data.write(to: plistURL, options: .atomic)
                return true
            } catch {
                return false
            }
        } else {
            if allowSMAppService && Bundle.main.bundleURL.pathExtension == "app" {
                try? SMAppService.mainApp.unregister()
            }
            if FileManager.default.fileExists(atPath: plistURL.path) {
                try? FileManager.default.removeItem(at: plistURL)
            }
            return true
        }
    }
}
