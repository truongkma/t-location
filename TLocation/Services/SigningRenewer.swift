//
//  SigningRenewer.swift
//  TLocation
//

import Foundation
import TLocationRenew

/// Renews TLocation's own 7-day signature on the device, SideStore-style but
/// without reinstalling anything.
///
/// A free-account signature lapses when its provisioning profile does; the
/// certificate behind it lives far longer. So a renewal is: log in to the
/// Apple ID that installed the app, download a fresh profile for this app's
/// App ID (`rust/tlocation-renew`), and hand it to `misagent` over the tunnel
/// the app already holds. The binary on disk is untouched and the app keeps
/// running. If SideStore has since replaced or revoked the certificate, the new
/// profile will not cover the installed binary and a full reinstall through
/// SideStore is the only fix; that shows up as an install or check failure.
final class SigningRenewer: ObservableObject {
    enum State: Equatable {
        case idle
        case working(String)
        case needsCode(sms: Bool, lastError: String?)
        case succeeded(Date)
        case failed(String)
    }

    static let shared = SigningRenewer()

    /// iloader's public anisette v3 server, the one isideload is built against.
    static let defaultAnisetteURL = "https://ani.iloader.app"
    /// Automatic renewal starts once less than this is left.
    static let autoRenewWindow: TimeInterval = 2 * 24 * 60 * 60
    /// Floor between two automatic attempts, so a failing login is not retried
    /// against Apple on every tunnel connect (repeated failures can lock an ID).
    private static let autoRetryFloor: TimeInterval = 6 * 60 * 60
    private static let codeTimeout: DispatchTimeInterval = .seconds(5 * 60)

    /// The outcome of the most recent renewal, manual or automatic, persisted.
    struct LastResult: Equatable {
        let at: Date
        let succeeded: Bool
        /// The new expiry, formatted, or the error message.
        let detail: String
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var signedInEmail: String? = AppleIDCredentialStore.email
    @Published private(set) var lastResult: LastResult? = SigningRenewer.loadLastResult()

    /// Only an interactive run (a button the user pressed) may ask for 2FA. An
    /// automatic run that needs a code fails instead of popping a prompt.
    private var isInteractive = false
    private var codeSemaphore: DispatchSemaphore?
    private var submittedCode: String?

    private init() {}

