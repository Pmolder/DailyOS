import SwiftUI
import AVFoundation
import UIKit

/// Live `AVFoundation` barcode & QR registration sheet for the Alarm Editor's Secondary Main Task.
/// Supports `.ean13`, `.ean8`, `.upce`, `.code128`, `.code39`, `.code93`, `.pdf417`, `.qr`, and `.dataMatrix`
/// with a dedicated Torch / Flashlight toggle.
struct BarcodeScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var scanner = QRScannerController()
    @State private var didCapture: Bool = false
    @State private var capturedPreview: String? = nil

    let onScanned: (String) -> Void

    var body: some View {
        ZStack {
            DailyOSTheme.canvas.ignoresSafeArea()

            VStack(spacing: 16) {
                // Header
                HStack {
                    FrostedCircleButton(icon: "xmark", size: 36) {
                        scanner.stopScanning()
                        dismiss()
                    }
                    Spacer()
                    Text("Scan Target Barcode")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                    Spacer()
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        scanner.toggleTorch()
                    } label: {
                        Image(systemName: scanner.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(scanner.isTorchOn ? Color.black : Color.white)
                            .frame(width: 36, height: 36)
                            .background(
                                scanner.isTorchOn ? SolarTheme.solarBright : DailyOSTheme.inputSurface,
                                in: Circle()
                            )
                            .overlay(Circle().stroke(DailyOSTheme.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(scanner.isTorchOn ? "Turn Off Flashlight" : "Turn On Flashlight")
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)

                Text("Scan any item outside your bedroom (toothpaste, soap, coffee) to force yourself out of bed right after Stage 1.")
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(DailyOSTheme.eyebrow)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)

                // Live Camera Viewfinder + Solar-Orange Reticle
                ZStack {
                    CameraPreviewView(session: scanner.captureSession)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .stroke(didCapture ? DailyOSTheme.emerald : SolarTheme.solarCore, lineWidth: 2.5)
                        )

                    // Reticle frame
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            didCapture ? DailyOSTheme.emerald : SolarTheme.solarGold,
                            style: StrokeStyle(lineWidth: 3, dash: didCapture ? [] : [12, 8])
                        )
                        .frame(width: 245, height: 155)
                        .shadow(color: (didCapture ? DailyOSTheme.emerald : SolarTheme.solarCore).opacity(0.45), radius: 10)

                    // Bottom live status bar
                    VStack {
                        Spacer()
                        HStack(spacing: 8) {
                            Image(systemName: didCapture ? "checkmark.circle.fill" : "barcode.viewfinder")
                                .foregroundStyle(didCapture ? DailyOSTheme.emerald : SolarTheme.solarGold)
                            Text(capturedPreview != nil ? "Captured: \(maskedCode(capturedPreview!))" : scanner.statusMessage)
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                .foregroundStyle(didCapture ? DailyOSTheme.emerald : Color.white)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .background(Color.black.opacity(0.76))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(.horizontal, 18)

                // Torch CTA pill
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    scanner.toggleTorch()
                } label: {
                    Label(
                        scanner.isTorchOn ? "Turn Off Flashlight" : "Turn On Flashlight",
                        systemImage: scanner.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill"
                    )
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(scanner.isTorchOn ? Color.black : SolarTheme.solarBright)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(
                        scanner.isTorchOn ? SolarTheme.solarBright : SolarTheme.solarCore.opacity(0.16),
                        in: Capsule()
                    )
                    .overlay(Capsule().stroke(SolarTheme.solarCore.opacity(0.45), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 18)
                .padding(.bottom, 16)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            didCapture = false
            capturedPreview = nil
            scanner.onPayloadScanned = { payload in
                let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !didCapture, !trimmed.isEmpty else { return }
                didCapture = true
                capturedPreview = trimmed
                scanner.stopScanning()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    onScanned(trimmed)
                    dismiss()
                }
            }
            scanner.startScanning()
        }
        .onDisappear {
            scanner.stopScanning()
        }
    }

    private func maskedCode(_ raw: String) -> String {
        if raw.count <= 4 { return raw }
        return "••••\(raw.suffix(4))"
    }
}
