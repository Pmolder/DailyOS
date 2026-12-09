import SwiftUI
import SwiftData
import UIKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var alarmEngine = AlarmEngine.shared
    @ObservedObject private var notificationScheduler = NotificationScheduler.shared
    @ObservedObject private var focusManager = FocusAccountabilityManager.shared
    @ObservedObject private var photoProofScheduler = PhotoProofScheduler.shared
    @ObservedObject private var sessionEngine = FocusAutoSessionEngine.shared

    @State private var selectedTab: Int = 0
    @State private var lastActiveDayKey: String = HabitItem.dateKey()
    @State private var dayRolloverToken: UUID = UUID()

    init() {
        let appearance = UITabBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.backgroundColor = UIColor(red: 0.055, green: 0.055, blue: 0.075, alpha: 0.95)
        appearance.shadowColor = UIColor.white.withAlphaComponent(0.075)
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Active root-window AVSampleBufferDisplayLayer host (2x2pt, 0.01 opacity, never hidden — zero black screen)
            PiPHostView()
                .frame(width: 2, height: 2)
                .opacity(0.01)
                .allowsHitTesting(false)

            TabView(selection: $selectedTab) {
                HabitsListView(onOpenFocusTab: {
                    withAnimation(ProMotionSpring.glide) {
                        selectedTab = 2
                    }
                })
                    .id("habits_\(dayRolloverToken.uuidString)")
                    .tabItem {
                        Label("Habits", systemImage: "square.grid.3x3.fill")
                    }
                    .tag(0)

                AlarmsListView()
                    .tabItem {
                        Label("Alarms", systemImage: "alarm.waves.left.and.right.fill")
                    }
                    .tag(1)

                FocusTabView()
                    .id("focus_\(dayRolloverToken.uuidString)")
                    .tabItem {
                        Label("Focus", systemImage: "timer")
                    }
                    .tag(2)

                SettingsView()
                    .tabItem {
                        Label("Settings", systemImage: "gearshape.fill")
                    }
                    .tag(3)
            }
        }
        .tint(DailyOSTheme.indigoGlow)
        .preferredColorScheme(.dark)
        .environment(\.calendar, ISOWeekCalendar.current)
        .environment(\.locale, Locale(identifier: "en_GB"))
        // Locked full-screen Wake Alarm cover (highest priority — Solar-Orange theme)
        .fullScreenCover(
            item: Binding(
                get: { alarmEngine.activeRingingAlarm },
                set: { _ in }
            )
        ) { ringingAlarm in
            AlarmRingingView(alarm: ringingAlarm) {
                alarmEngine.dismissActiveAlarm()
            }
        }
        // Smart Focus Photo Proof & Random Spot-Check Live Camera Capture Sheet
        .fullScreenCover(
            item: Binding(
                get: { alarmEngine.isAlarmRinging ? nil : photoProofScheduler.activeCaptureRequest },
                set: { if $0 == nil { photoProofScheduler.activeCaptureRequest = nil } }
            )
        ) { proofRequest in
            PhotoProofCaptureSheet(request: proofRequest)
        }
        // Scheduled Task 3-Min Escalation / Start Screen (1% → 50% 30s ramp + Extra 2 min ready buffer)
        .fullScreenCover(
            item: Binding(
                get: {
                    (alarmEngine.isAlarmRinging || photoProofScheduler.activeCaptureRequest != nil)
                        ? nil
                        : sessionEngine.activeTaskEscalation
                },
                set: { if $0 == nil, let esc = sessionEngine.activeTaskEscalation { sessionEngine.dismissTaskEscalation(esc) } }
            )
        ) { escalation in
            TaskEscalationSheet(escalation: escalation)
        }
        // Un-dismissible full-screen Focus Task Check-In Alarm / Evasion Penalty cover
        .fullScreenCover(
            isPresented: Binding(
                get: {
                    focusManager.isFocusAlarmFullScreenPresented
                    && !alarmEngine.isAlarmRinging
                    && photoProofScheduler.activeCaptureRequest == nil
                    && sessionEngine.activeTaskEscalation == nil
                },
                set: { _ in }
            )
        ) {
            FocusTaskAlarmFullScreenView()
        }
        // Global Auto-Start & Deep Work Timer Sheet (reachable from Focus Tab, Start Nudges & Floating PiP Pill)
        .fullScreenCover(
            isPresented: Binding(
                get: {
                    sessionEngine.shouldPresentTimerSheet
                    && !alarmEngine.isAlarmRinging
                    && photoProofScheduler.activeCaptureRequest == nil
                    && sessionEngine.activeTaskEscalation == nil
                    && !focusManager.isFocusAlarmFullScreenPresented
                },
                set: { sessionEngine.shouldPresentTimerSheet = $0 }
            )
        ) {
            FocusActiveTimerSheet()
        }
        .task {
            UIApplication.shared.isIdleTimerDisabled = false
            AlarmAudioManager.shared.setAppForegroundActive(true)
            _ = await notificationScheduler.requestAuthorizationIfNeeded()
            handleMidnightRolloverIfNeeded()
            WidgetSyncCoordinator.consumePendingDeltasAndSync()
            alarmEngine.syncWithAlarms()
            alarmEngine.checkForFiredUndismissedAlarm(triggeredByUserInteraction: false)
            focusManager.handleAppReopenCheck()
            await focusManager.syncAllSources()
            FocusNudgeScheduler.shared.rescheduleFromStore()
            sessionEngine.handleAppBecameActive()
            WidgetSyncCoordinator.syncSnapshotFromStore()
            await DailyNotificationManager.shared.refreshScheduledNotifications()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            handleMidnightRolloverIfNeeded()
            alarmEngine.syncWithAlarms()
            alarmEngine.checkForFiredUndismissedAlarm(triggeredByUserInteraction: false)
        }
        .onChange(of: photoProofScheduler.activeCaptureRequest) { oldReq, newReq in
            // Seamless return from PhotoProofCaptureSheet straight back into active timer sheet
            if oldReq != nil && newReq == nil && sessionEngine.hasLiveSession {
                sessionEngine.shouldPresentTimerSheet = true
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                AlarmAudioManager.shared.setAppForegroundActive(true)
                alarmEngine.startMonitoringClock()
                focusManager.resumeForegroundTimer()
                photoProofScheduler.resumeForegroundTimer()
                FocusPiPManager.shared.handleAppBecameActive()
                DispatchQueue.main.async {
                    SystemVolumeController.shared.ensureMountedInKeyWindow()
                }
                handleMidnightRolloverIfNeeded()
                WidgetSyncCoordinator.consumePendingDeltasAndSync()
                alarmEngine.refreshGuidedAccessStatus()
                alarmEngine.syncWithAlarms()
                alarmEngine.checkForFiredUndismissedAlarm(triggeredByUserInteraction: false)
                focusManager.handleAppReopenCheck()
                sessionEngine.handleAppBecameActive()
                Task {
                    await focusManager.syncAllSources()
                    FocusNudgeScheduler.shared.rescheduleFromStore()
                    sessionEngine.handleAppBecameActive()
                    WidgetSyncCoordinator.syncSnapshotFromStore()
                    await DailyNotificationManager.shared.refreshScheduledNotifications()
                }
            } else if newPhase == .background || newPhase == .inactive {
                // Zero overnight screen/audio/CPU drain: immediately re-enable display auto-lock and pause idle timers
                AlarmAudioManager.shared.setAppForegroundActive(false)
                alarmEngine.pauseMonitoringClockForBackground()
                sessionEngine.pauseBackgroundTimerIfIdle()
                focusManager.pauseBackgroundTimerIfIdle()
                photoProofScheduler.pauseBackgroundTimerIfIdle()
                AlarmAudioManager.shared.deactivateAudioSessionIfIdle()
                FocusNudgeScheduler.shared.rescheduleFromStore()
                WidgetSyncCoordinator.syncSnapshotFromStore()
                Task {
                    await DailyNotificationManager.shared.refreshScheduledNotifications()
                }
            }
        }
    }

    /// Detects midnight (00:00 local time) rollover cleanly, refreshing dayKeys, daily checklists,
    /// habit states, Today's Score, Evening Momentum notifications, and Home Screen widgets.
    private func handleMidnightRolloverIfNeeded() {
        let currentKey = HabitItem.dateKey(for: Date())
        guard currentKey != lastActiveDayKey else { return }
        lastActiveDayKey = currentKey
        dayRolloverToken = UUID()
        alarmEngine.syncWithAlarms()
        WidgetSyncCoordinator.syncSnapshotFromStore()
        Task {
            await DailyNotificationManager.shared.refreshScheduledNotifications()
        }
    }
}
