import SwiftUI
import Combine
import UIKit

/// Midnight Obsidian live camera check-in sheet (v4.6.0):
/// - Clean subtle top-right `×` escape button (stops audio/haptics and closes cleanly — never traps user)
/// - Tactile `Extra 2 min` ready buffer pill (silences audio/haptics, closes for 2 full min, schedules exact +2m return)
/// - No Gemini API key = immediately accepts ANY picture locally (`Verified ✓`, dismisses within 0.55s)
/// - Offline / network error = gracefully accepts locally so user can never get soft-locked
struct PhotoProofCaptureSheet: View {
    let request: ActivePhotoProofRequest

    @ObservedObject private var scheduler = PhotoProofScheduler.shared
    @StateObject private var cameraVM = LivePhotoCaptureViewModel()

    @State private var remainingSeconds: Int
    @State private var totalWindowSeconds: Int
    @State private var isBuzzMuted: Bool = false
    @State private var isSubmitting: Bool = false
    @State private var statusFeedback: String? = nil
    @State private var statusIsError: Bool = false
    @State private var statusIsVerified: Bool = false

    private let countdownTick = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()
    private let hapticTick = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    init(request: ActivePhotoProofRequest) {
        self.request = request
        let secsLeft = max(1, Int(ceil(request.deadline.timeIntervalSinceNow)))
        let configured = max(secsLeft, PhotoProofSettings.photoCaptureSeconds)
        _remainingSeconds = State(initialValue: secsLeft)
        _totalWindowSeconds = State(initialValue: configured)
    }

    private var ringProgress: Double {
        guard totalWindowSeconds > 0 else { return 0 }
        return max(0.0, min(1.0, Double(remainingSeconds) / Double(totalWindowSeconds)))
    }

    private var countdownAccent: Color {
        if statusIsVerified { return DailyOSTheme.emerald }
        return remainingSeconds <= 10 ? Color(hex: "#FF6B6B") : DailyOSTheme.skyGlow
    }

