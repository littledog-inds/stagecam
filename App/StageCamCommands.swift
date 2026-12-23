import StageCamKit
import SwiftUI

extension FocusedValues {
    @Entry var stageCamCommandRouter: StageCamCommandRouter?
    @Entry var stageCamControllerStore: StageControllerStore?
}

/// Native iPadOS hardware-keyboard shortcuts and Menu Bar commands discoverable via the
/// Hold-Command HUD and iPadOS 26 Menu Bar.
///
/// Commands route through `@FocusedValue` bound per-scene so multi-window iPadOS Stage Manager /
/// Split View sessions always target the keyboard-focused window rather than a shared global router.
///
/// Hard safety guarantees:
/// - `Cmd+R` starts only eligible stopped cameras and NEVER toggles or stops recording.
/// - `Cmd+Shift+.` ALWAYS opens the epoch-bound confirmation dialog on the focused window's active
///   workspace (`ControllerView` or `WoodstockMosaicView`) and NEVER stops recording silently.
/// - All shortcuts are automatically disabled while editing any text field or running in
///   iPhone Camera Node mode.
struct StageCamCommands: Commands {
    @FocusedValue(\.stageCamCommandRouter) private var router
    @FocusedValue(\.stageCamControllerStore) private var store

    private func canExecute(_ action: StageCamCommandAction) -> Bool {
        guard let router else { return false }
        return router.canExecute(action, store: store)
    }

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Preferences…") {
                _ = router?.performSynchronous(.openPreferences, store: store)
            }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(!canExecute(.openPreferences))
        }

        CommandMenu("Recording") {
            Button("Start All Eligible") {
                guard let router else { return }
                let targetStore = store
                Task { @MainActor in
                    _ = await router.performStartAllEligible(store: targetStore)
                }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!canExecute(.startAllEligible))

            Button("Stop All…") {
                _ = router?.performSynchronous(.prepareStopAll, store: store)
            }
            .keyboardShortcut(".", modifiers: [.command, .shift])
            .disabled(!canExecute(.prepareStopAll))

            Divider()

            Button("Drop Quick Cue Mark") {
                _ = router?.performSynchronous(.dropQuickCueMarker, store: store)
            }
            .keyboardShortcut("m", modifiers: .command)
            .disabled(!canExecute(.dropQuickCueMarker))
        }

        CommandMenu("Console") {
            Button("Controls") {
                _ = router?.performSynchronous(.switchToControls, store: store)
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(!canExecute(.switchToControls))

            Button("Woodstock Mosaic") {
                _ = router?.performSynchronous(.switchToWoodstock, store: store)
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(!canExecute(.switchToWoodstock))

            Divider()

            Button(
                (store?.kit.preferences.auditoriumDimModeEnabled ?? false)
                    ? "Disable Auditorium Dim Mode"
                    : "Enable Auditorium Dim Mode"
            ) {
                _ = router?.performSynchronous(.toggleAuditoriumDimMode, store: store)
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(!canExecute(.toggleAuditoriumDimMode))

            Button("Activity Log") {
                _ = router?.performSynchronous(.openActivityLog, store: store)
            }
            .keyboardShortcut("l", modifiers: .command)
            .disabled(!canExecute(.openActivityLog))
        }
    }
}
