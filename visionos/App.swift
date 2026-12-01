// The headset app.
//
// A small launcher window opens a mixed immersive space and then goes away:
// visionOS hands a PS VR2 Sense controller to an app reliably only while it
// has an immersive space open and no window of its own in view. The game
// plays on a screen in the room (Screen.swift), fed by the game thread.

import DioramaBridge
import GameController
import RealityKit
import SwiftUI

@main
struct DioramaApp: App {
    @State private var room = Room()

    var body: some SwiftUI.Scene {
        WindowGroup(id: "launcher") {
            LauncherView()
                .environment(room)
        }
        .windowResizability(.contentSize)

        ImmersiveSpace(id: "screen") {
            ScreenSpace()
                .environment(room)
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
    }
}

/// Whether the screen space is open, so the launcher never asks twice.
@MainActor
@Observable
final class Room {
    enum State { case closed, opening, open }
    var state: State = .closed
    /// The launcher opens the screen by itself once per launch. After that
    /// only the Play button does: reopening on every appearance stole focus
    /// back from any app that closed the space.
    var enteredOnce = false
}

struct LauncherView: View {
    @Environment(Room.self) private var room
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(spacing: 16) {
            Text("Parasite AVP")
                .font(.title)
            Text(room.state == .opening ? "Setting up the screen" : "The game plays on a screen in your room.")
                .foregroundStyle(.secondary)
            Button(room.state == .closed ? "Play" : "Return to the screen") {
                Task { await enter() }
            }
            .disabled(room.state == .opening)
        }
        .padding(32)
        .task {
            guard !room.enteredOnce else { return }
            room.enteredOnce = true
            await enter()
        }
    }

    private func enter() async {
        guard room.state != .opening else { return }
        if room.state == .closed {
            room.state = .opening
            switch await openImmersiveSpace(id: "screen") {
            case .opened:
                room.state = .open
            default:
                room.state = .closed
                return
            }
        }
        // The window has to go, not just lose focus: looking at it hands the
        // controllers back to the system pointer.
        dismissWindow(id: "launcher")
    }
}

struct ScreenSpace: View {
    @Environment(Room.self) private var room
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase
    @State private var screen: Entity?
    @State private var diorama = Diorama()
    /// Where the moved thing was when the current drag began.
    @State private var dragOrigin: SIMD3<Float>?
    @State private var lastDragUpdate = Date.distantPast

    /// The switches ride above the screen at a size readable from where
    /// the screen stands (two metres wide, a few metres off): at the
    /// attachment's natural size their labels were too small to read.
    private static func place(controls panel: Entity) {
        let scale: Float = 2.5
        panel.scale = [scale, scale, scale]
        let height = panel.visualBounds(relativeTo: nil).extents.y
        panel.position = [0, Screen.height / 2 + max(height / 2, 0.05 * scale) + 0.04, 0]
    }

    var body: some View {
        RealityView { content, attachments in
            let entity = Screen.shared.makeEntity()
            Placement.screen.restore(entity)
            content.add(entity)
            screen = entity
            // The buttons ride above the screen, so they move with it and
            // stay clear of the table when it is mounted over the room.
            // Attached here: the update pass runs only on a state change.
            if let panel = attachments.entity(for: "controls") {
                Self.place(controls: panel)
                entity.addChild(panel)
            }

            if let layers = PictureLayers.shared.makeTextures() {
                diorama.attach(floor: layers.floor, walls: layers.walls, picture: Screen.shared.texture)
            }
            Placement.diorama.restore(diorama.root)
            content.add(diorama.root)
            content.add(diorama.overlay.sheet)
            if let lock = attachments.entity(for: "lock") {
                diorama.lockAnchor.addChild(lock)
            }
            _ = content.subscribe(to: SceneEvents.Update.self) { [diorama] event in
                diorama.refresh(deltaTime: Float(event.deltaTime))
                ScreenMount.shared.follow(screen: entity, diorama: diorama.root, deltaTime: Float(event.deltaTime))
                diorama.overlay.followSheet(diorama: diorama.root)
            }
            Screen.shared.start()
        } update: { _, attachments in
            if let screen, let panel = attachments.entity(for: "controls"), panel.parent == nil {
                Self.place(controls: panel)
                screen.addChild(panel)
            }
        } attachments: {
            // The switches over the screen take a controller's press as a
            // pinch on the one looked at, and the game still gets the
            // press. The lock sits on the room's rim, where the eyes rest
            // during play, so there the game alone gets it.
            Attachment(id: "controls") {
                ScreenControls()
                    .handlesGameControllerEvents(matching: .gamepad, withOptions: .receivesEventsInView(true))
            }
            Attachment(id: "lock") {
                LockButton()
                    .handlesGameControllerEvents(matching: .gamepad)
            }
        }
        // The controllers are the game's wherever the eyes are. Without
        // this the system turns a controller's press into a pinch on
        // whatever is looked at that takes one (the rim, a move bar, a
        // button) and the game gets nothing until the eyes leave it: the
        // player lost Aya by glancing at the room's edge mid-press.
        .handlesGameControllerEvents(matching: .gamepad)
        .gesture(move)
        .simultaneousGesture(turn)
        .simultaneousGesture(spin)
        .onAppear { Screen.shared.setPaused(false) }
        .onChange(of: scenePhase) { _, phase in
            Screen.shared.setPaused(phase == .background)
        }
        .onDisappear {
            Screen.shared.setPaused(true)
            // Digital Crown or the system closed the space: bring the
            // launcher back so the screen can be reopened.
            room.state = .closed
            openWindow(id: "launcher")
        }
    }

