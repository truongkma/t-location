//
//  SettingsView.swift
//  TLocation
//

import CoreLocation
import SwiftUI
import UniformTypeIdentifiers
import UIKit

private enum SettingsLinks {
    static let pairingFileGuide = URL(string: "https://github.com/StikDebug/StikDebug-Guide/blob/main/pairing_file.md")!
    static let localDevVPN = URL(string: "https://apps.apple.com/us/app/localdevvpn/id6755608044")!
}

/// Wraps the encoded bookmark JSON for `.fileExporter`, which hands the user the
/// system save sheet (Files, iCloud Drive, and anything else with a document
/// provider). Read-only: the export never round-trips back through this type.
private struct BookmarksDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Which file picker is currently requested. SwiftUI only reliably presents one
/// `.fileImporter` per view — stacking two at the same modifier-chain level means
/// the second one silently never fires — so "Import Pairing File", "Import
/// Bookmarks" and "Link Sync File" all route through this single piece of state
/// and a single `.fileImporter` modifier below.
private enum PendingImport: Identifiable {
    case pairingFile
    case bookmarks
    case bookmarkSyncFile

    var id: Int {
        switch self {
        case .pairingFile: return 0
        case .bookmarks: return 1
        case .bookmarkSyncFile: return 2
        }
    }

    var allowedContentTypes: [UTType] {
        switch self {
        case .pairingFile: return PairingFileStore.supportedContentTypes
        // A `.json` file only reports `public.json` when whoever wrote it said
        // so. The same bytes arriving from iCloud Drive, a messaging app or a
        // Files copy often carry `public.text` or just `public.data`, and a
        // picker limited to `.json` greys those out — the file is visible but
        // cannot be chosen. Accepting the broader types keeps them selectable;
        // `BookmarkStore.decode` is what actually validates the contents, and
        // it already reports a clear error for anything that is not a
        // TLocation bookmarks file.
        case .bookmarks, .bookmarkSyncFile: return [.json, .plainText, .text, .data]
        }
    }
}

/// File-scope so it is built once rather than on every render of the sync rows.
private let syncTimestampFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .short
    formatter.timeStyle = .short
    return formatter
}()

struct SettingsView: View {
    @AppStorage("keepAliveLocation") private var keepAliveLocation = true
    @AppStorage(UserDefaults.Keys.targetDeviceIP) private var targetDeviceIP = DeviceConnectionContext.defaultTargetIPAddress
    /// Off by default — the user must opt in. Read live by the resend loop in
    /// `LocationSimulationView`, so this only ever affects the periodic resends
    /// of an already-active simulation, never the initial "Simulate Location"
    /// call, the pin, or anything else shown on screen.
    @AppStorage("naturalGPSDrift") private var naturalGPSDrift = false

    /// Mirrors `LanguageSettings.selected`; the `onChange` below is what writes
    /// the matching `AppleLanguages` override.
    @State private var selectedLanguage = LanguageSettings.selected
    /// True once the stored choice differs from the one this process launched
    /// with — i.e. only when reopening the app would actually change something.
    @State private var languageNeedsRestart = LanguageSettings.selected != LanguageSettings.activeAtLaunch

    @State private var isImportingFile = false
    /// Cheap existence check only — `prepareURL()` does directory creation and a
    /// full byte-compare, which has no business running while a view body renders.
    @State private var pairingFileExists = FileManager.default.fileExists(
        atPath: PairingFileStore.url.path
    )
    @State private var pairingImportMessage: (text: String, isError: Bool)?
    /// Drives the single consolidated `.fileImporter` below — see `PendingImport`.
    @State private var pendingImport: PendingImport?
    @State private var showDDIConfirmation = false
    @State private var isRedownloadingDDI = false
    @State private var ddiDownloadProgress: Double = 0.0
    @State private var ddiStatusMessage: String = ""
    @State private var ddiResultMessage: (text: String, isError: Bool)?

