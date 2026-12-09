import SwiftUI
import SwiftData
import UserNotifications
import AppIntents

final class DailyOSAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        application.isIdleTimerDisabled = false
        WavFileSynthesizer.ensureCustomSoundsInstalled()
        UNUserNotificationCenter.current().delegate = self

        Task { @MainActor in
            UIApplication.shared.isIdleTimerDisabled = false
            NotificationScheduler.shared.registerNotificationCategories()
            AlarmEngine.shared.syncWithAlarms()
            AlarmEngine.shared.checkForFiredUndismissedAlarm(triggeredByUserInteraction: false)
            FocusAccountabilityManager.shared.handleAppReopenCheck()
            DailyOSShortcutsProvider.updateAppShortcutParameters()
        }
        return true
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Global Notification Mute: ZERO banners, sounds, or badges while ANY alarm or photo-proof screen is open!
        if AlarmSuppressionState.shared.isAnyAlarmScreenActiveSync {
            completionHandler([])
            return
        }

        let userInfo = notification.request.content.userInfo
        if let alarmIDString = userInfo["alarmID"] as? String,
           let alarmUUID = UUID(uuidString: alarmIDString) {
            Task { @MainActor in
                let now = Date()
                let alarms = SharedModelContainer.shared.fetchAlarms()
                if let alarm = alarms.first(where: { $0.id == alarmUUID }) {
                    guard alarm.isEnabled,
                          let fireDate = AlarmWeekdayMapper.mostRecentValidTriggerDate(for: alarm, at: now),
                          now.timeIntervalSince(fireDate) <= 900 else {
                        NotificationScheduler.shared.clearDeliveredAlarmNotifications(for: alarm.id)
                        if !alarm.isEnabled {
                            NotificationScheduler.shared.cancelAlarmBurstNotifications(for: alarm.id)
                        }
                        completionHandler([])
                        return
                    }
                    let fireDayKey = HabitItem.dateKey(for: fireDate)
                    if AlarmEngine.shared.isAlarmDismissed(alarmID: alarm.id, dayKey: fireDayKey) {
                        NotificationScheduler.shared.clearDeliveredAlarmNotifications(for: alarm.id)
                        completionHandler([])
                        return
                    }
                    if AlarmEngine.shared.activeRingingAlarm == nil {
                        AlarmEngine.shared.checkForFiredUndismissedAlarm(triggeredByUserInteraction: false)
                    }
                } else {
                    NotificationScheduler.shared.cancelAlarmBurstNotifications(for: alarmUUID)
                    completionHandler([])
                    return
                }
                if AlarmSuppressionState.shared.isAnyAlarmScreenActive {
                    completionHandler([])
                } else {
                    completionHandler([.banner, .list, .sound])
                }
            }
            return
        } else if let type = userInfo["type"] as? String, type == PhotoProofScheduler.notificationType {
            Task { @MainActor in
                if AlarmSuppressionState.shared.isAnyAlarmScreenActive || FocusPiPManager.shared.isPiPActive {
                    completionHandler([])
                } else {
                    _ = PhotoProofScheduler.shared.handleNotificationInteraction(userInfo: userInfo)
                    completionHandler([])
                }
            }
            return
        } else if let type = userInfo["type"] as? String,
                  (type == FocusNudgeScheduler.taskEscalationType || type == FocusNudgeScheduler.extra2MinReturnType) {
            Task { @MainActor in
                let isWork = (userInfo["isWorkSession"] as? Bool) ?? false
                let isPhoto = (userInfo["isPhotoCheckIn"] as? Bool) ?? false
                let taskID = (userInfo["taskID"] as? String) ?? ""
                guard (isWork || isPhoto),
                      FocusAutoSessionEngine.shared.isScheduledTaskCurrentlyWorkSession(taskID: taskID) else {
                    if !taskID.isEmpty {
                        FocusNudgeScheduler.shared.cancelAllPendingAndDelivered(for: taskID)
                    }
                    return
                }
                _ = FocusNudgeScheduler.shared.handleNotificationTap(userInfo: userInfo)
            }
            completionHandler([])
            return
        } else if let type = userInfo["type"] as? String,
                  type == FocusNudgeScheduler.startNudgeType {
            Task { @MainActor in
                let taskID = (userInfo["taskID"] as? String) ?? ""
                guard FocusAutoSessionEngine.shared.isScheduledTaskCurrentlyWorkSession(taskID: taskID) else {
                    if !taskID.isEmpty {
                        FocusNudgeScheduler.shared.cancelAllPendingAndDelivered(for: taskID)
                    }
                    completionHandler([])
                    return
                }
                FocusNudgeScheduler.shared.handleDeliveredNudgeReplacement(userInfo: userInfo)
                completionHandler([.banner, .list, .sound])
            }
            return
        } else if let type = userInfo["type"] as? String,
                  (type == FocusNudgeScheduler.pre5HeadsUpType || type == FocusNudgeScheduler.pre1HeadsUpType) {
            // Universal T-5m and T-1m pre-start notifications apply to BOTH Regular and Work tasks!
            completionHandler([.banner, .list, .sound])
            return
        } else if let type = userInfo["type"] as? String, type == "focus_task_alarm" {
            let taskID = (userInfo["taskID"] as? String) ?? "active_focus_task"
            let taskTitle = (userInfo["taskTitle"] as? String) ?? "Scheduled Focus Task"
            let taskNotes = (userInfo["taskNotes"] as? String) ?? ""
            let taskSource = (userInfo["taskSource"] as? String) ?? "Focus"

            Task { @MainActor in
                if !FocusAccountabilityManager.shared.isFocusAlarmFullScreenPresented {
                    FocusAccountabilityManager.shared.activateFocusTaskAlarm(
                        taskID: taskID,
                        taskTitle: taskTitle,
                        taskNotes: taskNotes,
                        taskSource: taskSource,
                        evasionPenalty: FocusAccountabilityManager.shared.isEvasionPenaltyActive
                    )
                }
            }
            completionHandler([])
            return
        }
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        Task { @MainActor in
            if PhotoProofScheduler.shared.handleNotificationInteraction(userInfo: userInfo) {
                completionHandler()
                return
            }
            if FocusNudgeScheduler.shared.handleNotificationTap(userInfo: userInfo) {
                completionHandler()
                return
            }
            await NotificationScheduler.shared.handleNotificationResponse(response)
            completionHandler()
        }
    }
}

@main
struct DailyOSApp: App {
    @UIApplicationDelegateAdaptor(DailyOSAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                .modelContainer(SharedModelContainer.shared.container)
                .preferredColorScheme(.dark)
                .environment(\.calendar, ISOWeekCalendar.current)
                .environment(\.locale, Locale(identifier: "en_GB"))
        }
    }
}
