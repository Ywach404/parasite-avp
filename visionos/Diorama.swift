// The room on the table, first slice: the floor the game walks on, built
// from its collision triangles, with the live picture projected onto it
// through the game's own camera. Everything the game paints (the room,
// Aya, the enemies) lands on the floor where the camera saw it; nothing
// stands up yet.
//
// The projection is done per vertex on the CPU, so the triangles are cut
// small enough that the affine texture interpolation between corners
// stays close to the true perspective.

import CoreGraphics
import DioramaBridge
import Foundation
import Metal
import RealityKit

/// A line of the debugging log (see `diorama_log_on`): nothing, and the
/// message never built, unless DIORAMA_LOG=1 is in the environment.
func debugNote(_ message: @autoclosure () -> String) {
    if diorama_log_on() != 0 { fputs(message(), stderr) }
}

@MainActor
final class Diorama {
    /// Metres across the room's longest side on the table.
    static let span: Float = 0.7

    let root = Entity()
    private let floor = ModelEntity()
    /// The game's 3D models (Aya, enemies), rebuilt every frame from what
    /// the renderer drew, standing at their real depths.
    private let figures = ModelEntity()
    /// What the game draws over the room: the range dome, the target
    /// marker and the flat screen layers (Overlay.swift).
    let overlay = Overlay()
    /// The room-to-table transform of the current room.
    private var toTable: ((SIMD3<Float>) -> SIMD3<Float>)?
    /// The floor's picture: the room-space clean plate (PictureLayers).
    private var texture: TextureResource?
    private var floorGeneration: UInt32 = 0
    private var triangles: [SIMD3<Float>] = []

    init() {
        root.name = "diorama"
        root.addChild(floor)
        root.addChild(figures)
        root.addChild(scenery)
        root.addChild(overlay.wires)
        root.addChild(overlay.tag)
        overlay.wires.position.y = 0.002
        root.addChild(rim)
        root.addChild(wallsGroup)
        root.addChild(lockAnchor)
        lockAnchor.components.set(BillboardComponent())
        root.addChild(compass)
        // Shadows are models lying exactly on the floor; a hair above it
        // they cannot fight the floor for the same pixels.
        figures.position.y = 0.002
        figures.components.set(ModelSortGroupComponent(group: Overlay.drawOrder,
                                                       order: Overlay.Layer.figures.rawValue))
        root.addChild(moveBar)
        root.addChild(grab)
        // Two hands turn the room by pinching its move bar (the gesture
        // walks up to this root). No touch target over the table itself:
        // visionOS hands a Sense controller pointed at an input target to
        // that target, and the game loses its controller.
        root.components.set(TurnComponent(placementKey: Placement.diorama.key))
    }

    func attach(floor: TextureResource, walls: TextureResource, picture: TextureResource?) {
        texture = floor
        wallsTexture = walls
        livePicture = picture
    }
    /// The game's live picture, for models whose texture the CPU copy of
    /// video memory does not hold.
    private var livePicture: TextureResource?

    /// Every frame from the scene's update. The floor is built once per
    /// room, placed once: the room stays put on the table while the game's
    /// camera scrolls over it, and its picture fills in as it does.
    func refresh(deltaTime: Float = 1.0 / 90) {
        easeTurn(deltaTime)
        // Before anything that can wait for a room: a menu is drawn with or
        // without one.
        refreshAtlas()
        overlay.refresh(toTable: toTable, atlas: atlasTexture, mask: maskTexture)
        guard let texture else { return }
        var camera = DioramaCamera()
        guard diorama_copy_camera(&camera) != 0 else { return }

        var generation: UInt32 = 0
        let count = Int(diorama_copy_floor(&floorBuffer, UInt32(DIORAMA_MAX_FLOOR_TRIANGLES), &generation))
        // A new room's floor arrives a few frames before its camera does,
        // so placing it at once would fit it through the last room's view.
        // Wait for the camera to change (or give up after a second, for a
        // room that keeps the same camera).
        let view = Self.viewKey(camera)
        if generation != floorGeneration {
            floorGeneration = generation
            triangles = (0..<count * 3).map { i in
                SIMD3(floorBuffer[i * 3], floorBuffer[i * 3 + 1], floorBuffer[i * 3 + 2])
            }
            pendingView = view
            pendingFrames = 0
            toTable = nil
        }
        if let pending = pendingView {
            pendingFrames += 1
            guard view != pending || pendingFrames > 90 else { return }
            pendingView = nil
            if let built = triangles.isEmpty ? nil : Diorama.floorMesh(triangles, camera) {
                toTable = built.toTable
                buildRim(triangles.map(built.toTable))
                if floor.model == nil {
                    var material = UnlitMaterial()
                    material.color = .init(texture: .init(texture))
                    floor.model = ModelComponent(mesh: built.mesh, materials: [material])
                } else {
                    floor.model?.mesh = built.mesh
                }
            } else {
                floor.model = nil
                toTable = nil
            }
        }
        refreshFigures(camera)
        refreshScenery(camera)
        refreshWalls()
        refreshGuides(camera)
    }
    private var floorBuffer = [Float](repeating: 0, count: Int(DIORAMA_MAX_FLOOR_TRIANGLES) * 9)
    private var pendingView: [Float]?
    private var pendingFrames = 0

    /// The camera's matrix, translation and projection; not the scroll.
    private static func viewKey(_ c: DioramaCamera) -> [Float] {
        let r = withUnsafeBytes(of: c.rotation) { Array($0.bindMemory(to: Float.self)) }
        let t = withUnsafeBytes(of: c.translation) { Array($0.bindMemory(to: Float.self)) }
        return r + t + [c.projection]
    }

