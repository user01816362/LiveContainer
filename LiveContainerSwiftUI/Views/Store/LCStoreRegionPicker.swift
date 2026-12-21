import SwiftUI

struct LCStoreRegionPicker: View {
    @Binding var country: String
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""

    static func flag(_ code: String) -> String {
        String(String.UnicodeScalarView(code.unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }))
    }

    static func name(_ code: String) -> String {
        Locale.current.localizedString(forRegionCode: code) ?? code
    }

    private var matches: [String] {
        LCStoreCatalog.countries.filter {
            filter.isEmpty || $0.localizedCaseInsensitiveContains(filter) ||
                Self.name($0).localizedStandardContains(filter) || Self.flag($0) == filter
        }.sorted { Self.name($0).localizedStandardCompare(Self.name($1)) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(matches, id: \.self) { code in
                        Button {
                            country = code
                            dismiss()
                        } label: {
                            HStack {
                                Text(Self.flag(code)).accessibilityHidden(true)
                                Text(Self.name(code)).foregroundStyle(.primary)
                                Spacer()
                                Text(code).foregroundStyle(.secondary)
                                if country == code { Image(systemName: "checkmark") }
                            }
                        }
                        .accessibilityAddTraits(country == code ? .isSelected : [])
                    }
                } header: {
                    Text("lc.store.regionFooter".loc)
                }
            }
            .searchable(text: $filter, placement: .navigationBarDrawer(displayMode: .always), prompt: "lc.store.regionSearch".loc)
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle("lc.store.regionTitle".loc)
            .toolbar { Button("lc.store.cancel".loc) { dismiss() } }
        }
    }
}
