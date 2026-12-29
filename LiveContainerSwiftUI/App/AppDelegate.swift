import UIKit
import SwiftUI
import Intents

@objc class AppDelegate: UIResponder, UIApplicationDelegate {
        
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? ) -> Bool {
        application.shortcutItems = nil
        UserDefaults.standard.removeObject(forKey: "LCNeedToAcquireJIT")
        
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                // Fix launching app if user opens JIT waiting dialog and kills the app. Won't trigger normally.
                if DataManager.shared.model.isJITModalOpen && !UserDefaults.standard.bool(forKey: "LCKeepSelectedWhenQuit") {
                    UserDefaults.standard.removeObject(forKey: "selected")
                    UserDefaults.standard.removeObject(forKey: "selectedContainer")
                }
            }
        }
        
        // allow new scene pop up as a new fullscreen window
        method_exchangeImplementations(
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.requestSceneSessionActivation(_ :userActivity:options:errorHandler:)))!,
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.hook_requestSceneSessionActivation(_:userActivity:options:errorHandler:)))!)

        // remove symbol caches if user upgraded iOS
        if let lastIOSBuildVersion = LCUtils.appGroupUserDefault.string(forKey: "LCLastIOSBuildVersion"),
           let currentVersion = UIDevice.current.buildVersion,
           lastIOSBuildVersion == currentVersion {
            
        } else {
            LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
            LCUtils.appGroupUserDefault.setValue(UIDevice.current.buildVersion, forKey: "LCLastIOSBuildVersion")
        }

        if DataManager.shared.model.multiLCStatus != 2 {
            // Reconnect persistent background URLSession downloads synchronously on launch
            // so cold background-wake session events always see hydrated task metadata.
            _ = LCDownloadManager.shared
            Task { @MainActor in
                AltStoreSourcesViewModel.shared.loadSourcesIfNeeded()
                LCSelfSignerAutoRefreshScheduler.shared.handleLaunch()
            }
        }
        
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard DataManager.shared.model.multiLCStatus != 2 else {
            completionHandler()
            return
        }
        LCDownloadManager.shared.handleEventsForBackgroundSession(identifier: identifier, completionHandler: completionHandler)
    }
    
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
    
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        switch intent {
        case is ViewAppIntent: return ViewAppIntentHandler()
        default:
            return nil
        }
    }
}

@MainActor
class SceneDelegate: NSObject, UIWindowSceneDelegate, ObservableObject { // Make SceneDelegate conform ObservableObject
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        self.window = (scene as? UIWindowScene)?.keyWindow
    }
    
}


@objc extension UIApplication {
    private var lcActiveKeyWindow: UIWindow? {
        let windowScenes = connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .sorted { lhs, rhs in
                lhs.activationState == .foregroundActive && rhs.activationState != .foregroundActive
            }
        
        for scene in windowScenes {
            if let keyWindow = scene.keyWindow, !(keyWindow is LCAgentOverlayWindow) {
                return keyWindow
            }
            if let keyWindow = scene.windows.first(where: { $0.isKeyWindow && !($0 is LCAgentOverlayWindow) }) {
                return keyWindow
            }
            if let normalWindow = scene.windows.first(where: { !$0.isHidden && $0.windowLevel == .normal && !($0 is LCAgentOverlayWindow) }) {
                return normalWindow
            }
            if let firstWindow = scene.windows.first(where: { !($0 is LCAgentOverlayWindow) }) {
                return firstWindow
            }
        }
        return nil
    }
    
    func hook_requestSceneSessionActivation(
        _ sceneSession: UISceneSession?,
        userActivity: NSUserActivity?,
        options: UIScene.ActivationRequestOptions?,
        errorHandler: ((any Error) -> Void)? = nil
    ) {
        var newOptions = options
        if newOptions == nil {
            newOptions = UIScene.ActivationRequestOptions()
        }
        if let keyWindow = lcActiveKeyWindow, let windowScene = keyWindow.windowScene {
            // Compare the scene's effective geometry against its display bounds to detect
            // fullscreen vs Split View / Stage Manager windowed scenes accurately on iOS 27.
            let screenBounds = windowScene.screen.bounds
            let sceneBounds = windowScene.effectiveGeometry.coordinateSpace.bounds
            newOptions?._setRequestFullscreen(screenBounds.size == sceneBounds.size)
        }
        self.hook_requestSceneSessionActivation(sceneSession, userActivity: userActivity, options: newOptions, errorHandler: errorHandler)
    }
    
}

public class ViewAppIntentHandler: NSObject, ViewAppIntentHandling
{
    public func provideAppOptionsCollection(for intent: ViewAppIntent, with completion: @escaping (INObjectCollection<App>?, Error?) -> Void)
    {
        completion(INObjectCollection(items:[]), nil)
    }
}