    // MARK: Guides

    // The compass: which way up on the stick goes, however the room is
    // turned.
    private let compass = Entity()
    private var guideKey: [Float] = []

    private func refreshGuides(_ camera: DioramaCamera) {
        let settings = DioramaSettings.shared
        trackArea(camera)
        scenery.isEnabled = settings.scenery
        // The room's handles take no input while a controller is in use
        // (and for a few seconds after): visionOS hands a controller whose
        // pointer rests on an input target to that target, and the game
        // loses it. The rim is also inert while the room's turn is locked.
        let playing = diorama_pad_idle_ms() < 3000
        for (entity, on) in [(rim, !settings.locked && !playing), (grab, !playing), (moveBar, !playing)] {
            if var target = entity.components[InputTargetComponent.self], target.isEnabled != on {
                target.isEnabled = on
                entity.components.set(target)
            }
        }
        compass.isEnabled = settings.compass && toTable != nil
        guard toTable != nil, camera.projection > 0, !triangles.isEmpty else { return }
        // Redone with the room or the camera's view, not its scroll.
        let key = Self.viewKey(camera) + [Float(floorGeneration)]
        guard key != guideKey else { return }
        guideKey = key
        let r = withUnsafeBytes(of: camera.rotation) { Array($0.bindMemory(to: Float.self)) }

        // The compass: the camera's forward laid on the floor is where up
        // on the stick goes (the game moves the player in screen
        // directions). An arrow just past the floor's edge, on the table.
        let forward = SIMD3(r[6], 0, -r[8]) // room (x, y, z) to table (x, -y, -z)
        guard simd_length(forward) > 0.01 else { return }
        let ahead = simd_normalize(forward)
        compass.children.removeAll()
        compass.addChild(Self.compassMarker())
        // Just past the room's edge in that direction.
        let reach = rimCorners.map { simd_dot($0, ahead) }.max() ?? Diorama.span / 2
        compass.position = ahead * (reach + 0.05)
        compass.orientation = simd_quatf(from: [0, 0, -1], to: ahead)

        // Follow the camera: turn the room so up on the stick points away
        // from the player (the room's front edge, +Z, faces them). A turn
        // about the vertical by a adds a to atan2(x, z); away is pi.
        followAngle = Float.pi - atan2(ahead.x, ahead.z)

        // The lock floats above the UP marker, always facing the player,
        // clear of the room's edge and the move bar.
        lockAnchor.position = compass.position + [0, 0.14, 0]
    }

    // MARK: Areas

    // Each area (a room seen through one camera view) keeps its own pinned
    // turn. Entering an area turns the room to its pin, or, if it has none,
    // to face along the game camera (Follow camera). The lock button pins
    // or forgets the current area's turn. An area changes only on a real
    // camera cut: the camera's angle, held for a few frames, not its
    // translation or projection, which can flicker within one view.
    private var areaID: String?
    private var candidateArea: String?
    private var candidateFrames = 0
    private var followAngle: Float?
    private var pins: [String: Double] =
        UserDefaults.standard.dictionary(forKey: "diorama-one.pins") as? [String: Double] ?? [:]

    private func trackArea(_ camera: DioramaCamera) {
        guard toTable != nil else { return }
        let r = withUnsafeBytes(of: camera.rotation) { Array($0.bindMemory(to: Float.self)) }
        let id = String(diorama_room_key(), radix: 16) + ":"
            + r.map { String(Int(($0 * 50).rounded())) }.joined(separator: ",")
        let settings = DioramaSettings.shared
        if id == areaID {
            // The lock button pins or forgets this area's turn.
            let pinned = pins[id] != nil
            if settings.locked && !pinned {
                pins[id] = Double(targetTurn)
                savePins()
                debugNote("[diorama] pinned this area's turn\n")
            } else if !settings.locked && pinned {
                pins[id] = nil
                savePins()
                debugNote("[diorama] forgot this area's turn\n")
            }
            return
        }
        if id != candidateArea {
            candidateArea = id
            candidateFrames = 0
            return
        }
        candidateFrames += 1
        guard candidateFrames >= 6, let follow = followAngle else { return }
        areaID = id
        if let pin = pins[id] {
            settings.locked = true
            setTurn(nearest(Float(pin)), save: true)
            debugNote("[diorama] new area: its pinned turn\n")
        } else {
            settings.locked = false
            if settings.followCamera {
                setTurn(nearest(follow), save: true)
                debugNote("[diorama] new area: following the camera\n")
            }
        }
    }

    /// The same angle, the short way round from where the room is.
    private func nearest(_ turn: Float) -> Float {
        var t = turn
        while t - targetTurn > .pi { t -= 2 * .pi }
        while t - targetTurn < -.pi { t += 2 * .pi }
        return t
    }

    private func savePins() {
        UserDefaults.standard.set(pins, forKey: "diorama-one.pins")
    }

    // MARK: Turning

    /// The room's turn about the vertical. Gestures and camera cuts set the
    /// target; every frame the room eases toward it, so a turn glides even
    /// when the hand's pinch reports in steps.
    private(set) var targetTurn: Float = Placement.diorama.loadTurn()
    private var shownTurn: Float = Placement.diorama.loadTurn()
    /// Where the lock button is attached (App.swift), beside the compass.
    let lockAnchor = Entity()

    func setTurn(_ turn: Float, save: Bool) {
        targetTurn = turn
        if save { Placement.diorama.saveTurn(turn) }
    }

