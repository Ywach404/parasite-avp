// The diorama's switches: what it shows, kept between launches, shown in
// the strip under the big screen.
//
// Every layer of the diorama gets a switch here as it arrives; the walls
// will be the next.

import Observation
import SwiftUI

@MainActor @Observable
final class DioramaSettings {
    static let shared = DioramaSettings()

    /// The background's nearer layers, standing at their depths.
    var scenery: Bool { didSet { save("scenery", scenery) } }
    /// The walls the game camera paints, raised from the floor's edge.
    var walls: Bool { didSet { save("walls", walls) } }
    /// The current area's turn is pinned: the room returns to it on every
    /// visit, and a pinch on its edge does not spin it. Set per area by the
    /// diorama as areas change; the button pins or forgets.
    var locked = false
    /// The big screen rides with the diorama (ScreenMount, App.swift).
    var mountScreen: Bool { didSet { save("mountScreen", mountScreen) } }
    /// An arrow on the rim: the way up on the stick moves the player.
    var compass: Bool { didSet { save("compass", compass) } }
    /// On every camera cut, turn the room so the game camera's side faces
    /// the player and up on the stick points away from them.
    var followCamera: Bool { didSet { save("followCamera", followCamera) } }

    private init() {
        scenery = Self.load("scenery", default: false)
        walls = Self.load("walls", default: true)
        mountScreen = Self.load("mountScreen", default: true)
        compass = Self.load("compass", default: true)
        followCamera = Self.load("followCamera", default: true)
    }

    private static func load(_ key: String, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: "diorama-one.show." + key) as? Bool ?? value
    }

    private func save(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: "diorama-one.show." + key)
    }
}

/// The diorama's switches, in the strip under the big screen.
struct DioramaSwitches: View {
    @Bindable var settings = DioramaSettings.shared

    var body: some View {
        HStack(spacing: 10) {
            Switch(title: "Walls", symbol: "square.split.bottomrightquarter", on: $settings.walls)
            Switch(title: "Scenery", symbol: "square.3.layers.3d", on: $settings.scenery)
            Switch(title: "Compass", symbol: "location.north.line", on: $settings.compass)
            Switch(title: "Follow camera", symbol: "camera.rotate", on: $settings.followCamera)
            Switch(title: "Mount screen", symbol: "pin", on: $settings.mountScreen)
        }
    }

    /// One switch: a glass pill, filled when on, at least 60 points tall.
    private struct Switch: View {
        let title: String
        let symbol: String
        @Binding var on: Bool

        var body: some View {
            Button {
                on.toggle()
                // Beside the pad events in the run's log: which presses
                // of a controller reached a switch.
                debugNote("[switch] \(title) \(on ? "on" : "off")\n")
            } label: {
                Label(title, systemImage: symbol)
            }
            .buttonStyle(PillToggleStyle(on: on))
            .accessibilityValue(on ? "On" : "Off")
        }
    }
}

/// The lock beside the room's UP marker: a round glass button, filled
/// when the room's turn is locked.
struct LockButton: View {
    @Bindable var settings = DioramaSettings.shared

    var body: some View {
        Button { settings.locked.toggle() } label: {
            Image(systemName: settings.locked ? "lock.fill" : "lock.open")
                .font(.system(size: 26, weight: .bold))
                .frame(width: 64, height: 64)
                .foregroundStyle(settings.locked ? Color.white : Color.primary)
                .background {
                    Circle().fill(settings.locked ? AnyShapeStyle(Color.orange.gradient)
                                                  : AnyShapeStyle(.thinMaterial))
                    Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1)
                }
                .contentShape(Circle())
                .hoverEffect(.highlight)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(settings.locked ? "Forget this area's turn" : "Keep this turn for this area")
    }
}

/// A clear glass pill that fills with colour when its switch is on. Pressed
/// it sinks a little; looked at, it brightens (the system highlight is put
/// back, since a custom style drops it).
struct PillToggleStyle: ButtonStyle {
    var on: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .font(.system(size: 15, weight: .bold))
            .tracking(1)
            .foregroundStyle(on ? Color.white : Color.primary)
            .padding(.horizontal, 20)
            .frame(minWidth: 110, minHeight: 60)
            .background {
                Capsule()
                    .fill(on ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(.thinMaterial))
                Capsule()
                    .strokeBorder(.white.opacity(on ? 0.45 : 0.25), lineWidth: 1)
            }
            .brightness(pressed ? -0.1 : 0)
            .scaleEffect(pressed ? 0.96 : 1)
            .contentShape(Capsule())
            .hoverEffect(.highlight)
    }
}
