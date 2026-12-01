// The game's picture split for the diorama, on the game thread, once per
// frame:
//
// - the floor gets a clean plate in room space: a texture laid over the
//   room's floor, where each floor point keeps the colour the picture last
//   showed there with no model in front of it. Each frame projects every
//   floor point into the picture through the frame's camera, so a camera
//   that scrolls fills in more of the floor instead of sliding it. A point
//   only ever seen under a model keeps the picture's colour there until it
//   is seen clean. A new room starts the plate empty.

import DioramaBridge
import Foundation
import Metal
import RealityKit

final class PictureLayers: @unchecked Sendable {
    static let shared = PictureLayers()

    private let lock = NSLock()
    private let device = MTLCreateSystemDefaultDevice()
    private lazy var commandQueue = device?.makeCommandQueue()
    private lazy var pipelines = makePipelines()
    private var plate: MTLTexture?
    private var mask: MTLTexture?
    private var plateGeneration: UInt32 = 0
    private var floorVertices: MTLBuffer?
    private var floorVertexCount = 0
    private var floorFrame = SIMD3<Float>(0, 0, 1)
    private var floorBuffer = [Float](repeating: 0, count: Int(DIORAMA_MAX_FLOOR_TRIANGLES) * 9)
    private var floorQueue: TextureResource.DrawableQueue?
    private var wallsQueue: TextureResource.DrawableQueue?
    private var wallsPlate: MTLTexture?
    private var wallVertices: MTLBuffer?
    private var wallVertexCount = 0
    private var wallRuns: [WallRun] = []
    private var wallGeneration: UInt32 = 0
    private var walkable: [SIMD3<Float>] = []
    private var wholeFloor: [SIMD3<Float>] = []
    private var wallsBaked = false
    private var pendingRuns: [WallRun]?
    private var publishedWallsPlate: MTLTexture?
    private var bakedRoom: UInt32 = .max
    private var coverageProbe: MTLBuffer?
    private static let probeSize = 64

    /// Measurement: painted fraction of each plate, from a 64 row sample.
    private func logCoverage(_ buffer: MTLBuffer) {
        let bytes = buffer.contents().bindMemory(to: UInt8.self, capacity: Self.probeSize * Self.probeSize * 8)
        var painted = [0, 0]
        for plate in 0..<2 {
            for i in 0..<(Self.probeSize * Self.probeSize) where bytes[(plate * Self.probeSize * Self.probeSize + i) * 4 + 3] > 0 {
                painted[plate] += 1
            }
        }
        let total = Double(Self.probeSize * Self.probeSize)
        debugNote(String(format: "[bake] painted: floor %.0f%%, walls %.0f%% (left strip sample)\n",
                     Double(painted[0]) / total * 100, Double(painted[1]) / total * 100))
    }
    private var figureQueue: TextureResource.DrawableQueue?

    private var lastFigureFrame: UInt32 = 0
    private var buffer = [Float](repeating: 0, count: Int(DIORAMA_MAX_FIGURE_TRIANGLES) * 3 * Int(DIORAMA_FIGURE_STRIDE))

    // MARK: Main thread

    /// The floor's and the figures' textures, made with the space.
    @MainActor
    func makeTextures() -> (floor: TextureResource, walls: TextureResource, figures: TextureResource)? {
        guard let floor = Self.makeQueue(size: Self.plateSize, size: Self.plateSize),
              let walls = Self.makeQueue(size: Self.plateSize, size: Self.plateSize),
              let figures = Self.makeQueue(size: Int(DIORAMA_FRAME_WIDTH), size: Int(DIORAMA_FRAME_HEIGHT))
        else { return nil }
        lock.withLock {
            floorQueue = floor.queue
            wallsQueue = walls.queue
            figureQueue = figures.queue
        }
        return (floor.texture, walls.texture, figures.texture)
    }

    /// The walls baked last, with a generation that changes when they do.
    /// With the plate they were baked into, finished (process waits for
    /// its command buffer), to copy into the diorama's texture.
    func takeWalls(after generation: UInt32) -> (walls: [WallRun], generation: UInt32, plate: MTLTexture?)? {
        lock.withLock {
            wallGeneration == generation ? nil : (wallRuns, wallGeneration, publishedWallsPlate)
        }
    }

    // MARK: Game thread

    /// The room-space plate's side, in texels.
    static let plateSize = 2048

