//
//  LCLinuxBrowserBookmarksSheet.swift
//  LiveContainerSwiftUI
//
//  Bookmarks management sheet for the Linux Workspace Browser.
//

import SwiftUI

struct LCLinuxBrowserBookmarksSheet: View {
    @Environment(\.dismiss) private var dismiss
    let browserManager: LCLinuxBrowserManager
    let onSelectURL: (String) -> Void

    @State private var newTitle = ""
    @State private var newURL = ""
    @State private var showAddSection = false

    var body: some View {
        NavigationStack {
            List {
                if let active = browserManager.activeTab, !active.urlString.isEmpty {
                    Section {
                        Button {
                            browserManager.addBookmark(title: active.displayTitle, url: active.urlString)
                        } label: {
                            Label("Bookmark Current Page", systemImage: "bookmark.fill")
                        }
                    }
                }

                if showAddSection {
                    Section("New Bookmark") {
                        TextField("Title", text: $newTitle)
                        TextField("URL (e.g. http://127.0.0.1:8000)", text: $newURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        Button("Save Bookmark") {
                            browserManager.addBookmark(title: newTitle, url: newURL)
                            newTitle = ""
                            newURL = ""
                            showAddSection = false
                        }
                        .disabled(newURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section("Bookmarks") {
                    if browserManager.bookmarks.isEmpty {
                        Text("No bookmarks saved yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(browserManager.bookmarks) { bookmark in
                            Button {
                                onSelectURL(bookmark.url)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bookmark.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(bookmark.url)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    browserManager.removeBookmark(id: bookmark.id)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Bookmarks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        withAnimation {
                            showAddSection.toggle()
                        }
                    } label: {
                        Image(systemName: showAddSection ? "minus" : "plus")
                    }
                    .accessibilityLabel("Add Bookmark")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}
