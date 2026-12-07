import Foundation

extension UserDefaults {
    enum Keys {
        static let targetDeviceIP = "TunnelDeviceIP"
        /// `timeIntervalSince1970` of the signing expiry the user chose to stop being
        /// warned about. Keyed to the date rather than stored as a plain flag so that
        /// refreshing in SideStore — which mints a new certificate and a new expiry —
        /// brings the warning back next week instead of silencing it forever.
        static let suppressedExpiryWarning = "suppressedExpiryWarning"

        /// `timeIntervalSince1970` of the signing expiry last read from the
        /// device's `misagent` service. Absent when the last successful read
        /// found no profile covering this app — which is "unknown", not
        /// "expired". See `SigningExpiryMonitor`.
        static let signingExpiryDate = "signingExpiryDate"
        /// `timeIntervalSince1970` of the last *successful* signing-expiry read.
        /// Its absence is what "never checked" means, so a failed read must never
        /// write it.
        static let signingExpiryCheckedAt = "signingExpiryCheckedAt"

        /// Bool: renew the signature automatically when it nears expiry. See
        /// `SigningRenewer`. The Apple ID itself is in the Keychain, never here.
        static let renewAutomatically = "renewAutomatically"
        /// Anisette v3 server URL used for Apple ID logins. Absent = default.
        static let renewAnisetteURL = "renewAnisetteURL"
        /// `timeIntervalSince1970` of the last automatic renewal attempt, to
        /// rate-limit retries against Apple.
        static let renewLastAutoAttempt = "renewLastAutoAttempt"
        /// The last renewal's outcome, kept across launches so an automatic
        /// renewal can be confirmed later (the log lives in memory only):
        /// `timeIntervalSince1970` of when it finished, whether it succeeded,
        /// and either the new expiry (formatted) or the error message.
        static let renewLastResultAt = "renewLastResultAt"
        static let renewLastResultSucceeded = "renewLastResultSucceeded"
        static let renewLastResultDetail = "renewLastResultDetail"

        /// Security-scoped URL bookmark for the JSON file the user linked as a
        /// bookmark sync file. See `BookmarkSyncFile`.
        static let bookmarkSyncFileBookmark = "bookmarkSyncFileBookmark"
        /// Last known display name of that file. Stored separately from the URL
        /// bookmark so Settings can still name the file in an error message on a
        /// launch where the bookmark no longer resolves.
        static let bookmarkSyncFileName = "bookmarkSyncFileName"
        /// `timeIntervalSince1970` of the last successful read from or write to
        /// the sync file. Absent until the first one succeeds.
        static let bookmarkSyncLastSyncedAt = "bookmarkSyncLastSyncedAt"

        /// `AppLanguage.rawValue` for the language override chosen in Settings.
        /// Absent (or "system") means follow the device language. See
        /// `LanguageSettings`.
        static let appLanguage = "appLanguage"
    }
}