    /// From the frame sink, after the room snapshot of the same frame.
    func process(_ source: MTLTexture) {
        guard let commandQueue, let pipelines,
              let commands = commandQueue.makeCommandBuffer() else { return }
        ensureTargets(like: source)
        guard let plate, let mask else { return }

        var camera = DioramaCamera()
        let haveCamera = diorama_copy_camera(&camera) != 0
        var frame: UInt32 = 0
        let count = Int(diorama_copy_figures(&buffer, UInt32(DIORAMA_MAX_FIGURE_TRIANGLES), &frame, nil))

        var generation: UInt32 = 0
        let floorCount = Int(diorama_copy_floor(&floorBuffer, UInt32(DIORAMA_MAX_FLOOR_TRIANGLES), &generation))
        let newRoom = generation != plateGeneration
        if newRoom {
            plateGeneration = generation
            walkable = (0..<floorCount * 3).map {
                SIMD3(floorBuffer[$0 * 3], floorBuffer[$0 * 3 + 1], floorBuffer[$0 * 3 + 2])
            }
            // The whole floor, where the game has closed part of it off:
            // the walls are laid out on it (RoomWalls.layout).
            let wholeCount = Int(diorama_copy_floor_whole(&floorBuffer, UInt32(DIORAMA_MAX_FLOOR_TRIANGLES)))
            wholeFloor = wholeCount == floorCount ? [] : (0..<wholeCount * 3).map {
                SIMD3(floorBuffer[$0 * 3], floorBuffer[$0 * 3 + 1], floorBuffer[$0 * 3 + 2])
            }
            // A new room has no walls until its background is baked.
            wallsBaked = false
            lock.withLock {
                wallRuns = []
                wallGeneration &+= 1
            }
            // The same filled floor the diorama draws (FloorShape).
            let corners = FloorShape.filled(walkable)
            // Measurement: the room's outer edge, to check the walls' rule
            // for dents against real rooms.
            if let outer = FloorShape.loops(walkable).first {
                let points = outer.map { "\(Int($0.x)),\(Int($0.z))" }.joined(separator: " ")
                debugNote("[floor] outline \(outer.count): \(points)\n")
            }
            filledFloor = corners
            floorFrame = Diorama.floorFrame(corners)
            floorVertexCount = corners.count
            let flat = corners.flatMap { [$0.x, $0.y, $0.z] }
            floorVertices = corners.isEmpty
                ? nil
                : source.device.makeBuffer(bytes: flat, length: flat.count * MemoryLayout<Float>.size)
        }
        // Only a real game frame writes the plate. PsyZ shows a blended
        // frame between two real ones, with the room's scroll moved half a
        // step; written through the real frame's camera, it lands half a
        // step off and the next real frame puts it back, so the floor
        // shimmers while the room scrolls. Blended frames bring no models.
        let fresh = frame != lastFigureFrame
        lastFigureFrame = frame
        if haveCamera, newRoom || fresh, floorVertexCount > 0 {
            checks += 1
            if checks % 300 == 1 { logProjection(camera) }
        }
        // The floor is baked from the room's background, composed whole
        // from its tiles: once per background and camera, complete from
        // the first frame, never sampling the moving picture. Until a
        // background is composed, the picture fills it in as before.
        if diorama_copy_background(&backgroundBytes, &background, &backgroundGeneration) != 0 {
            uploadBackground(device: source.device)
        }
        if newRoom { framesInRoom = 0 } else if fresh { framesInRoom += 1 }
        if haveCamera, background.width > 0, background.viewProjection > 0, let backgroundTexture {
            // The bake's camera is the one in the picture's own view
            // record, never the live one. The live camera (paired with the
            // last models drawn) changes a frame or more after the picture
            // does, and a bake of the new picture through the old camera
            // paints the room wrong; under "best detail keeps" that wrong
            // painting then stays wherever it happened to score higher.
            var view = camera
            view.rotation = background.viewRotation
            view.translation = background.viewTranslation
            view.projection = background.viewProjection
            noteCameraAgreement(live: camera, record: view, fresh: fresh)
            let key = Self.bakeKey(view, background: background)
            if newRoom || key != bakedKey {
                bakedKey = key
                // A room's other views add to its floor; only a new room
                // starts it empty (a close-up that shows no floor must not
                // wipe what the wide view painted). A room's first second
                // is provisional: the floor can arrive a frame before the
                // room's picture, and what the old picture painted must
                // not stay.
                let clear = bakedRoom != plateGeneration || framesInRoom < 30
                bakedRoom = plateGeneration
                encodeBake(backgroundTexture, camera: view, commands: commands, plate: plate,
                           pipelines: pipelines, clear: clear)
                // No fill: copying the nearest painted floor into unseen
                // floor streaked long rooms. Unseen floor stays dark.
                encodeWalls(backgroundTexture, camera: view, commands: commands, pipelines: pipelines,
                            restart: clear)
            }
        } else if haveCamera, newRoom || fresh {
            encodePlate(source, count: count, camera: camera, clear: newRoom, commands: commands,
                        plate: plate, mask: mask, pipelines: pipelines)
        }

        let floorDrawable = lock.withLock({ floorQueue }).flatMap { try? $0.nextDrawable() }
        if let floorDrawable,
           let target = floorDrawable.texture.makeTextureView(pixelFormat: .bgra8Unorm),
           let blit = commands.makeBlitCommandEncoder() {
            Self.copy(plate, to: target, with: blit)
            blit.endEncoding()
        }

        commands.commit()
        commands.waitUntilCompleted()
        floorDrawable?.present()
        if let probe = coverageProbe {
            coverageProbe = nil
            logCoverage(probe)
        }
        // Walls go out once their bake has finished on the GPU.
        if let runs = pendingRuns {
            pendingRuns = nil
            lock.withLock {
                wallRuns = runs
                publishedWallsPlate = wallsPlate
                wallGeneration &+= 1
            }
            debugNote("[walls] published \(runs.count)\n")
        }
    }

