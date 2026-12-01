// What the game draws over the room, in the diorama, as its own shapes.
//
// Three things, each where it belongs:
//
// - The range dome the game draws around Aya while she aims: its edges, in
//   the room, whole (the game draws only the side its camera sees).
// - The target marker and what hangs from it (the pointer, the leader line,
//   the box of bullets and target): a card at the enemy, facing whoever
//   looks at it.
// - Everything else the game draws flat (dialogue, menus, the inventory,
//   the gauge): a sheet over the room with nothing on it but those shapes.
//
// Nothing here is a copy of the picture. The flat shapes are the game's own
// triangles (psyz patch 0006), wearing the game's textures from the same
// atlas as the figures, so between them the room shows through.

import DioramaBridge
import Foundation
import Metal
import RealityKit

/// A mesh rewritten each game frame: corners of a position and a texture
/// coordinate, three to a triangle, in one part per material.
@MainActor
final class LiveMesh {
    let resource: MeshResource
    private let low: LowLevelMesh
    private let capacity: Int

    init?(triangles: Int) {
        var descriptor = LowLevelMesh.Descriptor()
        descriptor.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: 0),
            .init(semantic: .uv0, format: .float2, offset: 12),
        ]
        descriptor.vertexLayouts = [.init(bufferIndex: 0, bufferStride: 20)]
        descriptor.vertexCapacity = triangles * 3
        descriptor.indexCapacity = triangles * 3
        descriptor.indexType = .uint32
        guard let low = try? LowLevelMesh(descriptor: descriptor),
              let resource = try? MeshResource(from: low) else { return nil }
        self.low = low
        self.resource = resource
        capacity = triangles
    }

    /// `corners` holds five floats a corner (x, y, z, u, v), the triangles
    /// of each part together and the parts in order; `parts` is how many
    /// triangles each has. Within a part they are drawn in the order given.
    func write(_ corners: [Float], parts: [Int]) {
        let count = min(corners.count / 15, capacity)
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        low.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            let out = raw.bindMemory(to: Float.self)
            for i in 0..<count * 15 { out[i] = corners[i] }
        }
        for i in 0..<count * 3 {
            let p = SIMD3(corners[i * 5], corners[i * 5 + 1], corners[i * 5 + 2])
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        low.withUnsafeMutableIndices { raw in
            let out = raw.bindMemory(to: UInt32.self)
            for i in 0..<count * 3 { out[i] = UInt32(i) }
        }
        let bounds = count > 0 ? BoundingBox(min: lo, max: hi) : BoundingBox()
        var start = 0
        var list: [LowLevelMesh.Part] = []
        for (material, triangles) in parts.enumerated() {
            let n = max(min(triangles, count - start), 0)
            // indexOffset is in bytes.
            list.append(LowLevelMesh.Part(indexOffset: start * 3 * MemoryLayout<UInt32>.stride, indexCount: n * 3,
                                          topology: .triangle, materialIndex: material, bounds: bounds))
            start += n
        }
        low.parts.replaceAll(list)
    }
}

@MainActor
final class Overlay {
    /// The dome's edges. A child of the diorama: table space.
    let wires = ModelEntity()
    /// The target marker and its box. A child of the diorama, at the enemy.
    let tag = ModelEntity()
    /// The flat sheet. In the scene, not the diorama: it faces the player
    /// however the room is turned.
    let sheet = ModelEntity()

    /// Metres per screen pixel on the sheet: the game's 320 across is 50 cm.
    private static let sheetScale: Float = 0.5 / 320
    /// Half the thickness of a dome edge on the table, metres.
    private static let wireHalf: Float = 0.0006
    /// How far the target's card stands off the enemy toward the viewer,
    /// metres, so the enemy's own shape does not cut through it.
    private static let tagStandOff: Float = 0.03

    private var wireMesh: LiveMesh?
    private var tagMesh: LiveMesh?
    private var sheetMesh: LiveMesh?
    private var textured = false

    private var screenData = [Float](repeating: 0, count: Int(DIORAMA_MAX_SCREEN_TRIANGLES) * 3 * Int(DIORAMA_SCREEN_STRIDE))
    private var wireData = [Float](repeating: 0, count: Int(DIORAMA_MAX_WIRE_SEGMENTS) * Int(DIORAMA_WIRE_STRIDE))
    private var screenFrame: UInt32 = .max
    private var wireFrame: UInt32 = .max
    private var logged = 0
    private var said = 0
    private var sheetAnnounced = false