    private func easeTurn(_ dt: Float) {
        let k = 1 - exp(-max(dt, 0) / 0.07)
        shownTurn += (targetTurn - shownTurn) * k
        if abs(targetTurn - shownTurn) < 0.0005 { shownTurn = targetTurn }
        root.orientation = simd_quatf(angle: shownTurn, axis: [0, 1, 0]) * Placement.facingStart(root.position)
    }

    // MARK: Rim

    /// A thin rim hugging the room's floor, square to the room and as big
    /// as it: the handle that turns the room (one hand drags it sideways).
    /// It is the only touch target at the room, and only its edge, because
    /// visionOS hands a controller pointed at a touch target to that target.
    private let rim = ModelEntity()
    private var rimCorners: [SIMD3<Float>] = []
    /// The bar that moves the room: in front of the rim with a clear gap
    /// between their touch boxes (they overlapped, and a reach for the bar
    /// turned the room instead), lower than the rim and solid white where
    /// the rim is faint, so the two read as different handles.
    /// The room's own area: a pinch on it moves the room (the rim turns
    /// it). A touch box over the floor, no model; off while a controller
    /// is in use, like every handle here.
    private let grab = Entity()
    private let moveBar = MoveBar.make(width: 0.36, at: [0, -0.015, Diorama.span / 2 + 0.13],
                                       placement: .diorama, opacity: 0.85)

