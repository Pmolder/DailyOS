import Foundation
import SwiftUI
import AVFoundation
import AVKit
import AudioToolbox
import CoreMedia
import CoreVideo
import UIKit
import Combine

// MARK: - Active SwiftUI Root Window Host View (Never Hidden, Never 0×0)

/// Dedicated `UIView` whose backing layer IS the `AVSampleBufferDisplayLayer`.
/// Embedded at `2×2pt` with `.opacity(0.01)` & `.allowsHitTesting(false)` in `ContentView`
/// so iOS ALWAYS composites PiP frames reliably with ZERO black screen.
final class SampleBufferHostUIView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var sampleBufferLayer: AVSampleBufferDisplayLayer {
        // Safe force-cast guaranteed by `layerClass` override above.
        layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        sampleBufferLayer.videoGravity = .resizeAspect
        sampleBufferLayer.backgroundColor = UIColor(red: 9.0 / 255.0, green: 9.0 / 255.0, blue: 13.0 / 255.0, alpha: 1.0).cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

struct PiPHostView: UIViewRepresentable {
    func makeUIView(context: Context) -> SampleBufferHostUIView {
        let view = SampleBufferHostUIView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        FocusPiPManager.shared.attachDisplayLayer(view.sampleBufferLayer)
        return view
    }

    func updateUIView(_ uiView: SampleBufferHostUIView, context: Context) {
        FocusPiPManager.shared.attachDisplayLayer(uiView.sampleBufferLayer)
    }
}

// MARK: - Thread-Safe Playback State Mirror (For Non-Isolated PiP Delegate Queries)

private final class PiPPlaybackStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _isPaused: Bool = false

    var isPaused: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isPaused
        }
        set {
            lock.lock()
            _isPaused = newValue
            lock.unlock()
        }
    }
}

// MARK: - Zero-Black-Screen Minimalistic Floating PiP Pill Manager (720×192 IOSurface-Backed)

/// Ultra-minimalistic notch-compact Floating PiP Pill (`720 × 192`, 3.75:1 aspect):
/// - ZERO words inside the pill:
///   - Normal mode: crisp vector timer icon (Emerald active / Amber paused), optional subtle camera + minutes (fixed interval only), bold white `2 / 180` pure numbers, and bottom `6px` progress bar
///   - Photo-Proof Alert mode: SOLID BRIGHT RED (`#DC2626`) pulsing background + oscillating white ringing bell (`-18° ↔ +18°` at 6 fps) with sound arcs + bold white `30..0` countdown + 2.5s vibration
/// - Zero manual PiP button: automatically activates on swipe-away, automatically dismisses on return to DailyOS
@MainActor
final class FocusPiPManager: NSObject, ObservableObject {
    static let shared = FocusPiPManager()

    struct SecondaryPillTimer: Equatable {
        var elapsedMinutes: Int
        var totalMinutes: Int
        var progressFraction: Double
        var isActiveDeepWork: Bool
    }

    struct PillSnapshot: Equatable {
        var elapsedMinutes: Int
        var totalMinutes: Int
        var progressFraction: Double
        var isActiveDeepWork: Bool
        /// Non-nil ONLY when Photo Proof is ON AND non-randomized fixed interval (`duration >= photoIntervalMinutes`).
        var fixedIntervalMinutesUntilNextPhoto: Int?
        /// Non-nil when a Photo-Proof check-in countdown (`30..0`) is actively alerting.
        var activePhotoCountdownSeconds: Int?
        /// Non-nil when 2+ Work sessions are running concurrently (renders dual side-by-side pill!).
        var secondaryTimer: SecondaryPillTimer? = nil
    }

    @Published private(set) var isPiPArmed: Bool = false
    @Published private(set) var isPiPActive: Bool = false

    private let frameSize = CGSize(width: 600, height: 120)
    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private var silentMixPlayer: AVAudioPlayer?
    private var framePumpTimer: Timer?
    private var currentFPS: Double = 2.0
    private var animTick: Int = 0
    private var lastVibrationDate: Date = .distantPast
    private let playbackStateBox = PiPPlaybackStateBox()

