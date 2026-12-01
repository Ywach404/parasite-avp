// The screen in the room: a plane whose texture is a DrawableQueue, filled
// from the game thread with each finished frame.
//
// PsyZ renders into an SDL_GPU texture on the system Metal device (the same
// device RealityKit uses) and calls the frame sink once the GPU is done with
// it. The sink blits that texture into the queue's next drawable on a
// command queue of its own and presents it.

import CoreGraphics
import Metal
import DioramaBridge
import RealityKit
import Foundation

final class Screen: @unchecked Sendable {
    static let shared = Screen()

    /// Metres. The frame is 4:3.
    static let width: Float = 2.0
    static var height: Float { width * Float(DIORAMA_FRAME_HEIGHT) / Float(DIORAMA_FRAME_WIDTH) }

    private let device = MTLCreateSystemDefaultDevice()
    private lazy var commandQueue = device?.makeCommandQueue()
    /// Written once on the main thread, read on the game thread.
    private let queueLock = NSLock()
    private var drawableQueue: TextureResource.DrawableQueue?
    /// The game's picture, also projected onto the diorama's floor.
    @MainActor private(set) var texture: TextureResource?
    private var started = false
    /// While set, the game thread waits in the frame sink, which holds the
    /// whole game (and its audio, which the game thread feeds) still.
    private let pause = NSCondition()
    private var paused = false

    @MainActor
    func makeEntity() -> Entity {
        let width = Int(DIORAMA_FRAME_WIDTH), height = Int(DIORAMA_FRAME_HEIGHT)
        let aspect = Float(height) / Float(width)
        let mesh = MeshResource.generatePlane(width: Screen.width, height: Screen.width * aspect)

        var material = UnlitMaterial(color: .black)
        do {
            // sRGB storage, written through a unorm view: the game's bytes are
            // already gamma encoded, so they must not be encoded twice.
            let descriptor = TextureResource.DrawableQueue.Descriptor(
                pixelFormat: .bgra8Unorm_srgb,
                width: width,
                height: height,
                usage: [.shaderRead, .renderTarget, .pixelFormatView],
                mipmapsMode: .none)
            let queue = try TextureResource.DrawableQueue(descriptor)
            queue.allowsNextDrawableTimeout = true
            let texture = try TextureResource(
                image: Screen.blackImage(width: width, height: height),
                options: .init(semantic: .color))
            texture.replace(withDrawables: queue)
            self.texture = texture
            material.color = .init(texture: .init(texture))
            queueLock.withLock { drawableQueue = queue }
        } catch {
            NSLog("[diorama] screen texture: \(error)")
        }
        let screen = ModelEntity(mesh: mesh, materials: [material])
        screen.addChild(MoveBar.make(
            width: 0.5, at: [0, -Screen.width * aspect / 2 - 0.07, 0], placement: .screen))
        return screen
    }

    /// Starts the game the first time the screen exists.
    @MainActor
    func start() {
        guard !started else { return }
        started = true
        diorama_set_frame_sink(presentFrame)
        diorama_start_game()
    }

    /// Main thread. Holds the game while the screen is out of view.
    func setPaused(_ value: Bool) {
        pause.lock()
        paused = value
        pause.broadcast()
        pause.unlock()
    }

    /// Game thread. Returns once the screen is in view again.
    fileprivate func waitWhilePaused() {
        pause.lock()
        while paused { pause.wait() }
        pause.unlock()
    }

    /// Placeholder contents until the first frame arrives.
    static func blackImage(width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// Game thread. Copies the frame before returning, as PsyZ expects.
    fileprivate func present(_ source: MTLTexture) {
        guard let queue = queueLock.withLock({ drawableQueue }),
              let commandQueue,
              let drawable = try? queue.nextDrawable(),
              let target = drawable.texture.makeTextureView(pixelFormat: .bgra8Unorm),
              let commands = commandQueue.makeCommandBuffer(),
              let blit = commands.makeBlitCommandEncoder()
        else { return }
        let size = MTLSize(
            width: min(source.width, target.width),
            height: min(source.height, target.height),
            depth: 1)
        blit.copy(from: source, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(), sourceSize: size,
                  to: target, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin())
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        drawable.present()
    }
}

/// The frame sink, at file scope so it carries no actor isolation: it runs on
/// the game thread, and a closure written inside a main-actor method would
/// trap there on Swift 6's isolation check.
private func presentFrame(_ texture: UnsafeMutableRawPointer?, _ width: UInt32, _ height: UInt32) {
    guard let texture,
          let source = Unmanaged<AnyObject>.fromOpaque(texture).takeUnretainedValue() as? MTLTexture
    else { return }
    Screen.shared.present(source)
    PictureLayers.shared.process(source)
    Screen.shared.waitWhilePaused()
}