    private func buildRim(_ points: [SIMD3<Float>]) {
        guard var lo = points.first else { return }
        var hi = lo
        for p in points { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let pad: Float = 0.015, width: Float = 0.025
        let x0 = lo.x - pad, x1 = hi.x + pad, z0 = lo.z - pad, z1 = hi.z + pad
        rimCorners = [[x0, 0, z0], [x1, 0, z0], [x1, 0, z1], [x0, 0, z1]]
        // Four bars, outside the floor.
        let bars: [(SIMD3<Float>, SIMD3<Float>)] = [
            ([(x0 + x1) / 2, 0, z0 - width / 2], [x1 - x0 + 2 * width, 0, width]),
            ([(x0 + x1) / 2, 0, z1 + width / 2], [x1 - x0 + 2 * width, 0, width]),
            ([x0 - width / 2, 0, (z0 + z1) / 2], [width, 0, z1 - z0]),
            ([x1 + width / 2, 0, (z0 + z1) / 2], [width, 0, z1 - z0]),
        ]
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        for (centre, size) in bars {
            let b = UInt32(positions.count)
            let h = size / 2
            positions += [centre + [-h.x, 0, -h.z], centre + [h.x, 0, -h.z],
                          centre + [h.x, 0, h.z], centre + [-h.x, 0, h.z]]
            indices += [b, b + 2, b + 1, b, b + 3, b + 2, b, b + 1, b + 2, b, b + 2, b + 3]
        }
        var descriptor = MeshDescriptor(name: "rim")
        descriptor.positions = MeshBuffers.Positions(positions)
        descriptor.primitives = .triangles(indices)
        var material = PhysicallyBasedMaterial()
        material.baseColor = .init(tint: .init(white: 0.85, alpha: 1))
        material.blending = .transparent(opacity: .init(floatLiteral: 0.3))
        material.roughness = .init(floatLiteral: 0.4)
        if let mesh = try? MeshResource.generate(from: [descriptor]) {
            rim.model = ModelComponent(mesh: mesh, materials: [material])
        }
        rim.position.y = -0.003
        rim.components.set(CollisionComponent(shapes: bars.map { centre, size in
            ShapeResource.generateBox(width: size.x + 0.02, height: 0.04, depth: size.z + 0.02)
                .offsetBy(translation: centre)
        }))
        // Any pinch, near or far. While the room is locked the rim is no
        // target at all (refreshGuides), so a stray controller cannot grab
        // it and take the game's input; direct touch only was too strict
        // (no gaze, no distance pinch).
        rim.components.set(InputTargetComponent())
        rim.components.set(HoverEffectComponent())
        rim.components.set(TurnRingComponent())
        // The bar's touch box (0.06 deep) starts 5 cm past the rim's.
        moveBar.position.z = z1 + width + 0.01 + 0.05 + 0.03
        grab.components.set(CollisionComponent(shapes: [
            ShapeResource.generateBox(width: x1 - x0, height: 0.04, depth: z1 - z0)
                .offsetBy(translation: [(x0 + x1) / 2, 0.02, (z0 + z1) / 2])]))
        grab.components.set(InputTargetComponent())
        grab.components.set(MoveBarComponent(placementKey: Placement.diorama.key))
    }

    /// Past the room's edge, where up on the stick goes: an arrow pointing
    /// out from the room and an upright "UP" that always faces the player.
    private static func compassMarker() -> Entity {
        var material = UnlitMaterial()
        material.color = .init(tint: .init(red: 1, green: 0.72, blue: 0.2, alpha: 1))
        let head: [SIMD3<Float>] = [[0, 0, -0.07], [0.045, 0, -0.01], [-0.045, 0, -0.01]]
        let shaft: [SIMD3<Float>] = [[-0.013, 0, -0.01], [0.013, 0, -0.01], [0.013, 0, 0.03], [-0.013, 0, 0.03]]
        var arrow = MeshDescriptor(name: "compass")
        arrow.positions = MeshBuffers.Positions(head + shaft)
        arrow.primitives = .triangles([0, 1, 2, 0, 2, 1, 3, 4, 5, 3, 5, 6, 3, 5, 4, 3, 6, 5])
        let entity = Entity()
        if let mesh = try? MeshResource.generate(from: [arrow]) {
            let model = ModelEntity(mesh: mesh, materials: [material])
            model.position.y = 0.002
            entity.addChild(model)
        }
        let text = MeshResource.generateText("UP", extrusionDepth: 0.002,
                                             font: .systemFont(ofSize: 0.04, weight: .heavy))
        let label = ModelEntity(mesh: text, materials: [material])
        let box = text.bounds
        label.position = [-(box.min.x + box.max.x) / 2, 0, 0]
        let holder = Entity()
        holder.addChild(label)
        holder.position = [0, 0.05, -0.03]
        holder.components.set(BillboardComponent())
        entity.addChild(holder)
        return entity
    }

    // MARK: Walls

    // The walls the game camera paints (RoomWalls), raised from the room's
    // outer floor edge and baked from the background (PictureLayers). One
    // entity per wall, cut out where the painting ends; the Walls switch
    // shows or hides them all.
    private let wallsGroup = Entity()
    private var wallsTexture: TextureResource?
    private var wallGeneration: UInt32 = 0
    private var wallRuns: [WallRun] = []
    private var wallsBuiltFor: UInt32 = .max

    /// The walls' texture: a low-level texture the bake's plate is copied
    /// into. (A drawable queue never handed out a drawable for it: RealityKit
    /// only does once something shows the texture, and nothing could.)
    private var wallsLow: LowLevelTexture?
    private var wallsResource: TextureResource?

    private func copyWallsPlate(_ plate: MTLTexture?) {
        guard let plate else { return }
        if wallsLow == nil {
            let descriptor = LowLevelTexture.Descriptor(
                textureType: .type2D, pixelFormat: .bgra8Unorm_srgb,
                width: plate.width, height: plate.height, depth: 1,
                mipmapLevelCount: 1, textureUsage: [.shaderRead])
            wallsLow = try? LowLevelTexture(descriptor: descriptor)
            wallsResource = wallsLow.flatMap { try? TextureResource(from: $0) }
        }
        guard let wallsLow, let commands = figureCommands?.makeCommandBuffer(),
              let blit = commands.makeBlitCommandEncoder() else { return }
        let target = wallsLow.replace(using: commands)
        blit.copy(from: plate, to: target)
        blit.endEncoding()
        commands.commit()
    }

    private func refreshWalls() {
        wallsGroup.isEnabled = DioramaSettings.shared.walls
        if let taken = PictureLayers.shared.takeWalls(after: wallGeneration) {
            wallGeneration = taken.generation
            wallRuns = taken.walls
            wallsBuiltFor = .max
            copyWallsPlate(taken.plate)
            debugNote("[walls] taken \(taken.walls.count), generation \(taken.generation), room placed \(toTable != nil), texture \(wallsTexture != nil)\n")
        }
        guard let toTable else {
            // No room placed: no walls, not the last room's.
            if !wallsGroup.children.isEmpty { wallsGroup.children.removeAll() }
            wallsBuiltFor = .max
            return
        }
        // Rebuilt with new walls or a new placement of the room.
        guard let wallsTexture = wallsResource, wallsBuiltFor != floorGeneration &+ wallGeneration else { return }
        wallsBuiltFor = floorGeneration &+ wallGeneration
        wallsGroup.children.removeAll()
        let sampler = MTLSamplerDescriptor()
        sampler.minFilter = .nearest
        sampler.magFilter = .nearest
        let parameter = MaterialParameters.Texture(wallsTexture, sampler: .init(sampler))
        var material = UnlitMaterial()
        material.color = .init(texture: parameter)
        // Opaque: cut out by the texture's alpha, every wall vanished
        // (the low-level texture's alpha did not reach the opacity). Above
        // its painting a wall is plain dark for now.
        for (i, run) in wallRuns.enumerated() {
            // Texture coordinates with the origin at the bottom.
            let uv = run.plate.map { SIMD2<Float>($0.x, 1 - $0.y) }
            var descriptor = MeshDescriptor(name: "wall")
            descriptor.positions = MeshBuffers.Positions(run.points.map(toTable))
            descriptor.textureCoordinates = MeshBuffers.TextureCoordinates(uv)
            // Both faces.
            var triangles = run.triangles
            for t in stride(from: 0, to: run.triangles.count - 2, by: 3) {
                triangles += [run.triangles[t], run.triangles[t + 2], run.triangles[t + 1]]
            }
            descriptor.primitives = .triangles(triangles)
            let mesh: MeshResource
            do { mesh = try MeshResource.generate(from: [descriptor]) } catch {
                debugNote("[walls] wall \(i) mesh failed: \(error)\n")
                continue
            }
            let wall = ModelEntity(mesh: mesh, materials: [material])
            wall.name = "wall \(i)"
            wallsGroup.addChild(wall)
            if i == 0 {
                debugNote(String(format: "[walls] built %d, first at table %.2f,%.2f,%.2f to %.2f,%.2f,%.2f\n",
                             wallRuns.count, toTable(run.points[0]).x, toTable(run.points[0]).y, toTable(run.points[0]).z,
                             toTable(run.points[run.points.count - 1]).x, toTable(run.points[run.points.count - 1]).y,
                             toTable(run.points[run.points.count - 1]).z))
            }
        }
    }

    // MARK: Scenery

    // The background's nearer layers (door frames, racks, curtains, a
    // desk) as cards (background_bake.c), each standing at the depth the
    // game sorts it at, facing the game's camera: from the game's angle the
    // room looks as it does on screen, from any other the scenery parts
    // into layers in front of and behind the figures. One entity per card,
    // so a card can be turned off on its own (walls, later).
    private let scenery = Entity()
    private var cardGeneration: UInt32 = 0
    private var cardKey: [Float] = []
    private var cards = [DioramaCard](repeating: DioramaCard(), count: Int(DIORAMA_MAX_CARDS))
    private var cardCount: UInt32 = 0
    private var cardAtlas = [UInt8](repeating: 0, count: Int(DIORAMA_CARD_ATLAS * DIORAMA_CARD_ATLAS) * 4)
    private var cardTexture: TextureResource?
    private var cardBackground = DioramaBackground()
    private var cardBackgroundGeneration: UInt32 = 0
    private var backgroundScratch = [UInt8](repeating: 0, count: Int(DIORAMA_BACKGROUND_MAX * DIORAMA_BACKGROUND_MAX) * 4)

    private func refreshScenery(_ camera: DioramaCamera) {
        guard let toTable else {
            scenery.children.removeAll()
            return
        }
        // The background's origin places the cards' corners.
        _ = diorama_copy_background(&backgroundScratch, &cardBackground, &cardBackgroundGeneration)
        logLoops(camera)
        let changed = diorama_copy_cards(&cardAtlas, &cards, DIORAMA_MAX_CARDS, &cardCount,
                                         &cardGeneration) != 0
        if changed {
            cardTexture = Self.makeCardTexture(cardAtlas)
        }
        // Rebuilt when the cards, the camera (not its scroll) or the room's
        // placement change.
        let key = Self.viewKey(camera) + [Float(cardGeneration), Float(floorGeneration),
                                          cardBackground.originX, cardBackground.originY]
        guard changed || key != cardKey else { return }
        cardKey = key
        scenery.children.removeAll()
        guard let cardTexture, cardBackground.width > 0, camera.projection > 0 else { return }
        let material = Self.cardMaterial(cardTexture)
        for i in 0..<Int(cardCount) {
            let card = cards[i]
            guard card.depth > 1, let mesh = cardMesh(card, camera: camera, toTable: toTable) else { continue }
            let entity = ModelEntity(mesh: mesh, materials: [material])
            entity.name = "card \(card.entry) slot \(card.slot)"
            entity.components.set(ModelSortGroupComponent(group: Overlay.drawOrder,
                                                          order: Overlay.Layer.scenery.rawValue))
            scenery.addChild(entity)
        }
    }

    /// Diagnostic, once per room and background: the floor's boundary
    /// loops, and whether each hole's middle lands on painted background.
    private var loggedLoops: [Float] = []
    private func logLoops(_ camera: DioramaCamera) {
        let key = [Float(floorGeneration), Float(cardBackgroundGeneration)] + Self.viewKey(camera)
        guard key != loggedLoops, cardBackground.width > 0, !triangles.isEmpty else { return }
        loggedLoops = key
        let loops = Self.floorLoops(triangles)
        let r = withUnsafeBytes(of: camera.rotation) { Array($0.bindMemory(to: Float.self)) }
        let t = withUnsafeBytes(of: camera.translation) { Array($0.bindMemory(to: Float.self)) }
        func painted(_ p: SIMD3<Float>) -> String {
            let v = SIMD3(r[0] * p.x + r[1] * p.y + r[2] * p.z + t[0],
                          r[3] * p.x + r[4] * p.y + r[5] * p.z + t[1],
                          r[6] * p.x + r[7] * p.y + r[8] * p.z + t[2])
            guard v.z > 1 else { return "behind" }
            let bx = Int(cardBackground.originX + v.x * camera.projection / v.z)
            let by = Int(cardBackground.originY + v.y * camera.projection / v.z)
            guard bx >= 0, by >= 0, bx < Int(cardBackground.width), by < Int(cardBackground.height) else { return "off" }
            return backgroundScratch[(by * Int(cardBackground.width) + bx) * 4 + 3] > 0 ? "painted" : "clear"
        }
        var line = "[floor] \(triangles.count / 3) triangles, \(loops.count) loops:"
        for (i, loop) in loops.enumerated() {
            let middle = loop.reduce(SIMD3<Float>(), +) / Float(loop.count)
            line += String(format: " %@ %d points area %.0f %@;", i == 0 ? "outer" : "hole",
                           loop.count, abs(Self.area(loop)), painted(middle))
        }
        debugNote(line + "\n")
    }

    /// A card's four corners: its background rectangle pushed out to its
    /// depth through the camera, then onto the table.
    private func cardMesh(_ card: DioramaCard, camera c: DioramaCamera,
                          toTable: (SIMD3<Float>) -> SIMD3<Float>) -> MeshResource? {
        let r = withUnsafeBytes(of: c.rotation) { Array($0.bindMemory(to: Float.self)) }
        let t = withUnsafeBytes(of: c.translation) { Array($0.bindMemory(to: Float.self)) }
        let z = card.depth
        func room(_ bx: Float, _ by: Float) -> SIMD3<Float> {
            let v = SIMD3((bx - cardBackground.originX) * z / c.projection - t[0],
                          (by - cardBackground.originY) * z / c.projection - t[1],
                          z - t[2])
            return SIMD3(r[0] * v.x + r[3] * v.y + r[6] * v.z,
                         r[1] * v.x + r[4] * v.y + r[7] * v.z,
                         r[2] * v.x + r[5] * v.y + r[8] * v.z)
        }
        let x0 = card.x, y0 = card.y, x1 = card.x + card.width, y1 = card.y + card.height
        let corners = [room(x0, y0), room(x1, y0), room(x1, y1), room(x0, y1)].map(toTable)
        let size = Float(DIORAMA_CARD_ATLAS)
        let u0 = card.u / size, u1 = (card.u + card.width) / size
        let v0 = 1 - card.v / size, v1 = 1 - (card.v + card.height) / size
        var descriptor = MeshDescriptor(name: "card")
        descriptor.positions = MeshBuffers.Positions(corners)
        descriptor.textureCoordinates = MeshBuffers.TextureCoordinates([[u0, v0], [u1, v0], [u1, v1], [u0, v1]])
        // Both faces.
        descriptor.primitives = .triangles([0, 1, 2, 0, 2, 3, 0, 2, 1, 0, 3, 2])
        return try? MeshResource.generate(from: [descriptor])
    }

    /// Sharp texels, cut out where the game's texel is clear, writing depth
    /// so cards and figures hide each other in their true order.
    private static func cardMaterial(_ texture: TextureResource) -> UnlitMaterial {
        let sampler = MTLSamplerDescriptor()
        sampler.minFilter = .nearest
        sampler.magFilter = .nearest
        sampler.sAddressMode = .clampToEdge
        sampler.tAddressMode = .clampToEdge
        let parameter = MaterialParameters.Texture(texture, sampler: .init(sampler))
        var material = UnlitMaterial()
        material.color = .init(texture: parameter)
        material.blending = .transparent(opacity: .init(scale: 1, texture: parameter))
        material.opacityThreshold = 0.5
        material.writesDepth = true
        return material
    }

    private static func makeCardTexture(_ rgba: [UInt8]) -> TextureResource? {
        let size = Int(DIORAMA_CARD_ATLAS)
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: size * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent)
        else { return nil }
        return try? TextureResource(image: image, options: .init(semantic: .color))
    }