    private var currentSnapshot = PillSnapshot(
        elapsedMinutes: 0,
        totalMinutes: 45,
        progressFraction: 0.0,
        isActiveDeepWork: true,
        fixedIntervalMinutesUntilNextPhoto: nil,
        activePhotoCountdownSeconds: nil
    )

    private override init() {
        super.init()
    }

    // MARK: - Layer Attachment from SwiftUI Root `PiPHostView`

    func attachDisplayLayer(_ layer: AVSampleBufferDisplayLayer) {
        if displayLayer !== layer {
            displayLayer = layer
            layer.videoGravity = .resizeAspect
            layer.backgroundColor = UIColor(red: 9.0 / 255.0, green: 9.0 / 255.0, blue: 13.0 / 255.0, alpha: 1.0).cgColor
            if isPiPArmed {
                rebuildPiPController(on: layer)
            }
        }
    }

    // MARK: - Arm / Update / Disarm Lifecycle (Strictly Active Only During Live Focus Sessions)

    func armAndWarmPiP(with snapshot: PillSnapshot) {
        currentSnapshot = snapshot
        playbackStateBox.isPaused = !snapshot.isActiveDeepWork

        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }

        // Activate mixing playback session + silent PCM loop ONLY while Focus session is live
        activateSilentMixAudioSession()

        guard let layer = displayLayer else { return }

        // Pump an immediate warm frame BEFORE initializing/arming AVPictureInPictureController!
        enqueueCurrentFrame()

        if pipController == nil || !isPiPArmed {
            rebuildPiPController(on: layer)
        } else {
            pipController?.invalidatePlaybackState()
        }

