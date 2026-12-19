//
//  LCAppSortManager.swift
//  LiveContainer
//
//  Created by boa-z on 2025/6/22.
//

import Foundation
import SwiftUI
import Combine

enum AppSortType: String, CaseIterable, Sendable {
    case defaultOrder = "default"
    case alphabetical = "alphabetical"
    case reverseAlphabetical = "reverse_alphabetical"
    case lastLaunched = "last_launched"
    case installationDate = "installationDate"
    case size = "size"
    case custom = "custom"
    
    var displayName: String {
        switch self {
        case .defaultOrder:
            return "lc.common.default".loc
        case .alphabetical:
            return "lc.appList.sort.alphabetical".loc
        case .reverseAlphabetical:
            return "lc.appList.sort.reverseAlphabetical".loc
        case .lastLaunched:
            return "lc.appList.sort.lastLaunched".loc
        case .installationDate:
            return "lc.appList.sort.installationDate".loc
        case .size:
            return "Size"
        case .custom:
            return "lc.appList.sort.custom".loc
        }
    }
    
    var systemImage: String {
        switch self {
        case .defaultOrder:
            return "ellipsis"
        case .alphabetical:
            return "chevron.down"
        case .reverseAlphabetical:
            return "chevron.up"
        case .lastLaunched:
            return "clock"
        case .installationDate:
            return "square.and.arrow.down.badge.clock"
        case .size:
            return "internaldrive"
        case .custom:
            return "list.bullet"
        }
    }
}

/// Manages the state and logic for sorting the list of applications.
@MainActor
class LCAppSortManager: ObservableObject {
    
    static let shared: LCAppSortManager = LCAppSortManager()
    
    @AppStorage("LCAppSortType", store: LCUtils.appGroupUserDefault) var appSortType: AppSortType = .defaultOrder {
        didSet {
            self.sortedApps = self.getSortedApps(DataManager.shared.model.apps, sortType: self.appSortType, customSortOrder: self.customSortOrder)
            if DataManager.shared.model.isHiddenAppUnlocked {
                self.sortedHiddenApps = self.getSortedApps(DataManager.shared.model.hiddenApps, sortType: self.appSortType, customSortOrder: self.customSortOrder)
            }
            self.updateSizeSortSubscriptions()
        }
    }

    @Published var customSortOrder: [String] {
        didSet {
            LCUtils.appGroupUserDefault.set(customSortOrder, forKey: "LCCustomSortOrder")
        }
    }
    
    @Published var sortedApps : [LCAppModel] = []
    @Published var sortedHiddenApps : [LCAppModel] = []
    
    private var cancellables = Set<AnyCancellable>()
    private var sizeSortCancellables: [AnyCancellable] = []
    private var pendingSizeSortTask: Task<Void, Never>?
    // MARK: - Initialization
    
    init() {
        self.customSortOrder = LCUtils.appGroupUserDefault.array(forKey: "LCCustomSortOrder") as? [String] ?? []
        
        DataManager.shared.model.$apps
            .sink { newValue in
                self.sortedApps = self.getSortedApps(newValue, sortType: self.appSortType, customSortOrder: self.customSortOrder)
                if self.appSortType == .size {
                    self.updateSizeSortSubscriptions()
                }
            }
            .store(in: &cancellables)
        
        DataManager.shared.model.$hiddenApps
            .sink { newValue in
                self.sortedHiddenApps = self.getSortedApps(newValue, sortType: self.appSortType, customSortOrder: self.customSortOrder)
                if self.appSortType == .size && DataManager.shared.model.isHiddenAppUnlocked {
                    self.updateSizeSortSubscriptions()
                }
            }
            .store(in: &cancellables)
        
        $customSortOrder
            .sink { newValue in
                if self.appSortType == .custom {
                    self.sortedApps = self.getSortedApps(DataManager.shared.model.apps, sortType: self.appSortType, customSortOrder: newValue)
                    if DataManager.shared.model.isHiddenAppUnlocked {
                        self.sortedHiddenApps = self.getSortedApps(DataManager.shared.model.hiddenApps, sortType: self.appSortType, customSortOrder: newValue)
                    }
                }
            }
            .store(in: &cancellables)
        DataManager.shared.model.$isHiddenAppUnlocked
            .sink { newValue in
                if(!newValue) {
                    if self.appSortType == .size {
                        self.updateSizeSortSubscriptions()
                    }
                    return
                }
                self.sortedHiddenApps = self.getSortedApps(DataManager.shared.model.hiddenApps, sortType: self.appSortType, customSortOrder: self.customSortOrder)
                if self.appSortType == .size {
                    self.updateSizeSortSubscriptions()
                }
            }
            .store(in: &cancellables)

        updateSizeSortSubscriptions()
    }
    
    // MARK: - Internal Logic
    