    var anisetteURL: String {
        get { UserDefaults.standard.string(forKey: UserDefaults.Keys.renewAnisetteURL) ?? Self.defaultAnisetteURL }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed.isEmpty ? nil : trimmed, forKey: UserDefaults.Keys.renewAnisetteURL)
        }
    }

    var isAutoRenewEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: UserDefaults.Keys.renewAutomatically) }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: UserDefaults.Keys.renewAutomatically)
        }
    }

    private var isWorking: Bool {
        switch state {
        case .working, .needsCode: return true
        default: return false
        }
    }

    // MARK: - Entry points (main thread)

    /// First sign-in. The credential is stored only once a renewal with it has
    /// gone all the way through, so a typo never sits in the Keychain.
    func signIn(email: String, password: String) {
        let credential = AppleIDCredentialStore.Credential(
            email: email.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password
        )
        run(credential, interactive: true, saveOnSuccess: true, reason: "signing in")
    }

    func renewNow() {
        guard let credential = AppleIDCredentialStore.load() else {
            state = .failed(String(localized: "Sign in with your Apple ID first."))
            return
        }
        run(credential, interactive: true, saveOnSuccess: false, reason: "a manual renewal")
    }

    /// Called with every fresh expiry reading. Silent: never prompts, never
    /// alerts, and declines unless everything lines up.
    func renewIfDue(expiry: Date?) {
        guard isAutoRenewEnabled, !isWorking,
              let expiry, expiry.timeIntervalSinceNow < Self.autoRenewWindow,
              let credential = AppleIDCredentialStore.load()
        else { return }

        let defaults = UserDefaults.standard
        let lastAttempt = defaults.double(forKey: UserDefaults.Keys.renewLastAutoAttempt)
        guard Date().timeIntervalSince1970 - lastAttempt >= Self.autoRetryFloor else { return }
        defaults.set(Date().timeIntervalSince1970, forKey: UserDefaults.Keys.renewLastAutoAttempt)

        run(credential, interactive: false, saveOnSuccess: false, reason: "the signature nearing expiry")
    }

    /// Answers a pending 2FA prompt; `nil` cancels the login.
    func submitCode(_ code: String?) {
        guard case .needsCode = state, let semaphore = codeSemaphore else { return }
        submittedCode = code?.trimmingCharacters(in: .whitespacesAndNewlines)
        state = .working(String(localized: "Verifying code…"))
        codeSemaphore = nil
        semaphore.signal()
    }

    /// Forgets the Apple ID and this device's anisette identity.
    func signOut() {
        guard !isWorking else { return }
        AppleIDCredentialStore.delete()
        try? FileManager.default.removeItem(at: Self.storageDirectory)
        isAutoRenewEnabled = false
        signedInEmail = nil
        state = .idle
        LogManager.shared.addInfoLog("Signed out of the Apple ID used for renewing the signature.")
    }

    // MARK: - The renewal

    private func run(
        _ credential: AppleIDCredentialStore.Credential,
        interactive: Bool,
        saveOnSuccess: Bool,
        reason: String
    ) {
        guard !isWorking else { return }

        guard TunnelManager.shared.isConnected else {
            fail(String(localized: "Connect to the device first: turn on LocalDevVPN and wait for TLocation to connect."), interactive: interactive)
            return
        }
        // Installing goes through the same device endpoint a simulation holds.
        guard !LocationSimulationSession.isOpen, !LocationSimulationSession.isMaintained else {
            fail(String(localized: "Stop simulating a location first, then renew."), interactive: interactive)
            return
        }
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else {
            fail("This build reports no bundle identifier.", interactive: interactive)
            return
        }

        isInteractive = interactive
        state = .working(String(localized: "Signing in to Apple…"))
        LogManager.shared.addInfoLog("Renewing the signature after \(reason).")

        let anisetteURL = self.anisetteURL
        let storage = Self.preparedStorageDirectory()

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let profile: Data
            do {
                profile = try fetchProfile(credential, anisetteURL: anisetteURL, storage: storage, bundleIdentifier: bundleIdentifier)
            } catch {
                DispatchQueue.main.async { self.fail(error.localizedDescription, interactive: interactive) }
                return
            }

            // Never install something that does not cover this app: a wrong
            // profile would not hurt, but it would not help either, and the
            // check catches a mismatched Apple ID with a clear message.
            guard let expiry = AppSigningInfo.expirationDate(forBundleIdentifier: bundleIdentifier, in: [profile]),
                  expiry > Date()
            else {
                DispatchQueue.main.async {
                    self.fail(String(localized: "Apple returned a profile that does not cover TLocation."), interactive: interactive)
                }
                return
            }

            DispatchQueue.main.async { self.state = .working(String(localized: "Installing the new profile…")) }

            LocationSimulationCommandQueue.shared.async {
                do {
                    try JITEnableContext.shared.installProvisioningProfile(profile)
                } catch {
                    DispatchQueue.main.async { self.fail(error.localizedDescription, interactive: interactive) }
                    return
                }

                DispatchQueue.main.async {
                    if saveOnSuccess {
                        AppleIDCredentialStore.save(credential)
                        self.signedInEmail = credential.email
                    }
                    self.state = .succeeded(expiry)
                    self.record(succeeded: true, detail: AppSigningInfo.formatted(expiry))
                    LogManager.shared.addInfoLog("Signature renewed until \(AppSigningInfo.formatted(expiry)).")
                    SigningExpiryMonitor.shared.refreshIfPossible(reason: "renewing the signature", force: true)
                }
            }
        }
    }

    /// Blocking: the Rust side runs the whole login on its own runtime and
    /// calls back into `askForCode` on one of its threads when Apple wants 2FA.
    private func fetchProfile(
        _ credential: AppleIDCredentialStore.Credential,
        anisetteURL: String,
        storage: URL,
        bundleIdentifier: String
    ) throws -> Data {
        var profilePointer: UnsafeMutablePointer<UInt8>?
        var profileLength = 0
        var errorPointer: UnsafeMutablePointer<CChar>?
        let context = Unmanaged.passUnretained(self).toOpaque()

        let status = tlr_fetch_profile(
            credential.email,
            credential.password,
            anisetteURL,
            storage.path,
            bundleIdentifier,
            { context, sms, lastError, outCode, capacity in
                guard let context, let outCode else { return false }
                let renewer = Unmanaged<SigningRenewer>.fromOpaque(context).takeUnretainedValue()
                let message = lastError.map { String(cString: $0) }
                guard let code = renewer.askForCode(sms: sms, lastError: message), !code.isEmpty else { return false }
                let bytes = Array(code.utf8.prefix(capacity - 1))
                for (index, byte) in bytes.enumerated() { outCode[index] = CChar(bitPattern: byte) }
                outCode[bytes.count] = 0
                return true
            },
            context,
            &profilePointer,
            &profileLength,
            &errorPointer
        )

        defer {
            tlr_free_bytes(profilePointer, profileLength)
            tlr_free_string(errorPointer)
        }

        guard status == TLR_OK, let profilePointer else {
            let detail = errorPointer.map { String(cString: $0) } ?? "Unknown error (\(status))"
            throw NSError(domain: "SigningRenewer", code: Int(status), userInfo: [NSLocalizedDescriptionKey: detail])
        }
        return Data(bytes: profilePointer, count: profileLength)
    }

    /// Runs on a Rust worker thread. Publishes the prompt and waits for
    /// `submitCode`, or gives up after five minutes.
    private func askForCode(sms: Bool, lastError: String?) -> String? {
        guard isInteractive else { return nil }
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.main.sync {
            self.submittedCode = nil
            self.codeSemaphore = semaphore
            self.state = .needsCode(sms: sms, lastError: lastError)
        }
        guard semaphore.wait(timeout: .now() + Self.codeTimeout) == .success else {
            DispatchQueue.main.sync { self.codeSemaphore = nil }
            return nil
        }
        return DispatchQueue.main.sync { self.submittedCode }
    }

    private func record(succeeded: Bool, detail: String) {
        let result = LastResult(at: Date(), succeeded: succeeded, detail: detail)
        lastResult = result
        let defaults = UserDefaults.standard
        defaults.set(result.at.timeIntervalSince1970, forKey: UserDefaults.Keys.renewLastResultAt)
        defaults.set(succeeded, forKey: UserDefaults.Keys.renewLastResultSucceeded)
        defaults.set(detail, forKey: UserDefaults.Keys.renewLastResultDetail)
    }

    private static func loadLastResult() -> LastResult? {
        let defaults = UserDefaults.standard
        guard let at = defaults.object(forKey: UserDefaults.Keys.renewLastResultAt) as? Double,
              let detail = defaults.string(forKey: UserDefaults.Keys.renewLastResultDetail)
        else { return nil }
        return LastResult(
            at: Date(timeIntervalSince1970: at),
            succeeded: defaults.bool(forKey: UserDefaults.Keys.renewLastResultSucceeded),
            detail: detail
        )
    }

    private func fail(_ message: String, interactive: Bool) {
        state = .failed(message)
        record(succeeded: false, detail: message)
        let prefix = interactive ? "Renewing the signature failed" : "Automatic signature renewal failed"
        LogManager.shared.addWarningLog("\(prefix): \(message)")
    }

    // MARK: - Anisette storage

    /// Anisette provisioning state (the per-"device" identity Apple sees). Not
    /// a secret like the password, but it is this install's login identity, so
    /// it is file-protected and kept out of backups.
    private static var storageDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AppleAuth", isDirectory: true)
    }

    private static func preparedStorageDirectory() -> URL {
        var url = storageDirectory
        try? FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }
}
