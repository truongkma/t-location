//
//  SigningRenewSection.swift
//  TLocation
//

import SwiftUI

/// Settings section for renewing the 7-day signature from inside TLocation.
/// All work and all state live in `SigningRenewer`; this only shows it.
struct SigningRenewSection: View {
    @ObservedObject private var renewer = SigningRenewer.shared

    @State private var isShowingSignIn = false
    @State private var isConfirmingSignOut = false
    @State private var code = ""

    private var isBusy: Bool {
        switch renewer.state {
        case .working, .needsCode: return true
        default: return false
        }
    }

    var body: some View {
        Section {
            accountRow

            // Persisted, so an automatic renewal can be confirmed later even
            // though the log does not survive a relaunch.
            if let result = renewer.lastResult {
                VStack(alignment: .leading, spacing: 2) {
                    Label(
                        result.succeeded ? "Last renewal succeeded" : "Last renewal failed",
                        systemImage: result.succeeded ? "checkmark.seal.fill" : "xmark.seal.fill"
                    )
                    .foregroundStyle(result.succeeded ? .green : .red)
                    Text(AppSigningInfo.formatted(result.at)).font(.caption).foregroundStyle(.secondary)
                    Text(result.succeeded ? "Valid until \(result.detail)" : result.detail)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if renewer.signedInEmail != nil {
                Toggle(isOn: Binding(
                    get: { renewer.isAutoRenewEnabled },
                    set: { renewer.isAutoRenewEnabled = $0 }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Renew Automatically")
                        Text("When less than 2 days are left and TLocation is connected. Never asks for a code on its own; if Apple wants one, renew here.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                Button { renewer.renewNow() } label: {
                    Label("Renew Now", systemImage: "arrow.clockwise")
                }
                .disabled(isBusy)

                Button(role: .destructive) { isConfirmingSignOut = true } label: {
                    Label("Sign Out", systemImage: "person.crop.circle.badge.xmark")
                }
                .disabled(isBusy)
            } else {
                Button { isShowingSignIn = true } label: {
                    Label("Sign In with Apple ID", systemImage: "person.badge.key")
                }
                .disabled(isBusy)
            }

            statusRow
        } header: {
            Text("Signature Renewal")
        } footer: {
            Text("Renews TLocation's 7-day signature in place, like SideStore's refresh. Use the Apple ID that installed TLocation, ideally a secondary one used only for sideloading. It is kept in this device's Keychain and sent only to Apple and the anisette server.")
        }
    }

    /// Every presentation hangs off this one always-visible row, never off the
    /// Section: a modifier on a Section in a Form is applied to each of its
    /// rows, so a single `.sheet` became several competing ones and the
    /// sign-in sheet dismissed itself the moment it appeared.
    private var accountRow: some View {
        LabeledContent("Apple ID", value: renewer.signedInEmail ?? String(localized: "Not signed in"))
        .sheet(isPresented: $isShowingSignIn) {
            AppleIDSignInView()
        }
        .alert("Verification Code", isPresented: Binding(
            get: { if case .needsCode = renewer.state { return true } else { return false } },
            set: { presented in
                if !presented, case .needsCode = renewer.state { renewer.submitCode(nil) }
            }
        )) {
            TextField("Code", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
            Button("Verify") {
                renewer.submitCode(code)
                code = ""
            }
            Button("Cancel", role: .cancel) {
                renewer.submitCode(nil)
                code = ""
            }
        } message: {
            if case .needsCode(let sms, let lastError) = renewer.state {
                let destination = sms
                    ? String(localized: "Enter the code sent by text message.")
                    : String(localized: "Enter the code shown on your other Apple devices.")
                Text(lastError.map { "\($0)\n\(destination)" } ?? destination)
            }
        }
        .confirmationDialog("Sign out of this Apple ID?", isPresented: $isConfirmingSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { renewer.signOut() }
        } message: {
            Text("TLocation forgets the Apple ID and stops renewing. The current signature is not affected.")
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch renewer.state {
        case .idle:
            EmptyView()
        case .working(let step):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(step).font(.caption).foregroundStyle(.secondary)
            }
        case .needsCode:
            Label("Waiting for the verification code…", systemImage: "lock.shield")
                .font(.caption).foregroundStyle(.secondary)
        case .succeeded(let expiry):
            Label("Renewed until \(AppSigningInfo.formatted(expiry))", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.red)
        }
    }
}

/// Collects the Apple ID once. Dismisses as soon as the login starts so the
/// 2FA prompt can appear over Settings; nothing is stored until it succeeds.
private struct AppleIDSignInView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var email = ""
    @State private var password = ""
    @State private var anisetteURL = SigningRenewer.shared.anisetteURL

    private var canSubmit: Bool {
        email.contains("@") && !password.isEmpty && URL(string: anisetteURL)?.scheme?.hasPrefix("http") == true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Apple ID (email)", text: $email)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                } footer: {
                    Text("Must be the Apple ID that signed TLocation in SideStore. Prefer a secondary Apple ID with nothing else on it.")
                }

                Section {
                    TextField(SigningRenewer.defaultAnisetteURL, text: $anisetteURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                } header: {
                    Text("Anisette Server")
                } footer: {
                    Text("Supplies the device identity Apple requires at login. It never sees your password. Keep using the same server: switching invalidates the identity.")
                }
            }
            .navigationTitle("Apple ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sign In") {
                        SigningRenewer.shared.anisetteURL = anisetteURL
                        SigningRenewer.shared.signIn(email: email, password: password)
                        password = ""
                        dismiss()
                    }
                    .disabled(!canSubmit)
                }
            }
        }
    }
}
