import SwiftUI
import SwiftData
import AVFoundation
import CoreMotion
import EventKit
import Photos
import UserNotifications
import UniformTypeIdentifiers
import UIKit

/// Midnight Obsidian Settings Tab: Daily Notifications, Connected Sources, Wake QR, Brain Games, Backup & Factory Reset.
struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    @ObservedObject private var alarmEngine = AlarmEngine.shared
    @ObservedObject private var alarmKitBridge = AlarmKitBridge.shared
    @ObservedObject private var notificationScheduler = NotificationScheduler.shared
    @ObservedObject private var dailyNotificationManager = DailyNotificationManager.shared
    @ObservedObject private var focusManager = FocusAccountabilityManager.shared
    @ObservedObject private var googleAuth = GoogleAuthService.shared

    // Daily Notification Studio, Weekly Recap & Calendar Filters
    @State private var showingNotificationStudio: Bool = false
    @State private var showingWeeklyRecap: Bool = false
    @State private var showingAppleCalendarFilter: Bool = false
    @State private var showingGoogleCalendarPicker: Bool = false

    // Smart Focus Photo Proof Timing Settings
    @AppStorage(PhotoProofSettings.initialMinutesKey) private var initialPhotoMinutes: Int = 2
    @AppStorage(PhotoProofSettings.intervalMinutesKey) private var photoIntervalMinutes: Int = 30
    @AppStorage(PhotoProofSettings.captureSecondsKey) private var photoCaptureSeconds: Int = 30
    @AppStorage(GoogleCalendarService.autoSyncStorageKey) private var autoSyncTasksToGoogleCalendar: Bool = true

    // Factory Reset (Two-Step Alert)
    @State private var showingResetConfirmationStep1: Bool = false
    @State private var showingResetConfirmationStep2: Bool = false
    @State private var resetSuccessBanner: String? = nil

    // Wake QR / Barcode State
    @State private var isWakeQRRegistered: Bool = WakeQRStorage.isRegistered
    @State private var wakeQRTruncated: String = WakeQRStorage.truncatedDisplay
    @State private var showingQRRegistrationSheet: Bool = false

    // Reflex Strike Threshold & Brain Game Practice Sandbox
    @State private var defaultReflexThresholdMs: Int = WakeQRStorage.defaultReflexThresholdMs
    @State private var practiceBrainGame: BrainGameMode?
    @State private var lastPracticeSummary: String?
    @State private var isClearingGhostAlarms: Bool = false
    @State private var isResyncingAlarmKit: Bool = false
    @State private var ghostAlarmResetMessage: String? = nil

    // Google Integration State
    @State private var googleClientIDInput: String = ""

    // Gemini Keychain State
    @State private var geminiKeyInput: String = ""
    @State private var revealGeminiKey: Bool = false
    @State private var offlineFallbackEnabled: Bool = KeychainService.offlineVisionFallbackEnabled
    @State private var keyStatusMessage: String?

    // Backup Export/Import State
    @State private var backupStatusMessage: String?
    @State private var backupStatusIsError: Bool = false
    @State private var showingFileExporter: Bool = false
    @State private var showingFileImporter: Bool = false
    @State private var exportDocument = DailyOSBackupDocument()

    // Permissions (populated lazily in .onAppear and scenePhase == .active so no hardware APIs run at init time)
    @State private var cameraAuthStatus: AVAuthorizationStatus = .notDetermined
    @State private var calendarAuthStatus: EKAuthorizationStatus = .notDetermined
    @State private var motionAuthStatus: CMAuthorizationStatus = .notDetermined
    @State private var photosAuthStatus: PHAuthorizationStatus = .notDetermined
    @State private var queuedFocusAlertsCount: Int = 0

    var body: some View {
        NavigationStack {
            ZStack {
                DailyOSTheme.canvas.ignoresSafeArea()

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        // Top Header
                        Text("Settings")
                            .font(.system(size: 32, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .padding(.top, 6)

                        if let resetSuccessBanner {
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark.seal.fill")
                                    .foregroundStyle(DailyOSTheme.emerald)
                                Text(resetSuccessBanner)
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .foregroundStyle(DailyOSTheme.emerald)
                                Spacer()
                            }
                            .padding(14)
                            .ambientCard(accent: DailyOSTheme.emerald, cornerRadius: 16, washOpacity: 0.12)
                        }

                        // 0. Daily Notifications Studio
                        dailyNotificationsEntryCard

                        // 0b. Weekly Winter Arc Recap (Quiet Entry Row)
                        weeklyRecapEntryCard

                        // 0c. Smart Focus Photo Proof Settings
                        focusPhotoProofSettingsCard

                        // 1. Wake-Up QR / Barcode Registration
                        wakeQRCard

                        // 1b. Live Native AlarmKit Health & Next-Fire Diagnostic
                        systemAlarmKitStatusCard

                        // 2. Test Solar-Orange Wake Screen & Stage-2 Brain Games
                        wakeAndBrainSandboxCard

                        // 3. Connected Sources (Google Calendar & Tasks + Optional Apple Calendar)
                        googleIntegrationCard

                        // 4. Gemini 2.5 Flash AI Vision Keychain
                        geminiKeychainCard

                        // 5. 1-Tap SideStore JSON Backup & Restore
                        jsonBackupCard

                        // 6. Permissions & System Status
                        permissionsStatusCard

                        // 7. Danger Zone (Two-Step Factory Reset)
                        dangerZoneCard

                        // Visible Build & Feature Verification Tag
                        Text("DailyOS v4.7.0 • Compact Habits")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(DailyOSTheme.eyebrow.opacity(0.85))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 6)
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 120)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                refreshQRState()
                defaultReflexThresholdMs = WakeQRStorage.defaultReflexThresholdMs
                googleClientIDInput = googleAuth.clientID
                geminiKeyInput = KeychainService.loadGeminiAPIKey()
                offlineFallbackEnabled = KeychainService.offlineVisionFallbackEnabled
                refreshAllPermissionStatuses()
                alarmEngine.refreshGuidedAccessStatus()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    refreshAllPermissionStatuses()
                    alarmEngine.refreshGuidedAccessStatus()
                }
            }
            .sheet(isPresented: $showingQRRegistrationSheet) {
                WakeQRRegistrationSheet { scannedPayload in
                    WakeQRStorage.registeredCode = scannedPayload
                    refreshQRState()
                }
            }
            .sheet(isPresented: $showingNotificationStudio) {
                NotificationStudioView()
            }
            .sheet(isPresented: $showingWeeklyRecap) {
                WeeklyRecapSheet()
            }
            .sheet(isPresented: $showingAppleCalendarFilter) {
                AppleCalendarFilterSheet()
            }
            .sheet(isPresented: $showingGoogleCalendarPicker) {
                GoogleCalendarPickerSheet()
            }
            .alert("Reset Whole App?", isPresented: $showingResetConfirmationStep1) {
                Button("Cancel", role: .cancel) {}
                Button("Continue", role: .destructive) {
                    showingResetConfirmationStep2 = true
                }
            } message: {
                Text("You are about to erase all DailyOS data and return to factory defaults.")
            }
            .alert("Reset Everything?", isPresented: $showingResetConfirmationStep2) {
                Button("Cancel", role: .cancel) {}
                Button("Erase Everything", role: .destructive) {
                    AppResetManager.performFactoryReset(modelContext: modelContext)
                    refreshQRState()
                    googleClientIDInput = ""
                    geminiKeyInput = ""
                    offlineFallbackEnabled = false
                    defaultReflexThresholdMs = WakeQRStorage.defaultReflexThresholdMs
                    backupStatusMessage = nil
                    keyStatusMessage = nil
                    resetSuccessBanner = "DailyOS reset to factory defaults"
                }
            } message: {
                Text("This permanently erases all habits, logs, alarms, focus sessions, streak freezes, custom notifications, and connected accounts. This cannot be undone.")
            }
            .fullScreenCover(item: $practiceBrainGame) { game in
                BrainGameContainerView(
                    game: game,
                    reflexThresholdMs: defaultReflexThresholdMs,
                    isPracticeMode: true,
                    onCompleted: { summary in
                        lastPracticeSummary = summary
                        practiceBrainGame = nil
                    },
                    onCancelPractice: {
                        practiceBrainGame = nil
                    }
                )
            }
            .fileExporter(
                isPresented: $showingFileExporter,
                document: exportDocument,
                contentType: .json,
                defaultFilename: "DailyOS_Backup_\(HabitItem.dateKey())"
            ) { result in
                switch result {
                case .success:
                    backupStatusIsError = false
                    backupStatusMessage = "Exported JSON backup file successfully."
                case .failure(let error):
                    backupStatusIsError = true
                    backupStatusMessage = "Export failed: \(error.localizedDescription)"
                }
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let fileURL = urls.first else { return }
                    let accessing = fileURL.startAccessingSecurityScopedResource()
                    defer {
                        if accessing { fileURL.stopAccessingSecurityScopedResource() }
                    }
                    do {
                        let data = try Data(contentsOf: fileURL)
                        let summary = try BackupService.importJSONData(data)
                        refreshQRState()
                        backupStatusIsError = false
                        backupStatusMessage = summary
                    } catch {
                        backupStatusIsError = true
                        backupStatusMessage = "Import failed: \(error.localizedDescription)"
                    }
                case .failure(let error):
                    backupStatusIsError = true
                    backupStatusMessage = "Could not open file: \(error.localizedDescription)"
                }
            }
        }
        .preferredColorScheme(.dark)
        .environment(\.calendar, ISOWeekCalendar.current)
        .environment(\.locale, Locale(identifier: "en_GB"))
    }

    // MARK: - 0. Daily Notifications Studio Card

    private var dailyNotificationsEntryCard: some View {
        let enabledSamples = dailyNotificationManager.sampleTemplates.filter(\.isEnabled).count
        let enabledCustom = dailyNotificationManager.customNotifications.filter(\.isEnabled).count
        let totalActive = enabledSamples + enabledCustom

        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            showingNotificationStudio = true
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                Text("DAILY NOTIFICATIONS")
                    .eyebrowStyle()

                HStack(spacing: 12) {
                    iconBadge("bell.badge.fill", color: DailyOSTheme.skyGlow)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Evening Momentum & Custom Alerts")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                        Text("\(totalActive) active • Dynamic {done}/{total}, {percent}%, {streak}")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(DailyOSTheme.eyebrow)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(DailyOSTheme.eyebrow)
                }
            }
            .padding(18)
            .ambientCard(accent: DailyOSTheme.skyGlow, cornerRadius: 22, washOpacity: 0.08)
        }
        .buttonStyle(MidnightPressStyle())
    }

    // MARK: - 0b. Weekly Winter Arc Recap Entry Row (Sundays Only)

    private var isWeeklyRecapUnlockedToday: Bool {
        Calendar.current.component(.weekday, from: Date()) == 1
    }

    private var weeklyRecapEntryCard: some View {
        let unlocked = isWeeklyRecapUnlockedToday
        return Button {
            guard unlocked else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            showingWeeklyRecap = true
        } label: {
            HStack(spacing: 12) {
                iconBadge(
                    unlocked ? "sparkles" : "lock.fill",
                    color: unlocked ? DailyOSTheme.indigoGlow : DailyOSTheme.eyebrow
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text("Weekly Winter Arc Recap")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(unlocked ? Color.white : Color.white.opacity(0.65))
                    Text("7-day score, habits, focus hours & 9:16 story card")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(DailyOSTheme.eyebrow)
                        .lineLimit(1)
                }
                Spacer()
                if unlocked {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(DailyOSTheme.eyebrow)
                } else {
                    Text("Sunday")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(DailyOSTheme.eyebrow)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.06), in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                }
            }
            .padding(18)
            .ambientCard(
                accent: unlocked ? DailyOSTheme.indigoGlow : Color.white,
                cornerRadius: 22,
                washOpacity: unlocked ? 0.08 : 0.02
            )
        }
        .buttonStyle(MidnightPressStyle())
        .disabled(!unlocked)
        .opacity(unlocked ? 1.0 : 0.55)
    }

    // MARK: - 0c. Focus Photo Proof Settings Card

    private var focusPhotoProofSettingsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("FOCUS PHOTO PROOF")
                .eyebrowStyle()

            HStack(spacing: 12) {
                iconBadge("camera.badge.clock.fill", color: DailyOSTheme.emerald)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Smart Proof & Random Spot-Checks")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.white)
                    Text("Applies only to opted-in tasks & calendar events")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(DailyOSTheme.eyebrow)
                }
                Spacer()
            }

            Divider().overlay(DailyOSTheme.hairline)

            Stepper("Initial Start Photo Window: \(initialPhotoMinutes) min", value: $initialPhotoMinutes, in: 1...10, step: 1)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color.white)

            Divider().overlay(DailyOSTheme.hairline)

            Stepper("Check-In Interval & Short Threshold: \(photoIntervalMinutes) min", value: $photoIntervalMinutes, in: 10...60, step: 5)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color.white)

            Divider().overlay(DailyOSTheme.hairline)

            Stepper("Capture Countdown Window: \(photoCaptureSeconds) sec", value: $photoCaptureSeconds, in: 15...120, step: 5)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color.white)

            Text("Tasks < \(photoIntervalMinutes) min get an initial start photo + 1 hidden random mid-task spot-check. Tasks ≥ \(photoIntervalMinutes) min re-anchor every \(photoIntervalMinutes) min.")
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(DailyOSTheme.eyebrow)
        }
        .padding(18)
        .ambientCard(cornerRadius: 22)
    }

    // MARK: - 1. Wake-Up QR Card

    private var wakeQRCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("WAKE-UP QR / BARCODE")
                .eyebrowStyle()

            HStack(spacing: 12) {
                iconBadge("qrcode.viewfinder", color: DailyOSTheme.solarAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Target QR / Barcode")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.white)
                    Text(isWakeQRRegistered ? wakeQRTruncated : "Scan bathroom mirror or coffee code")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(isWakeQRRegistered ? DailyOSTheme.solarAccent : DailyOSTheme.eyebrow)
                        .lineLimit(1)
                }
                Spacer()
                Text(isWakeQRRegistered ? "Registered" : "Not Set")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(isWakeQRRegistered ? DailyOSTheme.emerald : DailyOSTheme.eyebrow)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        (isWakeQRRegistered ? DailyOSTheme.emerald : DailyOSTheme.eyebrow).opacity(0.14),
                        in: Capsule()
                    )
            }

            HStack(spacing: 10) {
                Button {
                    showingQRRegistrationSheet = true
                } label: {
                    Label(
                        isWakeQRRegistered ? "Re-Scan QR / Barcode" : "Scan & Register QR / Barcode",
                        systemImage: "camera.viewfinder"
                    )
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(DailyOSTheme.indigoGlow, in: Capsule())
                }
                .buttonStyle(MidnightPressStyle())

                if isWakeQRRegistered {
                    Button {
                        WakeQRStorage.clear()
                        refreshQRState()
                    } label: {
                        Text("Clear")
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(Color(hex: "#FF6B6B"))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .background(Color(hex: "#FF6B6B").opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(18)
        .ambientCard(cornerRadius: 22)
    }

    // MARK: - 1b. System AlarmKit Health & Next-Fire Diagnostic Card

    private var systemAlarmKitStatusCard: some View {
        let snap = alarmKitBridge.healthSnapshot
        let authColor: Color = {
            if snap.isAuthorized { return DailyOSTheme.emerald }
            if snap.isDenied { return Color(hex: "#FF6B6B") }
            return DailyOSTheme.solarAccent
        }()

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("SYSTEM ALARMKIT STATUS")
                    .eyebrowStyle()
                Spacer()
                if snap.didRecoverAfterReinstall {
                    Text("iLoader Auto-Repaired")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundStyle(DailyOSTheme.emerald)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(DailyOSTheme.emerald.opacity(0.16), in: Capsule())
                }
            }

            // Authorization Row (tappable when Denied or Not Determined)
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if snap.isDenied {
                    openSystemSettings()
                } else if snap.isNotDetermined {
                    Task {
                        _ = await alarmKitBridge.requestAuthorizationFromSettings()
                    }
                } else {
                    Task {
                        _ = await alarmKitBridge.refreshHealthSnapshot()
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    iconBadge("alarm.waves.left.and.right.fill", color: authColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AlarmKit Authorization")
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.white)
                        Text(snap.isAuthorized
                             ? "Native iOS 26 system alarms active"
                             : (snap.isDenied ? "Tap to enable in iOS Settings" : "Tap to grant permission"))
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(DailyOSTheme.eyebrow)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(snap.authorizationLabel)
                        .font(.system(size: 11.5, weight: .bold, design: .rounded))
                        .foregroundStyle(authColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(authColor.opacity(0.14), in: Capsule())
                        .overlay(Capsule().stroke(authColor.opacity(0.32), lineWidth: 1))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider().overlay(DailyOSTheme.hairline)

            // Live Armed System Alarms Row
            HStack(spacing: 12) {
                iconBadge("checkmark.shield.fill", color: snap.armedMorningCount > 0 ? DailyOSTheme.emerald : DailyOSTheme.solarAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Armed System Alarms")
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.white)
                    Text(snap.lastSyncStatus)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(DailyOSTheme.eyebrow)
                        .lineLimit(2)
                }
                Spacer(minLength: 6)
                Text(snap.armedMorningSummary)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(snap.armedMorningCount > 0 ? DailyOSTheme.emerald : DailyOSTheme.eyebrow)
            }

            Divider().overlay(DailyOSTheme.hairline)

            // Re-Sync Now + Clear Ghost System Alarms Actions
            HStack(spacing: 10) {
                Button {
                    guard !isResyncingAlarmKit else { return }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    isResyncingAlarmKit = true
                    ghostAlarmResetMessage = nil
                    Task {
                        let alarms = SharedModelContainer.shared.fetchAlarms()
                        await alarmKitBridge.verifyAndRepairMorningAlarms(alarms: alarms, forceFullRepair: true)
                        await notificationScheduler.rescheduleAll()
                        isResyncingAlarmKit = false
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isResyncingAlarmKit {
                            ProgressView().scaleEffect(0.75).tint(Color.black)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 12, weight: .bold))
                        }
                        Text("Re-Sync Now")
                            .font(.system(size: 12.5, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(Color.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(DailyOSTheme.solarAccent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isResyncingAlarmKit || isClearingGhostAlarms)

                Button {
                    guard !isClearingGhostAlarms else { return }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    isClearingGhostAlarms = true
                    ghostAlarmResetMessage = nil
                    Task {
                        let cleared = await AlarmKitBridge.shared.clearAllGhostSystemAlarms()
                        isClearingGhostAlarms = false
                        ghostAlarmResetMessage = "Cleared \(cleared) stuck alarms & re-synced"
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isClearingGhostAlarms {
                            ProgressView().scaleEffect(0.75).tint(Color(hex: "#FF6B6B"))
                        } else {
                            Image(systemName: "bell.slash.fill")
                                .font(.system(size: 12, weight: .bold))
                        }
                        Text("Clear Ghosts")
                            .font(.system(size: 12.5, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(Color(hex: "#FF6B6B"))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color(hex: "#FF6B6B").opacity(0.14), in: Capsule())
                    .overlay(Capsule().stroke(Color(hex: "#FF6B6B").opacity(0.32), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(isClearingGhostAlarms || isResyncingAlarmKit)
            }

            if let ghostAlarmResetMessage {
                Text(ghostAlarmResetMessage)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(DailyOSTheme.emerald)
            }
        }
        .padding(18)
        .ambientCard(
            accent: snap.isAuthorized ? DailyOSTheme.emerald : DailyOSTheme.solarAccent,
            cornerRadius: 22,
            washOpacity: 0.07
        )
    }

    // MARK: - 2. Test Wake Screen & Brain Games Card

    private var wakeAndBrainSandboxCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("TEST WAKE SCREEN & BRAIN GAMES")
                .eyebrowStyle()

            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                alarmEngine.triggerTestWakeAlarm(mission: .random, brainGame: .random)
            } label: {
                HStack(spacing: 12) {
                    iconBadge("sun.max.fill", color: DailyOSTheme.solarAccent)
                    Text("Preview Solar-Orange Wake Screen")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(DailyOSTheme.solarAccent)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(DailyOSTheme.eyebrow)
                }
            }
            .buttonStyle(.plain)

            Divider().overlay(DailyOSTheme.hairline)

            VStack(alignment: .leading, spacing: 8) {
                Button {
                    guard !isClearingGhostAlarms else { return }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    isClearingGhostAlarms = true
                    ghostAlarmResetMessage = nil
                    Task {
                        let cleared = await AlarmKitBridge.shared.clearAllGhostSystemAlarms()
                        isClearingGhostAlarms = false
                        ghostAlarmResetMessage = "Cleared \(cleared) stuck alarms"
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                } label: {
                    HStack(spacing: 12) {
                        iconBadge("bell.slash.fill", color: Color(hex: "#FF6B6B"))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Clear Ghost System Alarms")
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                .foregroundStyle(Color(hex: "#FF6B6B"))
                            Text("Purges stuck iOS AlarmKit entries & re-syncs enabled alarms")
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundStyle(DailyOSTheme.eyebrow)
                                .lineLimit(1)
                        }
                        Spacer()
                        if isClearingGhostAlarms {
                            ProgressView().tint(Color(hex: "#FF6B6B"))
                        } else {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(Color(hex: "#FF6B6B").opacity(0.8))
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(isClearingGhostAlarms)

                if let ghostAlarmResetMessage {
                    Text(ghostAlarmResetMessage)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(DailyOSTheme.emerald)
                }
            }

            Divider().overlay(DailyOSTheme.hairline)

            Stepper("Default Reflex Threshold: \(defaultReflexThresholdMs) ms", value: $defaultReflexThresholdMs, in: 180...350, step: 10)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.white)
                .onChange(of: defaultReflexThresholdMs) { _, newValue in
                    WakeQRStorage.defaultReflexThresholdMs = newValue
                }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(BrainGameMode.playableGames) { game in
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        practiceBrainGame = game
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: game.iconName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(DailyOSTheme.solarAccent)
                            Text(game.displayName)
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .foregroundStyle(Color.white)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(DailyOSTheme.hairline, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            if let lastPracticeSummary {
                Text("Last Practice: \(lastPracticeSummary)")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(DailyOSTheme.emerald)
            }
        }
        .padding(18)
        .ambientCard(accent: DailyOSTheme.solarAccent, cornerRadius: 22, washOpacity: 0.06)
    }

    // MARK: - 3. Connected Sources (Google Calendar & Tasks + Apple Calendar)

    private var googleIntegrationCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("CONNECTED SOURCES")
                .eyebrowStyle()

            HStack(spacing: 12) {
                iconBadge("g.circle.fill", color: DailyOSTheme.skyGlow)
                Text("Google Calendar & Tasks")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white)
                Spacer()
                Text(googleAuth.isConnected ? "Connected" : "Not Connected")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(googleAuth.isConnected ? DailyOSTheme.emerald : DailyOSTheme.eyebrow)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        (googleAuth.isConnected ? DailyOSTheme.emerald : DailyOSTheme.eyebrow).opacity(0.14),
                        in: Capsule()
                    )
            }

            TextField("Google OAuth iOS Client ID", text: $googleClientIDInput)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(Color.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DailyOSTheme.hairline, lineWidth: 1))
                .onChange(of: googleClientIDInput) { _, newValue in
                    googleAuth.updateClientID(newValue)
                }

            HStack(spacing: 10) {
                Button {
                    googleAuth.updateClientID(googleClientIDInput)
                    Task {
                        await googleAuth.connectGoogle()
                        if googleAuth.isConnected {
                            await focusManager.syncAllSources()
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if googleAuth.isAuthenticating {
                            ProgressView()
                                .tint(.black)
                        }
                        Text(googleAuth.isConnected ? "Reconnect Google" : "Connect Google Calendar & Tasks")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(Color.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        googleClientIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? DailyOSTheme.emptyCell
                            : DailyOSTheme.skyGlow,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .disabled(googleAuth.isAuthenticating || googleClientIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if googleAuth.isConnected {
                    Button {
                        Task { await focusManager.syncAllSources() }
                    } label: {
                        Group {
                            if focusManager.isSyncingGoogle {
                                ProgressView().tint(DailyOSTheme.skyGlow)
                            } else {
                                Text("Sync Now")
                                    .font(.system(size: 13, weight: .bold, design: .rounded))
                                    .foregroundStyle(DailyOSTheme.skyGlow)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(DailyOSTheme.skyGlow.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        googleAuth.signOut()
                        GoogleCalendarSelectionStore.clearAll()
                        Task { await focusManager.syncAllSources() }
                    } label: {
                        Text("Disconnect")
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(Color(hex: "#FF6B6B"))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(Color(hex: "#FF6B6B").opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if googleAuth.needsWriteScopeReconnect {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Color(hex: "#FFB020"))
                    Text("Reconnect Google Calendar to enable 2-way task sync")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(hex: "#FFB020"))
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(hex: "#FFB020").opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if let status = googleAuth.statusMessage {
                Text(status)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(DailyOSTheme.skyGlow)
            }

            Divider().overlay(DailyOSTheme.hairline)

            Toggle("Auto-Sync Tasks to Google Calendar", isOn: $autoSyncTasksToGoogleCalendar)
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white)
                .tint(DailyOSTheme.indigoGlow)

            Toggle("Sync Google Calendar (v3)", isOn: Binding(
                get: { googleAuth.syncGoogleCalendarEnabled },
                set: { newVal in
                    googleAuth.setGoogleCalendarSync(newVal)
                    Task { await focusManager.syncAllSources() }
                }
            ))
            .font(.system(size: 14, weight: .medium, design: .rounded))
            .foregroundStyle(Color.white)
            .tint(DailyOSTheme.skyGlow)

            if googleAuth.isConnected && googleAuth.syncGoogleCalendarEnabled {
                Button {
                    showingGoogleCalendarPicker = true
                } label: {
                    HStack {
                        Label(
                            "Google Calendars (\(max(1, focusManager.selectedGoogleCalendarIDs.count)) selected)",
                            systemImage: "calendar.badge.checkmark"
                        )
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(DailyOSTheme.skyGlow)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(DailyOSTheme.eyebrow)
                    }
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }

            Toggle("Sync Google Tasks (v1)", isOn: Binding(
                get: { googleAuth.syncGoogleTasksEnabled },
                set: { newVal in
                    googleAuth.setGoogleTasksSync(newVal)
                    Task { await focusManager.syncAllSources() }
                }
            ))
            .font(.system(size: 14, weight: .medium, design: .rounded))
            .foregroundStyle(Color.white)
            .tint(DailyOSTheme.skyGlow)

            Toggle("Optional: Sync Apple Calendar (EventKit)", isOn: Binding(
                get: { focusManager.appleCalendarSyncEnabled },
                set: { enabled in
                    if enabled && !focusManager.isAppleCalendarAuthorized {
                        Task { await focusManager.requestAppleCalendarAccess() }
                    } else {
                        focusManager.setAppleCalendarSyncEnabled(enabled)
                    }
                }
            ))
            .font(.system(size: 14, weight: .medium, design: .rounded))
            .foregroundStyle(Color.white)
            .tint(Color(hex: "#A78BFA"))

            if focusManager.appleCalendarSyncEnabled && focusManager.isAppleCalendarAuthorized {
                Button {
                    showingAppleCalendarFilter = true
                } label: {
                    HStack {
                        Label("Filter Apple Calendars (\(focusManager.trackedAppleCalendarIDs.count) tracked)", systemImage: "line.3.horizontal.decrease.circle")
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(Color(hex: "#A78BFA"))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(DailyOSTheme.eyebrow)
                    }
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(18)
        .ambientCard(cornerRadius: 22)
    }

    // MARK: - 4. Gemini 2.5 Flash AI Vision Card

    private var geminiKeychainCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("GEMINI 3.5 FLASH-LITE AI VISION")
                .eyebrowStyle()

            HStack(spacing: 12) {
                iconBadge("sparkles", color: DailyOSTheme.emerald)
                Text("Focus Photo Proof Key")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white)
                Spacer()
            }

            HStack(spacing: 8) {
                Group {
                    if revealGeminiKey {
                        TextField("Gemini API Key", text: $geminiKeyInput)
                    } else {
                        SecureField("Gemini API Key", text: $geminiKeyInput)
                    }
                }
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(Color.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                Button {
                    revealGeminiKey.toggle()
                } label: {
                    Image(systemName: revealGeminiKey ? "eye.slash" : "eye")
                        .foregroundStyle(DailyOSTheme.eyebrow)
                }
                .buttonStyle(.plain)
            }
            .padding(12)
            .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DailyOSTheme.hairline, lineWidth: 1))

            HStack(spacing: 10) {
                Button {
                    let ok = KeychainService.saveGeminiAPIKey(geminiKeyInput)
                    keyStatusMessage = ok
                        ? (geminiKeyInput.isEmpty ? "Cleared Gemini API key." : "Saved Gemini API key in Keychain.")
                        : "Failed to save key in Keychain."
                } label: {
                    Text("Save to Keychain")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(DailyOSTheme.emerald, in: Capsule())
                }
                .buttonStyle(.plain)

                if KeychainService.hasGeminiAPIKey {
                    Button {
                        KeychainService.deleteGeminiAPIKey()
                        geminiKeyInput = ""
                        keyStatusMessage = "Gemini API key removed."
                    } label: {
                        Text("Clear")
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(Color(hex: "#FF6B6B"))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .background(Color(hex: "#FF6B6B").opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if let keyStatusMessage {
                Text(keyStatusMessage)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(DailyOSTheme.emerald)
            }

            Divider().overlay(DailyOSTheme.hairline)

            Toggle("Offline / No-Key Verification Fallback", isOn: $offlineFallbackEnabled)
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white)
                .tint(DailyOSTheme.skyGlow)
                .onChange(of: offlineFallbackEnabled) { _, newValue in
                    KeychainService.offlineVisionFallbackEnabled = newValue
                }
        }
        .padding(18)
        .ambientCard(cornerRadius: 22)
    }

    // MARK: - 5. 1-Tap JSON Backup Card

    private var jsonBackupCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("1-TAP JSON BACKUP (SIDESTORE)")
                .eyebrowStyle()

            HStack(spacing: 12) {
                iconBadge("externaldrive.badge.checkmark", color: Color(hex: "#A78BFA"))
                Text("Alarms, Habits, Logs & Focus Tasks")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white)
                Spacer()
            }

            HStack(spacing: 10) {
                Button(action: copyBackupToClipboard) {
                    Label("Copy JSON", systemImage: "doc.on.clipboard")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(DailyOSTheme.indigoGlow, in: Capsule())
                }
                .buttonStyle(MidnightPressStyle())

                Button(action: prepareFileExport) {
                    Label("Save File", systemImage: "square.and.arrow.up")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(DailyOSTheme.inputSurface, in: Capsule())
                        .overlay(Capsule().stroke(DailyOSTheme.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 10) {
                Button(action: importBackupFromClipboard) {
                    Label("Paste JSON", systemImage: "arrow.down.doc")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(DailyOSTheme.inputSurface, in: Capsule())
                        .overlay(Capsule().stroke(DailyOSTheme.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)

                Button {
                    showingFileImporter = true
                } label: {
                    Label("Load File", systemImage: "folder")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(DailyOSTheme.inputSurface, in: Capsule())
                        .overlay(Capsule().stroke(DailyOSTheme.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            if let backupStatusMessage {
                Text(backupStatusMessage)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(backupStatusIsError ? Color(hex: "#FF6B6B") : DailyOSTheme.emerald)
            }
        }
        .padding(18)
        .ambientCard(cornerRadius: 22)
    }

    // MARK: - 6. Permissions & System Status Card

    private enum UnifiedPermissionState {
        case granted
        case pending
        case denied

        var label: String {
            switch self {
            case .granted: return "Granted"
            case .pending: return "Pending"
            case .denied: return "Denied"
            }
        }

        var color: Color {
            switch self {
            case .granted: return DailyOSTheme.emerald
            case .pending: return DailyOSTheme.solarAccent
            case .denied: return Color(hex: "#FF6B6B")
            }
        }
    }

    private var notificationsPermissionState: UnifiedPermissionState {
        switch notificationScheduler.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return .granted
        case .denied: return .denied
        case .notDetermined: return .pending
        @unknown default: return .pending
        }
    }

    private var cameraPermissionState: UnifiedPermissionState {
        switch cameraAuthStatus {
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .pending
        @unknown default: return .pending
        }
    }

    private var calendarPermissionState: UnifiedPermissionState {
        switch calendarAuthStatus {
        case .fullAccess, .authorized, .writeOnly: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .pending
        @unknown default: return .pending
        }
    }

    private var motionPermissionState: UnifiedPermissionState {
        switch motionAuthStatus {
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .pending
        @unknown default: return .pending
        }
    }

    private var photosPermissionState: UnifiedPermissionState {
        switch photosAuthStatus {
        case .authorized, .limited: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .pending
        @unknown default: return .pending
        }
    }

    private var permissionsStatusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("PERMISSIONS & SYSTEM STATUS")
                .eyebrowStyle()

            statusRow(
                icon: "lock.shield.fill",
                iconColor: alarmEngine.isGuidedAccessEnabled ? DailyOSTheme.emerald : Color(hex: "#FF6B6B"),
                title: "Guided Access",
                value: alarmEngine.isGuidedAccessEnabled ? "LOCKED" : "OFF",
                valueColor: alarmEngine.isGuidedAccessEnabled ? DailyOSTheme.emerald : Color(hex: "#FF6B6B")
            )

            Divider().overlay(DailyOSTheme.hairline)

            permissionRow(
                icon: "bell.badge.fill",
                iconColor: DailyOSTheme.skyGlow,
                title: "Notifications",
                subtitle: notificationsPermissionState == .granted
                    ? "\(notificationScheduler.totalPendingCount)/64 scheduled"
                    : nil,
                state: notificationsPermissionState
            ) {
                switch notificationsPermissionState {
                case .pending:
                    Task {
                        _ = await notificationScheduler.requestAuthorizationIfNeeded()
                        refreshAllPermissionStatuses()
                    }
                case .denied:
                    openSystemSettings()
                case .granted:
                    break
                }
            }

            Divider().overlay(DailyOSTheme.hairline)

            permissionRow(
                icon: "camera.fill",
                iconColor: DailyOSTheme.solarAccent,
                title: "Camera",
                subtitle: "Squats, QR & Photo Proof",
                state: cameraPermissionState
            ) {
                switch cameraPermissionState {
                case .pending:
                    AVCaptureDevice.requestAccess(for: .video) { _ in
                        Task { @MainActor in
                            refreshAllPermissionStatuses()
                        }
                    }
                case .denied:
                    openSystemSettings()
                case .granted:
                    break
                }
            }

            Divider().overlay(DailyOSTheme.hairline)

            permissionRow(
                icon: "calendar",
                iconColor: Color(hex: "#A78BFA"),
                title: "Calendar",
                subtitle: "Apple Calendar Focus Blocks",
                state: calendarPermissionState
            ) {
                switch calendarPermissionState {
                case .pending:
                    Task {
                        await focusManager.requestAppleCalendarAccess()
                        refreshAllPermissionStatuses()
                    }
                case .denied:
                    openSystemSettings()
                case .granted:
                    break
                }
            }

            Divider().overlay(DailyOSTheme.hairline)

            permissionRow(
                icon: "figure.walk",
                iconColor: Color(hex: "#2DD4BF"),
                title: "Motion & Fitness",
                subtitle: "Steps Wake Mission",
                state: motionPermissionState
            ) {
                switch motionPermissionState {
                case .pending:
                    StepCounterManager.requestMotionPermission {
                        refreshAllPermissionStatuses()
                    }
                case .denied:
                    openSystemSettings()
                case .granted:
                    break
                }
            }

            Divider().overlay(DailyOSTheme.hairline)

            permissionRow(
                icon: "photo.on.rectangle.angled",
                iconColor: DailyOSTheme.indigoGlow,
                title: "Photos",
                subtitle: "Weekly Recap Story Card",
                state: photosPermissionState
            ) {
                switch photosPermissionState {
                case .pending:
                    PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in
                        Task { @MainActor in
                            refreshAllPermissionStatuses()
                        }
                    }
                case .denied:
                    openSystemSettings()
                case .granted:
                    break
                }
            }

            Divider().overlay(DailyOSTheme.hairline)

            statusRow(
                icon: "bell.and.waves.left.and.right.fill",
                iconColor: DailyOSTheme.skyGlow,
                title: "Queued Focus Alerts",
                value: "\(queuedFocusAlertsCount)",
                valueColor: queuedFocusAlertsCount > 0 ? DailyOSTheme.emerald : DailyOSTheme.eyebrow
            )

            Divider().overlay(DailyOSTheme.hairline)

            statusRow(
                icon: "app.badge.checkmark.fill",
                iconColor: Color(hex: "#A78BFA"),
                title: "Installed Version",
                value: installedVersionDisplay,
                valueColor: DailyOSTheme.solarAccent
            )
        }
        .padding(18)
        .ambientCard(cornerRadius: 22)
    }

    // MARK: - 7. Danger Zone (Data & Reset)

    private var dangerZoneCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("DATA & RESET")
                    .eyebrowStyle()
                Spacer()
                Text("DailyOS v4.7.0 • Compact Habits")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(DailyOSTheme.solarAccent)
            }

            Button {
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                showingResetConfirmationStep1 = true
            } label: {
                HStack(spacing: 12) {
                    iconBadge("trash.fill", color: Color(hex: "#FF6B6B"))
                    Text("Reset Whole App")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(Color(hex: "#FF6B6B"))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color(hex: "#FF6B6B").opacity(0.75))
                }
            }
            .buttonStyle(.plain)
        }
        .padding(18)
        .ambientCard(accent: Color(hex: "#FF6B6B"), cornerRadius: 22, washOpacity: 0.08)
    }

    // MARK: - Helpers

    private func iconBadge(_ icon: String, color: Color) -> some View {
        Image(systemName: icon)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 34, height: 34)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func statusRow(icon: String, iconColor: Color, title: String, value: String, valueColor: Color) -> some View {
        HStack(spacing: 12) {
            iconBadge(icon, color: iconColor)
            Text(title)
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(valueColor)
        }
    }

    private func permissionRow(
        icon: String,
        iconColor: Color,
        title: String,
        subtitle: String?,
        state: UnifiedPermissionState,
        onTap: @escaping () -> Void
    ) -> some View {
        let isActionable = state != .granted
        return Button {
            guard isActionable else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onTap()
        } label: {
            HStack(spacing: 12) {
                iconBadge(icon, color: iconColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.white)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(DailyOSTheme.eyebrow)
                            .lineLimit(1)
                    }
                }
                Spacer()
                HStack(spacing: 5) {
                    Text(state.label)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(state.color)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(state.color.opacity(0.14), in: Capsule())
                        .overlay(Capsule().stroke(state.color.opacity(0.28), lineWidth: 1))
                    if isActionable {
                        Image(systemName: state == .denied ? "arrow.up.right" : "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(DailyOSTheme.eyebrow)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isActionable)
    }

    private func refreshAllPermissionStatuses() {
        cameraAuthStatus = AVCaptureDevice.authorizationStatus(for: .video)
        calendarAuthStatus = EKEventStore.authorizationStatus(for: .event)
        motionAuthStatus = CMPedometer.authorizationStatus()
        photosAuthStatus = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        Task {
            await notificationScheduler.refreshAuthorizationStatus()
            queuedFocusAlertsCount = await FocusNudgeScheduler.shared.countQueuedFocusAlerts()
            _ = await alarmKitBridge.refreshHealthSnapshot()
        }
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func refreshQRState() {
        isWakeQRRegistered = WakeQRStorage.isRegistered
        wakeQRTruncated = WakeQRStorage.truncatedDisplay
    }

    private var installedVersionDisplay: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "4.7.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "30"
        return "v\(short) (Build \(build))"
    }

    private func copyBackupToClipboard() {
        do {
            let json = try BackupService.exportJSONString()
            UIPasteboard.general.string = json
            backupStatusIsError = false
            backupStatusMessage = "Copied full JSON backup to Clipboard (\(json.count) chars)."
        } catch {
            backupStatusIsError = true
            backupStatusMessage = "Backup failed: \(error.localizedDescription)"
        }
    }

    private func prepareFileExport() {
        do {
            let data = try BackupService.exportJSONData()
            exportDocument = DailyOSBackupDocument(jsonData: data)
            showingFileExporter = true
        } catch {
            backupStatusIsError = true
            backupStatusMessage = "Export preparation failed: \(error.localizedDescription)"
        }
    }

    private func importBackupFromClipboard() {
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let data = raw.data(using: .utf8) else {
            backupStatusIsError = true
            backupStatusMessage = "Clipboard does not contain a valid DailyOS JSON backup."
            return
        }
        do {
            let summary = try BackupService.importJSONData(data)
            refreshQRState()
            backupStatusIsError = false
            backupStatusMessage = summary
        } catch {
            backupStatusIsError = true
            backupStatusMessage = "Clipboard import failed: \(error.localizedDescription)"
        }
    }
}
