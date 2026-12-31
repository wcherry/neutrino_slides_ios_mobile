import SwiftUI
import NeutrinoCore
import NeutrinoAuth
import NeutrinoCrypto
import NeutrinoUI

// MARK: - NeutrinoSlidesApp

/// Composition root. Every service is constructed once here and injected into the view tree;
/// nothing reaches for a singleton.
///
/// The wiring is deliberately explicit rather than hidden behind a container: the services form a
/// small graph with a genuine cycle — the drive service needs the content service, which needs the
/// auth service — and writing it out is what makes that cycle visible and its ownership (`weak`)
/// obvious.
@main
struct NeutrinoSlidesApp: App {

    /// Routes an external display's scene to ``ExternalDisplaySceneDelegate``; nothing else.
    @UIApplicationDelegateAdaptor(SlidesAppDelegate.self) private var appDelegate

    // MARK: - Services

    // Built in `init()` rather than given default values here: defaults are evaluated before the
    // initializer body runs, and the shared services resolve their Keychain namespace through
    // `NeutrinoApp.current` the moment they are constructed.
    @StateObject private var authService: AuthService
    @StateObject private var settings: AppSettings
    @StateObject private var biometricService: BiometricAuthService
    @StateObject private var deviceSessionService: DeviceSessionService
    @StateObject private var keyProvisioningService: KeyProvisioningService
    @StateObject private var keyVaultService: KeyVaultService
    @StateObject private var driveService: SlidesDriveService
    @StateObject private var contentService: SlideContentService
    @StateObject private var deckSearch: DeckSearch
    @StateObject private var themeService: SlideThemeService
    @StateObject private var networkMonitor: NetworkMonitor
    @StateObject private var deepLinkRouter: DeepLinkRouter
    /// The one shared instance — see ``ExternalDisplayService`` for why it is.
    @StateObject private var externalDisplay = ExternalDisplayService.shared

    @Environment(\.scenePhase) private var scenePhase

    // MARK: - Init

    init() {
        // Before anything else. Every shared service resolves its Keychain namespace — `nslide.*`
        // — through this, so a service constructed before it would read the wrong app's session.
        NeutrinoApp.configure(.slides)
        NeutrinoBrand.use(.slides)

        _authService = StateObject(wrappedValue: AuthService())
        _settings = StateObject(wrappedValue: AppSettings())
        _biometricService = StateObject(wrappedValue: BiometricAuthService(
            isFeatureEnabled: FeatureFlags.biometricLock
        ))
        _deviceSessionService = StateObject(wrappedValue: DeviceSessionService())
        _keyProvisioningService = StateObject(wrappedValue: KeyProvisioningService())
        _keyVaultService = StateObject(wrappedValue: KeyVaultService())
        _driveService = StateObject(wrappedValue: SlidesDriveService())
        _contentService = StateObject(wrappedValue: SlideContentService())
        _deckSearch = StateObject(wrappedValue: DeckSearch())
        _themeService = StateObject(wrappedValue: SlideThemeService())
        _networkMonitor = StateObject(wrappedValue: NetworkMonitor())
        _deepLinkRouter = StateObject(wrappedValue: DeepLinkRouter())
    }

