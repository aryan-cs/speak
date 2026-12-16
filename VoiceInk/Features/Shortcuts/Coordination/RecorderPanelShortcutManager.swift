import AppKit
import Carbon.HIToolbox
import Combine
import Foundation

enum ModeToggleModifierKey: String, CaseIterable, Identifiable {
    case rightOption
    case leftOption
    case rightCommand
    case leftCommand
    case rightControl
    case leftControl
    case rightShift
    case leftShift
    case backtick
    case function

    static let userDefaultsKey = "ModeToggleModifierKey"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .rightOption: return String(localized: "Right Option")
        case .leftOption: return String(localized: "Left Option")
        case .rightCommand: return String(localized: "Right Command")
        case .leftCommand: return String(localized: "Left Command")
        case .rightControl: return String(localized: "Right Control")
        case .leftControl: return String(localized: "Left Control")
        case .rightShift: return String(localized: "Right Shift")
        case .leftShift: return String(localized: "Left Shift")
        case .backtick: return String(localized: "Backtick (`")
        case .function: return String(localized: "Fn")
        }
    }

    var keyCode: UInt16 {
        switch self {
        case .rightOption: return UInt16(kVK_RightOption)
        case .leftOption: return UInt16(kVK_Option)
        case .rightCommand: return UInt16(kVK_RightCommand)
        case .leftCommand: return UInt16(kVK_Command)
        case .rightControl: return UInt16(kVK_RightControl)
        case .leftControl: return UInt16(kVK_Control)
        case .rightShift: return UInt16(kVK_RightShift)
        case .leftShift: return UInt16(kVK_Shift)
        case .backtick: return UInt16(kVK_ANSI_Grave)
        case .function: return UInt16(kVK_Function)
        }
    }

    var modifierFlags: NSEvent.ModifierFlags {
        switch self {
        case .rightOption, .leftOption: return [.option]
        case .rightCommand, .leftCommand: return [.command]
        case .rightControl, .leftControl: return [.control]
        case .rightShift, .leftShift: return [.shift]
        case .function: return [.function]
        case .backtick: return []
        }
    }

    var withPrimaryRecordingShortcutFlags: NSEvent.ModifierFlags {
        if self == .backtick {
            return .command
        }
        return modifierFlags.union(.command)
    }

    var isModifierKey: Bool {
        switch self {
        case .backtick: return false
        default: return true
        }
    }

    static var stored: ModeToggleModifierKey {
        guard let raw = UserDefaults.standard.string(forKey: userDefaultsKey),
              let key = ModeToggleModifierKey(rawValue: raw)
        else { return .backtick }
        return key
    }
}

@MainActor
final class RecorderPanelShortcutManager: ObservableObject {
    private var recorderUIManager: RecorderUIManager
    private var visibilityTask: Task<Void, Never>?
    private var shortcutChangeObserver: NSObjectProtocol?
    private var settingsChangeObserver: NSObjectProtocol?
    private var recordingStateCancellable: AnyCancellable?
    private var observedSendKey: FinishAndSendKey
    private let visibleRecorderMonitor = ShortcutMonitor()

    // Double-tap Escape handling
    private var firstEscapePressTime: Date? = nil
    private let escapeDoublePressThreshold: TimeInterval = 1.5
    private var escapeTimeoutTask: Task<Void, Never>?
    private var activeEscapePressID: UUID?
    private var isEscapeConfirmationHintVisible = false

    private static let escapeConfirmationHintShownKey = "hasShownEscapeCancelConfirmationHint"

    static func resetEscapeConfirmationHint() {
        UserDefaults.standard.removeObject(forKey: escapeConfirmationHintShownKey)
    }