    var body: some View {
        ZStack {
            DailyOSTheme.canvas.ignoresSafeArea()

            VStack(spacing: 16) {
                // Top Bar: Countdown Ring + Task Title + Mute Buzz + Subtle Escape Close (`×`)
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.09), lineWidth: 3.5)
                            .frame(width: 48, height: 48)
                        Circle()
                            .trim(from: 0, to: ringProgress)
                            .stroke(countdownAccent, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 48, height: 48)
                            .shadow(color: countdownAccent.opacity(0.55), radius: 6)
                            .animation(.linear(duration: 0.9), value: ringProgress)
                        Text("\(remainingSeconds)s")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .foregroundStyle(countdownAccent)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("PHOTO CHECK-IN")
                            .eyebrowStyle()
                        Text(request.taskTitle)
                            .font(.system(size: 17, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    FrostedCircleButton(
                        icon: isBuzzMuted ? "bell.slash.fill" : "bell.and.waves.left.and.right",
                        size: 36,
                        tint: isBuzzMuted ? DailyOSTheme.eyebrow : countdownAccent
                    ) {
                        isBuzzMuted.toggle()
                    }

                    // Always-available subtle escape hatch so camera sheet can NEVER soft-lock
                    FrostedCircleButton(
                        icon: "xmark",
                        size: 36,
                        tint: DailyOSTheme.eyebrow
                    ) {
                        isBuzzMuted = true
                        cameraVM.stopSession()
                        scheduler.markMissedAndDismiss(request)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)

                // Concise Feedback Banner
                if let statusFeedback {
                    HStack(spacing: 8) {
                        if isSubmitting {
                            ProgressView().tint(DailyOSTheme.skyGlow)
                        } else {
                            Image(systemName: statusIsVerified ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(statusIsVerified ? DailyOSTheme.emerald : Color(hex: "#FF6B6B"))
                        }
                        Text(statusFeedback)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(statusIsVerified ? DailyOSTheme.emerald : (statusIsError ? Color(hex: "#FF6B6B") : Color.white))
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .ambientCard(
                        accent: statusIsVerified ? DailyOSTheme.emerald : (statusIsError ? Color(hex: "#FF6B6B") : DailyOSTheme.skyGlow),
                        cornerRadius: 14,
                        washOpacity: 0.14
                    )
                    .padding(.horizontal, 18)
                }

                // Live Rounded Camera Viewfinder
                ZStack {
                    if let captured = cameraVM.capturedImage {
                        Image(uiImage: captured)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: 410)
                            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 24, style: .continuous)
                                    .stroke(countdownAccent, lineWidth: 2)
                            )
                    } else {
                        CameraPreviewView(session: cameraVM.captureSession)
                            .frame(maxWidth: .infinity, maxHeight: 410)
                            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 24, style: .continuous)
                                    .stroke(countdownAccent.opacity(0.65), lineWidth: 2)
                            )
                    }

                    if statusIsVerified {
                        Circle()
                            .fill(DailyOSTheme.emerald.opacity(0.22))
                            .frame(width: 92, height: 92)
                            .overlay(Circle().stroke(DailyOSTheme.emerald, lineWidth: 3))
                            .overlay(
                                Image(systemName: "checkmark")
                                    .font(.system(size: 40, weight: .black))
                                    .foregroundStyle(DailyOSTheme.emerald)
                            )
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 18)

                Spacer(minLength: 0)

                // Tactile "Extra 2 min" Ready Buffer Pill (Tasks ONLY)
                if !statusIsVerified && !isSubmitting {
                    Button {
                        isBuzzMuted = true
                        cameraVM.stopSession()
                        scheduler.triggerExtra2Min(for: request)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 13, weight: .semibold))
                            Text("Extra 2 min")
                                .font(.system(size: 13.5, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(Color.white.opacity(0.92))
                        .padding(.horizontal, 18)
                        .frame(height: 38)
                        .background(DailyOSTheme.buttonSurface, in: Capsule())
                        .overlay(Capsule().stroke(DailyOSTheme.buttonStroke, lineWidth: 1))
                    }
                    .buttonStyle(MidnightPressButtonStyle())
                }

                // Bottom Action Controls
                if let captured = cameraVM.capturedImage {
                    HStack(spacing: 12) {
                        Button {
                            statusFeedback = nil
                            statusIsError = false
                            cameraVM.retakePhoto()
                        } label: {
                            Label("Retake", systemImage: "arrow.counterclockwise")
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                .foregroundStyle(Color.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .background(DailyOSTheme.buttonSurface, in: Capsule())
                                .overlay(Capsule().stroke(DailyOSTheme.buttonStroke, lineWidth: 1))
                        }
                        .buttonStyle(MidnightPressButtonStyle())
                        .disabled(isSubmitting || statusIsVerified)

                        Button {
                            submitPhoto(captured)
                        } label: {
                            HStack(spacing: 8) {
                                if isSubmitting {
                                    ProgressView().tint(.black)
                                } else {
                                    Image(systemName: "checkmark")
                                }
                                Text(isSubmitting ? "Checking..." : "Confirm")
                                    .font(.system(size: 15, weight: .bold, design: .rounded))
                            }
                            .foregroundStyle(Color.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(DailyOSTheme.emerald, in: Capsule())
                        }
                        .buttonStyle(MidnightPressButtonStyle())
                        .disabled(isSubmitting || statusIsVerified)
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 22)
                } else {
                    HStack(spacing: 36) {
                        Button {
                            isBuzzMuted = true
                            cameraVM.stopSession()
                            scheduler.markMissedAndDismiss(request)
                        } label: {
                            Text("Skip")
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                .foregroundStyle(DailyOSTheme.eyebrow)
                                .frame(width: 52, height: 52)
                                .background(DailyOSTheme.buttonSurface, in: Circle())
                        }
                        .buttonStyle(MidnightPressButtonStyle())

                        // Large Tactile Shutter Button
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            cameraVM.takeLivePhoto()
                        } label: {
                            ZStack {
                                Circle()
                                    .stroke(Color.white, lineWidth: 4)
                                    .frame(width: 78, height: 78)
                                Circle()
                                    .fill(countdownAccent)
                                    .frame(width: 64, height: 64)
                                Image(systemName: "camera.fill")
                                    .font(.system(size: 24, weight: .bold))
                                    .foregroundStyle(Color.black)
                            }
                        }
                        .buttonStyle(MidnightPressButtonStyle())
                        .disabled(cameraVM.isCapturing)

                        FrostedCircleButton(icon: "arrow.triangle.2.circlepath.camera", size: 52) {
                            cameraVM.switchCamera()
                        }
                    }
                    .padding(.bottom, 22)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            cameraVM.checkPermissionAndStart()
            fireHapticBuzz()
        }
        .onDisappear {
            cameraVM.stopSession()
        }
        .onReceive(countdownTick) { _ in
            guard !isSubmitting && !statusIsVerified else { return }
            let left = Int(ceil(request.deadline.timeIntervalSinceNow))
            if left > 0 {
                remainingSeconds = left
            } else {
                remainingSeconds = 0
                cameraVM.stopSession()
                scheduler.markMissedAndDismiss(request)
            }
        }
        .onReceive(hapticTick) { _ in
            guard !isBuzzMuted && !isSubmitting && !statusIsVerified && cameraVM.capturedImage == nil else { return }
            fireHapticBuzz()
        }
    }

    private func fireHapticBuzz() {
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    private func submitPhoto(_ image: UIImage) {
        let savedKey = KeychainService.loadGeminiAPIKey().trimmingCharacters(in: .whitespacesAndNewlines)

        // No Gemini API key = immediately accept ANY picture locally within 0.55s (never calls network, never rejects!)
        if savedKey.isEmpty {
            acceptPhotoLocallyAndDismiss(message: "Verified ✓")
            return
        }

        isSubmitting = true
        statusIsError = false
        statusFeedback = "Verifying..."

        Task {
            let result = await GeminiVisionService.verifyFocusPhoto(
                image: image,
                taskTitle: request.taskTitle,
                taskDescription: request.taskNotes
            )

            await MainActor.run {
                isSubmitting = false
                if result.verified || result.noAPIKeyConfigured || result.usedOfflineFallback {
                    acceptPhotoLocallyAndDismiss(message: "Verified ✓")
                } else {
                    statusIsError = true
                    statusFeedback = result.reason
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    cameraVM.retakePhoto()
                }
            }
        }
    }

    private func acceptPhotoLocallyAndDismiss(message: String) {
        isBuzzMuted = true
        isSubmitting = false
        withAnimation(ProMotionSpring.pop) {
            statusIsVerified = true
        }
        statusIsError = false
        statusFeedback = message
        AlarmAudioManager.shared.stopTaskEscalationRamp()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        cameraVM.stopSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            scheduler.markVerifiedAndDismiss(request)
        }
    }
}