    /// The room's walls (RoomWalls), laid out once per room; this view
    /// paints the ones that face its camera into the walls plate, each
    /// texel keeping the view that shows it in most detail, and raises
    /// each wall it paints to the tallest painting seen so far.
    private func encodeWalls(_ image: MTLTexture, camera: DioramaCamera, commands: MTLCommandBuffer,
                             pipelines: Pipelines, restart: Bool) {
        guard !walkable.isEmpty, background.width > 0 else { return }
        let width = Int(background.width), height = Int(background.height)
        let bytes = backgroundBytes
        let view = RoomWalls.View(
            rotation: withUnsafeBytes(of: camera.rotation) { Array($0.bindMemory(to: Float.self)) },
            translation: withUnsafeBytes(of: camera.translation) { SIMD3($0.bindMemory(to: Float.self).prefix(3)) },
            projection: camera.projection,
            origin: [background.originX, background.originY],
            size: [width, height],
            sample: { x, y in
                let i = (y * width + x) * 4
                if bytes[i + 3] == 0 { return 0 }
                return bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 ? 1 : 2
            })
        // A close-up paints no walls and raises none: its painting is of
        // the furniture in front of them.
        if isCloseUp(camera), wallsRoom == plateGeneration, !restart { return }
        // A new room: lay the walls out afresh and start their plate empty.
        let ceiling = RoomWalls.ceiling
        var fresh = false
        if restart || wallsRoom != plateGeneration {
            wallsRoom = plateGeneration
            roomWalls = RoomWalls.layout(walkable: walkable, whole: wholeFloor)
            columnHeights = Array(repeating: Array(repeating: 0, count: RoomWalls.columns), count: roomWalls.count)
            openHeights = columnHeights
            frameHeights = columnHeights
            shownHeights = Array(repeating: 0, count: roomWalls.count)
            fresh = true
        }
        var flat: [Float] = []
        for (i, wall) in roomWalls.enumerated() {
            guard let columns = RoomWalls.paintedColumns(wall, view: view, floor: walkable),
                  (columns.map(\.height).max() ?? 0) > RoomWalls.ceiling * 0.02 else { continue }
            // Each column keeps the tallest painting any view gave it; a
            // long wall no one view shows whole still adds up. A painting
            // that showed its own top counts before one that did not.
            for (k, column) in columns.enumerated() {
                if column.topped {
                    columnHeights[i][k] = max(columnHeights[i][k], column.height)
                } else {
                    openHeights[i][k] = max(openHeights[i][k], column.height)
                }
                frameHeights[i][k] = max(frameHeights[i][k], column.frame)
            }
            let h = RoomWalls.shownHeight(columns.indices.map {
                RoomWalls.columnHeight(topped: columnHeights[i][$0], open: openHeights[i][$0])
            })
            shownHeights[i] = h > RoomWalls.ceiling * 0.02 ? h : 0
            let r = wall.plate, corners = wall.corners
            // Bottom start, bottom end, top end, top start; plate top-left origin.
            let plate: [SIMD2<Float>] = [[r.x, r.y + r.w], [r.x + r.z, r.y + r.w], [r.x + r.z, r.y], [r.x, r.y]]
            for k in [0, 1, 2, 0, 2, 3] {
                let p = corners[k]
                flat += [plate[k].x, plate[k].y, p.x, p.y, p.z]
            }
        }
        let runs = roomWalls.indices.compactMap { i in
            shownHeights[i] > 0
                ? roomWalls[i].shown(tops: RoomWalls.tops(height: shownHeights[i], frames: frameHeights[i])) : nil
        }
        debugNote("[walls] \(roomWalls.count) laid out, \(flat.count / 30) painted by this view, \(runs.count) shown, ceiling \(Int(ceiling))\n")
        wallVertexCount = flat.count / 5
        wallVertices = flat.isEmpty ? nil : image.device.makeBuffer(bytes: flat, length: flat.count * MemoryLayout<Float>.size)
        if wallsPlate == nil {
            // sRGB storage written through a unorm view (the game's bytes
            // are already gamma encoded), copied as is into the diorama's
            // low-level texture.
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm_srgb, width: Self.plateSize, height: Self.plateSize, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead, .pixelFormatView]
            descriptor.storageMode = .private
            wallsPlate = image.device.makeTexture(descriptor: descriptor)
        }
        guard let wallsPlate, let wallsTarget = wallsPlate.makeTextureView(pixelFormat: .bgra8Unorm) else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = wallsTarget
        pass.colorAttachments[0].loadAction = fresh ? .clear : .load
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        if let wallVertices, wallVertexCount > 0 {
            var k = Self.plateConstants(camera, floor: floorFrame)
            // Keep what an earlier view painted in more detail (k[28]).
            k += [background.originX, background.originY, Float(background.width), Float(background.height),
                  fresh ? 0 : (isCloseUp(camera) ? 2 : 1)]
            encoder.setRenderPipelineState(pipelines.walls)
            encoder.setVertexBuffer(wallVertices, offset: 0, index: 0)
            encoder.setFragmentBytes(&k, length: MemoryLayout<Float>.size * k.count, index: 0)
            encoder.setFragmentTexture(image, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: wallVertexCount)
        }
        encoder.endEncoding()
        wallsBaked = true
        // Published now: RealityKit only hands out a drawable for the walls
        // texture once something shows it, and nothing shows it until the
        // walls exist. The texture catches up on the next frame it can.
        pendingRuns = runs
        // Measurement: how much of each plate the bakes painted.
        if let floorPlate = plate, let buffer = image.device.makeBuffer(length: Self.probeSize * Self.probeSize * 8,
                                                                        options: .storageModeShared),
           let blit = commands.makeBlitCommandEncoder() {
            for (i, texture) in [floorPlate, wallsPlate].enumerated() {
                // 64 rows spread down the plate, 64 texels of each from
                // the left edge: a rough sample, enough to tell empty from
                // painted.
                for row in 0..<Self.probeSize {
                    blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                              sourceOrigin: MTLOrigin(x: 0, y: row * (Self.plateSize / Self.probeSize), z: 0),
                              sourceSize: MTLSize(width: Self.probeSize, height: 1, depth: 1),
                              to: buffer, destinationOffset: (i * Self.probeSize + row) * Self.probeSize * 4,
                              destinationBytesPerRow: Self.probeSize * 4, destinationBytesPerImage: Self.probeSize * 4)
                }
            }
            blit.endEncoding()
            coverageProbe = buffer
        }
        let heights = runs.map { String(format: "%.0f", $0.height) }.joined(separator: ",")
        debugNote("[walls] \(runs.count) raised, heights \(heights)\n")
    }

    /// Mask the models' triangles in the picture, then draw the floor into
    /// the room-space plate, each point taking the picture's colour where
    /// the mask leaves it clean.
    private func encodePlate(_ source: MTLTexture, count: Int, camera: DioramaCamera, clear: Bool,
                             commands: MTLCommandBuffer, plate: MTLTexture, mask: MTLTexture,
                             pipelines: Pipelines) {
        var points: [SIMD2<Float>] = []
        points.reserveCapacity(count * 3)
        let stride = Int(DIORAMA_FIGURE_STRIDE)
        for i in 0..<count * 3 {
            let uv = Diorama.pictureUV(buffer[i * stride + 5], buffer[i * stride + 6], camera)
            points.append([uv.x, 1 - uv.y]) // top-left origin
        }

        let maskPass = MTLRenderPassDescriptor()
        maskPass.colorAttachments[0].texture = mask
        maskPass.colorAttachments[0].loadAction = .clear
        maskPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        maskPass.colorAttachments[0].storeAction = .store
        if let encoder = commands.makeRenderCommandEncoder(descriptor: maskPass) {
            if !points.isEmpty {
                encoder.setRenderPipelineState(pipelines.mask)
                points.withUnsafeBytes { bytes in
                    if bytes.count <= 4096 {
                        encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 0)
                    } else if let buffer = source.device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count) {
                        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                    }
                }
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: points.count)
            }
            encoder.endEncoding()
        }

        let platePass = MTLRenderPassDescriptor()
        platePass.colorAttachments[0].texture = plate
        platePass.colorAttachments[0].loadAction = clear ? .clear : .load
        platePass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        platePass.colorAttachments[0].storeAction = .store
        if let encoder = commands.makeRenderCommandEncoder(descriptor: platePass) {
            if let floorVertices, floorVertexCount > 0 {
                var k = Self.plateConstants(camera, floor: floorFrame)
                encoder.setRenderPipelineState(pipelines.plate)
                encoder.setVertexBuffer(floorVertices, offset: 0, index: 0)
                encoder.setVertexBytes(&k, length: MemoryLayout<Float>.size * k.count, index: 1)
                encoder.setFragmentBytes(&k, length: MemoryLayout<Float>.size * k.count, index: 0)
                encoder.setFragmentTexture(source, index: 0)
                encoder.setFragmentTexture(mask, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: floorVertexCount)
            }
            encoder.endEncoding()
        }
    }

    // MARK: Baking from the background

    private var background = DioramaBackground()
    private var backgroundGeneration: UInt32 = 0
    private var backgroundBytes = [UInt8](repeating: 0, count: Int(DIORAMA_BACKGROUND_MAX * DIORAMA_BACKGROUND_MAX) * 4)
    private var backgroundTexture: MTLTexture?
    private var bakedKey: [Float] = []
    private var filledFloor: [SIMD3<Float>] = []
    private var wallsRoom: UInt32 = .max
    private var columnHeights: [[Float]] = []
    private var openHeights: [[Float]] = []
    private var frameHeights: [[Float]] = []
    private var roomWalls: [RoomWalls.Wall] = []
    private var shownHeights: [Float] = []

    private func uploadBackground(device: MTLDevice) {
        let width = Int(background.width), height = Int(background.height)
        guard width > 0, height > 0 else { return }
        if backgroundTexture?.width != width || backgroundTexture?.height != height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
            descriptor.usage = [.shaderRead]
            descriptor.storageMode = .shared
            backgroundTexture = device.makeTexture(descriptor: descriptor)
        }
        backgroundBytes.withUnsafeBytes { bytes in
            backgroundTexture?.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                       withBytes: bytes.baseAddress!, bytesPerRow: width * 4)
        }
    }

    /// Whether this view shows only a small part of the room's floor
    /// (under a quarter of its area, by triangle): a close-up, whose
    /// detail is of the furniture in front of it, not of the room.
    private func isCloseUp(_ c: DioramaCamera) -> Bool {
        let r = withUnsafeBytes(of: c.rotation) { Array($0.bindMemory(to: Float.self)) }
        let t = withUnsafeBytes(of: c.translation) { Array($0.bindMemory(to: Float.self)) }
        var total: Float = 0, seen: Float = 0
        for i in stride(from: 0, to: filledFloor.count - 2, by: 3) {
            let a = filledFloor[i], b = filledFloor[i + 1], d = filledFloor[i + 2]
            let e1 = b - a, e2 = d - a
            let area = abs(e1.x * e2.z - e1.z * e2.x) / 2
            total += area
            let p = (a + b + d) / 3
            let v = SIMD3(r[0] * p.x + r[1] * p.y + r[2] * p.z + t[0],
                          r[3] * p.x + r[4] * p.y + r[5] * p.z + t[1],
                          r[6] * p.x + r[7] * p.y + r[8] * p.z + t[2])
            guard v.z > 1 else { continue }
            let x = background.originX + v.x * c.projection / v.z
            let y = background.originY + v.y * c.projection / v.z
            if x >= 0, y >= 0, x < Float(background.width), y < Float(background.height) { seen += area }
        }
        // Small both against the room and in itself: a long corridor's
        // views each see a small part of it, but a corridor's worth of
        // floor, and must keep improving it.
        let ceiling = RoomWalls.ceiling
        let closeUp = total > 0 && seen < total * 0.5 && seen < ceiling * ceiling * 0.6
        if closeUp != lastCloseUp {
            lastCloseUp = closeUp
            debugNote(String(format: "[bake] view sees %.0f of %.0f floor (ceiling %.0f): %@\n",
                         seen, total, ceiling, closeUp ? "close-up, fills only" : "room view"))
        }
        return closeUp
    }
    private var lastCloseUp = false
    private var framesInRoom = 0
    private var disagreeing = 0

    /// Says so when the live camera and the picture's view record differ
    /// for longer than a view change takes: the record is then not the
    /// camera the game draws with, and the bake is off.
    private func noteCameraAgreement(live: DioramaCamera, record: DioramaCamera, fresh: Bool) {
        guard fresh else { return }
        let a = Self.bakeKey(live, background: background), b = Self.bakeKey(record, background: background)
        let same = zip(a, b).allSatisfy { abs($0 - $1) < 0.01 }
        disagreeing = same ? 0 : disagreeing + 1
        if disagreeing == 1 || disagreeing == 30 {
            debugNote(String(format: "[bake] live camera H %.0f differs from the view record H %.0f for %d frame(s)\n",
                         live.projection, record.projection, disagreeing))
        }
    }

    /// What a bake depends on: the background, and the camera's matrix,
    /// translation and projection. The scroll is not in it: it does not
    /// change which background pixel a floor point shows.
    private static func bakeKey(_ c: DioramaCamera, background b: DioramaBackground) -> [Float] {
        let r = withUnsafeBytes(of: c.rotation) { Array($0.bindMemory(to: Float.self)) }
        let t = withUnsafeBytes(of: c.translation) { Array($0.bindMemory(to: Float.self)) }
        return [Float(b.generation)] + r + t + [c.projection]
    }

    /// The whole floor from the background, replacing the plate.
    private func encodeBake(_ image: MTLTexture, camera: DioramaCamera, commands: MTLCommandBuffer,
                            plate: MTLTexture, pipelines: Pipelines, clear: Bool) {
        let closeUp = isCloseUp(camera)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = plate
        pass.colorAttachments[0].loadAction = clear ? .clear : .load
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        if let floorVertices, floorVertexCount > 0 {
            var k = Self.plateConstants(camera, floor: floorFrame)
            k += [background.originX, background.originY, Float(background.width), Float(background.height),
                  clear ? 0 : (closeUp ? 2 : 1)]
            encoder.setRenderPipelineState(pipelines.bake)
            encoder.setVertexBuffer(floorVertices, offset: 0, index: 0)
            encoder.setVertexBytes(&k, length: MemoryLayout<Float>.size * k.count, index: 1)
            encoder.setFragmentBytes(&k, length: MemoryLayout<Float>.size * k.count, index: 0)
            encoder.setFragmentTexture(image, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: floorVertexCount)
        }
        encoder.endEncoding()
        debugNote(String(format: "[floor] baked from the background %ux%u (%u tiles, %u skipped), H %.0f\n",
                     background.width, background.height, background.tiles, background.skipped,
                     camera.projection))
    }

    /// How much of the floor the camera puts inside the picture, to the
    /// run's log (a black floor is either never in the picture or never
    /// written).
    private func logProjection(_ camera: DioramaCamera) {
        var inside = 0, behind = 0
        var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        for p in walkable {
            guard let uv = Diorama.project(p, camera) else { behind += 1; continue }
            lo = simd_min(lo, uv)
            hi = simd_max(hi, uv)
            if Diorama.covered(uv) { inside += 1 }
        }
        let t = camera.translation
        debugNote(String(format: "[floor] %d of %d corners in the picture, %d behind; uv x %.2f..%.2f y %.2f..%.2f; H %.0f offset %.0f,%.0f t %.0f,%.0f,%.0f\n",
                     inside, walkable.count, behind, lo.x, hi.x, lo.y, hi.y,
                     camera.projection, camera.offsetX, camera.offsetY, t.0, t.1, t.2))
    }
    private var checks = 0

    /// The camera, the picture's placement and the floor's frame, in the
    /// order the plate shaders read them.
    private static func plateConstants(_ c: DioramaCamera, floor: SIMD3<Float>) -> [Float] {
        let r = withUnsafeBytes(of: c.rotation) { Array($0.bindMemory(to: Float.self)) }
        let t = withUnsafeBytes(of: c.translation) { Array($0.bindMemory(to: Float.self)) }
        return r + t + [c.projection, c.offsetX, c.offsetY, c.mapX, c.scaleX, c.mapY, c.scaleY,
                        floor.x, floor.y, floor.z,
                        Float(DIORAMA_FRAME_WIDTH), Float(DIORAMA_FRAME_HEIGHT)]
    }

    private func ensureTargets(like source: MTLTexture) {
        if plate == nil {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: Self.plateSize, height: Self.plateSize, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            plate = source.device.makeTexture(descriptor: descriptor)
        }
        if mask == nil {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r8Unorm, width: source.width, height: source.height, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            mask = source.device.makeTexture(descriptor: descriptor)
        }
    }

    // MARK: Metal

    private struct Pipelines {
        var mask: MTLRenderPipelineState
        var plate: MTLRenderPipelineState
        var bake: MTLRenderPipelineState
        var fill: MTLRenderPipelineState
        var walls: MTLRenderPipelineState
    }

    private static let shaders = """
    #include <metal_stdlib>
    using namespace metal;
    struct Out { float4 position [[position]]; float2 uv; };

    vertex Out maskVertex(uint id [[vertex_id]], const device float2 *points [[buffer(0)]]) {
        float2 p = points[id];
        Out o;
        o.position = float4(p.x * 2 - 1, 1 - p.y * 2, 0, 1);
        o.uv = p;
        return o;
    }
    fragment half4 maskFragment(Out in [[stage_in]]) { return half4(1); }

    // Constants: rotation[9], translation[3], H, offset x, y, picture map
    // x, scale x, map y, scale y, floor x, z, extent, frame width, height.
    struct FloorOut { float4 position [[position]]; float3 room; };

    vertex FloorOut floorVertex(uint id [[vertex_id]], const device float *xyz [[buffer(0)]],
                                constant float *k [[buffer(1)]]) {
        float3 p = float3(xyz[id * 3], xyz[id * 3 + 1], xyz[id * 3 + 2]);
        float2 uv = float2(p.x - k[19], p.z - k[20]) / k[21];
        FloorOut o;
        o.position = float4(uv.x * 2 - 1, 1 - uv.y * 2, 0, 1);
        o.room = p;
        return o;
    }

    // A wall: its rectangle of the walls plate, and its room points.
    vertex FloorOut wallVertex(uint id [[vertex_id]], const device float *v [[buffer(0)]]) {
        const device float *w = v + id * 5;
        FloorOut o;
        o.position = float4(w[0] * 2 - 1, 1 - w[1] * 2, 0, 1);
        o.room = float3(w[2], w[3], w[4]);
        return o;
    }

    // A full-screen triangle for the fill passes.
    vertex float4 fillVertex(uint id [[vertex_id]]) {
        float2 p = float2((id << 1) & 2, id & 2);
        return float4(p * 2 - 1, 0, 1);
    }

    // One jump-flood step: a written texel stays; an unwritten one takes
    // the average of the written texels a stride away, and counts as
    // written (alpha 0.6) for the passes after.
    fragment half4 fillFragment(float4 position [[position]], texture2d<half> source [[texture(0)]],
                                constant float &stride [[buffer(0)]]) {
        int2 p = int2(position.xy);
        half4 c = source.read(uint2(p));
        if (c.a > 0.0h) return c;
        int s = int(stride);
        int2 size = int2(source.get_width(), source.get_height());
        half3 sum = 0;
        half count = 0;
        for (int y = -1; y <= 1; ++y)
            for (int x = -1; x <= 1; ++x) {
                if (x == 0 && y == 0) continue;
                int2 q = clamp(p + int2(x, y) * s, int2(0), size - 1);
                half4 n = source.read(uint2(q));
                if (n.a > 0.0h) { sum += n.rgb; count += 1; }
            }
        return count > 0 ? half4(sum / count, 0.6h) : c;
    }

    // Baking: constants as above, then the background's origin x, y and
    // size. A floor point shows background pixel origin + v.xy * H / v.z.
    // k[28]: keep texels a view already painted (a room's later views fill
    // only what is still empty, so a close-up does not stretch over the
    // wide view's floor).
    fragment half4 bakeFragment(FloorOut in [[stage_in]], constant float *k [[buffer(0)]],
                                texture2d<half> image [[texture(0)]],
                                half4 kept [[color(0)]]) {

        float3 p = in.room;
        float3 v = float3(k[0] * p.x + k[1] * p.y + k[2] * p.z + k[9],
                          k[3] * p.x + k[4] * p.y + k[5] * p.z + k[10],
                          k[6] * p.x + k[7] * p.y + k[8] * p.z + k[11]);
        if (v.z <= 1) discard_fragment();
        float2 b = float2(k[24], k[25]) + v.xy * k[12] / v.z;
        float2 uv = b / float2(k[26], k[27]);
        if (any(uv < 0) || any(uv > 1)) discard_fragment();
        constexpr sampler near(filter::nearest, address::clamp_to_edge);
        half4 c = image.sample(near, uv);
        if (c.a == 0.0h) discard_fragment();
        // Detail: background pixels per plate texel. A room's views each
        // keep the floor they see best (k[28]): a far, smeared view of a
        // corridor's floor gives way to a nearer one, never the reverse.
        float q = max(length(dfdx(b)), length(dfdy(b)));
        half a = half(clamp(q * 0.25, 0.02, 1.0));
        // Hidden: a nearer layer's pixel (alpha below 1 carries its slot
        // over 16, so view z is about alpha * 255 * 64) well in front of
        // this point shows furniture, not this floor or wall. It is kept
        // only where no view has shown the point (quality 0.01, below any
        // real view's), so a close-up over a dresser does not smear the
        // dresser across the floor behind it.
        if (c.a < 1.0h) {
            float depth = float(c.a) * 255.0 * 64.0 + 32.0;
            if (depth < v.z * 0.9 - 64.0) a = 0.01h;
        }
        // The plate keeps quality in eight bits, so it is compared in
        // those steps, and an equal score replaces. A view repainting what
        // it painted before (a door opening, a fade: the picture changes
        // under one camera) scores exactly what is stored and must win.
        // Comparing the unrounded score with the stored, rounded one kept
        // or replaced each texel by the direction of its rounding: the
        // old and new pictures in alternating stripes.
        const float step = 1.0 / 255.0;
        float score = round(float(a) * 255.0) * step;
        float held = float(kept.a);
        // k[28] 2: a close-up (a view of a small part of the room) only
        // fills what no view has painted, below any real view's quality,
        // so it cannot paint its near furniture over the room. It may
        // repaint what a close-up painted.
        if (k[28] > 1.5) {
            score = 4.0 * step;
            if (held > 0.0 && abs(held - score) > 0.5 * step) discard_fragment();
        }
        if (k[28] > 0.5 && held > score + 0.5 * step) discard_fragment();
        return half4(c.rgb, half(score));
    }

    // A model's edge pixels blend with what is behind it, so the mask is
    // widened by a few pixels before a pixel counts as clean. Clean pixels
    // are kept (alpha 1); a point not yet seen clean takes the picture
    // anyway (alpha 0.5), until it is.
    fragment half4 floorFragment(FloorOut in [[stage_in]], constant float *k [[buffer(0)]],
                                 texture2d<half> picture [[texture(0)]],
                                 texture2d<half> mask [[texture(1)]],
                                 half4 kept [[color(0)]]) {
        float3 p = in.room;
        float3 v = float3(k[0] * p.x + k[1] * p.y + k[2] * p.z + k[9],
                          k[3] * p.x + k[4] * p.y + k[5] * p.z + k[10],
                          k[6] * p.x + k[7] * p.y + k[8] * p.z + k[11]);
        if (v.z <= 1) discard_fragment();
        float2 s = float2(k[13], k[14]) + v.xy * k[12] / v.z;
        float2 uv = float2(k[15] + s.x * k[16], k[17] + s.y * k[18]) / float2(k[22], k[23]);
        if (any(uv < 0) || any(uv > 1)) discard_fragment();
        constexpr sampler near(filter::nearest, address::clamp_to_edge);
        half4 c = picture.sample(near, uv);
        if (max(c.r, max(c.g, c.b)) < 0.008h) discard_fragment(); // outside the picture
        float2 px = 3.0 / float2(mask.get_width(), mask.get_height());
        half covered = 0;
        for (int y = -1; y <= 1; ++y)
            for (int x = -1; x <= 1; ++x)
                covered = max(covered, mask.sample(near, uv + float2(x, y) * px).r);
        if (covered <= 0.5h) return half4(c.rgb, 1);
        if (kept.a > 0.75h) discard_fragment();
        return half4(c.rgb, 0.5h);
    }
    """

    private func makePipelines() -> Pipelines? {
        guard let device, let library = try? device.makeLibrary(source: Self.shaders, options: nil) else {
            NSLog("[diorama] picture layer shaders failed")
            return nil
        }
        let mask = MTLRenderPipelineDescriptor()
        mask.vertexFunction = library.makeFunction(name: "maskVertex")
        mask.fragmentFunction = library.makeFunction(name: "maskFragment")
        mask.colorAttachments[0].pixelFormat = .r8Unorm
        let plate = MTLRenderPipelineDescriptor()
        plate.vertexFunction = library.makeFunction(name: "floorVertex")
        plate.fragmentFunction = library.makeFunction(name: "floorFragment")
        plate.colorAttachments[0].pixelFormat = .bgra8Unorm
        let bake = MTLRenderPipelineDescriptor()
        bake.vertexFunction = library.makeFunction(name: "floorVertex")
        bake.fragmentFunction = library.makeFunction(name: "bakeFragment")
        bake.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let maskState = try? device.makeRenderPipelineState(descriptor: mask),
              let plateState = try? device.makeRenderPipelineState(descriptor: plate),
              let bakeState = try? device.makeRenderPipelineState(descriptor: bake) else { return nil }
        let fill = MTLRenderPipelineDescriptor()
        fill.vertexFunction = library.makeFunction(name: "fillVertex")
        fill.fragmentFunction = library.makeFunction(name: "fillFragment")
        fill.colorAttachments[0].pixelFormat = .bgra8Unorm
        let walls = MTLRenderPipelineDescriptor()
        walls.vertexFunction = library.makeFunction(name: "wallVertex")
        walls.fragmentFunction = library.makeFunction(name: "bakeFragment")
        walls.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let fillState = try? device.makeRenderPipelineState(descriptor: fill),
              let wallsState = try? device.makeRenderPipelineState(descriptor: walls) else { return nil }
        return Pipelines(mask: maskState, plate: plateState, bake: bakeState, fill: fillState, walls: wallsState)
    }

    private static func makeTexture(like source: MTLTexture, device: MTLDevice,
                                    renderTarget: Bool = false) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: source.width, height: source.height, mipmapped: false)
        descriptor.usage = renderTarget ? [.renderTarget, .shaderRead] : [.shaderRead]
        descriptor.storageMode = .private
        return device.makeTexture(descriptor: descriptor)
    }

    private static func copy(_ source: MTLTexture, to target: MTLTexture, with blit: MTLBlitCommandEncoder) {
        let size = MTLSize(width: min(source.width, target.width),
                           height: min(source.height, target.height), depth: 1)
        blit.copy(from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: size, to: target, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin())
    }

    /// A texture RealityKit samples, fed through a drawable queue in sRGB
    /// storage written through a unorm view (the game's bytes are already
    /// gamma encoded), as the screen's is.
    @MainActor
    private static func makeQueue(size width: Int, size height: Int)
        -> (queue: TextureResource.DrawableQueue, texture: TextureResource)?
    {
        do {
            let descriptor = TextureResource.DrawableQueue.Descriptor(
                pixelFormat: .bgra8Unorm_srgb, width: width, height: height,
                usage: [.shaderRead, .renderTarget, .pixelFormatView], mipmapsMode: .none)
            let queue = try TextureResource.DrawableQueue(descriptor)
            queue.allowsNextDrawableTimeout = true
            let texture = try TextureResource(image: Screen.blackImage(width: width, height: height),
                                              options: .init(semantic: .color))
            texture.replace(withDrawables: queue)
            return (queue, texture)
        } catch {
            NSLog("[diorama] picture layer texture: \(error)")
            return nil
        }
    }
}