    init(recorderUIManager: RecorderUIManager) {
        self.recorderUIManager = recorderUIManager
        self.observedSendKey = FinishAndSendSettings.selectedKey
        setupShortcutChangeObserver()
        settingsChangeObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let sendKey = FinishAndSendSettings.selectedKey
                guard sendKey != self.observedSendKey else { return }
                self.observedSendKey = sendKey
                self.refreshVisibleShortcuts()
            }
        }
        setupVisibilityObserver()
        recordingStateCancellable = recorderUIManager.recordingStatePublisher?.sink { [weak self] _ in
            Task { @MainActor in self?.refreshVisibleShortcuts() }
        }
    }

    private func setupShortcutChangeObserver() {
        shortcutChangeObserver = NotificationCenter.default.addObserver(
            forName: ShortcutStore.shortcutDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let action = notification.object as? ShortcutAction,
                action == .cancelRecorder
            else {
                return
            }

            Task { @MainActor in
                self?.resetEscapeState()
                self?.refreshVisibleShortcuts()
            }
        }
    }

    private func setupVisibilityObserver() {
        visibilityTask = Task { @MainActor in
            for await isVisible in recorderUIManager.$isRecorderPanelVisible.values {
                if isVisible {
                    refreshVisibleShortcuts()
                } else {
                    visibleRecorderMonitor.stop()
                    resetEscapeState()
                }
            }
        }
    }

    private var canUseModeShortcuts: Bool {
        !ModeManager.shared.enabledConfigurations.isEmpty
    }

    private var modeToggleModifier: ModeToggleModifierKey {
        ModeToggleModifierKey.stored
    }

    private func resetEscapeState() {
        firstEscapePressTime = nil
        activeEscapePressID = nil
        escapeTimeoutTask?.cancel()
        escapeTimeoutTask = nil

        if isEscapeConfirmationHintVisible {
            isEscapeConfirmationHintVisible = false
            NotificationManager.shared.dismissNotification()
        }
    }

    private func refreshVisibleShortcuts() {
        guard recorderUIManager.isRecorderPanelVisible else {
            visibleRecorderMonitor.stop()
            resetEscapeState()
            return
        }

        var shortcuts = ShortcutStore.shortcuts(for: ShortcutAction.recorderPanelStoredActions)

        if ShortcutStore.shortcut(for: .cancelRecorder) == nil {
            shortcuts[.recorderPanelEscape] = .key(keyCode: UInt16(kVK_Escape), modifierFlags: [])
        }

        if FinishAndSendSettings.selectedKey.isEnabled && recorderUIManager.isActivelyRecording {
            shortcuts[.recorderPanelReturn] = .key(keyCode: UInt16(kVK_Return), modifierFlags: [])
        }

        if canUseModeShortcuts {
            for (index, keyCode) in Self.digitKeyCodes.enumerated() {
                shortcuts[.recorderPanelMode(index)] = .key(
                    keyCode: keyCode,
                    modifierFlags: [.option]
                )
            }
        }

        // A tap of the chosen key steps to the next mode.
        // For modifier keys, we use modifier-only detection. For regular keys (like backtick), we use regular key shortcuts.
        if ModeManager.shared.enabledConfigurations.count > 1, !isModeToggleModifierAssigned {
            if modeToggleModifier.isModifierKey {
                shortcuts[.recorderPanelNextMode(withCommand: false)] = .modifierOnly(
                    keyCode: modeToggleModifier.keyCode,
                    modifierFlags: modeToggleModifier.modifierFlags
                )
                shortcuts[.recorderPanelNextMode(withCommand: true)] = .modifierOnly(
                    keyCode: modeToggleModifier.keyCode,
                    modifierFlags: modeToggleModifier.withPrimaryRecordingShortcutFlags
                )
            } else {
                // Regular key (e.g., backtick) - use key shortcut with no modifiers
                shortcuts[.recorderPanelNextMode(withCommand: false)] = .key(
                    keyCode: modeToggleModifier.keyCode,
                    modifierFlags: []
                )
                shortcuts[.recorderPanelNextMode(withCommand: true)] = .key(
                    keyCode: modeToggleModifier.keyCode,
                    modifierFlags: .command
                )
            }
        }

        let standaloneActions: Set<ShortcutAction> = modeToggleModifier.isModifierKey
            ? [.recorderPanelNextMode(withCommand: false), .recorderPanelNextMode(withCommand: true)]
            : []

        visibleRecorderMonitor.start(
            shortcuts: shortcuts,
            // Only a tap counts, so a held modifier for another shortcut or typed character does not cycle.
            standaloneModifierActions: standaloneActions,
            onShortcutDown: { [weak self] action, _ in
                Task { @MainActor in
                    await self?.handleRecorderPanelShortcut(action)
                }
            },
            onShortcutUp: { _, _ in }
        )
    }

    private func handleRecorderPanelShortcut(_ action: ShortcutAction) async {
        guard recorderUIManager.isRecorderPanelVisible else { return }

        switch action {
        case .cancelRecorder:
            guard ShortcutStore.shortcut(for: .cancelRecorder) != nil else { return }
            await recorderUIManager.cancelRecording()
        case .recorderPanelEscape:
            await handleEscapeShortcut()
        case .recorderPanelReturn:
            if FinishAndSendSettings.selectedKey.isEnabled {
                await recorderUIManager.finishRecordingAndSend()
            }
        case .recorderPanelMode(let index):
            handleModeSelectionShortcut(index: index)
        case .recorderPanelNextMode:
            selectNextMode()
        default:
            break
        }
    }

    private func handleEscapeShortcut() async {
        guard ShortcutStore.shortcut(for: .cancelRecorder) == nil else { return }

        let now = Date()
        if let firstTime = firstEscapePressTime,
            now.timeIntervalSince(firstTime) <= escapeDoublePressThreshold
        {
            resetEscapeState()
            await recorderUIManager.cancelRecording()
            return
        }

        let escapePressID = UUID()
        firstEscapePressTime = now
        activeEscapePressID = escapePressID
        showEscapeConfirmationHintIfNeeded()
        escapeTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(
                    nanoseconds: UInt64((self?.escapeDoublePressThreshold ?? 1.5) * 1_000_000_000)
                )
            } catch {
                return
            }

            await MainActor.run {
                guard self?.activeEscapePressID == escapePressID else { return }
                self?.firstEscapePressTime = nil
                self?.activeEscapePressID = nil
                self?.escapeTimeoutTask = nil
                self?.isEscapeConfirmationHintVisible = false
            }
        }
    }

    private func showEscapeConfirmationHintIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.escapeConfirmationHintShownKey) else { return }

        defaults.set(true, forKey: Self.escapeConfirmationHintShownKey)
        isEscapeConfirmationHintVisible = true
        NotificationManager.shared.showNotification(
            title: String(localized: "Press Esc again to cancel"),
            type: .info,
            duration: escapeDoublePressThreshold
        )
    }

    /// The chosen key stays free for this when the user has not given it to another shortcut.
    private var isModeToggleModifierAssigned: Bool {
        let actions = ShortcutAction.legacyKeyboardShortcutActions
            + ModeManager.shared.configurations.map { ShortcutAction.mode($0.id) }
        return actions.contains { action in
            guard let shortcut = ShortcutStore.shortcut(for: action) else { return false }
            if modeToggleModifier.isModifierKey {
                return shortcut.isModifierOnly && shortcut.keyCode == modeToggleModifier.keyCode
            } else {
                // For regular keys, check if the key is used as a regular key shortcut
                return shortcut.kind == .key && shortcut.keyCode == modeToggleModifier.keyCode
            }
        }
    }

    /// Steps through the enabled modes in order, wrapping around, and shows the new one.
    private func selectNextMode() {
        let modeManager = ModeManager.shared
        let modes = modeManager.enabledConfigurations
        guard modes.count > 1 else { return }

        let currentIndex = modes.firstIndex { $0.id == modeManager.currentEffectiveConfiguration?.id } ?? -1
        modeManager.chooseConfiguration(modes[(currentIndex + 1) % modes.count])
        modeManager.announceActiveMode()
    }

    private func handleModeSelectionShortcut(index: Int) {
        guard canUseModeShortcuts else { return }

        let modeManager = ModeManager.shared
        let availableConfigurations = modeManager.enabledConfigurations

        guard index < availableConfigurations.count else { return }

        let selectedConfig = availableConfigurations[index]
        modeManager.chooseConfiguration(selectedConfig)
        modeManager.announceActiveMode()
    }

    deinit {
        if let shortcutChangeObserver {
            NotificationCenter.default.removeObserver(shortcutChangeObserver)
        }
        if let settingsChangeObserver {
            NotificationCenter.default.removeObserver(settingsChangeObserver)
        }

        visibilityTask?.cancel()
        MainActor.assumeIsolated {
            visibleRecorderMonitor.stop()
            resetEscapeState()
        }
    }

    private static let digitKeyCodes: [UInt16] = [
        UInt16(kVK_ANSI_1),
        UInt16(kVK_ANSI_2),
        UInt16(kVK_ANSI_3),
        UInt16(kVK_ANSI_4),
        UInt16(kVK_ANSI_5),
        UInt16(kVK_ANSI_6),
        UInt16(kVK_ANSI_7),
        UInt16(kVK_ANSI_8),
        UInt16(kVK_ANSI_9),
        UInt16(kVK_ANSI_0),
    ]
}
