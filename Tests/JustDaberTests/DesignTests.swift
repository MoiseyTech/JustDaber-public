import AppKit
import SwiftUI
import Testing
@testable import JustDaberProcessing
@testable import JustDaberApp
@testable import JustDaberCore

@Suite("Menu and capsule design")
@MainActor
struct DesignTests {
    private static let rest = HUDWaveformNormalizer.rest

    /// A controller that records, with one bar for every level given.
    private func recording(_ levels: [Float], language: DictationLanguageMode = .hebrew) -> FloatingHUDController {
        let hud = FloatingHUDController(showsPanel: false)
        hud.updatePhase(.starting(SessionID(), language))
        hud.updatePhase(.recording(SessionID(), language, isModelWarming: false))
        for level in levels { for _ in 0..<3 { hud.updateAudioLevel(level) } }
        return hud
    }

    @Test("The bars are the last 17 levels in order, newest on the right")
    func history() {
        let bars = recording([0.09] + (1...17).map { Float($0) * 0.005 }).viewModel.waveformBars
        #expect(bars.count == 17)
        #expect(bars == bars.sorted() && Set(bars).count == 17)
        #expect(WaveBars.height(Self.rest) == 2 && WaveBars.height(1) == 20)
        #expect(WaveBars.width(17) == 50 && WaveBars.width(14) == 41)
    }

    @Test("The last wave stays still while writing, and the next dictation starts empty")
    func frozenWave() {
        let hud = recording([0.02, 0.06, 0.04])
        let wave = hud.viewModel.waveformBars
        hud.updatePhase(.finalizing(SessionID(), .hebrew))
        for _ in 0..<9 { hud.updateAudioLevel(0.1) }
        #expect(hud.viewModel.waveformBars == wave)
        hud.updatePhase(.starting(SessionID(), .hebrew))
        #expect(hud.viewModel.waveformBars == HUDWaveformNormalizer.restingBars)
    }

    @Test("Each state has its own look")
    func looks() {
        let silent = HUDWaveformNormalizer.restingBars, loud = Array(repeating: 1.0, count: 17)
        func look(_ state: HUDViewModel.CapsuleState, mixed: Bool = false, bars: [Double]) -> CapsuleLook { CapsuleLook(state: state, isMixed: mixed, bars: bars) }

        #expect(look(.starting, bars: loud).content == .wave(silent, opacity: 0.5))
        #expect(look(.starting, bars: loud).strength == 0.35)
        #expect(abs(look(.recording, bars: silent).strength - 0.62) < 0.001)
        #expect(abs(look(.recording, bars: loud).strength - 1) < 0.001)
        #expect(look(.processing, bars: loud).content == .wave(loud, opacity: 0.55))
        #expect(look(.muted, bars: loud).content == .crossedMic(warning: false))
        #expect(look(.muted, bars: loud).strength == 0)
        #expect(look(.quiet, mixed: true, bars: silent).content == .crossedMic(warning: true))
        #expect(look(.quiet, mixed: true, bars: silent).glow == .quiet)
        #expect(look(.recording, bars: loud).glow == .dictation)
        #expect(look(.recording, mixed: true, bars: loud).glow == .mix)
    }

    @Test("The menu's light follows the language that records, and its wave the newest 14 levels")
    func menuLook() {
        let vm = MenuBarPopoverViewModel()
        #expect(vm.glow == .dictation)
        vm.phase = .recording(SessionID(), .mixed, isModelWarming: false)
        #expect(vm.glow == .mix)
        vm.phase = .idle
        vm.activeLanguage = .mixed
        #expect(vm.glow == .mix)

        let levels = (0..<17).map { Double($0) / 16 }
        vm.wave.take(levels)
        #expect(vm.wave.bars == Array(levels.suffix(14)))
        vm.wave.take([])
        #expect(vm.wave.bars.count == 14)
    }

    @Test("A closed menu takes no levels")
    func closedMenu() {
        let menu = MenuBarPopoverController()
        var asked = 0
        menu.levels = { asked += 1; return HUDWaveformNormalizer.restingBars }
        menu.refreshWave()
        #expect(asked == 0 && !menu.isShown)
    }

    @Test("Closing clears the marked button")
    func closingClearsHover() {
        let menu = MenuBarPopoverController()
        menu.viewModel.hoveredItem = "History"
        menu.close()
        #expect(menu.viewModel.hoveredItem == nil)
    }

