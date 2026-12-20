import SwiftUI

struct LCStoreHubView: View {
    enum Destination { case guest, device }
    let importIPA: (Destination) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("LCStoreBrowseCountry") private var country = LCStoreCatalog.defaultCountry
    @State private var pickingRegion = false
    @State private var beta = false
    @State private var query = ""
    @State private var invite = ""
    @State private var searchID: UUID?
    @State private var apps: [LCStoreCatalog.App] = []
    @State private var loading = false
    @State private var error: String?
    @State private var openFailed = false

    var body: some View {
        NavigationStack {
            List {
                Picker("Source", selection: $beta) {
                    Text("App Store").tag(false)
                    Text("TestFlight").tag(true)
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                if beta { invitation } else { catalog }
            }
            .navigationTitle("Discover")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                if !beta {
                    ToolbarItem {
                        Button { pickingRegion = true } label: {
                            Text("\(LCStoreRegionPicker.flag(country)) \(country)")
                        }
                        .accessibilityLabel("Browse region, \(LCStoreRegionPicker.name(country))")
                    }
                }
            }
            .sheet(isPresented: $pickingRegion) { LCStoreRegionPicker(country: $country) }
            .alert("Couldn’t open the Apple link", isPresented: $openFailed) {
                Button("OK", role: .cancel) {}
            }
            .onChange(of: country) { reset(submit: !query.isEmpty) }
            .onChange(of: query) { reset() }
            .onChange(of: beta) { reset() }
            .task(id: searchID) { await load() }
        }
    }

    @ViewBuilder private var catalog: some View {
        Section {
            HStack {
                TextField("App name, ID or App Store link", text: $query)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { reset(submit: true) }
                Button(loading ? "Cancel" : "Search") { reset(submit: !loading) }
                    .buttonStyle(.borderless)
                    .disabled(query.isEmpty)
            }
        } footer: {
            Text("Browsing \(LCStoreRegionPicker.name(country)). Purchases and downloads use your App Store account.")
        }

        if loading {
            ProgressView("Searching…")
        } else if let error {
            Section {
                Text(error)
                Button("Retry") { reset(submit: true) }
            }
        } else if searchID != nil {
            if apps.isEmpty {
                ContentUnavailableView("No results in \(country)", systemImage: "magnifyingglass",
                                       description: Text("Try another name or region."))
            }
            ForEach(apps) { app in
                Button { open(app.link(in: country)) } label: {
                    LCStoreResultRow(app: app)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the App Store")
            }
        } else {
            Section {
                Button("Import into LiveContainer", systemImage: "square.stack.3d.up") { importIPA(.guest) }
                Button("Sign and Install on Device", systemImage: "iphone") { importIPA(.device) }
            } header: {
                Text("Have your own IPA?")
            } footer: {
                Text("Import a compatible IPA to run inside LiveContainer, or use Self-Signer for a separate app on this device.")
            }
        }
    }

    private var invitation: some View {
        Section {
            TextField("https://testflight.apple.com/join/…", text: $invite)
                .autocorrectionDisabled()
            if let url = LCStoreCatalog.invitation(invite) {
                Button("Open Invitation", systemImage: "arrow.up.forward.app") { open(url) }
            } else if !invite.isEmpty {
                Text("Paste the full public join link from the developer. For a private invitation, open the original email.")
            }
            Link("Get TestFlight", destination: URL(string: "https://apps.apple.com/app/id899247664")!)
        } header: {
            Text("Public invitation")
        } footer: {
            Text("If you haven’t joined, review the invitation and tap Accept in TestFlight. Apple checks eligibility and available places. If the beta is closed, contact the developer.")
        }
    }

    private func open(_ url: URL) {
        openURL(url) { accepted in openFailed = !accepted }
    }

    private func reset(submit: Bool = false) {
        apps = []
        error = nil
        loading = submit
        searchID = submit ? UUID() : nil
    }

    private func load() async {
        guard let id = searchID else { return }
        defer { if id == searchID { loading = false } }
        do {
            let results = try await LCStoreCatalog.search(query, country: country)
            guard !Task.isCancelled, id == searchID else { return }
            apps = results
        } catch {
            guard !Task.isCancelled, id == searchID else { return }
            self.error = error.localizedDescription
        }
    }
}

private struct LCStoreResultRow: View {
    let app: LCStoreCatalog.App

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: app.icon) { image in image.resizable() }
                placeholder: { Image(systemName: "app.dashed").foregroundStyle(.secondary) }
                .frame(width: 48, height: 48)
                .clipShape(.rect(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.trackName).font(.headline)
                Text(app.artistName).font(.subheadline).foregroundStyle(.secondary)
                Text([app.formattedPrice, app.version.map { "v\($0)" }, app.minimumOsVersion.map { "iOS \($0)+" }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}
