import Foundation

public struct ResolvedSessionProfile: Sendable, Equatable {
    public let language: DictationLanguageMode
    public let modelID: String
    public let naturalPunctuationEnabled: Bool
    public let forceTrailingPeriod: Bool
    public let stripTrailingPeriodOnShortMessage: Bool
    public let matchedAppBundleID: String?

    public init(
        language: DictationLanguageMode,
        modelID: String,
        naturalPunctuationEnabled: Bool,
        forceTrailingPeriod: Bool,
        stripTrailingPeriodOnShortMessage: Bool,
        matchedAppBundleID: String?
    ) {
        self.language = language
        self.modelID = modelID
        self.naturalPunctuationEnabled = naturalPunctuationEnabled
        self.forceTrailingPeriod = forceTrailingPeriod
        self.stripTrailingPeriodOnShortMessage = stripTrailingPeriodOnShortMessage
        self.matchedAppBundleID = matchedAppBundleID
    }
}

/// Resolves per-session dictation rules once at session start (§5 ProfileResolver, §14.2 #3).
/// Precedence: 1. One-shot language override -> 2. Enabled per-app profile (only if master `appProfilesEnabled` is true) -> 3. Global default.
/// Global privacy restrictions are NEVER weakened by an app profile.
public enum ProfileResolver {
    public static func resolve(
        settings: AppSettings,
        targetBundleID: String?,
        oneShotLanguage: DictationLanguageMode?
    ) -> ResolvedSessionProfile {
        let matchedProfile: AppProfileOverride? = {
            guard settings.appProfilesEnabled,
                  let bundleID = targetBundleID?.lowercased(),
                  !bundleID.isEmpty else {
                return nil
            }
            return settings.appProfiles.first {
                $0.isEnabled && $0.bundleID.lowercased() == bundleID
            }
        }()

        let finalLanguage = oneShotLanguage ?? matchedProfile?.languageOverride ?? settings.defaultLanguage
        let finalModelID = settings.modelID(for: finalLanguage)

        let naturalPunct: Bool
        if let profile = matchedProfile, profile.disablePunctuationCleanup {
            naturalPunct = false
        } else {
            naturalPunct = settings.naturalPunctuationEnabled
        }

        let forcePeriod: Bool
        let stripShortPeriod: Bool
        if let profile = matchedProfile {
            switch profile.trailingPeriodPolicy {
            case .keepDefault:
                forcePeriod = settings.forceTrailingPeriod
                stripShortPeriod = false
            case .stripOnShortMessage:
                forcePeriod = false
                stripShortPeriod = true
            case .forcePeriod:
                forcePeriod = true
                stripShortPeriod = false
            }
        } else {
            forcePeriod = settings.forceTrailingPeriod
            stripShortPeriod = false
        }

        return ResolvedSessionProfile(
            language: finalLanguage,
            modelID: finalModelID,
            naturalPunctuationEnabled: naturalPunct,
            forceTrailingPeriod: forcePeriod,
            stripTrailingPeriodOnShortMessage: stripShortPeriod,
            matchedAppBundleID: matchedProfile?.bundleID
        )
    }
}
