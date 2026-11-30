import SwiftUI
import UIKit

/// Ultra-minimalistic Scheduled Task 3-Min Escalation Screen:
/// - Plays `AlarmAudioManager.shared.startTaskEscalationRamp()` (`1% → 50%` hardware volume over `30s`)
/// - Primary emerald CTA immediately silences audio and starts the Focus session
/// - Tactile `Extra 2 min` ready buffer pill immediately silences audio, closes the screen for 2 full minutes,
///   and schedules an exact `+2 min` return trigger (foreground auto-reopen + background/locked alert)
/// - Clean top-right `×` dismiss button so the user is never trapped
struct TaskEscalationSheet: View {
    let escalation: FocusAutoSessionEngine.ActiveTaskEscalation

    @ObservedObject private var sessionEngine = FocusAutoSessionEngine.shared
    @ObservedObject private var audioManager = AlarmAudioManager.shared
    @State private var bellPulse: Bool = false

    private var rampFraction: Double {
        min(1.0, max(0.0, Double(audioManager.focusWarningVolumeFraction) / 0.50))
    }

    var body: some View {
        ZStack {
            DailyOSTheme.canvas.ignoresSafeArea()

            RadialGradient(
                colors: [DailyOSTheme.solarAccent.opacity(0.16), Color.clear],
                center: .center,
                startRadius: 30,
                endRadius: 280
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                // Top Bar: Time Window Eyebrow + Subtle Escape Close Button
                HStack {
                    Color.clear.frame(width: 38, height: 38)

                    Spacer()

                    Text(escalation.timeWindowLabel)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .tracking(1.4)
                        .monospacedDigit()
                        .foregroundStyle(DailyOSTheme.eyebrow)

                    Spacer()

                    FrostedCircleButton(icon: "xmark", size: 38, tint: DailyOSTheme.eyebrow) {
                        sessionEngine.dismissTaskEscalation(escalation)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                Spacer()

                // Minimalist Centerpiece
                VStack(spacing: 22) {
                    ZStack {
                        OrganicBreathingAura(color: DailyOSTheme.solarAccent, diameter: 240)

                        Circle()
                            .fill(DailyOSTheme.solarAccent.opacity(0.14))
                            .frame(width: 96, height: 96)
                            .overlay(
                                Circle().stroke(DailyOSTheme.solarAccent.opacity(0.65), lineWidth: 2)
                            )
                            .scaleEffect(bellPulse ? 1.05 : 0.96)

                        Image(systemName: escalation.requiresPhotoProof ? "camera.fill" : "bell.and.waves.left.and.right.fill")
                            .font(.system(size: 36, weight: .semibold))
                            .foregroundStyle(DailyOSTheme.solarAccent)
                    }

                    VStack(spacing: 8) {
                        Text(escalation.title)
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)

                        if !escalation.cue.isEmpty {
                            Text(escalation.cue)
                                .font(.system(size: 14, weight: .medium, design: .rounded))
                                .foregroundStyle(DailyOSTheme.eyebrow)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                        }
                    }

                    // Minimal Volume Ramp Hairline (1% → 50% over 30s)
                    if audioManager.isFocusWarningActive {
                        VStack(spacing: 6) {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(Color.white.opacity(0.10))
                                    Capsule()
                                        .fill(DailyOSTheme.solarAccent)
                                        .frame(width: max(8, geo.size.width * CGFloat(rampFraction)))
                                        .animation(.linear(duration: 0.2), value: rampFraction)
                                }
                            }
                            .frame(width: 160, height: 4)

                            Text("\(Int(round(audioManager.focusWarningVolumeFraction * 100)))%")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .contentTransition(.numericText())
                                .foregroundStyle(DailyOSTheme.eyebrow)
                        }
                    }
                }

                Spacer()

                // Bottom Controls: Primary Start CTA + Tactile "Extra 2 min" Ready Buffer Pill
                VStack(spacing: 12) {
                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        sessionEngine.startTaskFromEscalation(escalation)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: escalation.requiresPhotoProof ? "camera.fill" : "play.fill")
                                .font(.system(size: 15, weight: .bold))
                            Text(escalation.requiresPhotoProof ? "Capture & Start" : "Start Task")
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(DailyOSTheme.emerald, in: Capsule())
                        .shadow(color: DailyOSTheme.emerald.opacity(0.35), radius: 14)
                    }
                    .buttonStyle(MidnightPressButtonStyle())

                    Button {
                        sessionEngine.triggerExtra2MinFromEscalation(escalation)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 14, weight: .semibold))
                            Text("Extra 2 min")
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(DailyOSTheme.buttonSurface, in: Capsule())
                        .overlay(Capsule().stroke(DailyOSTheme.buttonStroke, lineWidth: 1))
                    }
                    .buttonStyle(MidnightPressButtonStyle())
                    .accessibilityLabel("Extra 2 min ready buffer")
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 34)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            SystemVolumeController.shared.ensureMountedInKeyWindow()
            withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) {
                bellPulse = true
            }
        }
    }
}
