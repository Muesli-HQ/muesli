import AppKit
import Foundation
import MuesliCore

@MainActor
extension MuesliController {
    // MARK: - Marauder's Map

    func checkMaraudersMapActivation(_ text: String) {
        guard !config.maraudersMapUnlocked else { return }
        guard MaraudersMapDetector.containsActivationPhrase(text) else { return }

        fputs("[muesli-native] Marauder's Map unlocked!\n", stderr)
        updateConfig { $0.maraudersMapUnlocked = true }
        #if DEBUG
        if dictationOutputTestHooks != nil { return }
        #endif
        SoundController.playMaraudersMapUnlock()
        indicator.showWarning("Mischief Managed", icon: "\u{26A1}", duration: 3.0)
        startMaraudersMapMonitoring()
    }

    func startMaraudersMapMonitoring() {
        guard config.maraudersMapUnlocked else { return }
        guard maraudersMapCountdown == nil else { return }

        let countdown = MaraudersMapCountdownController()
        self.maraudersMapCountdown = countdown

        countdown.startMonitoring(
            eventProvider: { [weak self] in
                guard let self else { return nil }
                let now = Date()
                let hidden = self.appState.hiddenCalendarEventIDs
                guard let event = (self.appState.upcomingCalendarEvents
                    .filter {
                        ScheduledMeetingNotificationPolicy.isJoinableMeeting($0, hiddenEventIDs: hidden)
                            && $0.startDate > now
                    }
                    .min(by: { $0.startDate < $1.startDate })) else { return nil }
                return (id: event.id, title: event.title, startDate: event.startDate)
            },
            audioClipID: config.maraudersMapAudioClip,
            customAudioPath: config.maraudersMapCustomAudioPath,
            onStatusBarUpdate: { [weak self] text in
                self?.statusBarController?.setCountdownOverride(text)
            },
            onCountdownFinished: { [weak self] info in
                guard let self, !self.isMeetingRecording() else { return }
                // Cancel any scheduled "starting now" timer for this event.
                // Match by event ID prefix so deleted/cancelled events (no longer
                // in upcomingCalendarEvents) still get their timers cancelled.
                let prefix = "\(info.id)|"
                let matchingTimerKeys = self.meetingStartingNowTimers.keys.filter { $0.hasPrefix(prefix) }
                for key in matchingTimerKeys {
                    guard let timer = self.meetingStartingNowTimers[key] else { continue }
                    timer.invalidate()
                    self.meetingStartingNowTimers.removeValue(forKey: key)
                }
                guard let event = ScheduledMeetingNotificationPolicy.startingNowCandidate(
                    from: self.appState.upcomingCalendarEvents,
                    eventID: info.id,
                    startDate: info.startDate,
                    hiddenEventIDs: self.appState.hiddenCalendarEventIDs
                ) else { return }
                // Reuse the same notification method as the timer path
                self.showMeetingStartingNowNotification(
                    title: event.title,
                    calendarOccurrence: event.resolvedCalendarOccurrence,
                    meetingURL: event.meetingURL,
                    endDate: event.endDate
                )
            }
        )
    }

    @discardableResult
    func importMaraudersAudioClip(_ url: URL) async throws -> String {
        guard config.maraudersMapUnlocked else {
            throw MuesliSettings.Failure.rejected("Unlock the meeting countdown before choosing audio.")
        }
        guard !importingMaraudersAudioClip else {
            throw MuesliSettings.Failure.rejected("A countdown audio import is already in progress.")
        }
        importingMaraudersAudioClip = true
        defer { importingMaraudersAudioClip = false }
        let revision = maraudersClipRevision
        let path = try await SoundController.importCustomClip(from: url, supportDir: configStore.supportDirectory(),
                                                             currentPath: config.maraudersMapCustomAudioPath)
        try await withSettingsMutation {
            guard !isShuttingDown, config.maraudersMapUnlocked, revision == maraudersClipRevision else {
                throw MuesliSettings.Failure.rejected("The countdown selection changed during import.")
            }
            updateConfig {
                $0.maraudersMapAudioClip = SoundController.customClipID
                $0.maraudersMapCustomAudioPath = path
            }
            updateMaraudersMapAudioClip()
            let saved = try await savedCLIConfig()
            guard saved.maraudersMapAudioClip == SoundController.customClipID, saved.maraudersMapCustomAudioPath == path,
                  config.maraudersMapAudioClip == SoundController.customClipID, config.maraudersMapCustomAudioPath == path else {
                throw MuesliSettings.Failure.rejected("Could not verify the saved audio clip.")
            }
        }
        return path
    }

    func updateMaraudersMapAudioClip() {
        maraudersClipRevision &+= 1
        maraudersMapCountdown?.updateAudioClip(config.maraudersMapAudioClip, customPath: config.maraudersMapCustomAudioPath)
    }

    func resetMaraudersMap() {
        maraudersClipRevision &+= 1
        maraudersMapCountdown?.stopMonitoring()
        maraudersMapCountdown = nil
        updateConfig {
            $0.maraudersMapUnlocked = false
            $0.maraudersMapAudioClip = "bbc_world_news"
            $0.maraudersMapCustomAudioPath = nil
        }
    }
}
