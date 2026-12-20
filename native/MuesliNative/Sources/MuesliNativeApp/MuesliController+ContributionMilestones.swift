import AppKit
import Foundation
import MuesliCore

@MainActor
extension MuesliController {
    func refreshContributionMilestonePrompt(totalWords: Int, totalMeetings: Int) {
        let resolvedNextWordMilestone = ContributionMilestonePolicy.resolvedNextMilestone(
            storedNextMilestone: config.contributionPromptNextWordCount,
            total: totalWords,
            intervalKind: .dictationWords,
            githubStarClicked: config.contributionGitHubStarClicked,
            buyMeCoffeeClicked: config.contributionBuyMeCoffeeClicked,
            tweetClicked: config.contributionTweetClicked,
            linkedInClicked: config.contributionLinkedInClicked
        )
        let resolvedNextMeetingMilestone = ContributionMilestonePolicy.resolvedNextMilestone(
            storedNextMilestone: config.contributionPromptNextMeetingCount,
            total: totalMeetings,
            intervalKind: .meetings,
            githubStarClicked: config.contributionGitHubStarClicked,
            buyMeCoffeeClicked: config.contributionBuyMeCoffeeClicked
        )

        if config.contributionPromptNextWordCount != resolvedNextWordMilestone ||
            config.contributionPromptNextMeetingCount != resolvedNextMeetingMilestone {
            persistConfigMutation { config in
                config.contributionPromptNextWordCount = resolvedNextWordMilestone
                config.contributionPromptNextMeetingCount = resolvedNextMeetingMilestone
            }
        }

        publishConfig()
        appState.contributionMilestonePrompt = ContributionMilestonePolicy.prompt(
            kind: .dictationWords,
            total: totalWords,
            nextMilestone: resolvedNextWordMilestone,
            githubStarClicked: config.contributionGitHubStarClicked,
            buyMeCoffeeClicked: config.contributionBuyMeCoffeeClicked,
            tweetClicked: config.contributionTweetClicked,
            linkedInClicked: config.contributionLinkedInClicked,
            dismissedThisLaunch: contributionMilestonePromptDismissedThisLaunch
        ) ?? ContributionMilestonePolicy.prompt(
            kind: .meetings,
            total: totalMeetings,
            nextMilestone: resolvedNextMeetingMilestone,
            githubStarClicked: config.contributionGitHubStarClicked,
            buyMeCoffeeClicked: config.contributionBuyMeCoffeeClicked,
            dismissedThisLaunch: contributionMilestonePromptDismissedThisLaunch
        )
    }

    func recordContributionMilestonePromptSeen() {
        guard let prompt = appState.contributionMilestonePrompt,
              contributionMilestonePromptSeenIDsThisLaunch.insert(prompt.id).inserted else { return }
        MuesliTelemetry.signal("contribution_prompt_seen", parameters: [
            "kind": prompt.kind.rawValue,
            "count": "\(prompt.count)",
            "github_star_clicked": "\(config.contributionGitHubStarClicked)",
            "buy_me_coffee_clicked": "\(config.contributionBuyMeCoffeeClicked)",
            "tweet_clicked": "\(config.contributionTweetClicked)",
            "linkedin_clicked": "\(config.contributionLinkedInClicked)",
        ])
    }

    func dismissContributionMilestonePrompt() {
        guard let prompt = appState.contributionMilestonePrompt else { return }
        contributionMilestonePromptDismissedThisLaunch = true
        appState.contributionMilestonePrompt = nil
        let nextMilestone = ContributionMilestonePolicy.nextMilestone(
            after: prompt.kind == .dictationWords ? appState.dictationStats.totalWords : appState.meetingStats.totalMeetings,
            kind: prompt.kind
        )
        persistConfigMutation { config in
            switch prompt.kind {
            case .dictationWords:
                config.contributionPromptNextWordCount = nextMilestone
            case .meetings:
                config.contributionPromptNextMeetingCount = nextMilestone
            }
        }
        publishConfig()
    }

    func openContributionMilestoneAction(_ action: ContributionMilestoneAction) {
        guard let prompt = appState.contributionMilestonePrompt else { return }
        if action == .tweetAboutMuesli || action == .postOnLinkedIn {
            openContributionSocialAction(action, wordCount: prompt.count)
        } else if let supportURL = action.supportURL {
            NSWorkspace.shared.open(supportURL)
        }
        // CTA clicks intentionally dismiss for this launch; any remaining CTA can reappear next launch.
        contributionMilestonePromptDismissedThisLaunch = true
        MuesliTelemetry.signal("contribution_prompt_action_clicked", parameters: [
            "action": action.rawValue,
            "kind": prompt.kind.rawValue,
            "count": "\(prompt.count)",
        ])

        updateConfig { config in
            switch action {
            case .githubStar:
                config.contributionGitHubStarClicked = true
            case .buyMeCoffee:
                config.contributionBuyMeCoffeeClicked = true
            case .tweetAboutMuesli:
                config.contributionTweetClicked = true
            case .postOnLinkedIn:
                config.contributionLinkedInClicked = true
            }
            if config.contributionGitHubStarClicked && config.contributionBuyMeCoffeeClicked {
                config.contributionPromptNextMeetingCount = nil
            }
            if config.contributionGitHubStarClicked && config.contributionBuyMeCoffeeClicked &&
                config.contributionTweetClicked && config.contributionLinkedInClicked {
                config.contributionPromptNextWordCount = nil
            }
        }
        refreshContributionMilestonePrompt(
            totalWords: appState.dictationStats.totalWords,
            totalMeetings: appState.meetingStats.totalMeetings
        )
    }

    func openContributionSidebarShare(_ action: ContributionMilestoneAction) {
        guard let wordCount = ContributionSocialShare.completedWordMilestone(
            totalWords: appState.dictationStats.totalWords
        ) else { return }
        openContributionSocialAction(action, wordCount: wordCount)
        updateConfig { config in
            switch action {
            case .tweetAboutMuesli:
                config.contributionTweetClicked = true
            case .postOnLinkedIn:
                config.contributionLinkedInClicked = true
            case .githubStar, .buyMeCoffee:
                break
            }
            if config.contributionGitHubStarClicked && config.contributionBuyMeCoffeeClicked &&
                config.contributionTweetClicked && config.contributionLinkedInClicked {
                config.contributionPromptNextWordCount = nil
            }
        }
        refreshContributionMilestonePrompt(
            totalWords: appState.dictationStats.totalWords,
            totalMeetings: appState.meetingStats.totalMeetings
        )
        MuesliTelemetry.signal("contribution_sidebar_share_clicked", parameters: [
            "action": action.rawValue,
            "count": "\(wordCount)",
        ])
    }

    private func openContributionSocialAction(_ action: ContributionMilestoneAction, wordCount: Int) {
        switch action {
        case .tweetAboutMuesli:
            NSWorkspace.shared.open(ContributionSocialShare.tweetURL(wordCount: wordCount))
        case .postOnLinkedIn:
            let message = ContributionSocialShare.message(wordCount: wordCount)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(message, forType: .string)
            NSWorkspace.shared.open(ContributionSocialShare.linkedInURL(wordCount: wordCount))
        case .githubStar, .buyMeCoffee:
            assertionFailure("Support contribution actions should open through supportURL.")
        }
    }
}
