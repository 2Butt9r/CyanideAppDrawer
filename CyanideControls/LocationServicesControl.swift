//
//  LocationServicesControl.swift
//  CyanideControls
//
//  A Control Center toggle for Location Services. It shows the real state
//  (read with CLLocationManager, which needs no entitlement); tapping it runs
//  SetLocationServicesIntent, which opens Cyanide to do the actual switch.
//  Cyanide asks Control Center to refresh this control afterwards.
//
//  Below it, the quick one: with Quick Location Toggle, SpringBoard changes
//  Location Services itself when asked (Cyanide/tweaks/location_listener.h), and
//  Cyanide isn't started at all. A control can't choose between two actions, so
//  these are two controls.
//

import AppIntents
import CoreLocation
import SwiftUI
import WidgetKit
import notify

@main
struct CyanideControlsBundle: WidgetBundle {
    var body: some Widget {
        if #available(iOS 18.0, *) {
            LocationServicesControl()
            QuickLocationControl()
            RespringControl()
            RebootControl()
            CarPlayControl()
        }
    }
}

@available(iOS 18.0, *)
struct LocationServicesControl: ControlWidget {
    // Must match the kind Cyanide reloads after a change (CYControlReloader).
    static let kind = "com.zeroxjf.ios-cyanide1.controls.location"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind, provider: Provider()) { isOn in
            ControlWidgetToggle("Location Services", isOn: isOn, action: SetLocationServicesIntent()) { on in
                let status: LocalizedStringKey = on ? "On" : "Off"
                Label(status, systemImage: on ? "location.fill" : "location.slash.fill")
            }
            .tint(.blue)
        }
        .displayName("Location Services")
        .description("Turns Location Services on or off through Cyanide.")
    }

    struct Provider: ControlValueProvider {
        var previewValue: Bool { true }

        func currentValue() async throws -> Bool {
            CLLocationManager.locationServicesEnabled()
        }
    }
}

@available(iOS 18.0, *)
struct QuickLocationControl: ControlWidget {
    // Reloaded by Cyanide too (CYControlReloader).
    static let kind = "com.zeroxjf.ios-cyanide1.controls.location.quick"

    struct State {
        var isOn: Bool
        var isReady: Bool
    }

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind, provider: Provider()) { state in
            ControlWidgetToggle("Location Services", isOn: state.isOn, action: QuickLocationIntent()) { on in
                let status: LocalizedStringKey = !state.isReady ? "Run Cyanide first" : on ? "On" : "Off"
                Label(status, systemImage: on ? "location.fill" : "location.slash.fill")
            }
            .tint(.blue)
            .disabled(!state.isReady)
        }
        .displayName("Quick Location Toggle")
        .description("Turns Location Services on or off without opening Cyanide. Needs the Quick Location Toggle package.")
    }

    struct Provider: ControlValueProvider {
        var previewValue: State { State(isOn: true, isReady: true) }

        func currentValue() async throws -> State {
            State(isOn: CLLocationManager.locationServicesEnabled(), isReady: LocationListener.isReady)
        }
    }
}

// Only in the extension: if the app had it too, iOS would start Cyanide to run it.
@available(iOS 18.0, *)
struct QuickLocationIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Quick Location Toggle"
    static let isDiscoverable: Bool = false

    @Parameter(title: "Location Services On")
    var value: Bool

    init() {}

    // Afterwards Control Center reads the real state again, so a request that
    // came to nothing shows.
    func perform() async throws -> some IntentResult {
        _ = await LocationListener.set(value)
        ControlCenter.shared.reloadControls(ofKind: await LocationServicesControl.kind)
        return .result()
    }
}

// The names are those in Cyanide/tweaks/location_listener.h.
enum LocationListener {
    private static let on = "com.zeroxjf.ios-cyanide1.location.on"
    private static let off = "com.zeroxjf.ios-cyanide1.location.off"
    private static let ready: UInt64 = 1

    /// Whether SpringBoard listens. notifyd forgets the state with SpringBoard.
    static var isReady: Bool {
        var token: Int32 = 0
        guard notify_register_check(on, &token) == NOTIFY_STATUS_OK else { return false }
        defer { notify_cancel(token) }
        var state: UInt64 = 0
        return notify_get_state(token, &state) == NOTIFY_STATUS_OK && state == ready
    }

    /// Asks SpringBoard and waits for the change. False if it isn't listening or
    /// nothing came of it.
    static func set(_ enabled: Bool) async -> Bool {
        if CLLocationManager.locationServicesEnabled() == enabled { return true }
        guard isReady, notify_post(enabled ? on : off) == NOTIFY_STATUS_OK else { return false }
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if CLLocationManager.locationServicesEnabled() == enabled { return true }
        }
        return false
    }
}