    // MARK: - Scene

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(authService)
                .environmentObject(settings)
                .environmentObject(biometricService)
                .environmentObject(deviceSessionService)
                .environmentObject(keyProvisioningService)
                .environmentObject(keyVaultService)
                .environmentObject(driveService)
                .environmentObject(contentService)
                .environmentObject(deckSearch)
                .environmentObject(themeService)
                .environmentObject(networkMonitor)
                .environmentObject(deepLinkRouter)
                .environmentObject(externalDisplay)
                .preferredColorScheme(settings.theme.colorScheme)
                .onOpenURL { url in
                    guard FeatureFlags.appLinks else { return }
                    deepLinkRouter.handle(url)
                }
                .task { await configure() }
        }
        .onChange(of: scenePhase) { phase in
            handle(phase)
        }
    }

    // MARK: - Wiring

    @MainActor
    private func configure() async {
        // Idempotent: `.task` can run again if the scene is rebuilt, and every assignment here is a
        // plain reference write.
        contentService.authService = authService
        if contentService.offlineCache == nil {
            contentService.offlineCache = .inApplicationSupport(named: "OfflinePresentations")
        }

        driveService.authService = authService
        driveService.contentService = contentService
        driveService.networkMonitor = networkMonitor

        deckSearch.driveService = driveService
        deckSearch.contentService = contentService

        themeService.authService = authService
        deviceSessionService.authService = authService
        // Minting a key and restoring one from a printed kit both talk to the account's key
        // directory, so this needs the same token refresher as everything else.
        keyProvisioningService.authService = authService

        keyVaultService.authService = authService

        biometricService.lockOnLaunch()

        // Top up this device's retired keys from the account's key file. Enrolment already does
        // this, so on a healthy install it finds nothing; it is here for the device enrolled before
        // the key file existed, and for the one that was offline when its key arrived. One request,
        // and a failure is not worth surfacing — the next launch tries again.
        KeyFileService.shared.authService = authService
        if authService.isAuthenticated && KeyImportService.hasStoredKeys() {
            Task { try? await KeyFileService.shared.restoreArchivedKeys() }
        }

        if authService.isAuthenticated {
            await authService.refreshTokenIfNeeded()
            // Whether this device still holds the account's key. One GET, and the answer is what
            // turns "No encryption key found" on the first presentation the user opens into a prompt
            // for the encryption password now — see `RootView`.
            await keyVaultService.refresh()
        }
    }

    // MARK: - Lifecycle

    @MainActor
    private func handle(_ phase: ScenePhase) {
        switch phase {
        case .active:
            biometricService.sceneDidBecomeActive()
        case .inactive:
            // Fires *before* `.background`, and is when iOS takes the app-switcher snapshot.
            biometricService.sceneDidBecomeInactive()
        case .background:
            biometricService.sceneDidEnterBackground()
        @unknown default:
            break
        }
    }
}

// MARK: - RootView

/// Chooses between the login screen, the app, and the lock overlay, and owns the prompt that asks
/// a newly signed-in device for the account's encryption key.
private struct RootView: View {

    @EnvironmentObject private var authService: AuthService
    @EnvironmentObject private var biometricService: BiometricAuthService
    @EnvironmentObject private var keyVaultService: KeyVaultService
    @EnvironmentObject private var contentService: SlideContentService
    @EnvironmentObject private var deckSearch: DeckSearch

    @State private var showsUnlock = false
    /// Offered once per launch. Somebody who dismissed it gets back through
    /// Settings › Encryption, and every presentation that needs the key still says so when opened.
    @State private var hasOfferedUnlock = false

    var body: some View {
        ZStack {
            if authService.isAuthenticated {
                ContentView()
            } else {
                LoginView()
            }

            // Drawn over everything, including the login screen: the switcher snapshot is taken
            // regardless of which one is showing.
            if biometricService.shouldPresentOverlay {
                LockScreenView(biometricService: biometricService)
                    .zIndex(1)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: biometricService.shouldPresentOverlay)
        .sheet(isPresented: $showsUnlock) {
            VaultUnlockView()
                .environmentObject(keyVaultService)
        }
        // Prompted rather than blocked, matching the other Neutrino apps. The browser still
        // lists presentations and Settings still opens — which matters, because the key file and
        // recovery kit routes live there — so a hard gate would lock the user out of their own way
        // back in. Only `.locked` prompts: `.unreachable` means the server never answered, which
        // is no evidence that this device has the wrong key.
        .onChange(of: keyVaultService.status) { status in
            guard status == .locked, !hasOfferedUnlock else { return }
            hasOfferedUnlock = true
            showsUnlock = true
        }
        .onChange(of: authService.isAuthenticated) { isAuthenticated in
            guard isAuthenticated else {
                // The next account to sign in here must be asked about its own vault rather than
                // judged against the one that just left — and must not find its presentations.
                keyVaultService.reset()
                contentService.offlineCache?.removeAll()
                deckSearch.forget()
                return
            }
            // The launch-time refresh in `configure()` is skipped for a signed-out start, so this
            // is the only one a fresh sign-in gets.
            hasOfferedUnlock = false
            Task { await keyVaultService.refresh() }
        }
    }
}
