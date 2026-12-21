import SwiftUI

struct LCStoreDownloadsView: View {
    @ObservedObject var downloads: LCStoreDownloadController
    @ObservedObject var beta: LCStoreTestFlightController
    @State private var files: [LCStoreSavedFile] = []
    @State private var query = ""
    @State private var selection: LCStoreSavedFile?
    @State private var failure: String?
    @State private var loaded = false

    private var matches: [LCStoreSavedFile] {
        files.filter { file in
            if let app = downloads.activeApp, file.source == "lc.store.appStore",
               file.url.lastPathComponent.hasPrefix("\(app.trackId)-") { return false }
            return query.isEmpty || file.url.lastPathComponent.localizedStandardContains(query)
                || file.source.loc.localizedStandardContains(query)
        }
    }

    var body: some View {
        List {
            if downloads.isDownloading {
                Section { LCStoreTransferView(downloads: downloads) }
            }
            if beta.busy {
                HStack {
                    ProgressView()
                    Text("lc.store.testFlight".loc)
                    Spacer()
                    Button("lc.store.cancel".loc, role: .destructive) { beta.cancel() }
                        .buttonStyle(.borderless)
                }
            }
            if let message = failure ?? downloads.errorText {
                Text(message).foregroundStyle(.red)
            }
            if !loaded {
                ProgressView()
            } else if matches.isEmpty {
                if !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else if !downloads.isDownloading && !beta.busy {
                    ContentUnavailableView("lc.store.files.empty".loc, systemImage: "arrow.down.circle")
                }
            } else {
                Section {
                    ForEach(matches) { file in
                        row(file)
                            .swipeActions {
                                Button(role: .destructive) { selection = file } label: {
                                    Label("lc.store.files.delete".loc, systemImage: "trash")
                                }
                            }
                    }
                } header: {
                    Text("\(matches.count) · \(ByteCountFormatter.string(fromByteCount: matches.reduce(0) { $0 + $1.size }, countStyle: .file))")
                } footer: {
                    Text("lc.store.files.privacy".loc)
                }
            }
        }
        .navigationTitle("lc.store.files.title".loc)
        .searchable(text: $query)
        .task(id: [downloads.isDownloading, beta.busy]) { await reload() }
        .refreshable { await reload() }
        .alert("lc.store.files.delete".loc, isPresented: Binding(
            get: { selection != nil }, set: { if !$0 { selection = nil } }
        ), presenting: selection) { file in
            Button("lc.store.files.delete".loc, role: .destructive) {
                do {
                    try file.delete()
                    files.removeAll { $0.id == file.id }
                } catch { failure = error.localizedDescription }
            }
            Button("lc.store.cancel".loc, role: .cancel) {}
        } message: { file in
            Text(file.url.lastPathComponent)
        }
    }

    private func row(_ file: LCStoreSavedFile) -> some View {
        HStack(spacing: 12) {
            Image(systemName: file.source == "lc.store.testFlight" ? "airplane" : "shippingbox")
                .foregroundStyle(.tint).frame(width: 42, height: 42)
                .background(.tint.opacity(0.1), in: .rect(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(file.name).font(.headline).lineLimit(2)
                Text("\(file.source.loc) · \(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))")
                    .font(.subheadline)
                Text(file.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Menu {
                ShareLink(item: file.url)
                Button(role: .destructive) { selection = file } label: {
                    Label("lc.store.files.delete".loc, systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
            }
            .accessibilityLabel(file.url.lastPathComponent)
        }
    }

    private func reload() async {
        let root = LCPath.docPath
        do {
            let updated = try await Task.detached(priority: .utility) {
                try LCStoreSavedFile.list(in: root)
            }.value
            guard !Task.isCancelled else { return }
            files = updated
            failure = nil
        } catch { failure = error.localizedDescription }
        loaded = true
    }
}
