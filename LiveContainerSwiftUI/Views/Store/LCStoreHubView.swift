import SwiftUI

struct LCStoreHubView: View {
    enum Destination { case guest, device }
    enum Source: Int { case appStore, testFlight, decrypt }
    let importIPA: (Destination) -> Void
    let installDecrypted: (URL, Destination) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("LCStoreBrowseCountry") private var country = LCStoreCatalog.defaultCountry
    @State private var pickingRegion = false
    @State private var showingAccount = false
    @State private var downloadPromptApp: LCStoreCatalog.App?
    @State private var freeLicenseApp: LCStoreCatalog.App?
    @State private var decryptIPA: URL?
    @State private var source: Source = .appStore
    @State private var query = ""
    @State private var invite = ""
    @State private var searchID: UUID?
    @State private var apps: [LCStoreCatalog.App] = []
    @State private var partial = false
    @State private var loading = false
    @State private var error: String?
    @State private var openFailed = false
    @StateObject private var beta = LCStoreTestFlightController()
    @StateObject private var storeAccount = LCStoreAccountController()
    @ObservedObject private var downloads = LCStoreDownloadController.shared

    var body: some View {
        NavigationStack {
            List {
                Picker("lc.store.source".loc, selection: $source) {
                    Text("lc.store.appStore".loc).tag(Source.appStore)
                    Text("lc.store.testFlight".loc).tag(Source.testFlight)
                    Text("lc.store.decrypt.short".loc).tag(Source.decrypt)
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)

                switch source {
                case .testFlight:
                    LCStoreTestFlightSection(model: beta)
                    invitation
                case .decrypt:
                    LCStoreDecryptView(installDecrypted: installDecrypted, initialIPA: decryptIPA)
                case .appStore:
                    catalog
                }
            }
            .navigationTitle("lc.store.title".loc)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.store.close".loc, systemImage: "xmark") { dismiss() }
                }
                if source == .appStore {
                    ToolbarItem {
                        Button { showingAccount = true } label: {
                            Image(systemName: storeAccount.session == nil
                                ? "person.crop.circle"
                                : "person.crop.circle.fill")
                        }
                        .accessibilityLabel(storeAccount.session == nil
                            ? "lc.store.account.signIn".loc
                            : "lc.store.account.manage".loc)
                    }
                }
                ToolbarItem {
                    NavigationLink {
                        LCStoreDownloadsView(downloads: downloads, beta: beta)
                    } label: {
                        if downloads.isDownloading {
                            LCStoreTransferRing(downloads: downloads)
                        } else {
                            Image(systemName: "arrow.down.circle")
                        }
                    }
                    .accessibilityLabel("lc.store.files.title".loc)
                }
            }
            .sheet(isPresented: $showingAccount) {
                LCStoreAccountView(controller: storeAccount)
            }
            .sheet(item: $downloads.result) { result in
                LCStoreDownloadResultView(result: result, installDecrypted: installDecrypted) { url in
                    decryptIPA = url
                    source = .decrypt
                }
            }
            .confirmationDialog(
                "lc.store.download.confirm %@".localizeWithFormat(downloadPromptApp?.trackName ?? ""),
                isPresented: Binding(
                    get: { downloadPromptApp != nil },
                    set: { if !$0 { downloadPromptApp = nil } }
                ),
                titleVisibility: .visible,
                presenting: downloadPromptApp
            ) { app in
                Button("lc.store.download.action".loc) {
                    startDownload(app, acquireFreeLicense: false)
                }
                Button("lc.store.download.acquireFree".loc) {
                    freeLicenseApp = app
                }
                Button("lc.store.cancel".loc, role: .cancel) { downloadPromptApp = nil }
            } message: { app in
                Text("lc.store.download.confirmMessage %@ %@".localizeWithFormat(
                    LCStoreRegionPicker.name(storeAccount.session?.requestCountryCode ?? country),
                    app.bundleId
                ))
            }
            .onChange(of: downloads.licenseRequiredApp?.trackId, initial: true) { _, _ in
                guard let app = downloads.licenseRequiredApp else { return }
                downloads.dismissLicensePrompt()
                freeLicenseApp = app
            }
            .alert(
                "lc.store.download.freeTitle %@".localizeWithFormat(freeLicenseApp?.trackName ?? ""),
                isPresented: Binding(
                    get: { freeLicenseApp != nil },
                    set: { if !$0 { freeLicenseApp = nil } }
                ),
                presenting: freeLicenseApp
            ) { app in
                Button("lc.store.download.freeConfirm".loc) {
                    startDownload(app, acquireFreeLicense: true)
                }
                Button("lc.store.cancel".loc, role: .cancel) {}
            } message: { _ in
                Text("lc.store.download.freeCountry %@".localizeWithFormat(
                    LCStoreRegionPicker.name(storeAccount.session?.requestCountryCode ?? country)
                ))
            }
            .alert("lc.store.openError".loc, isPresented: $openFailed) {
                Button("lc.common.ok".loc, role: .cancel) {}
            }
            .onChange(of: country) { _, _ in reset(submit: !query.isEmpty) }
            .onChange(of: query) { _, _ in reset() }
            .onChange(of: source) { _, _ in reset() }
            .onChange(of: storeAccount.session?.accountID) { oldValue, newValue in
                if oldValue != newValue {
                    freeLicenseApp = nil
                    downloadPromptApp = nil
                    downloads.cancel()
                }
            }
        }
        .task(id: searchID) { await load() }
        .onDisappear { beta.cancel() }
    }

    @ViewBuilder private var catalog: some View {
        Section {
            HStack {
                Button { pickingRegion = true } label: {
                    HStack(spacing: 4) {
                        Text(LCStoreRegionPicker.flag(country))
                        Image(systemName: "chevron.down").font(.caption2.bold())
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("lc.store.browseRegion %@".localizeWithFormat(LCStoreRegionPicker.name(country)))
                .popover(isPresented: $pickingRegion) {
                    LCStoreRegionPicker(country: $country)
                        .frame(idealWidth: 340, idealHeight: 440)
                        .presentationCompactAdaptation(.popover)
                }
                Divider().frame(height: 22)
                TextField("lc.store.searchPlaceholder".loc, text: $query)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .onSubmit { reset(submit: true) }
                if !query.isEmpty && !loading {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("lc.store.files.clear".loc)
                    .buttonStyle(.borderless)
                }
                Button { reset(submit: !loading) } label: {
                    Image(systemName: loading ? "stop.circle.fill" : "magnifyingglass")
                        .frame(width: 36, height: 44)
                }
                .accessibilityLabel(loading ? "lc.store.cancel".loc : "lc.store.search".loc)
                .buttonStyle(.borderless)
                .disabled(query.isEmpty)
            }
            .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 6))
        } footer: {
            Text("lc.store.browsingFooter %@".localizeWithFormat(LCStoreRegionPicker.name(country)))
        }

        if downloads.isDownloading {
            Section { LCStoreTransferView(downloads: downloads) }
        }
        if let downloadError = downloads.errorText {
            Section {
                Text(downloadError).foregroundStyle(.red)
            } header: {
                Text("lc.store.download.errorHeader".loc)
            }
        }

        if loading {
            ProgressView("lc.store.searching".loc)
        } else if let error {
            Section {
                Text(error)
                Button("lc.store.retry".loc) { reset(submit: true) }
            }
        } else if searchID != nil {
            if partial {
                Section {
                    Text("lc.store.partial".loc)
                    Button("lc.store.retry".loc) { reset(submit: true) }
                }
            }
            if apps.isEmpty {
                ContentUnavailableView(
                    "lc.store.noResults %@".localizeWithFormat(country),
                    systemImage: "magnifyingglass",
                    description: Text("lc.store.noResultsHint".loc)
                )
            }
            ForEach(apps) { app in
                LCStoreResultRow(
                    app: app,
                    signedIn: storeAccount.session != nil,
                    downloadAvailable: !downloads.isDownloading,
                    onOpen: { open(app.link(in: country)) },
                    onDownload: {
                        guard storeAccount.session != nil else {
                            showingAccount = true
                            return
                        }
                        downloadPromptApp = app
                    }
                )
            }
        } else {
            Section {
                Button("lc.store.importGuest".loc, systemImage: "square.stack.3d.up") { importIPA(.guest) }
                Button("lc.store.installDevice".loc, systemImage: "iphone") { importIPA(.device) }
            } header: {
                Text("lc.store.haveIPA".loc)
            } footer: {
                Text("lc.store.importFooter".loc)
            }
        }
    }

    private var invitation: some View {
        Section {
            TextField("lc.store.invitationPlaceholder".loc, text: $invite)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
            if let url = LCStoreCatalog.invitation(invite) {
                Button("lc.store.openInvitation".loc, systemImage: "arrow.up.forward.app") { open(url) }
            } else if !invite.isEmpty {
                Text("lc.store.invitationHelp".loc)
            }
            Link("lc.store.getTestFlight".loc, destination: URL(string: "https://apps.apple.com/app/id899247664")!)
        } header: {
            Text("lc.store.publicInvitation".loc)
        } footer: {
            Text("lc.store.invitationFooter".loc)
        }
    }

    private func open(_ url: URL) {
        openURL(url) { accepted in openFailed = !accepted }
    }

    private func startDownload(_ app: LCStoreCatalog.App, acquireFreeLicense: Bool) {
        downloadPromptApp = nil
        guard let account = storeAccount.session else {
            showingAccount = true
            return
        }
        downloads.start(app: app, account: account, acquireFreeLicense: acquireFreeLicense)
    }

    private func reset(submit: Bool = false) {
        partial = false
        apps = []
        error = nil
        loading = submit
        searchID = submit ? UUID() : nil
    }

    private func load() async {
        guard let id = searchID, !Task.isCancelled else { return }
        defer { if id == searchID { loading = false } }
        do {
            let results = try await LCStoreCatalog.search(query, country: country)
            guard !Task.isCancelled, id == searchID else { return }
            apps = results.apps
            partial = results.partial
        } catch {
            guard !Task.isCancelled, id == searchID else { return }
            self.error = (error as? LCStoreCatalog.Failure)?.localizationKey.loc ?? error.localizedDescription
        }
    }
}

private struct LCStoreResultRow: View {
    let app: LCStoreCatalog.App
    let signedIn: Bool
    let downloadAvailable: Bool
    let onOpen: () -> Void
    let onDownload: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    AsyncImage(url: app.icon) { image in image.resizable() }
                        placeholder: { Image(systemName: "app.dashed").foregroundStyle(.secondary) }
                        .frame(width: 48, height: 48)
                        .clipShape(.rect(cornerRadius: 11))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.trackName).font(.headline)
                        Text(app.artistName).font(.subheadline).foregroundStyle(.secondary)
                        Text([app.formattedPrice, app.displaySize, app.version.map { "v\($0)" }, app.minimumOsVersion.map { "iOS \($0)+" }]
                            .compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 2)
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("lc.store.opensAppStore".loc)

            Button(action: onDownload) {
                Image(systemName: signedIn ? "arrow.down.circle" : "person.crop.circle.badge.plus")
                    .font(.title3)
                    .frame(minWidth: 38, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!downloadAvailable)
            .accessibilityLabel(signedIn
                ? "lc.store.download.action".loc
                : "lc.store.download.signInToDownload".loc)
            .accessibilityHint("lc.store.download.actionHint".loc)
        }
        .contentShape(Rectangle())
    }
}
