import SwiftUI

/// Keeping the Mac awake while agents work, as one line of the controls' menu
/// with its options beside it: the switch, what it is doing right now, and
/// the few settings that go with it. State lives in `KeepAwake`.
@MainActor
enum KeepAwakeMenu {
    private static let idleChoices = [2, 5, 10, 15, 30, 60]
    private static var keepAwake: KeepAwake { KeepAwake.shared }

    static func item() -> ControlsMenuItem {
        .submenu("Keep Awake", items: { items() })
    }

    private static func items() -> [ControlsMenuItem] {
        var items: [ControlsMenuItem] = [
            .action("Keep the Mac awake while agents work", isOn: keepAwake.isEnabled) { keepAwake.toggle() },
            .separator,
            .note(statusLine),
            .note(keepAwake.networkOnline ? "Network online" : "Network offline · paused after 90 s"),
            .note(lidLine),
        ]
        if let percent = keepAwake.batteryPercent {
            items.append(.note("Battery \(percent)% · \(keepAwake.onBattery ? "on battery" : "charging")"))
        }
        if !keepAwake.isHolding, let release = keepAwake.lastAutoRelease {
            items.append(.note("Last release: \(release.reason.message) at \(release.date.formatted(date: .omitted, time: .shortened))"))
        }
        if let error = keepAwake.lastError {
            items.append(.note("⚠︎ \(error)"))
        }
        items.append(.separator)
        items.append(.submenu("Sleep After Inactivity", items: {
            idleChoices.map { minutes in
                .action("\(minutes) min", isOn: keepAwake.idleMinutes == minutes) { keepAwake.idleMinutes = minutes }
            }
        }))
        items.append(.action("Keep the screen on while agents work", isOn: keepAwake.keepScreenOn) {
            keepAwake.keepScreenOn.toggle()
        })
        items.append(.action("Stay awake with the lid closed", isOn: keepAwake.blockLidSleep) {
            keepAwake.blockLidSleep.toggle()
        })
        if keepAwake.blockLidSleep {
            items.append(.note(keepAwake.sudoRuleInstalled
                ? "Administrator rule installed, no password needed"
                : "Asks for your password once, the first time it turns on"))
        }
        return items
    }

    private static var statusLine: String {
        guard keepAwake.isEnabled else { return "Off · the Mac sleeps as usual" }
        switch keepAwake.workingCount {
        case 0:
            guard keepAwake.isHolding else { return "Armed · waiting for an agent to work" }
            let idle = keepAwake.idleSince.map { Int(Date().timeIntervalSince($0)) } ?? 0
            let seconds = max(0, keepAwake.idleMinutes * 60 - idle)
            return "Agents idle · sleep allowed in \(seconds >= 60 ? "\(seconds / 60) min" : "\(seconds) s")"
        case 1: return "Awake · 1 agent working"
        default: return "Awake · \(keepAwake.workingCount) agents working"
        }
    }

    private static var lidLine: String {
        if !keepAwake.blockLidSleep { return "Lid closed: the Mac sleeps" }
        if keepAwake.lidClosed, keepAwake.isHolding {
            return keepAwake.screenDimmed
                ? "Lid closed · screen dimmed, agents keep working"
                : "Lid closed · screen off, agents keep working"
        }
        if keepAwake.lidSleepBlocked { return "Lid closed: screen off, agents keep working" }
        if keepAwake.isHolding, !keepAwake.sudoRuleInstalled { return "Lid protection not granted" }
        return "Lid protection applied while agents work"
    }
}
