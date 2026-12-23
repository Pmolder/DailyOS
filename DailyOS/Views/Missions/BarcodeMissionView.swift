import SwiftUI
import AVFoundation
import AudioToolbox
import UIKit

/// Stage 1B Secondary Main Task: Full-screen Barcode / QR Scan mission fired IMMEDIATELY after Stage 1 (e.g., Squats).
/// - 20-second walk grace timer pauses wake audio so the user can walk out of their room.
/// - If 20s expires without scanning the exact matching barcode, immediately ramps alarm audio 0% -> 100%
///   (backed by `AlarmAudioManager`'s 1-second playback watchdog) until the exact barcode is scanned.
/// - Includes a tiny low-contrast `Lost barcode?` anti-brick fallback requiring manual typing of a random
///   20-character alphanumeric code with clipboard paste completely blocked.
struct BarcodeMissionView: View {
    let targetBarcodeValue: String
    let targetBarcodeLabel: String
    let allowCancelWhenNotGuidedAccess: Bool
    let onDismissUnblocked: () -> Void
    let onCompleted: (String) -> Void

    @ObservedObject private var alarmEngine = AlarmEngine.shared
    @ObservedObject private var audioManager = AlarmAudioManager.shared
    @StateObject private var scanner = QRScannerController()

    @State private var graceStartDate: Date = Date()
    @State private var graceSecondsRemaining: Double = 20.0
    @State private var graceExpiredRamping: Bool = false
    @State private var feedbackState: FeedbackState = .idle
    @State private var didComplete: Bool = false

    // Anti-brick emergency override state (no-paste random 20-char code)
    @State private var showingEmergencyOverride: Bool = false
    @State private var emergencyCode: String = BarcodeMissionView.generateEmergencyCode(length: 20)
    @State private var emergencyInput: String = ""
    @State private var emergencyMismatchFlash: Bool = false

    private let tickTimer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private enum FeedbackState: Equatable {
        case idle
        case wrongItem
        case matched
    }

    private var cleanLabel: String {
        let trimmed = targetBarcodeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Target Barcode" : trimmed
    }

