import XCTest
import AppKit
import Darwin
import Metal
import MetalKit
import QuartzCore
@testable import Blackbird

/// Blind tests for giving back a hidden tab's spare drawables, written from
/// the contract only.
///
/// Cost: one windowless view or standalone layer per test, no PTY, no
/// controller. The two footprint tests hold 3 x 16 MiB of drawables for a few
/// seconds; the rest stay under 10 MiB. Time ~20 s, mostly waiting out trim
/// delays that must not fire.
@MainActor
final class SpareDrawableTrimBlindTests: XCTestCase {

    override class func setUp() {
        super.setUp()
        TestHostTermination.shared.register()
    }

    override func tearDown() {
        rigs.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    @discardableResult
    private func spin(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            pump(0.01)
        }
        return condition()
    }

    private func makeLayer(device: MTLDevice?, size: CGSize, count: Int = 3) -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = size
        layer.maximumDrawableCount = count
        return layer
    }

    /// Takes `count` drawables at once and clears each on the GPU, so the pool
    /// really has that many with resident pages, then lets them all go.
    private func fillPool(of layer: CAMetalLayer, count: Int, queue: MTLCommandQueue) throws {
        try autoreleasepool { () throws -> Void in
            var held: [CAMetalDrawable] = []
            for index in 0..<count {
                guard let drawable = layer.nextDrawable() else {
                    throw XCTSkip("host vends no drawable \(index + 1) of \(count) for a windowless CAMetalLayer")
                }
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = drawable.texture
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
                pass.colorAttachments[0].storeAction = .store
                let buffer = try XCTUnwrap(queue.makeCommandBuffer(), "no command buffer")
                let encoder = try XCTUnwrap(buffer.makeRenderCommandEncoder(descriptor: pass), "no encoder")
                encoder.endEncoding()
                buffer.commit()
                buffer.waitUntilCompleted()
                held.append(drawable)
            }
        }
    }

    /// Sizes of `count` drawables taken at once; a missing one is a missing entry.
    private func nextDrawableSizes(of layer: CAMetalLayer, count: Int) -> [CGSize] {
        autoreleasepool { () -> [CGSize] in
            let drawables = (0..<count).compactMap { _ in layer.nextDrawable() }
            return drawables.map { CGSize(width: $0.texture.width, height: $0.texture.height) }
        }
    }

    /// What Activity Monitor calls Memory for this process.
    private func footprintMiB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        XCTAssertEqual(kr, KERN_SUCCESS, "task_info(TASK_VM_INFO) failed")
        return Double(info.phys_footprint) / 1_048_576
    }

    private static let bigSize = CGSize(width: 2048, height: 2048)  // 16 MiB a drawable

    /// Fills a three-deep 16 MiB pool, runs `trim`, and expects two drawables
    /// (32 MiB) or more back. The bar is 24 MiB: freeing one is not enough.
    private func assertPoolMemoryReturns(
        _ layer: CAMetalLayer,
        device: MTLDevice,
        timeout: TimeInterval,
        trim: () -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        try requireTestFitsInBudget(estimatedBytes: 3 * 2048 * 2048 * 4)
        let queue = try XCTUnwrap(device.makeCommandQueue(), "no command queue", file: file, line: line)
        let empty = footprintMiB()
        try fillPool(of: layer, count: 3, queue: queue)
        // Also the control: idle for a second, the pool must keep its memory by itself.
        pump(1.0)
        let held = footprintMiB()
        guard held - empty >= 40 else {
            throw XCTSkip("host does not charge an idle drawable pool to phys_footprint "
                + "(grew \(held - empty) MiB, expected about 48)")
        }

        trim()

        spin(timeout: timeout) { held - footprintMiB() >= 24 }
        let freed = held - footprintMiB()
        XCTAssertGreaterThanOrEqual(
            freed, 24,
            "of \(held - empty) MiB in three pooled drawables only \(freed) MiB came back",
            file: file, line: line
        )
    }

    /// MTKView hands its size to the layer only when it next needs a drawable. Without a window that
    /// leaves the layer at 0 x 0, where there is no pool to trim and every size check passes vacuously.
    private func setDrawableSize(_ size: CGSize, of view: TerminalView, layer: CAMetalLayer) {
        view.autoResizeDrawable = false
        view.drawableSize = size
        layer.drawableSize = size
    }

    /// `TerminalView.session` is weak; `rigs` keeps each one alive until tearDown.
    private var rigs: [Rig] = []

    private struct Rig {
        let view: TerminalView
        let layer: CAMetalLayer
        let term: BBTerm
        let session: TerminalSession
    }

    private func makeRig(
        trimDelay: TimeInterval,
        frame: NSRect = NSRect(x: 0, y: 0, width: 640, height: 240)
    ) throws -> Rig {
        let view = TerminalView(frame: frame, device: try requireMetalDevice())
        let term = try XCTUnwrap(BBTerm(size: .init(cols: 40, rows: 6), scrollback: 16), "BBTerm init failed")
        let session = TerminalSession.makeHeadlessForTests()
        view.session = session
        view.currentSnapshot = try XCTUnwrap(term.snapshot(), "snapshot() returned nil")
        view.spareDrawableTrimDelay = trimDelay
        let layer = try XCTUnwrap(view.layer as? CAMetalLayer, "an MTKView is backed by a CAMetalLayer")
        setDrawableSize(frame.size, of: view, layer: layer)
        let rig = Rig(view: view, layer: layer, term: term, session: session)
        rigs.append(rig)
        return rig
    }

    // MARK: - CAMetalLayer.releaseSpareDrawables

    func test_releaseSpareDrawables_returnsPooledMemory() throws {
        let device = try requireMetalDevice()
        let layer = makeLayer(device: device, size: Self.bigSize)

        try assertPoolMemoryReturns(layer, device: device, timeout: 6) {
            layer.releaseSpareDrawables()
        }

        XCTAssertEqual(layer.drawableSize, Self.bigSize)
        XCTAssertEqual(layer.maximumDrawableCount, 3)
        XCTAssertEqual(nextDrawableSizes(of: layer, count: 1), [Self.bigSize],
                       "the next frame is full size")
    }

    /// Both legal pool depths, so a hard-coded restore to 3 fails.
    func test_releaseSpareDrawables_keepsSizeAndDepth_andTheWholePoolStillWorks() throws {
        let device = try requireMetalDevice()
        let queue = try XCTUnwrap(device.makeCommandQueue(), "no command queue")
        let size = CGSize(width: 320, height: 192)
        for depth in [2, 3] {
            let layer = makeLayer(device: device, size: size, count: depth)
            try fillPool(of: layer, count: depth, queue: queue)

            // Twice: trimming an already trimmed pool is safe too.
            for pass in 1...2 {
                layer.releaseSpareDrawables()
                XCTAssertEqual(layer.drawableSize, size, "depth \(depth), pass \(pass)")
                XCTAssertEqual(layer.maximumDrawableCount, depth, "depth \(depth), pass \(pass)")
            }
            XCTAssertEqual(nextDrawableSizes(of: layer, count: depth),
                           [CGSize](repeating: size, count: depth),
                           "depth \(depth): every drawable is available again, at full size")
        }
    }

    func test_releaseSpareDrawables_withoutADeviceOrASize_changesNothing() throws {
        let noDevice = makeLayer(device: nil, size: CGSize(width: 320, height: 192))
        let noSize = makeLayer(device: try requireMetalDevice(), size: .zero)
        for (name, layer) in [("no device", noDevice), ("zero size", noSize)] {
            let sizeBefore = layer.drawableSize
            let depthBefore = layer.maximumDrawableCount
            let hadDevice = layer.device != nil

            layer.releaseSpareDrawables()

            XCTAssertEqual(layer.drawableSize, sizeBefore, name)
            XCTAssertEqual(layer.maximumDrawableCount, depthBefore, name)
            XCTAssertEqual(layer.device != nil, hadDevice, name)
        }
    }

    // MARK: - TerminalView scheduling

    #if DEBUG
    func test_trimDelay_defaultsToTwoSeconds() throws {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 100, height: 100),
                                device: try requireMetalDevice())
        XCTAssertEqual(view.spareDrawableTrimDelay, 2)
        XCTAssertEqual(view.spareDrawableTrimsForTesting, 0)
    }

    func test_hiding_trimsOnceAfterTheDelay_evenWhenHiddenTwice() throws {
        let view = try makeRig(trimDelay: 0.3).view
        let hiddenAt = CACurrentMediaTime()
        view.windowOcclusionDidChange(visible: false)
        view.windowOcclusionDidChange(visible: false)
        XCTAssertEqual(view.spareDrawableTrimsForTesting, 0, "a quick tab switch must not pay for a trim")

        spin(timeout: 5) { view.spareDrawableTrimsForTesting > 0 }
        XCTAssertGreaterThanOrEqual(CACurrentMediaTime() - hiddenAt, 0.28, "not before the delay")
        pump(0.9)
        XCTAssertEqual(view.spareDrawableTrimsForTesting, 1, "two hides in a row are one trim")

        // Occlusion notifications can repeat long after the trim.
        view.windowOcclusionDidChange(visible: false)
        pump(0.9)
        XCTAssertEqual(view.spareDrawableTrimsForTesting, 1, "still the same hidden stretch")
    }

    func test_becomingVisibleBeforeTheDelay_cancelsTheTrim() throws {
        let view = try makeRig(trimDelay: 1.0).view
        view.windowOcclusionDidChange(visible: false)
        pump(0.2)
        view.windowOcclusionDidChange(visible: true)
        pump(1.6)
        XCTAssertEqual(view.spareDrawableTrimsForTesting, 0, "the tab is back on screen")
    }

    func test_hidingAgain_schedulesAFreshTrim() throws {
        let view = try makeRig(trimDelay: 0.6).view
        view.windowOcclusionDidChange(visible: false)
        pump(0.1)
        view.windowOcclusionDidChange(visible: true)
        let hiddenAgainAt = CACurrentMediaTime()
        view.windowOcclusionDidChange(visible: false)

        spin(timeout: 5) { view.spareDrawableTrimsForTesting > 0 }
        XCTAssertGreaterThanOrEqual(CACurrentMediaTime() - hiddenAgainAt, 0.58,
                                    "the delay runs from the second hide, not the cancelled one")
        pump(1.2)
        XCTAssertEqual(view.spareDrawableTrimsForTesting, 1, "the cancelled trim must not run as well")

        view.windowOcclusionDidChange(visible: true)
        view.windowOcclusionDidChange(visible: false)
        spin(timeout: 5) { view.spareDrawableTrimsForTesting > 1 }
        XCTAssertEqual(view.spareDrawableTrimsForTesting, 2, "every hidden stretch gets its own trim")
    }

    func test_visibleView_isNeverTrimmed() throws {
        let untouched = try makeRig(trimDelay: 0.2).view
        let notified = try makeRig(trimDelay: 0.2).view
        notified.windowOcclusionDidChange(visible: true)
        notified.windowOcclusionDidChange(visible: true)
        pump(1.0)
        XCTAssertEqual(untouched.spareDrawableTrimsForTesting, 0, "a view nobody hid")
        XCTAssertEqual(notified.spareDrawableTrimsForTesting, 0, "a view reported visible")
    }

    /// Creates a view, optionally hides it, drops it, and reports whether it
    /// was released within `timeout`.
    private func viewIsReleased(hiding: Bool, trimDelay: TimeInterval, timeout: TimeInterval) throws -> Bool {
        weak var released: TerminalView?
        try autoreleasepool { () throws -> Void in
            // Not a rig: `rigs` would keep it alive.
            let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 240),
                                    device: try requireMetalDevice())
            view.spareDrawableTrimDelay = trimDelay
            if hiding { view.windowOcclusionDidChange(visible: false) }
            released = view
        }
        return spin(timeout: timeout) { released == nil }
    }

    /// Closing a background tab inside the delay.
    func test_viewReleasedBeforeTheDelay_isNotKeptAlive_andTheTrimIsHarmless() throws {
        guard try viewIsReleased(hiding: false, trimDelay: 2, timeout: 1.5) else {
            throw XCTSkip("this host keeps even a never-hidden view alive; nothing to observe")
        }
        let hiddenAt = Date()
        XCTAssertTrue(try viewIsReleased(hiding: true, trimDelay: 2, timeout: 1.5),
                      "a pending trim must not keep a closed tab's view alive")
        // Past the deadline with no view left; a crash here is the failure.
        RunLoop.main.run(until: hiddenAt.addingTimeInterval(2.6))
    }

    // MARK: - TerminalView hide / trim / show

    /// Hides, trims and shows a view that has drawn once.
    private func assertCycleIsInvisible(_ rig: Rig, file: StaticString = #filePath, line: UInt = #line) {
        let view = rig.view
        // Settles any pending size change into the atlas before the baseline.
        view.draw()
        let size = rig.layer.drawableSize
        XCTAssertGreaterThan(size.width, 1, "precondition: there is a pool to trim", file: file, line: line)
        let scale = view.renderer.atlas.scale
        let draws = view.synchronousDrawsForTesting

        view.windowOcclusionDidChange(visible: false)
        spin(timeout: 5) { view.spareDrawableTrimsForTesting > 0 }
        XCTAssertEqual(view.spareDrawableTrimsForTesting, 1, "precondition: trimmed", file: file, line: line)
        XCTAssertTrue(view.isPaused, "trimming must not resume a hidden view", file: file, line: line)
        XCTAssertEqual(view.synchronousDrawsForTesting, draws, "nor draw it", file: file, line: line)
        XCTAssertEqual(rig.layer.drawableSize, size, "size after the trim", file: file, line: line)
        XCTAssertEqual(view.renderer.atlas.scale, scale, "atlas scale after the trim", file: file, line: line)

        view.windowOcclusionDidChange(visible: true)
        XCTAssertEqual(view.synchronousDrawsForTesting, draws + 1, "showing draws exactly once",
                       file: file, line: line)
        XCTAssertFalse(view.isPaused, "showing resumes the display link", file: file, line: line)
        XCTAssertEqual(rig.layer.drawableSize, size, "size after showing", file: file, line: line)
        XCTAssertEqual(rig.layer.maximumDrawableCount, 3, "120 Hz needs three drawables", file: file, line: line)
        XCTAssertEqual(view.renderer.atlas.scale, scale, "atlas scale after showing", file: file, line: line)
    }

    func test_hideTrimShow_leavesTheViewAsItWas() throws {
        assertCycleIsInvisible(try makeRig(trimDelay: 0.2))
    }

    /// The same with a known 2x drawable, whatever a windowless view defaults to.
    func test_hideTrimShow_keepsARetinaDrawableAndAtlasScale() throws {
        let rig = try makeRig(trimDelay: 0.2)
        setDrawableSize(CGSize(width: 1280, height: 480), of: rig.view, layer: rig.layer)
        XCTAssertEqual(rig.layer.drawableSize, CGSize(width: 1280, height: 480),
                       "precondition: the view's drawable size reaches its layer")
        assertCycleIsInvisible(rig)
    }

    /// Ties the counter to the real thing: hiding a view returns its layer's memory.
    func test_hiddenView_returnsItsPooledMemory() throws {
        let rig = try makeRig(trimDelay: 0.2, frame: NSRect(x: 0, y: 0, width: 1024, height: 1024))
        let view = rig.view
        setDrawableSize(Self.bigSize, of: view, layer: rig.layer)
        // A paused view cannot take a drawable while the pool is filled.
        view.isPaused = true
        view.releaseDrawables()

        try assertPoolMemoryReturns(rig.layer, device: try requireMetalDevice(), timeout: 6) {
            // Hidden only once the full pool is measured, so the delay races nothing.
            XCTAssertEqual(view.spareDrawableTrimsForTesting, 0, "precondition: not trimmed yet")
            view.windowOcclusionDidChange(visible: false)
        }
        XCTAssertEqual(view.spareDrawableTrimsForTesting, 1)
        XCTAssertEqual(rig.layer.drawableSize, Self.bigSize)
    }
    #endif
}