    /// The order the see-through parts of the diorama are drawn in. The
    /// flat shapes read no depth, so whatever is drawn after them covers
    /// them: left to the renderer's own sorting (by distance, which
    /// changes as the figures move), the card blinked. Scenery cards
    /// first, then the figures and their effects, then the target's card,
    /// then the sheet.
    static let drawOrder = ModelSortGroup(depthPass: nil)
    enum Layer: Int32 {
        case scenery, figures, tag, sheet
    }

    init() {
        wires.name = "range dome"
        tag.name = "target"
        sheet.name = "screen layers"
        tag.components.set(BillboardComponent())
        tag.components.set(ModelSortGroupComponent(group: Self.drawOrder, order: Layer.tag.rawValue))
        sheet.components.set(ModelSortGroupComponent(group: Self.drawOrder, order: Layer.sheet.rawValue))
        for entity in [wires, tag, sheet] { entity.isEnabled = false }
    }

    /// The flat shapes' look: the atlas's colours, see-through where `mask`
    /// says (the atlas's alpha in every channel, so it reads the same
    /// whichever channel the opacity is taken from), drawn in order with no
    /// depth of their own, visible from both sides. They do not read depth
    /// either: the game draws them over everything, and here a wall
    /// between the viewer and an enemy cut the enemy's card in half.
    private static func flatMaterial(_ atlas: TextureResource, mask: TextureResource) -> UnlitMaterial {
        let sampler = MTLSamplerDescriptor()
        sampler.minFilter = .nearest
        sampler.magFilter = .nearest
        sampler.sAddressMode = .clampToEdge
        sampler.tAddressMode = .clampToEdge
        var material = UnlitMaterial()
        material.color = .init(tint: .white, texture: .init(atlas, sampler: .init(sampler)))
        material.blending = .transparent(opacity: .init(scale: 1, texture: .init(mask, sampler: .init(sampler))))
        material.writesDepth = false
        material.readsDepth = false
        material.faceCulling = .none
        return material
    }

    private static func lineMaterial(_ colour: UnlitMaterial.BaseColor) -> UnlitMaterial {
        var material = UnlitMaterial()
        material.color = colour
        material.faceCulling = .none
        return material
    }

    /// Every scene update. `toTable` is nil while no room is placed: the
    /// sheet still shows (a menu needs no room), the rest waits.
    func refresh(toTable: ((SIMD3<Float>) -> SIMD3<Float>)?, atlas: TextureResource?, mask: TextureResource?) {
        if !textured, let atlas, let mask,
           let tagMesh = LiveMesh(triangles: Int(DIORAMA_MAX_SCREEN_TRIANGLES)),
           let sheetMesh = LiveMesh(triangles: Int(DIORAMA_MAX_SCREEN_TRIANGLES)),
           let wireMesh = LiveMesh(triangles: Int(DIORAMA_MAX_WIRE_SEGMENTS) * 4) {
            textured = true
            self.tagMesh = tagMesh
            self.sheetMesh = sheetMesh
            self.wireMesh = wireMesh
            let flat = Self.flatMaterial(atlas, mask: mask)
            tag.model = ModelComponent(mesh: tagMesh.resource, materials: [flat])
            sheet.model = ModelComponent(mesh: sheetMesh.resource, materials: [flat])
            wires.model = ModelComponent(mesh: wireMesh.resource, materials: [
                Self.lineMaterial(.init(tint: .init(red: 0, green: 1, blue: 0.1, alpha: 1))),
                Self.lineMaterial(.init(tint: .init(red: 0, green: 1, blue: 1, alpha: 1))),
            ])
        }
        guard textured else { return }
        refreshWires(toTable)
        refreshFlat(toTable)
    }