    var body: some View {
        ZStack {
            // Live full-screen camera background
            CameraPreviewView(session: scanner.captureSession)
                .ignoresSafeArea()

            // Subtle dark vignette for legibility
            LinearGradient(
                colors: [
                    Color.black.opacity(0.74),
                    Color.black.opacity(0.18),
                    Color.black.opacity(0.84)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            // Wrong-item red flash / Matched emerald flash overlay
            if feedbackState == .wrongItem {
                Color.red.opacity(0.32)
                    .ignoresSafeArea()
                    .transition(.opacity)
            } else if feedbackState == .matched {
                DailyOSTheme.emerald.opacity(0.34)
                    .ignoresSafeArea()
                    .transition(.opacity)
            }

            VStack(spacing: 16) {
                // Top HUD: 20s Walk Grace / Audio Ramp + Torch + Unblocked Dismiss
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: graceExpiredRamping ? "speaker.wave.3.fill" : "figure.walk")
                        if graceExpiredRamping {
                            Text("ALARM \(Int(round(audioManager.currentTargetVolumeFraction * 100)))%")
                                .monospacedDigit()
                        } else {
                            Text("WALK GRACE: \(Int(ceil(max(0, graceSecondsRemaining))))s")
                                .monospacedDigit()
                        }
                    }
                    .font(.system(size: 12, weight: .black, design: .rounded))
                    .foregroundStyle(graceExpiredRamping ? Color.white : SolarTheme.solarGold)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        graceExpiredRamping ? Color.red.opacity(0.92) : Color.black.opacity(0.75),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().stroke(
                            graceExpiredRamping ? Color.red : SolarTheme.solarCore.opacity(0.6),
                            lineWidth: 1
                        )
                    )

                    Spacer()

                    // Torch / Flashlight toggle
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        scanner.toggleTorch()
                    } label: {
                        Image(systemName: scanner.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(scanner.isTorchOn ? Color.black : Color.white)
                            .frame(width: 40, height: 40)
                            .background(
                                scanner.isTorchOn ? SolarTheme.solarBright : Color.black.opacity(0.72),
                                in: Circle()
                            )
                            .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(scanner.isTorchOn ? "Turn Off Flashlight" : "Turn On Flashlight")

                    if allowCancelWhenNotGuidedAccess {
                        Button {
                            scanner.stopScanning()
                            onDismissUnblocked()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 36, height: 36)
                                .background(Color.black.opacity(0.72), in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 12)

                // Stage 1B Target Banner
                VStack(spacing: 4) {
                    Text("SECONDARY MAIN TASK • STAGE 1B")
                        .font(.system(size: 10.5, weight: .black, design: .rounded))
                        .tracking(1.1)
                        .foregroundStyle(SolarTheme.solarGold)

                    Text("Scan: \(cleanLabel)")
                        .font(.system(size: 26, weight: .black, design: .rounded))
                        .foregroundStyle(Color.white)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(SolarTheme.solarCore.opacity(0.45), lineWidth: 1)
                )

                Spacer()

                // Center Solar-Orange Scanning Reticle
                ZStack {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(
                            reticleColor,
                            style: StrokeStyle(lineWidth: 3.5, dash: feedbackState == .matched ? [] : [14, 9])
                        )
                        .frame(width: 260, height: 165)
                        .shadow(color: reticleColor.opacity(0.55), radius: 14)

                    if feedbackState == .matched {
                        VStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 46, weight: .bold))
                                .foregroundStyle(DailyOSTheme.emerald)
                            Text("VERIFIED")
                                .font(.system(size: 14, weight: .black, design: .rounded))
                                .foregroundStyle(DailyOSTheme.emerald)
                        }
                    }
                }

                // Live Match / Mismatch Status Pill
                Group {
                    if feedbackState == .wrongItem {
                        Label("Wrong item — scan \(cleanLabel)", systemImage: "xmark.octagon.fill")
                            .font(.system(size: 14, weight: .black, design: .rounded))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color.red.opacity(0.92), in: Capsule())
                    } else if feedbackState == .matched {
                        Label("\(cleanLabel) scanned — advancing…", systemImage: "checkmark.seal.fill")
                            .font(.system(size: 14, weight: .black, design: .rounded))
                            .foregroundStyle(Color.black)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(DailyOSTheme.emerald, in: Capsule())
                    } else {
                        Text(graceExpiredRamping
                             ? "Walk grace expired — alarm ramping 0% → 100% until scanned!"
                             : "Walk to \(cleanLabel) and align barcode inside the frame")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.white.opacity(0.9))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(Color.black.opacity(0.72), in: Capsule())
                    }
                }

                Spacer()

                // Anti-Brick Emergency Override Trigger (tiny low-contrast footer)
                Button {
                    emergencyCode = Self.generateEmergencyCode(length: 20)
                    emergencyInput = ""
                    emergencyMismatchFlash = false
                    showingEmergencyOverride = true
                } label: {
                    Text("Lost barcode?")
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.36))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 10)
            }
            .padding(.horizontal, 18)

            // Anti-Brick Emergency 20-Character Manual Typing Overlay (No Paste Allowed)
            if showingEmergencyOverride {
                emergencyOverrideModal
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            graceStartDate = Date()
            graceSecondsRemaining = 20.0
            graceExpiredRamping = false
            feedbackState = .idle
            didComplete = false
            _ = alarmEngine.silenceForChallenge()

            scanner.onPayloadScanned = { payload in
                handleScannedBarcode(payload)
            }
            scanner.startScanning()
        }
        .onDisappear {
            scanner.stopScanning()
        }
        .onReceive(tickTimer) { _ in
            guard !didComplete else { return }
            let elapsed = Date().timeIntervalSince(graceStartDate)
            graceSecondsRemaining = max(0.0, 20.0 - elapsed)
            if graceSecondsRemaining <= 0.0 && !graceExpiredRamping {
                graceExpiredRamping = true
                alarmEngine.startBarcodeTimeoutFullRamp()
            }
        }
    }

    private var reticleColor: Color {
        switch feedbackState {
        case .idle: return SolarTheme.solarGold
        case .wrongItem: return Color.red
        case .matched: return DailyOSTheme.emerald
        }
    }

    private func handleScannedBarcode(_ payload: String) {
        guard !didComplete else { return }
        let scanned = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = targetBarcodeValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scanned.isEmpty else { return }

        if scanned == target {
            didComplete = true
            scanner.stopScanning()
            _ = alarmEngine.silenceForChallenge()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            withAnimation(.easeOut(duration: 0.2)) {
                feedbackState = .matched
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                onCompleted("Scanned \(cleanLabel)")
            }
        } else {
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            withAnimation(.easeOut(duration: 0.15)) {
                feedbackState = .wrongItem
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                if !didComplete && feedbackState == .wrongItem {
                    withAnimation(.easeOut(duration: 0.2)) {
                        feedbackState = .idle
                    }
                }
            }
        }
    }

    // MARK: - Anti-Brick Emergency Override Modal (20-Char Exact Manual Entry, Paste Disabled)

    private var emergencyOverrideModal: some View {
        ZStack {
            Color.black.opacity(0.86).ignoresSafeArea()

            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("EMERGENCY BARCODE OVERRIDE")
                        .font(.system(size: 11, weight: .black, design: .rounded))
                        .tracking(1.0)
                        .foregroundStyle(SolarTheme.solarGold)
                    Spacer()
                    Button {
                        showingEmergencyOverride = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 30, height: 30)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                Text("Type this exact 20-character code manually to bypass a lost or thrown-away barcode (paste disabled):")
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.8))

                Text(emergencyCode)
                    .font(.system(size: 18, weight: .black, design: .monospaced))
                    .foregroundStyle(SolarTheme.solarBright)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .padding(.horizontal, 10)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(SolarTheme.solarCore.opacity(0.45), lineWidth: 1)
                    )

                NoPasteCodeTextField(
                    text: $emergencyInput,
                    placeholder: "Type 20 characters…"
                )
                .frame(height: 46)
                .padding(.horizontal, 12)
                .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(emergencyMismatchFlash ? Color.red : DailyOSTheme.hairline, lineWidth: 1.5)
                )

                HStack {
                    Text("\(emergencyInput.count) / 20 characters")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(DailyOSTheme.eyebrow)
                    Spacer()
                    if emergencyMismatchFlash {
                        Text("Code does not match")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.red)
                    }
                }

                Button {
                    if emergencyInput.uppercased() == emergencyCode {
                        didComplete = true
                        showingEmergencyOverride = false
                        scanner.stopScanning()
                        _ = alarmEngine.silenceForChallenge()
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        onCompleted("Emergency override verified")
                    } else {
                        emergencyMismatchFlash = true
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                    }
                } label: {
                    Text("Verify & Continue")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(SolarTheme.solarBright, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(20)
            .background(Color(red: 0.08, green: 0.08, blue: 0.10), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(Color.white.opacity(0.14), lineWidth: 1)
            )
            .padding(.horizontal, 22)
        }
    }

    private static func generateEmergencyCode(length: Int) -> String {
        // Unambiguous uppercase alphanumeric alphabet (excludes O/0 and I/1/L)
        let chars = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
        return String((0..<length).map { _ in chars.randomElement()! })
    }
}