    // MARK: Figures

    // The figures wear their own textures: the game's model textures,
    // decoded from video memory into an atlas (figure_atlas.c), so every
    // side of Aya is Aya and nothing of the room shows through her. The
    // shape is a low-level mesh rewritten each game frame; the atlas
    // changes only when the game's textures do.
    private static let figureCapacity = Int(DIORAMA_MAX_FIGURE_TRIANGLES) * 3
    private static let atlasWidth = Int(DIORAMA_ATLAS_WIDTH), atlasHeight = Int(DIORAMA_ATLAS_HEIGHT)
    private let metal = MTLCreateSystemDefaultDevice()
    private lazy var figureCommands = metal?.makeCommandQueue()
    private var figureMesh: LowLevelMesh?
    private var atlas: LowLevelTexture?
    private var atlasGeneration: UInt32 = 0
    private var atlasBytes = [UInt8](repeating: 0, count: Int(DIORAMA_ATLAS_WIDTH * DIORAMA_ATLAS_HEIGHT) * 4)
    /// The atlas's alpha in every channel, for the see-through shapes of
    /// the overlay (Overlay.flatMaterial).
    private var mask: LowLevelTexture?
    private var maskBytes = [UInt8](repeating: 0, count: Int(DIORAMA_ATLAS_WIDTH * DIORAMA_ATLAS_HEIGHT) * 4)
    private var maskTexture: TextureResource?
    private var figureData = [Float](repeating: 0, count: Int(DIORAMA_MAX_FIGURE_TRIANGLES) * 3 * Int(DIORAMA_FIGURE_STRIDE))
    private var figureFrame: UInt32 = 0
    private var figureLight: Float = -1

