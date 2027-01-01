import AppKit
import Foundation
import Testing
@testable import JustDaberApp
@testable import JustDaberCore
@testable import JustDaberEngines

@MainActor
@Suite struct SettingsWindowTests {
    private func model(_ change: (inout AppSettings) -> Void = { _ in }) -> (SettingsViewModel, SettingsStore) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("JustDaberTest-" + UUID().uuidString)
        let store = SettingsStore(directory: dir)
        store.update(change)
        return (SettingsViewModel(settingsStore: store, registry: ModelRegistry(), onSettingsUpdated: {}), store)
    }

    @Test func aShortcutInUseIsRefusedAndNamed() {
        let (vm, store) = model()
        vm.assignRecordedBinding(.defaultPrimary, to: .recovery)
        #expect(store.settings.recoveryHotkey == .defaultRecovery)
        #expect(vm.shortcutFeedbackIsProblem)
        #expect(vm.shortcutFeedbackMessage?.contains("Dictate") == true)

        let free = HotkeyBinding(keyCode: 96, carbonModifiers: 0)
        vm.assignRecordedBinding(free, to: .recovery)
        #expect(store.settings.recoveryHotkey == free)
        #expect(!vm.shortcutFeedbackIsProblem)
    }

    @Test func resettingOneShortcutDoesNotTakeAnothersKeys() {
        let (vm, store) = model {
            $0.recoveryHotkey = HotkeyBinding(keyCode: 96, carbonModifiers: 0)
            $0.polishHotkey = .defaultRecovery
        }
        vm.resetSingleShortcut(.recovery)
        #expect(store.settings.recoveryHotkey.keyCode == 96)
        vm.resetShortcutsToDefaults()
        #expect(store.settings.recoveryHotkey == .defaultRecovery && store.settings.polishHotkey == .defaultPolish)
    }

    @Test func theAppsShortcutsPauseOnlyWhileOneIsRecorded() {
        let (vm, _) = model()
        var calls: [Bool] = []
        vm.onShortcutCapture = { calls.append($0); return true }
        vm.toggleShortcutCapture(for: .primary)
        #expect(vm.activeShortcutCapture == .primary && calls == [true])
        vm.toggleShortcutCapture(for: .mixed)
        #expect(vm.activeShortcutCapture == .mixed && calls == [true, false, true])
        vm.stopShortcutCapture()
        vm.stopShortcutCapture()
        #expect(calls == [true, false, true, false])
    }

    @Test func recordingAShortcutDuringADictationIsRefused() {
        let (vm, _) = model()
        vm.onShortcutCapture = { !$0 }
        vm.toggleShortcutCapture(for: .primary)
        #expect(vm.activeShortcutCapture == nil && vm.shortcutFeedbackIsProblem)
    }

    @Test func everyKeyOnAMacKeyboardHasAName() {
        #expect(HotkeyBinding(keyCode: 121, carbonModifiers: 256).compactDisplay == "⌘ Page Down")
        #expect(HotkeyBinding(keyCode: 115, carbonModifiers: 256).compactDisplay == "⌘ Home")
        // 52, 66, 68, 70, 72 to 74, 77, 90, 93 to 95, 102, 104, 108, 110 and 112 are unused, media or Japanese keys.
        let skipped: Set<UInt32> = [52, 57, 66, 68, 70, 72, 73, 74, 77, 90, 93, 94, 95, 102, 104, 108, 110, 112]
        for code in UInt32(0)...126 where !skipped.contains(code) {
            #expect(!HotkeyBinding.compactKeyName(for: code).hasPrefix("Key "), "\(code)")
        }
    }

    @Test func aMissingModelStaysVisibleInItsPicker() {
        let (vm, _) = model { $0.hebrewModelID = "custom-gone" }
        #expect(vm.modelChoices(for: .hebrew, chosen: "custom-gone").map(\.id) == ["custom-gone"])
    }

    @Test func everyPageIsInTheSidebarOnce() {
        #expect(SettingsSidebarSection.groups.flatMap(\.sections) == SettingsSidebarSection.allCases)
        // Pages most people never need stay out of the way.
        #expect(SettingsSidebarSection.groups.first { $0.title == "Advanced" }?.sections.contains(.snippets) == true)
        #expect(SettingsSidebarSection.groups.first { $0.title == "Advanced" }?.sections.contains(.apps) == true)
    }

    @Test func editingKeysHaveMenuItems() {
        let keys = AppMenu.make(target: NSObject(), settings: #selector(NSObject.description)).items
            .flatMap { $0.submenu?.items ?? [] }.map(\.keyEquivalent)
        #expect(Set(["c", "v", "x", "a", "z", "w", ","]).isSubset(of: Set(keys)))
        #expect(!keys.contains("q"))
    }

    @Test func theSidebarIsWalkedWithTheKeyboard() {
        let first = SettingsSidebarSection.general, last = SettingsSidebarSection.privacy
        #expect(first.next(by: 1) == .keybinds && first.next(by: -1) == first)
        #expect(SettingsSidebarSection.dictionary.next(by: 1) == .polish && last.next(by: 1) == last)
        #expect(first.next(startingWith: "a") == .audio && SettingsSidebarSection.audio.next(startingWith: "A") == .apps)
        #expect(SettingsSidebarSection.apps.next(startingWith: "a") == .audio && first.next(startingWith: "z") == nil)
    }
}