    /// Pinch and drag a bar to move what it hangs from (the screen or the
    /// diorama). The bar, not the picture, takes the pinch, so a stray
    /// pinch during play moves nothing.
    private var move: some Gesture {
        DragGesture()
            .targetedToEntity(where: .has(MoveBarComponent.self))
            .onChanged { value in
                guard let target = value.entity.parent,
                      let bar = value.entity.components[MoveBarComponent.self] else { return }
                let travel = value.convert(value.translation3D, from: .local, to: .scene)
                // A cancelled drag never reaches onEnded; a pause in updates
                // marks a new drag so the target does not jump.
                if dragOrigin == nil || Date().timeIntervalSince(lastDragUpdate) > 0.25 {
                    dragOrigin = target.position - travel
                }
                lastDragUpdate = Date()
                let position = dragOrigin! + travel
                if target === screen {
                    ScreenMount.shared.dragging = true
                    // Mounted, the pair moves as one: the room goes where
                    // the screen is taken, as the screen goes where the
                    // room is.
                    if DioramaSettings.shared.mountScreen { diorama.root.position += position - target.position }
                }
                target.position = position
                if target !== diorama.root { // the diorama applies its own turn
                    target.orientation = Placement(key: bar.placementKey, initial: position).orientation(at: position)
                }
            }
            .onEnded { value in
                dragOrigin = nil
                guard let target = value.entity.parent,
                      let bar = value.entity.components[MoveBarComponent.self] else { return }
                Placement(key: bar.placementKey, initial: target.position).save(target.position)
                if target === screen {
                    ScreenMount.shared.dragging = false
                    if DioramaSettings.shared.mountScreen { Placement.diorama.save(diorama.root.position) }
                } else if let screen, DioramaSettings.shared.mountScreen {
                    Placement.screen.save(screen.position)
                }
            }
    }
}

extension ScreenSpace {
    /// Two hands turn the diorama: pinch its move bar with one hand, then
    /// the other, and move the hands around each other (or twist them like a steering
    /// wheel). Whichever dominates becomes a turn about the vertical, so the
    /// room stays level on the table. The turn is kept between launches.
    var turn: some Gesture {
        // Only on the move bars: listening on every target made the system
        // hold back a one-hand drag on the room's rim until the pinch ended,
        // waiting for a second hand, so the room turned only on release.
        RotateGesture3D(minimumAngleDelta: .degrees(1))
            .targetedToEntity(where: .has(MoveBarComponent.self))
            .onChanged { value in
                guard let target = Self.turnable(value.entity),
                      let key = target.components[TurnComponent.self]?.placementKey else { return }
                let placement = Placement(key: key, initial: target.position)
                guard !DioramaSettings.shared.locked else { return }
                let drag = TurnDrag.shared
                if drag.twistOrigin == nil { drag.twistOrigin = diorama.targetTurn }
                let r = value.rotation
                let axis = r.axis
                let twist = Float(r.angle.radians) * Float(abs(axis.y) >= abs(axis.z) ? axis.y : -axis.z)
                let turn = drag.twistOrigin! + twist
                drag.turn = turn
                diorama.setTurn(turn, save: false)
                _ = placement
            }
            .onEnded { _ in
                let drag = TurnDrag.shared
                if drag.twistOrigin != nil { diorama.setTurn(drag.turn, save: true) }
                drag.twistOrigin = nil
            }
    }