    @Test("The open panel grows downwards, takes levels, and Esc closes it")
    func panel() async throws {
        let menu = MenuBarPopoverController()
        menu.levels = { Array(repeating: 1, count: 17) }
        let far = CGRect(x: -30_000, y: -30_000, width: 1512, height: 944)
        menu.open(under: CGRect(x: -29_300, y: -29_054, width: 30, height: 30), visible: far, takesKeyboard: false)
        defer { menu.close() }
        let panel = try #require(menu.panel)
        let small = panel.frame
        #expect(menu.isShown && menu.viewModel.isPresented)
        #expect(small.width == 280 && small.maxY == -29_062)
        #expect(menu.viewModel.wave.bars.allSatisfy { $0 == 1 })
        #expect(panel.canBecomeKey && !panel.canBecomeMain && panel.styleMask.contains(.nonactivatingPanel))

        // Mute and Cancel: a row of 32 and a gap of 10.
        menu.viewModel.phase = .recording(SessionID(), .hebrew, isModelWarming: false)
        for _ in 0..<40 where panel.frame.height == small.height { try await Task.sleep(for: .milliseconds(25)) }
        #expect(panel.frame.height == small.height + 42)
        #expect(panel.frame.maxY == small.maxY)

        panel.cancelOperation(nil)
        #expect(!menu.isShown && !menu.viewModel.isPresented)
    }

    @Test("The menu opens under its item and stays inside the screen")
    func placement() {
        let size = CGSize(width: 280, height: 200), visible = CGRect(x: 0, y: 0, width: 1512, height: 944)
        func frame(itemAt x: CGFloat, y: CGFloat = 946, _ visible: CGRect) -> CGRect {
            MenuPlacement.frame(size: size, under: CGRect(x: x, y: y, width: 30, height: 30), visible: visible)
        }
        #expect(frame(itemAt: 700, visible) == CGRect(x: 575, y: 738, width: 280, height: 200))
        #expect(frame(itemAt: 1480, visible).maxX == 1504)
        #expect(frame(itemAt: 2, visible).minX == 8)
        // A second screen, to the left and lower.
        let left = CGRect(x: -1920, y: -300, width: 1920, height: 1055)
        #expect(left.contains(frame(itemAt: -40, y: 757, left)))
        // A taller menu keeps its top edge.
        let taller = MenuPlacement.frame(size: CGSize(width: 280, height: 260), under: CGRect(x: 700, y: 946, width: 30, height: 30), visible: visible)
        #expect(taller.maxY == frame(itemAt: 700, visible).maxY)
    }

    @Test("A click outside closes the menu. One on its item is left to the item")
    func closingRules() {
        let item = CGRect(x: 700, y: 946, width: 30, height: 30)
        #expect(MenuPlacement.closes(clickAt: CGPoint(x: 100, y: 100), item: item, insideMenu: false))
        #expect(!MenuPlacement.closes(clickAt: CGPoint(x: 100, y: 100), item: item, insideMenu: true))
        #expect(!MenuPlacement.closes(clickAt: CGPoint(x: 715, y: 960), item: item, insideMenu: false))

        // The copy of the item on another screen, and opening from the keyboard.
        let click = CGPoint(x: -300, y: 740)
        let copy = MenuPlacement.item(reported: item, click: click)
        #expect(copy.contains(click) && copy.size == item.size)
        #expect(!MenuPlacement.closes(clickAt: click, item: copy, insideMenu: false))
        #expect(MenuPlacement.item(reported: item, click: nil) == item)
        #expect(MenuPlacement.item(reported: item, click: CGPoint(x: 701, y: 950)) == item)
    }

    @Test("Text keeps a contrast of 4.5 on the brightest part of the light")
    func contrast() throws {
        func luminance(_ c: [Double]) -> Double {
            let l = c.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
        }
        func white(_ opacity: Double, over c: [Double]) -> [Double] { c.map { $0 + (1 - $0) * opacity } }
        func worst(_ glow: Theme.Glow, text: Double, card: Double, rows: ClosedRange<Double>) throws -> Double {
            let surface = GlowSurface(shape: Theme.rounded(Theme.Corner.surface), glow: glow).frame(width: 280, height: 214)
            let image = try #require(ImageRenderer(content: surface).cgImage)
            let rep = NSBitmapImageRep(cgImage: image)
            var lowest = 21.0
            for y in Int(rows.lowerBound * 214)..<Int(rows.upperBound * 214) where y % 3 == 0 {
                for x in stride(from: 24, to: 256, by: 4) {
                    let c = try #require(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    let under = white(card, over: [c.redComponent, c.greenComponent, c.blueComponent])
                    lowest = min(lowest, (luminance(white(text, over: under)) + 0.05) / (luminance(under) + 0.05))
                }
            }
            return lowest
        }
        for glow in [Theme.Glow.dictation, .mix] {
            // The footer labels, with the pointer on them, and the language names.
            #expect(try worst(glow, text: 0.78, card: Theme.Fill.card, rows: 0.72...0.94) >= 4.5)
            #expect(try worst(glow, text: 0.72, card: Theme.Fill.card, rows: 0.50...0.70) >= 4.5)
        }
    }

