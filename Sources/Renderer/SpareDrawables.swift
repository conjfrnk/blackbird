import QuartzCore

extension CAMetalLayer {
    /// Frees every pooled drawable except the one on screen. Main thread, with no frame in flight.
    ///
    /// A layer drops its pool when its drawable size changes; the frame on screen stays, so showing the
    /// view again cannot flash. (`MTKView.releaseDrawables()` leaves the pool allocated.)
    func releaseSpareDrawables() {
        let size = drawableSize
        guard size.width > 1, size.height > 1 else { return }
        drawableSize = CGSize(width: 1, height: 1)
        drawableSize = size
    }
}
