// SPDX-License-Identifier: BSD-2-Clause-Patent
// Exercise the shipping controller and SwiftUI hierarchy on an unshown window.
// Do not start the HID bridge, take focus or submit any settings.
import AppKit
import Combine
import SwiftUI

@main
struct ControlWindowHost {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let store = TouchControlStore()
        let keyboard = OPDKeyboardController(bridge: store.bridge)
        let telemetry = OPDTelemetryStore()
        let controller = OPDMainWindowController(store: store, kbd: keyboard, telemetry: telemetry) { visible in
            precondition(!visible, "offscreen window became visible")
        }
        store.syncFromBridge()
        var invalidations = 0
        let token = store.objectWillChange.sink { invalidations += 1 }
        for _ in 0..<100 { store.syncFromBridge() }
        precondition(invalidations == 0, "identical samples invalidated the view hierarchy")
        token.cancel()

        let sections = OPDControlCenterSection.allCases
        let window = controller.prepareWindow(section: .overview)
        let count = sections.count * 16
        var worst = 0.0
        for i in 0..<count {
            autoreleasepool {
                let begin = ProcessInfo.processInfo.systemUptime
                let win = controller.prepareWindow(section: sections[i % sections.count])
                precondition(win === window && !win.isVisible)
                let cycle = i / sections.count
                win.appearance = NSAppearance(named: cycle.isMultiple(of: 2) ? .aqua : .darkAqua)
                win.setContentSize(i.isMultiple(of: 3) || cycle.isMultiple(of: 3)
                    ? NSSize(width: 600, height: 480) : NSSize(width: 920, height: 660))
                guard let view = win.contentView else { fatalError("missing window content") }
                view.needsLayout = true
                view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.008))
                view.layoutSubtreeIfNeeded()
                precondition(view.bounds.width >= 590 && view.bounds.height >= 440)
                worst = max(worst, ProcessInfo.processInfo.systemUptime - begin)
            }
        }
        precondition(!window.isVisible)
        store.onLockScreen = { preconditionFailure("layout invoked a lock action") }
        let sample = OPDCoreTelemetrySample()
        sample.tbPower = true
        sample.dpuRefreshHz = 120
        telemetry.sample = sample
        let menu = OPDPopoverView(store: store, telemetry: telemetry, onDismiss: {},
                                   onOpenMainWindow: { _ in }, onHeightChange: { _ in })
        let row = NSHostingView(rootView: menu.healthAndEntryRow.fixedSize()).fittingSize
        let size = NSHostingView(rootView: menu).fittingSize
        precondition(size.width == 348 && row.width <= size.width - 16 && row.height == 28,
                     "menu row \(row) overflows panel \(size)")

        // A covered window may retain the independent menu bar / torch timer.
        // Resuming one reason must never override another pause.
        telemetry.setMainWindowSection(.power)
        telemetry.setMainWindowCovered(false)
        telemetry.setMainWindowVisible(true)
        precondition(telemetry.bridge.isPolling)
        telemetry.setMainWindowCovered(true)
        precondition(telemetry.bridge.isPolling == (telemetry.showMenuBarMetrics || telemetry.torch))
        telemetry.setDesktopPaused("lock", true)
        telemetry.setMainWindowCovered(false)
        precondition(!telemetry.bridge.isPolling)
        telemetry.setDesktopPaused("session", true)
        telemetry.setDesktopPaused("lock", false)
        precondition(!telemetry.bridge.isPolling)
        telemetry.setDesktopPaused("display", true)
        telemetry.setDesktopPaused("session", false)
        precondition(!telemetry.bridge.isPolling)
        telemetry.setDesktopPaused("display", false)
        precondition(telemetry.bridge.isPolling)
        telemetry.setMainWindowVisible(false)
        telemetry.stop()
        precondition(!telemetry.bridge.isPolling)
        print("menu: row=\(row) panel=\(size) pause=ok")
        print("control window: sections=\(sections.count) layouts=\(count) unchanged_publishes=\(invalidations) max_ms=\(Int(worst * 1000))")
    }
}