    /// Which import the user asked for, kept separate from `pendingImport`.
    ///
    /// `pendingImport` drives the picker's `isPresented`, so choosing a file
    /// dismisses the picker and clears it — and that happens before the
    /// completion closure runs. Reading `pendingImport` there therefore found
    /// `nil` and silently did nothing. This copy is cleared only after the
    /// result has been routed, so it is still valid when the completion fires.
    @State private var requestedImport: PendingImport?

    // Bookmarks. Loaded once when the sheet appears and kept in step with every
    // import, so the count row never lies about what is in the store.
    @State private var bookmarks: [LocationBookmark] = []
    @State private var isShowingBookmarkExporter = false
    @State private var bookmarkExportDocument: BookmarksDocument?
    /// Stamped when Create Sync File is tapped rather than computed in `body`,
    /// which would rebuild a `DateFormatter` on every render.
    @State private var bookmarkExportFilename = ""
    @State private var bookmarkMessage: (text: String, isError: Bool)?

    // Linked sync file. A singleton that outlives this sheet, so `@ObservedObject`
    // rather than `@StateObject`: this view watches it, it does not own it.
    @ObservedObject private var syncFile = BookmarkSyncFile.shared
    /// Only for the error badge on the Logs row — the log itself is read by
    /// `LogsView`. Another singleton this view watches rather than owns.
    @ObservedObject private var logManager = LogManager.shared
    @State private var isSyncing = false
    @State private var syncMessage: (text: String, isError: Bool)?

    /// Watched, not owned — same singleton the keep-alive toggle drives. It
    /// republishes the app's location authorization from its
    /// `CLLocationManagerDelegate`, which is the only reliable notice of a
    /// change the user makes over in system Settings.
    @ObservedObject private var backgroundLocation = BackgroundLocationManager.shared

    /// Watched, not owned. Holds the last signing expiry read from the device;
    /// this view shows it and asks for a refresh, and never reads the app bundle.
    @ObservedObject private var signing = SigningExpiryMonitor.shared