    private func makeFigureResources() -> Bool {
        if figureMesh != nil, atlas != nil { return true }
        var mesh = LowLevelMesh.Descriptor()
        mesh.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: 0),
            .init(semantic: .uv0, format: .float2, offset: 12),
        ]
        mesh.vertexLayouts = [.init(bufferIndex: 0, bufferStride: 20)]
        mesh.vertexCapacity = Self.figureCapacity
        mesh.indexCapacity = Self.figureCapacity * 2
        mesh.indexType = .uint32
        let picture = LowLevelTexture.Descriptor(
            textureType: .type2D, pixelFormat: .rgba8Unorm_srgb,
            width: Self.atlasWidth, height: Self.atlasHeight, depth: 1,
            mipmapLevelCount: 1, textureUsage: [.shaderRead])
        var cover = picture
        cover.pixelFormat = .rgba8Unorm
        guard let lowMesh = try? LowLevelMesh(descriptor: mesh),
              let lowAtlas = try? LowLevelTexture(descriptor: picture),
              let lowMask = try? LowLevelTexture(descriptor: cover),
              let resource = try? MeshResource(from: lowMesh),
              let texture = try? TextureResource(from: lowAtlas),
              let maskResource = try? TextureResource(from: lowMask) else { return false }
        mask = lowMask
        maskTexture = maskResource
        figures.model = ModelComponent(mesh: resource, materials: figureMaterials(texture, light: 1))
        figureMesh = lowMesh
        atlas = lowAtlas
        atlasTexture = texture
        return true
    }
    private var atlasTexture: TextureResource?

    /// Texels as the PlayStation shows them: sharp, tinted by the light the
    /// game put on the models, so Aya is as bright as she is on the screen.
    ///
    /// Solid triangles draw opaque. The ones that cover the game's clear
    /// texels are cut out, which puts them in RealityKit's transparent pass,
    /// and that pass does not write depth: a figure drawn whole in it shows
    /// its far side through its near side (a leg through a dress). So only
    /// the few cut out triangles (hair edges) go there, drawn after the
    /// solid ones they are tested against.
    private static func figureMaterial(_ texture: TextureResource, light: Float, cutout: Bool) -> UnlitMaterial {
        let sampler = MTLSamplerDescriptor()
        sampler.minFilter = .nearest
        sampler.magFilter = .nearest
        sampler.sAddressMode = .clampToEdge
        sampler.tAddressMode = .clampToEdge
        let parameter = MaterialParameters.Texture(texture, sampler: .init(sampler))
        var material = UnlitMaterial()
        let k = CGFloat(min(max(light, 0.2), 1))
        material.color = .init(tint: .init(white: k, alpha: 1), texture: parameter)
        if cutout {
            material.blending = .transparent(opacity: .init(scale: 1, texture: parameter))
            material.opacityThreshold = 0.5
        }
        return material
    }

    /// Spells, sparks and glows. The game adds most of them onto the
    /// picture (black adds nothing); RealityKit has no additive blend, so
    /// they draw see-through with the atlas as their opacity, which clears
    /// their dark texels and keeps the bright ones. Full light: an effect
    /// is its own light.
    private static func effectMaterial(_ texture: TextureResource) -> UnlitMaterial {
        let sampler = MTLSamplerDescriptor()
        sampler.minFilter = .linear
        sampler.magFilter = .linear
        sampler.sAddressMode = .clampToEdge
        sampler.tAddressMode = .clampToEdge
        let parameter = MaterialParameters.Texture(texture, sampler: .init(sampler))
        var material = UnlitMaterial()
        material.color = .init(tint: .white, texture: parameter)
        material.blending = .transparent(opacity: .init(scale: 1, texture: parameter))
        material.writesDepth = false
        return material
    }

    /// One material per DIORAMA_FIGURE_* kind, in its order.
    private func figureMaterials(_ atlas: TextureResource, light: Float) -> [any RealityKit.Material] {
        var picture = UnlitMaterial()
        if let livePicture {
            picture.color = .init(texture: .init(livePicture))
        }
        return [Self.figureMaterial(atlas, light: light, cutout: false),
                Self.figureMaterial(atlas, light: light, cutout: true),
                picture,
                Self.effectMaterial(atlas)]
    }

    /// The atlas and its mask, uploaded when the game's textures changed.
    private func refreshAtlas() {
        guard makeFigureResources(), let atlas, let mask, let metal,
              diorama_copy_atlas(&atlasBytes, &maskBytes, &atlasGeneration) != 0,
              let commands = figureCommands?.makeCommandBuffer(),
              let blit = commands.makeBlitCommandEncoder() else { return }
        for (bytes, texture) in [(atlasBytes, atlas), (maskBytes, mask)] {
            guard let staging = bytes.withUnsafeBytes({ metal.makeBuffer(bytes: $0.baseAddress!, length: $0.count) })
            else { continue }
            blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: Self.atlasWidth * 4,
                      sourceBytesPerImage: bytes.count,
                      sourceSize: MTLSize(width: Self.atlasWidth, height: Self.atlasHeight, depth: 1),
                      to: texture.replace(using: commands), destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin())
        }
        blit.endEncoding()
        commands.commit()
    }

    private func refreshFigures(_ camera: DioramaCamera) {
        guard let toTable, makeFigureResources(), let figureMesh else { return }
        var frame: UInt32 = 0
        var light: Float = 1
        let count = min(Int(diorama_copy_figures(&figureData, UInt32(DIORAMA_MAX_FIGURE_TRIANGLES),
                                                 &frame, &light)), Self.figureCapacity / 3)
        guard frame != figureFrame else { return }
        figureFrame = frame

        if abs(light - figureLight) > 0.03, let atlasTexture {
            figureLight = light
            figures.model?.materials = figureMaterials(atlasTexture, light: light)
        }

        let data = figureData
        let stride = Int(DIORAMA_FIGURE_STRIDE)
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        var kinds = [Int](repeating: 0, count: count)
        figureMesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            let out = raw.bindMemory(to: Float.self)
            for i in 0..<count * 3 {
                let o = i * stride
                let p = toTable(SIMD3(data[o], data[o + 1], data[o + 2]))
                lo = simd_min(lo, p)
                hi = simd_max(hi, p)
                out[i * 5 + 0] = p.x
                out[i * 5 + 1] = p.y
                out[i * 5 + 2] = p.z
                let kind = Int(data[o + 7])
                kinds[i / 3] = kind
                if kind == Int(DIORAMA_FIGURE_PICTURE) {
                    let uv = Diorama.pictureUV(data[o + 5], data[o + 6], camera)
                    out[i * 5 + 3] = uv.x
                    out[i * 5 + 4] = uv.y
                } else {
                    out[i * 5 + 3] = data[o + 3]
                    out[i * 5 + 4] = 1 - data[o + 4]
                }
            }
        }
        // Grouped by kind (solid, cut out, picture, effect), one part each;
        // both faces of each triangle (the game's winding is not kept).
        let kindCount = 4
        var partStart = [Int](repeating: 0, count: kindCount + 1)
        figureMesh.withUnsafeMutableIndices { raw in
            let out = raw.bindMemory(to: UInt32.self)
            var w = 0
            for kind in 0..<kindCount {
                partStart[kind] = w
                for t in 0..<count where kinds[t] == kind {
                    let b = UInt32(t * 3)
                    out[w + 0] = b
                    out[w + 1] = b + 1
                    out[w + 2] = b + 2
                    out[w + 3] = b
                    out[w + 4] = b + 2
                    out[w + 5] = b + 1
                    w += 6
                }
            }
            partStart[kindCount] = w
        }
        let bounds = count > 0 ? BoundingBox(min: lo, max: hi) : BoundingBox()
        // indexOffset is in bytes.
        figureMesh.parts.replaceAll((0..<kindCount).map { kind in
            LowLevelMesh.Part(indexOffset: partStart[kind] * MemoryLayout<UInt32>.stride,
                              indexCount: partStart[kind + 1] - partStart[kind],
                              topology: .triangle, materialIndex: kind, bounds: bounds)
        })
    }

    /// A point of the game's screen to texture coordinates, through the
    /// mapping the renderer drew the picture with this frame (the widescreen
    /// view included).
    nonisolated static func pictureUV(_ sx: Float, _ sy: Float, _ c: DioramaCamera) -> SIMD2<Float> {
        let x = c.mapX + sx * c.scaleX
        let y = c.mapY + sy * c.scaleY
        return [x / Float(DIORAMA_FRAME_WIDTH), 1 - y / Float(DIORAMA_FRAME_HEIGHT)]
    }

    // MARK: Building the floor

    /// Room point to the projected picture's texture coordinates, or nil
    /// behind the camera.
    nonisolated static func project(_ p: SIMD3<Float>, _ c: DioramaCamera) -> SIMD2<Float>? {
        let r = withUnsafeBytes(of: c.rotation) { Array($0.bindMemory(to: Float.self)) }
        let t = withUnsafeBytes(of: c.translation) { Array($0.bindMemory(to: Float.self)) }
        let vx = r[0] * p.x + r[1] * p.y + r[2] * p.z + t[0]
        let vy = r[3] * p.x + r[4] * p.y + r[5] * p.z + t[1]
        let vz = r[6] * p.x + r[7] * p.y + r[8] * p.z + t[2]
        guard vz > 1 else { return nil }
        return pictureUV(c.offsetX + vx * c.projection / vz, c.offsetY + vy * c.projection / vz, c)
    }

    /// The floor's corner (x, z) and extent in room units: the room-space
    /// plate covers this square, here and in PictureLayers.
    nonisolated static func floorLoops(_ corners: [SIMD3<Float>]) -> [[SIMD3<Float>]] {
        FloorShape.loops(corners)
    }

    nonisolated static func area(_ loop: [SIMD3<Float>]) -> Float { FloorShape.area(loop) }

    nonisolated static func floorFrame(_ corners: [SIMD3<Float>]) -> SIMD3<Float> {
        guard var lo = corners.first else { return [0, 0, 1] }
        var hi = lo
        for p in corners { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        return [lo.x, lo.z, max(hi.x - lo.x, hi.z - lo.z, 1)]
    }

    /// Game space (+Y down, units) to the table: Y up, metres, the part of
    /// the room the camera shows as the room is entered centred on the
    /// root and fitted to `span`, its lowest floor at zero. Fixed for the
    /// room; the rest of the floor extends past it.
    private static func placement(for all: [SIMD3<Float>], camera: DioramaCamera)
        -> (SIMD3<Float>) -> SIMD3<Float>
    {
        let seen = all.filter { project($0, camera).map(covered) ?? false }
        let points = seen.count >= 3 ? seen : all
        var lo = points[0], hi = points[0]
        for p in points { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        let scale = span / max(hi.x - lo.x, hi.z - lo.z, 1)
        let centre = (lo + hi) / 2
        let lowest = all.map(\.y).max() ?? hi.y // +Y is down: the largest y is the lowest floor
        // A half turn about X: (x, y, z) to (x, -y, -z) keeps handedness.
        return { p in
            SIMD3((p.x - centre.x) * scale, (lowest - p.y) * scale, -(p.z - centre.z) * scale)
        }
    }

    nonisolated static func covered(_ uv: SIMD2<Float>) -> Bool {
        let lo = uv.x >= 0 && uv.y >= 0
        let hi = uv.x <= 1 && uv.y <= 1
        return lo && hi
    }

    /// The whole floor, textured with the room-space plate: (x, z) over the
    /// floor's frame, the same mapping PictureLayers draws it with.
    private static func floorMesh(_ walkable: [SIMD3<Float>], _ camera: DioramaCamera)
        -> (mesh: MeshResource, toTable: (SIMD3<Float>) -> SIMD3<Float>)?
    {
        // Placed by the walkable floor; drawn with its holes filled.
        let toTable = placement(for: walkable, camera: camera)
        let corners = FloorShape.filled(walkable)
        let frame = floorFrame(corners)
        let uvs = corners.map { p in
            SIMD2((p.x - frame.x) / frame.z, 1 - (p.z - frame.y) / frame.z)
        }
        // Both faces: the game's winding is not known to face up.
        var indices: [UInt32] = []
        for i in stride(from: 0, to: corners.count - 2, by: 3) {
            let b = UInt32(i)
            indices += [b, b + 1, b + 2, b, b + 2, b + 1]
        }
        var descriptor = MeshDescriptor(name: "floor")
        descriptor.positions = MeshBuffers.Positions(corners.map(toTable))
        descriptor.textureCoordinates = MeshBuffers.TextureCoordinates(uvs)
        descriptor.primitives = .triangles(indices)
        guard let mesh = try? MeshResource.generate(from: [descriptor]) else { return nil }
        return (mesh, toTable)
    }
}
