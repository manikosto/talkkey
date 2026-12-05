import AppKit
import SwiftUI
import Combine
import Sparkle
import UserNotifications

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var hotkeyManager: HotkeyManager?
    private var cancellables = Set<AnyCancellable>()
    private var updaterController: SPUStandardUpdaterController!

    func applicationDidFinishLaunching(_ notification: Notification) {

        // Initialize Sparkle updater
        updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

        // Create status bar item FIRST
        setupStatusItem()

        // Without this, every UNUserNotificationCenter alert the app posts
        // (errors, Pro prompts) is silently dropped — it was never requested.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        // Check permissions on launch
        Task {
            await PermissionsManager.shared.checkAllPermissions()

            // Spinning up the audio HAL costs ~1s. Pay it here, off the main
            // thread, so the first hotkey press records immediately instead of
            // waiting for the engine to come up.
            Task.detached(priority: .utility) {
                AudioRecorder.shared.prewarm()
            }
        }

        // Auto-load previously downloaded model if available
        Task {
            let localService = LocalTranscriptionService.shared
            if localService.hasAnyModel && !localService.isModelLoaded {
                localService.isModelLoading = true
                do {
                    try await localService.loadModel()
                    print("Model loaded successfully: \(localService.selectedModel)")
                } catch {
                    print("Failed to auto-load model: \(error)")
                }
            } else if !localService.hasAnyModel && SettingsManager.shared.offlineModeEnabled {
                // A fresh install: fetch the recommended model (Parakeet on Apple
                // silicon) right away, so dictation works without a setup step.
                localService.ensureDefaultModel()
            }
        }

        // Setup hotkeys
        hotkeyManager = HotkeyManager.shared
        hotkeyManager?.setup()

        // Translate on Enter was removed in 2.34; drop what it left behind.
        UserDefaults.standard.removeObject(forKey: "enterTranslationPerApp")

        if SettingsManager.shared.onDeviceTranslationEnabled, #available(macOS 15.0, *) {
            OnDeviceTranslator.shared.warmUp(target: SettingsManager.shared.targetLanguage)
        }
        // Observe state changes to update icon
        AppState.shared.$isRecording
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateStatusIcon() }
            .store(in: &cancellables)

        AppState.shared.$isTranscribing
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateStatusIcon() }
            .store(in: &cancellables)

        AppState.shared.$isTranslatingText
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateStatusIcon() }
            .store(in: &cancellables)

        // Debug hooks, for testing without a keyboard:
        //   TALKKEY_TRANSLATE_FIELD=<lang>  translates whatever is focused
        //   TALKKEY_TRANSLATE_TEXT=<text>   translates the text and prints it
        //   TALKKEY_TRANSCRIBE_FILE=<path>  transcribes the file with the selected
        //     model (or TALKKEY_TRANSCRIBE_MODEL), downloading it if needed
        let environment = ProcessInfo.processInfo.environment
        //   TALKKEY_RENDER_MODELS=<png>     renders Settings' model list and the
        //     first-launch banner to an image
        //   TALKKEY_SNAPSHOT_DIR=<dir>      photographs every tab of the main
        //     window into <dir>/tab-N.png
        if let dir = environment["TALKKEY_SNAPSHOT_DIR"] {
            let tabs = ["showLicenseKeyInput", "switchToHistory", "switchToDictionary", "switchToSettings"]
            let height = CGFloat(Double(environment["TALKKEY_SNAPSHOT_HEIGHT"] ?? "") ?? 900)
            for (index, name) in tabs.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 + Double(index) * 1.5) {
                    MainWindowController.shared.show()
                    NotificationCenter.default.post(name: .init(name), object: nil)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0 + Double(index) * 1.5) {
                    MainWindowController.shared.snapshot(to: "\(dir)/tab-\(index).png", height: height)
                    if index == tabs.count - 1 { DebugLog.append("SNAPSHOT done") }
                }
            }
        }
        if let png = environment["TALKKEY_RENDER_MODELS"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                if environment["TALKKEY_RENDER_DOWNLOADING"] != nil {
                    let service = LocalTranscriptionService.shared
                    service.busyModel = LocalTranscriptionService.parakeetModel
                    service.isDownloading = true
                    service.downloadProgress = 0.33
                    service.isPreparing = false
                    service.isModelLoading = false
                }
                let view = VStack(spacing: 28) {
                    ModelSetupBanner()
                    ModelLibraryCard(localTranscription: LocalTranscriptionService.shared)
                }
                .padding(28)
                .frame(width: 760)
                .background(Theme.contentBackground)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                if let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                   let data = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: png))
                }
                DebugLog.append("RENDER done")
            }
        }
        if let path = environment["TALKKEY_TRANSCRIBE_FILE"] {
            Task {
                let service = LocalTranscriptionService.shared
                let started = Date()
                do {
                    try await service.loadModel(environment["TALKKEY_TRANSCRIBE_MODEL"])
                    DebugLog.append("TRANSCRIBE loaded \(service.selectedModel) in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
                    for file in path.split(separator: ",").map(String.init) {
                        let t0 = Date()
                        let result = try await service.transcribe(audioURL: URL(fileURLWithPath: file))
                        DebugLog.append("TRANSCRIBE ok \(String(format: "%.2f", Date().timeIntervalSince(t0)))s: \(result.text)")
                    }
                } catch {
                    DebugLog.append("TRANSCRIBE failed: \(error)")
                }
            }
        }
        if let code = environment["TALKKEY_TRANSLATE_FIELD"],
           let target = TranslationLanguage(rawValue: code) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if let text = environment["TALKKEY_TRANSLATE_TEXT"] {
                    Task {
                        DebugLog.append("TRANSLATE_TEXT start → \(target.rawValue)")
                        let line: String
                        do {
                            let result = try await TranslationService.shared.translateDetailed(text: text, to: target)
                            line = "TRANSLATE_TEXT ok \(result.engine.label): \(result.text)"
                        } catch {
                            line = "TRANSLATE_TEXT failed: \(error)"
                        }
                        DebugLog.append(line)
                    }
                } else {
                    TextFieldTranslator.shared.translateFocusedText(to: target)
                }
            }
        }

        // Listen for check updates notification from SwiftUI
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCheckForUpdates),
            name: .init("checkForUpdates"),
            object: nil
        )

        // Check if model setup is needed (offline mode, no model downloaded)
        Task {
            let localService = LocalTranscriptionService.shared
            if SettingsManager.shared.offlineModeEnabled && !localService.hasAnyModel {
                AppState.shared.needsModelSetup = true
            }
        }

        // Show main window on first launch or if no API key
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            MainWindowController.shared.show()
            ControlBarController.shared.restoreIfNeeded()
            self.updateControlBarMenuItem()
        }
    }

    @objc private func handleCheckForUpdates() {
        updaterController.checkForUpdates(nil)
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "TalkKey")
        }

        let menu = NSMenu()

        // Status item
        let statusMenuItem = NSMenuItem(title: "Ready", action: nil, keyEquivalent: "")
        statusMenuItem.tag = 100
        menu.addItem(statusMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Shortcut hint
        let hintItem = NSMenuItem(title: "Right ⌘ to record", action: nil, keyEquivalent: "")
        hintItem.isEnabled = false
        menu.addItem(hintItem)

        menu.addItem(NSMenuItem.separator())

        // Open main window
        let openItem = NSMenuItem(title: "Open TalkKey...", action: #selector(openMainWindow), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        // Floating control bar
        let controlBarItem = NSMenuItem(title: "Show Control Bar", action: #selector(toggleControlBar), keyEquivalent: "b")
        controlBarItem.target = self
        controlBarItem.tag = 101
        menu.addItem(controlBarItem)

        // Translate the text in whatever field is focused — the mouse route
        // to the Translate-text key action.
        let translateItem = NSMenuItem(title: "Translate Text in Field", action: #selector(translateFocusedField), keyEquivalent: "t")
        translateItem.target = self
        translateItem.tag = 102
        menu.addItem(translateItem)

        // Settings
        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        // Check for Updates
        let updateItem = NSMenuItem(title: "Check for Updates...", action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
        updateItem.target = updaterController
        menu.addItem(updateItem)

        menu.addItem(NSMenuItem.separator())

        // Quit
        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }

        let iconName: String
        let statusText: String

        if AppState.shared.isRecording {
            iconName = "mic.fill"
            statusText = "Recording..."
        } else if AppState.shared.isTranscribing {
            iconName = "ellipsis.circle"
            statusText = "Transcribing..."
        } else if AppState.shared.isTranslatingText {
            iconName = "character.cursor.ibeam"
            statusText = "Translating text..."
        } else if !AppState.shared.hasAPIKey {
            iconName = "mic.badge.xmark"
            statusText = "API key needed"
        } else {
            iconName = "mic"
            statusText = "Ready"
        }

        button.image = NSImage(systemSymbolName: iconName, accessibilityDescription: "TalkKey")

        // Update status menu item
        if let menu = statusItem.menu, let statusMenuItem = menu.item(withTag: 100) {
            statusMenuItem.title = statusText
        }
        if let item = statusItem.menu?.item(withTag: 102) {
            item.title = "Translate Text in Field → \(SettingsManager.shared.targetLanguage.displayName)"
        }
    }

    @objc private func translateFocusedField() {
        if !LicenseManager.checkIsPro() {
            ResultToastController.shared.show(
                kind: .warning,
                title: "Pro feature",
                detail: "Translating text requires a Pro license."
            )
            return
        }
        TextFieldTranslator.shared.translateFocusedText(to: SettingsManager.shared.targetLanguage)
    }

    @objc private func openMainWindow() {
        MainWindowController.shared.show()
    }

    @objc private func toggleControlBar() {
        ControlBarController.shared.toggle()
        updateControlBarMenuItem()
    }

    private func updateControlBarMenuItem() {
        guard let item = statusItem.menu?.item(withTag: 101) else { return }
        item.title = ControlBarController.shared.isVisible ? "Hide Control Bar" : "Show Control Bar"
    }

    @objc private func openSettings() {
        MainWindowController.shared.show()
        // Switch to Settings tab
        NotificationCenter.default.post(name: .init("switchToSettings"), object: nil)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    func checkForUpdates() {
        updaterController.checkForUpdates(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyManager?.cleanup()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Open main window when clicking Dock icon
        if !flag {
            MainWindowController.shared.show()
        }
        return true
    }
}