    private func refreshWires(_ toTable: ((SIMD3<Float>) -> SIMD3<Float>)?) {
        var frame: UInt32 = 0
        let count = Int(diorama_copy_wires(&wireData, UInt32(DIORAMA_MAX_WIRE_SEGMENTS), &frame))
        guard let toTable, count > 0 else {
            if wires.isEnabled { wires.isEnabled = false }
            return
        }
        if !wires.isEnabled { wires.isEnabled = true }
        guard frame != wireFrame else { return }
        wireFrame = frame
        // Each edge is two thin ribbons crossed, so it has width from every
        // side. Green above the floor first, then the floor's cyan.
        var corners: [Float] = []
        corners.reserveCapacity(count * 4 * 15)
        var parts = [0, 0]
        let stride = Int(DIORAMA_WIRE_STRIDE)
        for kind in 0..<2 {
            for i in 0..<count where Int(wireData[i * stride + 6]) == kind {
                let o = i * stride
                let a = toTable(SIMD3(wireData[o], wireData[o + 1], wireData[o + 2]))
                let b = toTable(SIMD3(wireData[o + 3], wireData[o + 4], wireData[o + 5]))
                let along = b - a
                guard simd_length(along) > 1e-5 else { continue }
                let d = simd_normalize(along)
                let across: SIMD3<Float> = abs(d.y) < 0.9 ? [0, 1, 0] : [1, 0, 0]
                let side = simd_normalize(simd_cross(d, across)) * Self.wireHalf
                let up = simd_normalize(simd_cross(d, side)) * Self.wireHalf
                for offset in [side, up] {
                    for p in [a - offset, b - offset, b + offset, a - offset, b + offset, a + offset] {
                        corners.append(contentsOf: [p.x, p.y, p.z, 0, 0])
                    }
                    parts[kind] += 2
                }
            }
        }
        wireMesh?.write(corners, parts: parts)
    }

    private func refreshFlat(_ toTable: ((SIMD3<Float>) -> SIMD3<Float>)?) {
        var frame: UInt32 = 0
        var anchor: [Float] = [0, 0, 0, 0]
        var anchored: Int32 = 0
        let count = Int(diorama_copy_screen(&screenData, UInt32(DIORAMA_MAX_SCREEN_TRIANGLES), &anchor, &anchored, &frame))
        guard frame != screenFrame else { return }
        screenFrame = frame

        // The target's card: its pixels as wide as they are at the enemy.
        var scale: Float = 0
        if anchored != 0, let toTable {
            let room = SIMD3(anchor[0], anchor[1], anchor[2])
            let at = toTable(room)
            scale = simd_length(toTable(room + [anchor[3], 0, 0]) - at)
            tag.position = at
        }
        var onTag: [Float] = [], onSheet: [Float] = []
        let stride = Int(DIORAMA_SCREEN_STRIDE)
        for t in 0..<count {
            let hung = screenData[t * 3 * stride + 4] != 0
            // A triangle that hangs from a target with no place in the room
            // (no room on the table yet) is left out.
            if hung && scale <= 0 { continue }
            for k in 0..<3 {
                let o = (t * 3 + k) * stride
                let x = screenData[o], y = screenData[o + 1]
                let u = screenData[o + 2], v = 1 - screenData[o + 3]
                if hung {
                    onTag.append(contentsOf: [x * scale, -y * scale, Self.tagStandOff, u, v])
                } else {
                    onSheet.append(contentsOf: [(x - 160) * Self.sheetScale, (240 - y) * Self.sheetScale, 0, u, v])
                }
            }
        }
        tagMesh?.write(onTag, parts: [onTag.count / 15])
        sheetMesh?.write(onSheet, parts: [onSheet.count / 15])
        if tag.isEnabled != !onTag.isEmpty {
            tag.isEnabled = !onTag.isEmpty
            if said < 60 {
                said += 1
                debugNote("[overlay] target card \(tag.isEnabled ? "shown" : "hidden") at capture \(frame), \(onTag.count / 15) triangles\n")
            }
        }
        if sheet.isEnabled != !onSheet.isEmpty { sheet.isEnabled = !onSheet.isEmpty }
        if logged < 6, count > 0 {
            logged += 1
            debugNote("[overlay] sheet \(onSheet.count / 15) triangles, target card \(onTag.count / 15), scale \(scale) m per pixel\n")
        }
    }

    /// Every scene update: the sheet stands a fixed step in front of the
    /// diorama's origin, facing the player, its foot on the table, so
    /// dialogue (the foot of the game's screen) reads low across the room.
    /// It is drawn over the room (flatMaterial), so it may stand in one.
    /// Over the room's top it stood between the player and the mounted
    /// screen, and a menu on it read as a double image of the screen's.
    /// Past the floor's furthest reach toward the player it left the view:
    /// a corridor's floor runs on, unseen and black, to the player's lap,
    /// and every menu went there with it.
    func followSheet(diorama: Entity) {
        guard sheet.isEnabled else {
            sheetAnnounced = false
            return
        }
        let frame = Placement.facingStart(diorama.position)
        var position = diorama.position + frame.act([0, 0, Diorama.span / 2 + 0.04])
        position.y = diorama.position.y + 0.01
        sheet.position = position
        sheet.orientation = Placement.facingStart(position)
        if !sheetAnnounced, said < 60 {
            sheetAnnounced = true
            said += 1
            debugNote("[overlay] sheet shown at \(position), the diorama at \(diorama.position)\n")
        }
    }
}