    /// One hand on the room's rim turns it like a turntable: the rim point
    /// where the pinch began follows the hand round the room's centre.
    /// Driven by the hand's smooth travel, not by where the pinch hits the
    /// rim, which jumps from one touch box to the next.
    var spin: some Gesture {
        DragGesture(minimumDistance: 0)
            .targetedToEntity(where: .has(TurnRingComponent.self))
            .onChanged { value in
                guard !DioramaSettings.shared.locked,
                      let target = Self.turnable(value.entity) else { return }
                let drag = TurnDrag.shared
                let centre = target.position(relativeTo: nil)
                if drag.spinArm == nil {
                    let start = value.convert(value.startLocation3D, from: .local, to: .scene)
                    var arm = start - centre
                    arm.y = 0
                    drag.spinArm = simd_length(arm) > 0.05 ? arm : [0, 0, 0.3]
                    drag.spinOrigin = diorama.targetTurn
                }
                let travel = value.convert(value.translation3D, from: .local, to: .scene)
                let arm = drag.spinArm!
                let swing = (arm.z * travel.x - arm.x * travel.z) / simd_length_squared(arm)
                drag.turn = drag.spinOrigin + swing
                diorama.setTurn(drag.turn, save: false)
                // Measurement: updates should arrive across the drag, not
                // all at its end.
                let now = Date().timeIntervalSinceReferenceDate
                if drag.events == 0 { drag.firstEvent = now }
                drag.events += 1
                drag.lastEvent = now
            }
            .onEnded { _ in
                // Saved once, on release: a write per frame made the drag lag.
                let drag = TurnDrag.shared
                if drag.spinArm != nil { diorama.setTurn(drag.turn, save: true) }
                debugNote(String(format: "[drag] %d updates over %.2f s\n", drag.events,
                             drag.lastEvent - drag.firstEvent))
                drag.spinArm = nil
                drag.events = 0
            }
    }

    /// The entity a turn applies to: the pinched one or the nearest parent
    /// that can be turned.
    static func turnable(_ entity: Entity) -> Entity? {
        var e: Entity? = entity
        while let current = e {
            if current.components.has(TurnComponent.self) { return current }
            e = current.parent
        }
        return nil
    }
}

/// Marks what two hands can turn, and where its turn is kept.
struct TurnComponent: Component {
    var placementKey: String
}

/// Marks the rim one hand drags round to turn the room.
struct TurnRingComponent: Component {}

/// A turn in progress. Kept out of SwiftUI state: a state change per frame
/// redrew the whole space and made the turn step.
@MainActor
final class TurnDrag {
    static let shared = TurnDrag()
    var twistOrigin: Float?
    var spinArm: SIMD3<Float>?
    var spinOrigin: Float = 0
    var turn: Float = 0
    var events = 0
    var firstEvent: Double = 0
    var lastEvent: Double = 0
}

/// Pinch buttons under the screen. Fast forward stays on the right stick
/// click, where a thumb can hold the game's pace without looking.
struct ScreenControls: View {
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Button("Quick save", systemImage: "square.and.arrow.down") {
                    debugNote("[switch] quick save\n")
                    diorama_quick_save()
                }
                Button("Quick load", systemImage: "arrow.counterclockwise") {
                    debugNote("[switch] quick load\n")
                    diorama_quick_load()
                }
            }
            DioramaSwitches()
        }
        .padding(12)
        .glassBackgroundEffect()
    }
}

/// The big screen, mounted to the diorama: the two move as one. The
/// screen stands at one fixed place behind the room (in the room's
/// unturned frame, so turning the room leaves it put), facing the player,
/// upright and readable, at a fixed clearance over the room's highest
/// point, so it rises over a room with tall walls and comes back down
/// over a low one. Moving either moves both. The Mount screen switch
/// frees the screen; switching it back on returns it to that place.
@MainActor
final class ScreenMount {
    static let shared = ScreenMount()
    /// The screen's bar is being dragged. Set on every update of the
    /// drag: a cancelled drag never ends, so one that has gone quiet for
    /// half a second is taken as over.
    var dragging = false { didSet { if dragging { lastDrag = Date() } } }
    private var lastDrag = Date.distantPast

    /// Where the mounted screen always stands from the room: behind it,
    /// across the room's unturned frame. One fixed place, never learnt
    /// from where the screen was left: switching the mount on after
    /// moving the screen freely used to mount it wherever it had been
    /// put.
    private static let offset: SIMD3<Float> = [0, 0, -0.7]

    /// The screen's lower edge over the room's top: its move bar hangs
    /// under that edge, and the bar's touch box reaches 11.5 cm below it.
    private static let gap: Float = 0.16

    /// The room's top (its walls and figures) over the room's own origin,
    /// measured six times a second, and the height the screen is riding
    /// at, which eases after it so a new room does not snap the screen.
    private var measuredTop: Float?
    private var ridingTop: Float = 0
    private var sinceMeasure = 0