        isPiPArmed = true
        ensureFramePumpRunning(targetFPS: snapshot.activePhotoCountdownSeconds != nil ? 6.0 : 2.0)
    }

    func updateSnapshot(_ snapshot: PillSnapshot) {
        let wasPaused = playbackStateBox.isPaused
        let newPaused = !snapshot.isActiveDeepWork
        currentSnapshot = snapshot
        playbackStateBox.isPaused = newPaused

        guard isPiPArmed else { return }

        if wasPaused != newPaused {
            pipController?.invalidatePlaybackState()
        }

        let desiredFPS: Double = (snapshot.activePhotoCountdownSeconds != nil) ? 6.0 : 2.0
        ensureFramePumpRunning(targetFPS: desiredFPS)
        enqueueCurrentFrame()

        // Trigger rhythmic 2.5s vibration pulses while RED pill alert is active in PiP
        if snapshot.activePhotoCountdownSeconds != nil && isPiPActive {
            let now = Date()
            if now.timeIntervalSince(lastVibrationDate) >= 2.5 {
                lastVibrationDate = now
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
        }
    }

    /// Automatically dismisses PiP when returning to DailyOS, and keeps it warmed for next swipe-away if session is live.
    func handleAppBecameActive() {
        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        isPiPActive = false
        if isPiPArmed {
            enqueueCurrentFrame()
        }
    }

    /// Convenience alias for immediate PiP stop & teardown (e.g. Work -> Regular switch).
    func stop() {
        stopAndDisarmPiP()
    }

    func stopAndDisarmPiP() {
        framePumpTimer?.invalidate()
        framePumpTimer = nil
        currentFPS = 2.0
        lastVibrationDate = .distantPast

        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        pipController?.delegate = nil
        pipController = nil
        displayLayer?.flushAndRemoveImage()

        silentMixPlayer?.stop()
        silentMixPlayer = nil
        deactivateMixAudioSessionIfIdle()

        isPiPArmed = false
        isPiPActive = false
    }

    // MARK: - Internal PiP Setup & Dynamic 2 fps / 6 fps Frame Pump

    private func rebuildPiPController(on layer: AVSampleBufferDisplayLayer) {
        if let existing = pipController, existing.isPictureInPictureActive {
            existing.stopPictureInPicture()
        }
        pipController?.delegate = nil

        // Always warm the layer with a fresh IOSurface frame before creating the controller
        enqueueCurrentFrame()

        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.requiresLinearPlayback = true
        self.pipController = controller
    }

    private func ensureFramePumpRunning(targetFPS: Double) {
        if framePumpTimer != nil && abs(currentFPS - targetFPS) < 0.05 {
            return
        }
        framePumpTimer?.invalidate()
        currentFPS = targetFPS
        let interval = 1.0 / max(1.0, targetFPS)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pumpTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        framePumpTimer = timer
    }

    private func pumpTick() {
        guard isPiPArmed else { return }
        animTick &+= 1
        enqueueCurrentFrame()

        if currentSnapshot.activePhotoCountdownSeconds != nil && isPiPActive {
            let now = Date()
            if now.timeIntervalSince(lastVibrationDate) >= 2.5 {
                lastVibrationDate = now
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
        }
    }

    private func enqueueCurrentFrame() {
        guard let layer = displayLayer else { return }
        if layer.status == .failed {
            layer.flush()
        }
        guard let pixelBuffer = drawPillPixelBuffer(snapshot: currentSnapshot, tick: animTick),
              let sampleBuffer = makeImmediateSampleBuffer(from: pixelBuffer) else {
            return
        }
        layer.enqueue(sampleBuffer)
    }

    // MARK: - IOSurface-Backed 720×192 CoreGraphics Ultra-Minimalistic Renderer (ZERO Words!)

    private func drawPillPixelBuffer(snapshot: PillSnapshot, tick: Int) -> CVPixelBuffer? {
        let width = Int(frameSize.width)
        let height = Int(frameSize.height)
        var pixelBuffer: CVPixelBuffer?

        // MANDATORY kCVPixelBufferIOSurfacePropertiesKey prevents black frames in iOS PiP!
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]

        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Flip to top-left UIKit coordinates
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1.0, y: -1.0)

        let rect = CGRect(x: 0, y: 0, width: width, height: height)

        if let countdownSecs = snapshot.activePhotoCountdownSeconds {
            drawRedPhotoAlertPill(in: ctx, rect: rect, countdownSeconds: max(0, countdownSecs), tick: tick)
        } else if let secondary = snapshot.secondaryTimer {
            drawDualNormalPill(in: ctx, rect: rect, primary: snapshot, secondary: secondary)
        } else {
            drawMinimalNormalPill(in: ctx, rect: rect, snapshot: snapshot)
        }

        return buffer
    }

    private func drawDualNormalPill(
        in ctx: CGContext,
        rect: CGRect,
        primary: PillSnapshot,
        secondary: SecondaryPillTimer
    ) {
        let width = rect.width
        let height = rect.height
        let halfW = width * 0.5

        // 1. Solid Opaque Dark Obsidian (#13151F)
        ctx.setFillColor(UIColor(red: 19.0 / 255.0, green: 21.0 / 255.0, blue: 31.0 / 255.0, alpha: 1.0).cgColor)
        ctx.fill(rect)

        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.11).cgColor)
        ctx.setLineWidth(2.0)
        ctx.stroke(rect.insetBy(dx: 1.0, dy: 1.0))

        // Subtle center vertical hairline divider (rgba(255,255,255,0.18))
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.18).cgColor)
        ctx.setLineWidth(2.0)
        ctx.move(to: CGPoint(x: halfW, y: 18))
        ctx.addLine(to: CGPoint(x: halfW, y: height - 18))
        ctx.strokePath()

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        drawDualHalf(
            in: ctx,
            xOrigin: 0,
            halfWidth: halfW,
            height: height,
            elapsedMinutes: primary.elapsedMinutes,
            totalMinutes: primary.totalMinutes,
            progress: primary.progressFraction,
            isActive: primary.isActiveDeepWork
        )
        drawDualHalf(
            in: ctx,
            xOrigin: halfW,
            halfWidth: halfW,
            height: height,
            elapsedMinutes: secondary.elapsedMinutes,
            totalMinutes: secondary.totalMinutes,
            progress: secondary.progressFraction,
            isActive: secondary.isActiveDeepWork
        )
    }

    private func drawDualHalf(
        in ctx: CGContext,
        xOrigin: CGFloat,
        halfWidth: CGFloat,
        height: CGFloat,
        elapsedMinutes: Int,
        totalMinutes: Int,
        progress: Double,
        isActive: Bool
    ) {
        let tint = isActive
            ? UIColor(red: 52.0 / 255.0, green: 211.0 / 255.0, blue: 153.0 / 255.0, alpha: 1.0)
            : UIColor(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0, alpha: 0.95)

        // Status dot on left of half
        let dotR: CGFloat = 10.0
        let dotCenter = CGPoint(x: xOrigin + 34.0, y: height * 0.46)
        ctx.setFillColor(tint.cgColor)
        ctx.fillEllipse(in: CGRect(x: dotCenter.x - dotR, y: dotCenter.y - dotR, width: dotR * 2, height: dotR * 2))

        // Pure numbers (`62/180`) — ZERO words!
        let text = "\(max(0, elapsedMinutes))/\(max(1, totalMinutes))"
        let fontSize: CGFloat = text.count >= 6 ? 40 : 44
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byClipping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: UIColor.white,
            .paragraphStyle: style
        ]
        text.draw(
            in: CGRect(x: xOrigin + 52, y: (height - fontSize - 16) * 0.5, width: halfWidth - 74, height: fontSize + 12),
            withAttributes: attrs
        )

        // Mini bottom progress bar for this half
        let barH: CGFloat = 4.0
        let barY = height - barH - 9.0
        let barX = xOrigin + 20.0
        let barW = halfWidth - 40.0
        ctx.addPath(UIBezierPath(roundedRect: CGRect(x: barX, y: barY, width: barW, height: barH), cornerRadius: 2).cgPath)
        ctx.setFillColor(UIColor.white.withAlphaComponent(0.12).cgColor)
        ctx.fillPath()

        let fillW = max(6.0, barW * CGFloat(max(0.0, min(1.0, progress))))
        ctx.addPath(UIBezierPath(roundedRect: CGRect(x: barX, y: barY, width: fillW, height: barH), cornerRadius: 2).cgPath)
        ctx.setFillColor(tint.cgColor)
        ctx.fillPath()
    }

    private func drawMinimalNormalPill(in ctx: CGContext, rect: CGRect, snapshot: PillSnapshot) {
        let width = rect.width
        let height = rect.height

        // 1. Solid Opaque Dark Obsidian (#13151F)
        ctx.setFillColor(UIColor(red: 19.0 / 255.0, green: 21.0 / 255.0, blue: 31.0 / 255.0, alpha: 1.0).cgColor)
        ctx.fill(rect)

        // Subtle inner hairline border (rgba(255,255,255,0.11))
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.11).cgColor)
        ctx.setLineWidth(2.0)
        ctx.stroke(rect.insetBy(dx: 1.0, dy: 1.0))

        // 2. Left: Crisp Status Dot (Emerald #34D399 active / Amber #F59E0B paused)
        let iconColor = snapshot.isActiveDeepWork
            ? UIColor(red: 52.0 / 255.0, green: 211.0 / 255.0, blue: 153.0 / 255.0, alpha: 1.0)
            : UIColor(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0, alpha: 0.90)

        let iconCenter = CGPoint(x: 56, y: height * 0.46)
        let dotRadius: CGFloat = 14

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        if let glow = CGGradient(
            colorsSpace: colorSpace,
            colors: [iconColor.withAlphaComponent(0.32).cgColor, iconColor.withAlphaComponent(0.0).cgColor] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawRadialGradient(
                glow,
                startCenter: iconCenter,
                startRadius: 4,
                endCenter: iconCenter,
                endRadius: 40,
                options: []
            )
        }
        ctx.setFillColor(iconColor.cgColor)
        ctx.fillEllipse(in: CGRect(
            x: iconCenter.x - dotRadius,
            y: iconCenter.y - dotRadius,
            width: dotRadius * 2,
            height: dotRadius * 2
        ))

        // 3. Never expose upcoming random photo check-in times in the PiP pill
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        // 4. Right: Pure Bold White Monospaced Numbers ONLY (`12 / 45`) — ZERO words!
        let numbersText = "\(max(0, snapshot.elapsedMinutes)) / \(max(1, snapshot.totalMinutes))"
        let numFontSize: CGFloat = numbersText.count >= 8 ? 46 : 52
        let numStyle = NSMutableParagraphStyle()
        numStyle.alignment = .right
        numStyle.lineBreakMode = .byClipping
        let numAttr: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: numFontSize, weight: .bold),
            .foregroundColor: UIColor.white,
            .paragraphStyle: numStyle
        ]
        numbersText.draw(in: CGRect(x: 160, y: (height - numFontSize - 14) * 0.5, width: width - 194, height: numFontSize + 14), withAttributes: numAttr)

        // 5. Bottom Edge: Clean 4px Subtle Progress Hairline (0% -> 100%)
        let barHeight: CGFloat = 4.0
        let barY = height - barHeight - 7.0
        let barX: CGFloat = 22.0
        let barMaxW = width - 44.0
        let trackRect = CGRect(x: barX, y: barY, width: barMaxW, height: barHeight)
        ctx.addPath(UIBezierPath(roundedRect: trackRect, cornerRadius: 2).cgPath)
        ctx.setFillColor(UIColor.white.withAlphaComponent(0.11).cgColor)
        ctx.fillPath()

        let clampedProgress = max(0.0, min(1.0, snapshot.progressFraction))
        let fillW = max(8.0, barMaxW * CGFloat(clampedProgress))
        let fillRect = CGRect(x: barX, y: barY, width: fillW, height: barHeight)
        ctx.addPath(UIBezierPath(roundedRect: fillRect, cornerRadius: 2).cgPath)
        ctx.setFillColor(iconColor.cgColor)
        ctx.fillPath()
    }

    private func drawRedPhotoAlertPill(in ctx: CGContext, rect: CGRect, countdownSeconds: Int, tick: Int) {
        let width = rect.width
        let height = rect.height

        // 1. SOLID BRIGHT RED (#DC2626) with crisp pulsing brightness
        let pulse = 0.5 + 0.5 * sin(Double(tick) * 0.9)
        let redVal = CGFloat(220.0 + pulse * 22.0) / 255.0
        let greenVal = CGFloat(38.0 + pulse * 14.0) / 255.0
        let blueVal = CGFloat(38.0 + pulse * 14.0) / 255.0
        ctx.setFillColor(UIColor(red: redVal, green: greenVal, blue: blueVal, alpha: 1.0).cgColor)
        ctx.fill(rect)

        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.26).cgColor)
        ctx.setLineWidth(2.5)
        ctx.stroke(rect.insetBy(dx: 1.25, dy: 1.25))

        // 2. Left/Center: Animated Pure WHITE Ringing Bell (-18° <-> +18° at 6 fps) + Sound Wave Arcs
        let bellCenter = CGPoint(x: 174, y: height * 0.5)
        let angleDeg = sin(Double(tick) * 1.45) * 18.0
        let angleRad = CGFloat(angleDeg * Double.pi / 180.0)

        let arcAlpha = CGFloat(0.45 + 0.55 * abs(sin(Double(tick) * 1.45)))
        ctx.saveGState()
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(arcAlpha).cgColor)
        ctx.setLineWidth(5.0)
        ctx.setLineCap(.round)

        ctx.addArc(center: CGPoint(x: bellCenter.x - 12, y: bellCenter.y - 4), radius: 44, startAngle: CGFloat(145 * Double.pi / 180), endAngle: CGFloat(215 * Double.pi / 180), clockwise: false)
        ctx.strokePath()
        ctx.addArc(center: CGPoint(x: bellCenter.x - 14, y: bellCenter.y - 4), radius: 58, startAngle: CGFloat(152 * Double.pi / 180), endAngle: CGFloat(208 * Double.pi / 180), clockwise: false)
        ctx.strokePath()

        ctx.addArc(center: CGPoint(x: bellCenter.x + 12, y: bellCenter.y - 4), radius: 44, startAngle: CGFloat(-35 * Double.pi / 180), endAngle: CGFloat(35 * Double.pi / 180), clockwise: false)
        ctx.strokePath()
        ctx.addArc(center: CGPoint(x: bellCenter.x + 14, y: bellCenter.y - 4), radius: 58, startAngle: CGFloat(-28 * Double.pi / 180), endAngle: CGFloat(28 * Double.pi / 180), clockwise: false)
        ctx.strokePath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.translateBy(x: bellCenter.x, y: bellCenter.y - 22)
        ctx.rotate(by: angleRad)
        ctx.setFillColor(UIColor.white.cgColor)

        let bellPath = UIBezierPath()
        bellPath.append(UIBezierPath(ovalIn: CGRect(x: -7, y: -9, width: 14, height: 14)))
        bellPath.move(to: CGPoint(x: 0, y: 0))
        bellPath.addCurve(to: CGPoint(x: -27, y: 31), controlPoint1: CGPoint(x: -20, y: 2), controlPoint2: CGPoint(x: -26, y: 15))
        bellPath.addLine(to: CGPoint(x: -35, y: 49))
        bellPath.addQuadCurve(to: CGPoint(x: -30, y: 55), controlPoint: CGPoint(x: -36, y: 55))
        bellPath.addLine(to: CGPoint(x: 30, y: 55))
        bellPath.addQuadCurve(to: CGPoint(x: 35, y: 49), controlPoint: CGPoint(x: 36, y: 55))
        bellPath.addLine(to: CGPoint(x: 27, y: 31))
        bellPath.addCurve(to: CGPoint(x: 0, y: 0), controlPoint1: CGPoint(x: 26, y: 15), controlPoint2: CGPoint(x: 20, y: 2))
        bellPath.close()
        ctx.addPath(bellPath.cgPath)
        ctx.fillPath()
        ctx.fillEllipse(in: CGRect(x: -9, y: 58, width: 18, height: 14))
        ctx.restoreGState()

        // 3. Right: Large Bold Pure WHITE Countdown Number (`30` .. `0`) — ZERO Words!
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let countText = "\(countdownSeconds)"
        let countStyle = NSMutableParagraphStyle()
        countStyle.alignment = .right
        let countAttr: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 84, weight: .black),
            .foregroundColor: UIColor.white,
            .paragraphStyle: countStyle
        ]
        countText.draw(in: CGRect(x: 310, y: (height - 96) * 0.5, width: width - 356, height: 100), withAttributes: countAttr)
    }

    // MARK: - CMSampleBuffer Creation with Immediate Display Attachment

    private func makeImmediateSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var formatDesc: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let format = formatDesc else { return nil }

        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 4),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let buffer = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return buffer
    }

    // MARK: - Background Silent PCM Mix Session (Never Interrupts Spotify / Apple Music)

    private func activateSilentMixAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if silentMixPlayer == nil {
                let wav = WavFileSynthesizer.makeSilentWavData(durationSeconds: 1.0)
                let player = try AVAudioPlayer(data: wav)
                player.numberOfLoops = -1
                player.volume = 0.0
                player.prepareToPlay()
                player.play()
                silentMixPlayer = player
            } else if !(silentMixPlayer?.isPlaying ?? false) {
                silentMixPlayer?.play()
            }
        } catch {
            print("[FocusPiPManager] Audio session notice: \(error.localizedDescription)")
        }
    }

    private func deactivateMixAudioSessionIfIdle() {
        // Never deactivate if a morning Wake Alarm or Focus Warning audio is actively playing
        if AlarmAudioManager.shared.isWakeSirenActive || AlarmAudioManager.shared.isFocusWarningActive {
            return
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}

// MARK: - AVPictureInPictureControllerDelegate & SampleBufferPlaybackDelegate

extension FocusPiPManager: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = true
            self.enqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = false
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor in
            self.isPiPActive = false
            if PhotoProofScheduler.shared.hasActiveCheckIn {
                // Immediately route straight into PhotoProofCaptureSheet (already published as activeCaptureRequest)
                FocusAutoSessionEngine.shared.shouldPresentTimerSheet = false
            } else if FocusAutoSessionEngine.shared.hasLiveSession {
                FocusAutoSessionEngine.shared.shouldPresentTimerSheet = true
            }
            completionHandler(true)
        }
    }
}

extension FocusPiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        Task { @MainActor in
            guard FocusAutoSessionEngine.shared.hasLiveSession else {
                self.stopAndDisarmPiP()
                return
            }
            FocusAutoSessionEngine.shared.setActiveTracking(playing)
            self.playbackStateBox.isPaused = !playing
            pictureInPictureController.invalidatePlaybackState()
            self.enqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        playbackStateBox.isPaused
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