// MARK: - Strict Paste-Blocked UITextField Representable

private final class PasteBlockedUITextField: UITextField {
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)) ||
            action == #selector(UIResponderStandardEditActions.pasteAndMatchStyle(_:)) ||
            action == #selector(UIResponderStandardEditActions.pasteAndGo(_:)) ||
            action == #selector(UIResponderStandardEditActions.pasteAndSearch(_:)) {
            return false
        }
        return super.canPerformAction(action, withSender: sender)
    }
}

private struct NoPasteCodeTextField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeUIView(context: Context) -> UITextField {
        let tf = PasteBlockedUITextField()
        tf.delegate = context.coordinator
        tf.placeholder = placeholder
        tf.textColor = .white
        tf.tintColor = .systemOrange
        tf.font = .monospacedSystemFont(ofSize: 15, weight: .bold)
        tf.autocapitalizationType = .allCharacters
        tf.autocorrectionType = .no
        tf.spellCheckingType = .no
        tf.smartQuotesType = .no
        tf.smartDashesType = .no
        tf.smartInsertDeleteType = .no
        tf.keyboardType = .asciiCapable
        tf.returnKeyType = .done
        tf.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        return tf
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        @Binding var text: String

        init(text: Binding<String>) {
            _text = text
        }

        func textField(
            _ textField: UITextField,
            shouldChangeCharactersIn range: NSRange,
            replacementString string: String
        ) -> Bool {
            // Reject multi-character paste or autofill bursts; allow single-char typing and backspace only
            if string.count > 1 {
                return false
            }
            let current = textField.text ?? ""
            guard let swiftRange = Range(range, in: current) else { return false }
            let next = current.replacingCharacters(in: swiftRange, with: string)
            return next.count <= 20
        }

        @objc func editingChanged(_ sender: UITextField) {
            let cleaned = (sender.text ?? "").uppercased().filter { $0.isLetter || $0.isNumber }
            let capped = String(cleaned.prefix(20))
            if sender.text != capped {
                sender.text = capped
            }
            text = capped
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder()
            return true
        }
    }
}