    /// The room's top over its origin, as the screen rides it.
    var roomTop: Float { ridingTop }

    func follow(screen: Entity, diorama: Entity, deltaTime: Float) {
        sinceMeasure += 1
        if sinceMeasure >= 15 || measuredTop == nil {
            sinceMeasure = 0
            // With nothing to measure (no room placed and every layer
            // off) the bounds are empty: the screen rides as over a bare
            // table, never off after a top that is not a number.
            let bounds = diorama.visualBounds(relativeTo: nil, excludeInactive: true)
            let above = bounds.max.y - diorama.position.y
            let top = bounds.isEmpty || !above.isFinite ? 0 : min(max(above, 0), 3)
            if measuredTop == nil { ridingTop = top }
            measuredTop = top
        }
        if dragging, Date().timeIntervalSince(lastDrag) > 0.5 { dragging = false }
        guard let measuredTop else { return }
        // Up at once (a taller room must never reach the screen), down
        // over about a third of a second.
        if measuredTop >= ridingTop {
            ridingTop = measuredTop
        } else {
            ridingTop += (measuredTop - ridingTop) * min(deltaTime * 8, 1)
            if ridingTop - measuredTop < 0.0005 { ridingTop = measuredTop }
        }
        guard DioramaSettings.shared.mountScreen, !dragging else { return }
        let frame = Placement.facingStart(diorama.position)
        var position = diorama.position + frame.act(Self.offset)
        position.y = diorama.position.y + ridingTop + Self.gap + Screen.height / 2
        if simd_distance(position, screen.position) > 0.0005 {
            screen.position = position
            screen.orientation = Placement.facingStart(position)
        }
    }
}

/// Where a movable thing stands, kept between launches. Only the position
/// is kept; it always turns to face where the session started.
struct Placement {
    let key: String
    let initial: SIMD3<Float>

    static let screen = Placement(key: "diorama-one.screen.position", initial: [0, 1.4, -2.2])
    /// Table height, an arm's length ahead.
    static let diorama = Placement(key: "diorama-one.diorama.position", initial: [0, 0.8, -0.75])

    func load() -> SIMD3<Float> {
        guard let saved = UserDefaults.standard.array(forKey: key) as? [Double],
              saved.count == 3 else { return initial }
        let position = SIMD3<Float>(Float(saved[0]), Float(saved[1]), Float(saved[2]))
        return simd_length(position) < 10 ? position : initial
    }

    func save(_ position: SIMD3<Float>) {
        UserDefaults.standard.set([Double(position.x), Double(position.y), Double(position.z)], forKey: key)
    }

    /// The turn two hands gave it, radians about the vertical.
    func loadTurn() -> Float {
        Float(UserDefaults.standard.double(forKey: key + ".turn"))
    }

    func saveTurn(_ turn: Float) {
        UserDefaults.standard.set(Double(turn), forKey: key + ".turn")
    }

    /// Facing where the session started, plus any turn it was given.
    func orientation(at position: SIMD3<Float>) -> simd_quatf {
        simd_quatf(angle: loadTurn(), axis: [0, 1, 0]) * Placement.facingStart(position)
    }

    @MainActor
    func restore(_ entity: Entity) {
        let position = load()
        entity.position = position
        entity.orientation = orientation(at: position)
    }

    static func facingStart(_ position: SIMD3<Float>) -> simd_quatf {
        simd_quatf(angle: atan2(-position.x, -position.z), axis: [0, 1, 0])
    }
}

/// The pale bar that moves its parent. Its collision box is larger than the
/// bar so a fingertip finds it.
struct MoveBarComponent: Component {
    var placementKey: String
}

enum MoveBar {
    @MainActor
    static func make(width: Float, at position: SIMD3<Float>, placement: Placement,
                     opacity: Float = 0.55) -> Entity {
        var material = PhysicallyBasedMaterial()
        material.baseColor = .init(tint: .init(white: 0.85, alpha: 1))
        material.blending = .transparent(opacity: .init(floatLiteral: opacity))
        material.roughness = .init(floatLiteral: 0.4)
        let bar = ModelEntity(
            mesh: .generateBox(width: width, height: 0.035, depth: 0.02, cornerRadius: 0.0175),
            materials: [material])
        bar.position = position
        bar.components.set(CollisionComponent(
            shapes: [.generateBox(width: width + 0.1, height: 0.09, depth: 0.06)]))
        bar.components.set(InputTargetComponent())
        bar.components.set(HoverEffectComponent())
        bar.components.set(MoveBarComponent(placementKey: placement.key))
        return bar
    }
}