    func getUniqueIdentifier(for app: LCAppModel) -> String? {
        guard let bundleId = app.appInfo.bundleIdentifier(),
              let relativePath = app.appInfo.relativeBundlePath else {
            return nil
        }
        return "\(bundleId):\(relativePath)"
    }
    
    func matches(uniqueId: String, app: LCAppModel) -> Bool {
        guard let appUniqueId = getUniqueIdentifier(for: app) else {
            return false
        }
        return uniqueId == appUniqueId
    }
    
    func getSortedApps(_ appList: [LCAppModel], sortType: AppSortType, customSortOrder: [String]) -> [LCAppModel] {
        switch sortType {
        case .defaultOrder:
            return appList
        case .alphabetical:
            return appList.sorted { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedAscending }
            
        case .reverseAlphabetical:
            return appList.sorted { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedDescending }
            
        case .lastLaunched:
            let appsWithLaunchDate = appList.compactMap { app -> (LCAppModel, Date)? in
                guard let launchDate = app.appInfo.lastLaunched else { return nil }
                return (app, launchDate)
            }
            .sorted { $0.1 > $1.1 } // Sort by date, newest first
            .map { $0.0 } // Extract just the app models

            let appsWithoutLaunchDate = appList.filter { app in
                return app.appInfo.lastLaunched == nil
            }
            
            return appsWithLaunchDate + appsWithoutLaunchDate
            
        case .installationDate:
            let appsWithinstallationDate = appList.compactMap { app -> (LCAppModel, Date)? in
                guard let installationDate = app.appInfo.installationDate else { return nil }
                return (app, installationDate)
            }
            .sorted { $0.1 > $1.1 } // Sort by date, newest first
            .map { $0.0 } // Extract just the app models

            let appsWithoutInstallationDate = appList.filter { app in
                return app.appInfo.installationDate == nil
            }
            
            return appsWithinstallationDate + appsWithoutInstallationDate
        case .size:
            return appList.sorted { lhs, rhs in
                let lhsTotal = LCAppStorageSizeStore.shared.totalBytes(for: lhs)
                let rhsTotal = LCAppStorageSizeStore.shared.totalBytes(for: rhs)
                if lhsTotal != rhsTotal {
                    return lhsTotal > rhsTotal
                }
                return lhs.appInfo.displayName().localizedStandardCompare(rhs.appInfo.displayName()) == .orderedAscending
            }
        case .custom:
            return sortByCustomOrder(appList, customSortOrder: customSortOrder)
        }
    }

    private func updateSizeSortSubscriptions() {
        sizeSortCancellables.forEach { $0.cancel() }
        sizeSortCancellables.removeAll()
        pendingSizeSortTask?.cancel()
        pendingSizeSortTask = nil

        guard appSortType == .size else {
            return
        }

        let appsToWatch = DataManager.shared.model.apps
            + (DataManager.shared.model.isHiddenAppUnlocked ? DataManager.shared.model.hiddenApps : [])
        for app in appsToWatch {
            if LCAppStorageSizeStore.shared.snapshot(for: app) == nil {
                LCAppStorageSizeStore.shared.requestScan(for: app, highPriority: false)
            }
            let cancellable = LCAppStorageSizeStore.shared.subscribe(for: app) { [weak self] _ in
                self?.scheduleSizeResort()
            }
            sizeSortCancellables.append(cancellable)
        }
    }

    private func scheduleSizeResort() {
        pendingSizeSortTask?.cancel()
        pendingSizeSortTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, self.appSortType == .size else {
                return
            }
            self.refreshSort()
        }
    }
    
    private func sortByCustomOrder(_ appList: [LCAppModel], customSortOrder: [String]) -> [LCAppModel] {
        if customSortOrder.isEmpty {
            return appList.sorted { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedAscending }
        }
        
        var sortedApps: [LCAppModel] = []
        var remainingApps = appList
        
        for uniqueId in customSortOrder {
            if let index = remainingApps.firstIndex(where: { matches(uniqueId: uniqueId, app: $0) }) {
                sortedApps.append(remainingApps.remove(at: index))
            }
        }
        
        remainingApps.sort { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedAscending }
        sortedApps.append(contentsOf: remainingApps)
        
        return sortedApps
    }

    func updateBundleIdentifier(oldBundleId: String, newBundleId: String, relativeBundlePath: String) {
        let oldKey = "\(oldBundleId):\(relativeBundlePath)"
        let newKey = "\(newBundleId):\(relativeBundlePath)"
        if let index = customSortOrder.firstIndex(of: oldKey) {
            customSortOrder[index] = newKey
        }
    }

    func refreshSort() {
        sortedApps = getSortedApps(DataManager.shared.model.apps, sortType: appSortType, customSortOrder: customSortOrder)
        if DataManager.shared.model.isHiddenAppUnlocked {
            sortedHiddenApps = getSortedApps(DataManager.shared.model.hiddenApps, sortType: appSortType, customSortOrder: customSortOrder)
        }
    }
    
}