    @Test("Text in the windows keeps a contrast of 4.5, also in a field inside a group")
    func windowContrast() throws {
        func parts(_ color: Color) throws -> [Double] {
            let c = try #require(NSColor(color).usingColorSpace(.sRGB))
            return [c.redComponent, c.greenComponent, c.blueComponent]
        }
        func mix(_ top: [Double], _ opacity: Double, over c: [Double]) -> [Double] { zip(top, c).map { $0 * opacity + $1 * (1 - opacity) } }
        func luminance(_ c: [Double]) -> Double {
            let l = c.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
        }
        func contrast(_ text: [Double], on under: [Double]) -> Double { (luminance(text) + 0.05) / (luminance(under) + 0.05) }
        let white = [1.0, 1, 1]
        let group = mix(white, Theme.Fill.group, over: try parts(Color(hex: Theme.Graphite.top)))
        let field = mix(white, Theme.Fill.card, over: group)
        for under in [group, field] { #expect(contrast(mix(white, 0.72, over: under), on: under) >= 4.5) }
        for color in [Theme.Ink.caution, Theme.Ink.success, Theme.Ink.accent] { #expect(contrast(try parts(color), on: field) >= 4.5) }
        #expect(contrast(white, on: mix(white, Theme.Fill.mainHover, over: group)) >= 4.5)
    }
}

/// Draws the real views to PNG files, without opening anything on the screen:
/// JUSTDABER_PREVIEW=.build/redesign-preview swift test -c release --filter DesignPreview
@Suite("DesignPreview", .enabled(if: ProcessInfo.processInfo.environment["JUSTDABER_PREVIEW"] != nil))
@MainActor
struct DesignPreview {
    private static let voice: [Float] = [0.004, 0.02, 0.05, 0.03, 0.008, 0.015, 0.06, 0.09, 0.05, 0.02, 0.004, 0.01, 0.04, 0.07, 0.03, 0.05, 0.02]
    private static let bars = voice.reduce(HUDWaveformNormalizer.restingBars) { HUDWaveformNormalizer.nextBars(previous: $0, rms: $1, isMuted: false) }
    private static let backgrounds: [(String, Color)] = [("light", Color(white: 0.93)), ("dark", Color(white: 0.16))]

    private func save(_ name: String, _ view: some View) throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["JUSTDABER_PREVIEW"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(name + ".png"))
    }

    private func menu(_ change: (MenuBarPopoverViewModel) -> Void) -> MenuBarPopoverViewModel {
        let vm = MenuBarPopoverViewModel()
        vm.isPresented = true
        vm.isModelWarmReady = true
        vm.nextMicName = "MacBook Pro Microphone"
        vm.wave.take(Self.bars)
        change(vm)
        return vm
    }

    @Test func menus() throws {
        let id = SessionID()
        let states: [(String, MenuBarPopoverViewModel)] = [
            ("menu-idle", menu { _ in }),
            ("menu-recording", menu { $0.phase = .recording(id, .hebrew, isModelWarming: false); $0.recordingMicName = "MacBook Pro Microphone" }),
            ("menu-recording-mix", menu { $0.phase = .recording(id, .mixed, isModelWarming: false); $0.activeLanguage = .mixed; $0.primaryHotkey = .defaultMixedOneShot }),
            ("menu-permission", menu { $0.permissionsOK = false; $0.micAuthorized = true; $0.usesStandIn = true }),
            ("menu-offer", menu { $0.offer = CorrectionOffer(from: "גיטהאב", to: "GitHub"); $0.hoveredItem = "History" })
        ]
        for (name, vm) in states {
            for (tone, color) in Self.backgrounds {
                try save("\(name)-\(tone)", MenuBarPopoverRootView(vm: vm).padding(24).background(color))
            }
        }
    }

    @Test func capsules() throws {
        let states: [(String, HUDViewModel.CapsuleState, Bool)] = [
            ("starting", .starting, false), ("listening", .recording, false), ("mix", .recording, true),
            ("muted", .muted, false), ("quiet", .quiet, false), ("writing", .processing, false)
        ]
        for (tone, color) in Self.backgrounds {
            for (name, state, mixed) in states {
                try save("capsule-\(name)-\(tone)", RecordingCapsuleView(bars: Self.bars, state: state, isMixedLanguage: mixed).padding(16).background(color))
            }
            try save("capsules-\(tone)", HStack(spacing: 20) {
                ForEach(states, id: \.0) { name, state, mixed in
                    VStack(spacing: 8) {
                        RecordingCapsuleView(bars: Self.bars, state: state, isMixedLanguage: mixed)
                        Text(name).font(.system(size: 11)).foregroundStyle(tone == "light" ? .black : .white)
                    }
                }
            }.padding(24).background(color))
        }
    }
}