    @Environment(\.scenePhase) private var scenePhase

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    var body: some View {
        NavigationStack {
            Form {
                languageSection

                Section("Pairing File") {
                    // Deliberately not a green "imported" tick.
                    //
                    // The only thing this app can cheaply know is that a file
                    // exists at the expected path; whether the device still
                    // accepts it is answered by the pairing handshake inside
                    // `tunnel_create_rppairing` and nowhere else. A reassuring
                    // checkmark next to a pairing file that has since expired is
                    // exactly what kept one user re-reading this row while every
                    // connection attempt failed, so the row now says only what
                    // is true and points at the one action that can help.
                    if pairingFileExists {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Pairing file present", systemImage: "doc.text.fill")
                            Text("TLocation cannot tell whether it still works until it connects to the device. If connecting keeps failing, replace it with a freshly generated file.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    // One button, always live, and its label says what the tap
                    // will actually do.
                    //
                    // This used to be a prominent "Import Pairing File" that was
                    // `.disabled` once a file existed, with a small "Replace
                    // Pairing File" link underneath. A disabled row in a Form
                    // looks very much like an enabled one, so tapping the
                    // obvious button did nothing at all — no picker, no message
                    // — and a user reasonably concluded they had replaced the
                    // file when they had not. A control that swallows a tap is
                    // worse than no control, and the original point of the
                    // disabling (don't re-import by accident) is served just as
                    // well by a button that says "Replace".
                    Button {
                        pairingImportMessage = nil
                        pendingImport = .pairingFile
                        requestedImport = .pairingFile
                    } label: {
                        Label(
                            pairingFileExists ? "Replace Pairing File" : "Import Pairing File",
                            systemImage: pairingFileExists ? "arrow.triangle.2.circlepath" : "doc.badge.plus"
                        )
                    }
                    // The only remaining disabled state, and it lasts for the
                    // duration of one file copy. The spinner row directly below
                    // says why, so the tap is never silently ignored.
                    .disabled(isImportingFile)

                    if isImportingFile {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("Importing pairing file…")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else if let pairingImportMessage {
                        Label(
                            pairingImportMessage.text,
                            systemImage: pairingImportMessage.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(pairingImportMessage.isError ? .red : .green)
                    }
                }

                Section("Background Keep-Alive") {
                    Toggle(isOn: $keepAliveLocation) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Background Location")
                            Text("Uses low-accuracy location to stay alive while simulating.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: keepAliveLocation) { _, enabled in
                        if !enabled { BackgroundLocationManager.shared.stop() }
                    }

                    alwaysAuthorizationWarning
                }

                Section("Simulation") {
                    Toggle(isOn: $naturalGPSDrift) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Natural GPS Drift")
                            Text("Adds a few metres of random movement so the simulated position looks like a real GPS fix.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Bookmarks") {
                    Text(bookmarkCountText)
                        .foregroundStyle(bookmarks.isEmpty ? .secondary : .primary)

                    Button {
                        bookmarkMessage = nil
                        pendingImport = .bookmarks
                        requestedImport = .bookmarks
                    } label: {
                        Label("Import Bookmarks", systemImage: "square.and.arrow.down")
                    }
                    .foregroundStyle(.primary)

                    if let bookmarkMessage {
                        Label(
                            bookmarkMessage.text,
                            systemImage: bookmarkMessage.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(bookmarkMessage.isError ? .red : .green)
                    } else {
                        Text("Exported bookmarks are saved as a JSON file you can keep in Files or iCloud Drive and import again after reinstalling.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                bookmarkSyncSection

                SigningRenewSection()

                Section("Advanced") {
                    signingExpiryRows

                    HStack {
                        Text("Target Device IP")
                        Spacer()
                        TextField(DeviceConnectionContext.defaultTargetIPAddress, text: $targetDeviceIP)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(.secondary)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .keyboardType(.numbersAndPunctuation)
                            .frame(maxWidth: 160)
                    }
                    Button { showDDIConfirmation = true } label: {
                        Label("Redownload DDI", systemImage: "arrow.down.circle")
                    }
                    .foregroundStyle(.primary)
                    .disabled(isRedownloadingDDI)

                    if isRedownloadingDDI {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: ddiDownloadProgress, total: 1.0)
                            Text(ddiStatusMessage).font(.caption).foregroundStyle(.secondary)
                        }
                    } else if let result = ddiResultMessage {
                        Text(result.text).font(.caption).foregroundStyle(result.isError ? .red : .green)
                    }
                }

                // Public releases ship without the log viewer; Debug and builds
                // made with `TLOCATION_LOGS` in SWIFT_ACTIVE_COMPILATION_CONDITIONS keep it.
                #if DEBUG || TLOCATION_LOGS
                Section("Diagnostics") {
                    // A push, not a sheet: Settings is already inside a
                    // `NavigationStack`, and the log screen adds no file
                    // importer or exporter of its own — sharing goes through
                    // `ShareLink` — so it cannot collide with the single
                    // importer/exporter pair this view owns.
                    NavigationLink {
                        LogsView()
                    } label: {
                        Label("Logs", systemImage: "doc.text.magnifyingglass")
                    }
                    .badge(logManager.errorCount)

                    Text("A record of what happened while connecting, mounting the DDI and simulating a location. Copy or share it when reporting a problem. Coordinates are never recorded.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                #endif

                Section("Help") {
                    Link(destination: SettingsLinks.pairingFileGuide) {
                        Label("Pairing File Guide", systemImage: "questionmark.circle")
                    }
                    Link(destination: SettingsLinks.localDevVPN) {
                        Label("Download LocalDevVPN", systemImage: "arrow.down.circle")
                    }
                }

                Section {
                    Text("TLocation \(appVersion) • iOS \(UIDevice.current.systemVersion)")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                bookmarks = BookmarkStore.load()
                // Confirms the linked file is still where it was, so a file
                // deleted or moved since the last launch is reported here
                // rather than only after the next failed write.
                syncFile.refresh()
                // Opportunistic, like every other caller: it declines unless the
                // tunnel is up, nothing is simulating, and the last reading is
                // old enough to be worth replacing.
                signing.refreshIfPossible(reason: "opening Settings")
            }
            // Belt and braces only. `BackgroundLocationManager` republishes the
            // status from its authorization delegate callback, which already
            // covers a change made in system Settings while this sheet was
            // open; this just re-reads it on the way back in case that callback
            // is ever missed. It is deliberately not the sole mechanism — the
            // sheet can sit on screen through an authorization change without
            // the scene ever leaving `.active`.
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active { backgroundLocation.refreshAuthorizationStatus() }
            }
        }
        // The exporter lives on its own invisible subview (rather than chained
        // directly alongside the importer below) so its presentation trigger has
        // its own view identity — the same modifier-conflict class of bug that
        // broke the two stacked `.fileImporter`s can bite an exporter mixed in
        // with an importer at the same level, and this sidesteps it entirely.
        .background(
            Color.clear
                .fileExporter(
                    isPresented: $isShowingBookmarkExporter,
                    document: bookmarkExportDocument,
                    contentType: .json,
                    defaultFilename: bookmarkExportFilename
                ) { result in
                    switch result {
                    case .success(let url):
                        // The save sheet has already written the bookmarks
                        // into the new file; linking it records the URL
                        // bookmark and reconciles the two sides.
                        linkSyncFile(at: url, wasJustCreated: true)
                    case .failure(let error):
                        // Cancelling the save sheet reports itself as a failure.
                        // It is not one, and saying "Could not create a sync
                        // file" for a deliberate Cancel would be nonsense.
                        guard !isUserCancellation(error) else { return }
                        let detail = error.localizedDescription
                        syncMessage = (String(localized: "Could not create a sync file: \(detail)"), true)
                        scheduleSyncStatusDismiss()
                    }
                }
        )
        // Single consolidated importer for "Import Pairing File" / "Replace
        // Pairing File", "Import Bookmarks" and "Link Sync File" — see
        // `PendingImport`. Adding a fourth caller means a fourth enum case, not
        // a second `.fileImporter`.
        // `isPresented` derives from `pendingImport`, and clears it on dismiss
        // (including cancel, which never invokes the completion closure) so a
        // stale non-nil `pendingImport` can never block the next tap.
        .fileImporter(
            isPresented: Binding(
                get: { pendingImport != nil },
                set: { isPresented in if !isPresented { pendingImport = nil } }
            ),
            allowedContentTypes: pendingImport?.allowedContentTypes ?? PairingFileStore.supportedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            let requested = requestedImport
            requestedImport = nil
            pendingImport = nil
            switch requested {
            case .bookmarks:
                importBookmarks(from: result)
            case .bookmarkSyncFile:
                linkSyncFile(from: result)
            case .pairingFile:
                importPairingFile(from: result)
            case nil:
                break
            }
        }
        .confirmationDialog("Redownload DDI Files?", isPresented: $showDDIConfirmation, titleVisibility: .visible) {
            Button("Redownload", role: .destructive) { redownloadDDIPressed() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Existing DDI files will be removed before downloading fresh copies.")
        }
    }

    // MARK: - Signing Expiry

    /// What the device last said about when this install's signature expires,
    /// and when it said it.
    ///
    /// Three honest states, and no fourth:
    ///
    /// * never read — says so. It does **not** fall back to the date baked into
    ///   the app bundle at install time, which stops moving the moment SideStore
    ///   first refreshes the app and from then on reads as long expired.
    /// * read, no profile for this app — says that too. An App Store or
    ///   TrollStore install has no expiry to report, which is not "expired".
    /// * read — the date, how long is left, and when it was checked.
    @ViewBuilder
    private var signingExpiryRows: some View {
        HStack {
            Text("Signing expires")
            Spacer()
            Text(signingExpiryValue)
                .foregroundStyle(signingExpiryColor)
                .multilineTextAlignment(.trailing)
        }

        if let reading = signing.reading {
            HStack {
                Text("Last checked")
                Spacer()
                Text(syncTimestampFormatter.string(from: reading.checkedAt))
                    .foregroundStyle(.secondary)
            }
            Text("Read from the provisioning profile on this device, so it follows a SideStore refresh.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("TLocation reads this from the device, and can only check it while connected.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var signingExpiryValue: String {
        guard let reading = signing.reading else {
            return String(localized: "Not checked yet")
        }
        guard let expiry = reading.expirationDate else {
            return String(localized: "No profile on this device")
        }
        return "\(AppSigningInfo.formatted(expiry)) (\(AppSigningInfo.remainingPhrase(until: expiry)))"
    }

    /// Red once the signature has lapsed, orange inside the last day, otherwise
    /// the same muted grey as every other detail value in this form.
    ///
    /// Alarm colours are spent only on a reading recent enough to still be true.
    /// A stale one keeps the muted grey — it is still shown, with its "Last
    /// checked" time beside it, but it does not get to shout: an expiry only ever
    /// moves later, so an old reading can be wrong in exactly the alarming
    /// direction, which is the bug this whole change exists to stop repeating.
    private var signingExpiryColor: Color {
        guard let expiry = signing.reading?.expirationDate, signing.isTrustworthy else {
            return .secondary
        }
        if AppSigningInfo.hasExpired(expiry) { return .red }
        return AppSigningInfo.isExpiringSoon(expiry) ? .orange : .secondary
    }

    // MARK: - Background Keep-Alive Warning

    /// Background location updates only keep a backgrounded app alive under
    /// `.authorizedAlways`. Under "While Using the App" — which is what the
    /// system prompt offers first, and what iOS leaves the app on whenever it
    /// defers the Always upgrade prompt — the toggle above looks on and does
    /// nothing: iOS suspends TLocation shortly after it is backgrounded, the
    /// resend loop stops, and the device quietly falls back to its real
    /// location. That failure is completely silent without this row.
    ///
    /// Shown only when the toggle is on *and* the authorization is not
    /// `.authorizedAlways`, so the normal case is never nagged. `.denied` and
    /// `.restricted` deliberately land here too: the outcome for the user is
    /// identical, and so is the fix.
    ///
    /// Deliberately does not call `requestAlwaysAuthorization()`. That stays in
    /// `BackgroundLocationManager.start()`; iOS only shows the prompt in
    /// limited circumstances, so a button here would often do nothing visible
    /// at all — worse than no button. This opens system Settings instead, which
    /// always works.
    @ViewBuilder
    private var alwaysAuthorizationWarning: some View {
        if keepAliveLocation, backgroundLocation.authorizationStatus != .authorizedAlways {
            VStack(alignment: .leading, spacing: 8) {
                Label(
                    "Background keep-alive needs “Always” location access and will not work without it. Set location access to Always so the simulation keeps running when TLocation is in the background.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)

                // `.plain` so only the label itself is a hit target: a default
                // button inside a Form row makes the whole row tappable, and
                // this row is mostly explanatory text.
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.plain)
                .font(.footnote)
                .foregroundStyle(.tint)
            }
        }
    }

    // MARK: - Language Section

    /// Forces the app's language regardless of the device setting. See
    /// `LanguageSettings` for why this only takes effect on the next launch —
    /// the footer says so, because a control that looks instant and is not
    /// would be worse than no control at all.
    @ViewBuilder
    private var languageSection: some View {
        Section("Language") {
            Picker("Language", selection: $selectedLanguage) {
                ForEach(AppLanguage.allCases) { language in
                    if let endonym = language.endonym {
                        // Language names are shown in their own language, so
                        // they are deliberately not translated.
                        Text(verbatim: endonym).tag(language)
                    } else {
                        Text("System").tag(language)
                    }
                }
            }
            .pickerStyle(.menu)
            .onChange(of: selectedLanguage) { _, language in
                LanguageSettings.apply(language)
                languageNeedsRestart = language != LanguageSettings.activeAtLaunch
            }

            if languageNeedsRestart {
                Label(
                    "Close and reopen TLocation to switch language.",
                    systemImage: "arrow.clockwise.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            } else {
                Text("The new language is applied the next time you open TLocation.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Sync File Section

    /// A linked JSON file that TLocation rewrites on every bookmark change.
    /// Deliberately its own section: it is a standing arrangement, unlike the
    /// one-shot Export and Import above it.
    @ViewBuilder
    private var bookmarkSyncSection: some View {
        Section("Bookmark Sync File") {
            if let fileName = syncFile.status.fileName {
                HStack {
                    Text("Linked File")
                    Spacer()
                    Text(fileName)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if let failure = syncFile.status.failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if let lastSyncedAt = syncFile.status.lastSyncedAt {
                    HStack {
                        Text("Last Synced")
                        Spacer()
                        Text(syncTimestampFormatter.string(from: lastSyncedAt))
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    syncNowPressed()
                } label: {
                    Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                }
                .foregroundStyle(.primary)
                .disabled(isSyncing)

                Button(role: .destructive) {
                    unlinkSyncFilePressed()
                } label: {
                    Label("Unlink Sync File", systemImage: "xmark.circle")
                }
                .disabled(isSyncing)
            } else {
                Button {
                    syncMessage = nil
                    pendingImport = .bookmarkSyncFile
                    requestedImport = .bookmarkSyncFile
                } label: {
                    Label("Link Sync File", systemImage: "link")
                }
                .foregroundStyle(.primary)
                .disabled(isSyncing)

                Button {
                    createSyncFilePressed()
                } label: {
                    Label("Create Sync File", systemImage: "doc.badge.plus")
                }
                .foregroundStyle(.primary)
                .disabled(isSyncing)
            }

            if isSyncing {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Syncing bookmarks…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if let syncMessage {
                Label(
                    syncMessage.text,
                    systemImage: syncMessage.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(syncMessage.isError ? .red : .green)
            } else if syncFile.status.isLinked {
                Text("Bookmarks are written to this file whenever they change. Link the same file on another device to share them.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Link a JSON file — one kept in iCloud Drive works well — and TLocation keeps it up to date, so your bookmarks survive reinstalling the app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Sync File Actions

    private func createSyncFilePressed() {
        syncMessage = nil
        bookmarks = BookmarkStore.load()
        do {
            bookmarkExportDocument = BookmarksDocument(data: try BookmarkStore.exportData(bookmarks))
            bookmarkExportFilename = BookmarkStore.syncFileName
            isShowingBookmarkExporter = true
        } catch {
            let detail = error.localizedDescription
            syncMessage = (String(localized: "Could not create a sync file: \(detail)"), true)
            scheduleSyncStatusDismiss()
        }
    }

    private func linkSyncFile(from result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            linkSyncFile(at: url)
        case .failure(let error):
            guard !isUserCancellation(error) else { return }
            let detail = error.localizedDescription
            syncMessage = (String(localized: "Could not link that file: \(detail)"), true)
            scheduleSyncStatusDismiss()
        }
    }

    private func isUserCancellation(_ error: Error) -> Bool {
        (error as? CocoaError)?.code == .userCancelled
    }

    /// Shared by "Link Sync File" (a file the picker returned) and "Create Sync
    /// File" (a file the save sheet just wrote). Both hand back a URL that is
    /// security scoped for as long as this call runs, which is when
    /// `BookmarkSyncFile` has to mint its bookmark data.
    ///
    /// `wasJustCreated` only changes the failure wording: a file that was just
    /// written but could not be linked is a state the user can recover from by
    /// picking it, and the message has to say so rather than leave them
    /// wondering whether the file exists.
    private func linkSyncFile(at url: URL, wasJustCreated: Bool = false) {
        syncMessage = nil
        isSyncing = true
        // Opened here, synchronously inside the picker's completion, and held
        // for the whole async link so the sandbox extension cannot be reclaimed
        // while the work is still in flight. `BookmarkSyncFile` opens its own
        // nested scope; start/stop calls are reference counted.
        let accessing = url.startAccessingSecurityScopedResource()
        Task {
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let outcome = try await BookmarkSyncFile.shared.link(to: url)
                syncMessage = (linkSummary(outcome), false)
            } catch {
                let detail = error.localizedDescription
                syncMessage = wasJustCreated
                    ? (String(localized: "The file was saved, but TLocation could not link it. Tap Link Sync File and choose it."), true)
                    : (String(localized: "Could not link that file: \(detail)"), true)
            }
            // Reloaded on both paths: a link that failed part-way may still have
            // merged the file's contents into the local list, and the count row
            // above must not go stale.
            bookmarks = BookmarkStore.load()
            isSyncing = false
            scheduleSyncStatusDismiss()
        }
    }

    private func syncNowPressed() {
        syncMessage = nil
        isSyncing = true
        Task {
            do {
                let outcome = try await BookmarkSyncFile.shared.pull()
                syncMessage = (syncSummary(outcome), false)
            } catch {
                let detail = error.localizedDescription
                syncMessage = (String(localized: "Sync failed: \(detail)"), true)
            }
            bookmarks = BookmarkStore.load()
            isSyncing = false
            scheduleSyncStatusDismiss()
        }
    }

    private func unlinkSyncFilePressed() {
        BookmarkSyncFile.shared.unlink()
        syncMessage = (String(localized: "Sync file unlinked. The file itself was not deleted."), false)
        scheduleSyncStatusDismiss()
    }

    // Whole sentences per case rather than assembled fragments, so a translator
    // gets a complete string to work with.

    private func linkSummary(_ outcome: BookmarkSyncFile.SyncOutcome) -> String {
        let name = outcome.fileName
        if outcome.added == 0 {
            return String(localized: "Linked “\(name)”.")
        }
        if outcome.skipped == 0 {
            return String(localized: "Linked “\(name)”. Added \(outcome.added) saved locations from the file.")
        }
        return String(localized: "Linked “\(name)”. Added \(outcome.added), skipped \(outcome.skipped) already saved.")
    }

    private func syncSummary(_ outcome: BookmarkSyncFile.SyncOutcome) -> String {
        if outcome.added == 0 && outcome.skipped == 0 {
            return String(localized: "Synced. The file had nothing new.")
        }
        if outcome.skipped == 0 {
            return String(localized: "Synced. Added \(outcome.added) saved locations.")
        }
        return String(localized: "Synced. Added \(outcome.added), skipped \(outcome.skipped) already saved.")
    }

    /// Same self-cancelling pattern as `scheduleBookmarkStatusDismiss`: only
    /// clears the line if it still shows the message this call scheduled.
    private func scheduleSyncStatusDismiss() {
        let pending = syncMessage?.text
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await MainActor.run {
                if syncMessage?.text == pending { syncMessage = nil }
            }
        }
    }

    // MARK: - Pairing File

    private func importPairingFile(from result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            isImportingFile = true
            pairingImportMessage = nil
            do {
                try PairingFileStore.importFromPicker(url)
                isImportingFile = false
                pairingFileExists = true
                LogManager.shared.addInfoLog("Pairing file imported from \(url.lastPathComponent)")
                pairingImportMessage = (String(localized: "Imported successfully"), false)
                startTunnelInBackground()
                schedulePairingStatusDismiss()
            } catch {
                isImportingFile = false
                let detail = error.localizedDescription
                LogManager.shared.addErrorLog("Pairing file import failed for \(url.lastPathComponent): \(detail)")
                pairingImportMessage = (String(localized: "Import failed: \(detail)"), true)
                schedulePairingStatusDismiss()
            }
        case .failure(let error):
            isImportingFile = false
            let detail = error.localizedDescription
            LogManager.shared.addErrorLog("Pairing file picker failed: \(detail)")
            pairingImportMessage = (String(localized: "Import failed: \(detail)"), true)
            schedulePairingStatusDismiss()
        }
    }

    // MARK: - Bookmarks

    /// "No saved locations" is its own string rather than the zero case of the
    /// plural one: English wants words there, not a digit.
    private var bookmarkCountText: String {
        bookmarks.isEmpty
            ? String(localized: "No saved locations")
            : String(localized: "\(bookmarks.count) saved locations")
    }

    /// Merges the picked file into the saved list. Nothing already saved is ever
    /// removed, and any failure surfaces as a message in the section rather than
    /// as silence or a crash.
    private func importBookmarks(from result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }

            do {
                let imported = try BookmarkStore.decode(try Data(contentsOf: url))
                let merge = BookmarkStore.merge(imported, into: BookmarkStore.load())
                BookmarkStore.save(merge.bookmarks)
                bookmarks = merge.bookmarks

                if merge.added == 0 && merge.skipped == 0 {
                    bookmarkMessage = (String(localized: "That file contains no saved locations."), false)
                } else if merge.skipped == 0 {
                    bookmarkMessage = (String(localized: "Imported \(merge.added) saved locations."), false)
                } else {
                    bookmarkMessage = (String(localized: "Imported \(merge.added), skipped \(merge.skipped) already saved."), false)
                }
            } catch {
                bookmarkMessage = (String(localized: "Import failed: the file is not a valid TLocation bookmarks file."), true)
            }
        case .failure(let error):
            let detail = error.localizedDescription
            bookmarkMessage = (String(localized: "Import failed: \(detail)"), true)
        }
        scheduleBookmarkStatusDismiss()
    }

    /// Clears the status line after a few seconds, but only if it still shows
    /// the message this call was scheduled for — a second import landing in the
    /// meantime keeps its own full window.
    private func scheduleBookmarkStatusDismiss() {
        let pending = bookmarkMessage?.text
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await MainActor.run {
                if bookmarkMessage?.text == pending { bookmarkMessage = nil }
            }
        }
    }

    private func redownloadDDIPressed() {
        guard !isRedownloadingDDI else { return }
        Task {
            await MainActor.run {
                isRedownloadingDDI = true
                ddiDownloadProgress = 0
                ddiStatusMessage = String(localized: "Preparing download…")
                ddiResultMessage = nil
            }
            do {
                try await redownloadDDI { progress, status in
                    Task { @MainActor in
                        self.ddiDownloadProgress = progress
                        self.ddiStatusMessage = status
                    }
                }
                await MainActor.run {
                    isRedownloadingDDI = false
                    ddiResultMessage = (String(localized: "DDI files refreshed successfully."), false)
                }
            } catch {
                let detail = error.localizedDescription
                LogManager.shared.addErrorLog("DDI redownload failed: \(detail)")
                await MainActor.run {
                    isRedownloadingDDI = false
                    ddiResultMessage = (String(localized: "Failed to redownload DDI files: \(detail)"), true)
                }
            }
        }
        scheduleDDIStatusDismiss()
    }

    private func schedulePairingStatusDismiss() {
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await MainActor.run {
                if !isImportingFile { pairingImportMessage = nil }
            }
        }
    }

    private func scheduleDDIStatusDismiss() {
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await MainActor.run {
                if !isRedownloadingDDI { ddiResultMessage = nil }
            }
        }
    }
}
