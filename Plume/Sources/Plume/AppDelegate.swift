import AppKit
import Combine
import ApplicationServices
import SwiftUI

@main
enum PlumeMain {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--selftest-polish") {
            let texts = Array(args[(i + 1)...])
            Task { exit(await SelfTest.polishOnly(texts)) }
            dispatchMain()
        }
        if let i = args.firstIndex(of: "--download-model"), i + 1 < args.count {
            let id = args[i + 1]
            Task { exit(await SelfTest.download(id)) }
            dispatchMain()
        }
        if let i = args.firstIndex(of: "--update-install-test"), i + 1 < args.count {
            let target = args[i + 1]
            Task { exit(await Updater.installTest(target)) }
            dispatchMain()
        }
        if let i = args.firstIndex(of: "--meeting-selftest"), i + 2 < args.count {
            let seconds = Double(args[i + 1]) ?? 60
            let report = args[i + 2]
            MainActor.assumeIsolated { MeetingSelfTest.run(seconds: seconds, report: report) }
        }
        if let i = args.firstIndex(of: "--dictation-selftest"), i + 3 < args.count {
            // Comme `--unit-tests` : les données de test d'abord, avant que quoi
            // que ce soit lise le vrai historique. Les modèles installés restent
            // visibles (lien, lecture seule) pour que le moteur démarre.
            let fm = FileManager.default
            let scratch = fm.temporaryDirectory.appendingPathComponent("plume-dictees-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
            let realModels = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Plume/Models", isDirectory: true)
            if fm.fileExists(atPath: realModels.path) {
                try? fm.createSymbolicLink(at: scratch.appendingPathComponent("Models"), withDestinationURL: realModels)
            }
            setenv("PLUME_DATA_DIR", scratch.path, 1)
            let count = Int(args[i + 2]) ?? 20
            MainActor.assumeIsolated { DictationSelfTest.run(wav: args[i + 1], count: count, report: args[i + 3]) }
        }
        if args.contains("--update-dry-run") {
            Task { exit(await Updater.dryRun()) }
            dispatchMain()
        }
        if args.contains("--unit-tests") {
            // 🔴 **Avant tout le reste.** `HistoryStore.shared` est un global
            // `@MainActor` : le simple fait de démarrer l'application le
            // construit, et il charge — puis RÉÉCRIT, ramené à 200 — le vrai
            // historique . Le test « historique illisible » allait
            // jusqu'à mettre son fichier de côté. Un lancement de tests ne doit
            // jamais toucher aux données de quelqu'un : on les envoie dans un
            // dossier temporaire **avant** que quoi que ce soit les lise.
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("plume-tests-\(UUID().uuidString)", isDirectory: true)
            setenv("PLUME_DATA_DIR", scratch.path, 1)
            MainActor.assumeIsolated { exit(UnitTests.run()) }
        }
        if let i = args.firstIndex(of: "--selftest") {
            let files = Array(args[(i + 1)...])
            Task {
                let failures = await SelfTest.run(files)
                exit(failures)
            }
            dispatchMain()
        }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            MainActor.assumeIsolated { Snapshot.run(into: args[i + 1]) }
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var shared: AppDelegate?

    let hotkey = HotkeyMonitor()
    private var hotkeyRetry: Timer?
    private var launchedAsLoginItem = false

    override init() {
        super.init()
        AppDelegate.shared = self
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Lancée à l'ouverture de session → on reste invisible.
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.eventID == kAEOpenApplication,
           event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem {
            launchedAsLoginItem = true
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Une seule Plume à la fois.
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if let other = others.first {
            other.activate()
            NSApp.terminate(nil)
            return
        }

        Log.info("Plume démarre (\(launchedAsLoginItem ? "ouverture de session" : "lancement manuel"))")
        installTerminationSignals()
        Task.detached {
            for model in ModelCatalog.local {
                await SpeechEngine.engine(for: model).cleanUpOrphanAtLaunch(idleSeconds: Prefs.idleSeconds)
            }
        }
        // Modèle manquant (supprimé, ou mise à jour d'une ancienne version) : on
        // le télécharge. Au tout premier lancement, c'est l'assistant qui s'en charge.
        if Prefs.shared.onboardingDone { ModelStore.shared.prefetchDefaultIfNeeded() }
        NSApp.mainMenu = buildMenu()

        let controller = DictationController.shared
        controller.onOpenWindow = { MainWindowController.shared.show() }
        hotkey.shortcut = Prefs.shared.shortcut
        hotkey.onTap = { DictationController.shared.handleTap() }
        // Le second geste (1337) : écouté seulement quand il est activé.
        hotkey.leetShortcut = Prefs.shared.leetEnabled ? Prefs.shared.leetShortcut : nil
        hotkey.onLeetTap = { DictationController.shared.handleLeetTap() }
        if !Setup.demo { startHotkey() }
        installMeetingMode()

        // Les apps Electron n'exposent leurs champs de texte qu'à la demande.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                TextInserter.enableManualAccessibility(pid: app.processIdentifier)
            }
        }
        if let front = NSWorkspace.shared.frontmostApplication {
            TextInserter.enableManualAccessibility(pid: front.processIdentifier)
        }
        StatusItemController.shared.update()

        let prefs = Prefs.shared
        prefs.appearance.apply()
        if prefs.isFirstLaunch && !Setup.demo {
            prefs.isFirstLaunch = false
            // Plume doit tourner pour que la touche marche : ouverture de
            // session activée d'office (désactivable dans les réglages).
            Permissions.shared.setLaunchAtLogin(true)
        }
        Permissions.shared.refresh()

        // Premier lancement : l'assistant. Ensuite, la fenêtre à l'ouverture,
        // sauf au démarrage du Mac si tout est en ordre.
        // Captures d'écran : `PLUME_DEMO_SECTION=models|settings|…`, `PLUME_DEMO_STEP=<n° d'étape>`.
        if Setup.demo, let raw = ProcessInfo.processInfo.environment["PLUME_DEMO_STEP"], let step = Int(raw) {
            OnboardingWindowController.shared.show()
            OnboardingWindowController.shared.model.step = step
            return
        }
        if Setup.demo, let raw = ProcessInfo.processInfo.environment["PLUME_DEMO_SECTION"], let section = SidebarItem(rawValue: raw) {
            MainWindowController.shared.show(section: section)
            return
        }
        // Vérification de l'animation, sans micro ni touche :
        //   Plume --demo-pill <style>   affiche la pastille puis quitte.
        // ⚠️ **Ici et pas dans `willFinishLaunching`** : le panneau a besoin de
        // `NSApp` et d'un écran déjà configuré, sinon il ne s'affiche jamais.
        if let i = CommandLine.arguments.firstIndex(of: "--demo-pill"),
           CommandLine.arguments.count > i + 1 {
            let style = PillStyle(rawValue: CommandLine.arguments[i + 1]) ?? .notch
            prefs.pillStyle = style
            DictationController.shared.setPhaseForSnapshot(.recording)
            PillPanel.shared.present()
            // Entrée → pause → **sortie**, pour vérifier les deux animations.
            // ⚠️ On passe par `hide()`, **le vrai chemin** — sinon la démo ne
            // teste pas l'ordre qui compte : remonter d'abord, vider ensuite.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                DictationController.shared.hideForDemo()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { NSApp.terminate(nil) }
            return
        }

        let showedNews = VersionTracker.handleLaunch()
        if !prefs.onboardingDone {
            OnboardingWindowController.shared.show()
        } else if !showedNews && (!launchedAsLoginItem || !Permissions.shared.allGood) {
            MainWindowController.shared.show()
        }
        if !Setup.demo { Updater.shared.checkAtLaunchIfNeeded() }
    }

    /// Le mode Réunion : l'appui long sur la touche, le widget, et la remise en
    /// ordre d'une réunion que l'app aurait laissée en plan (arrêt brutal).
    private func installMeetingMode() {
        guard MeetingRecorder.isSupported else { return }
        MeetingWidgetController.shared.install()
        hotkey.onLongPress = { MeetingRecorder.shared.toggle() }
        hotkey.onHoldProgress = { MeetingWidgetController.shared.holdProgress($0) }
        let prefs = Prefs.shared
        prefs.$meetingEnabled.combineLatest(prefs.$meetingHoldSeconds)
            .sink { [weak self] enabled, seconds in self?.hotkey.longPressSeconds = enabled ? seconds : 0 }
            .store(in: &observers)
        Task.detached(priority: .utility) { MeetingTranscript.recoverInterrupted() }
    }
    private var observers: Set<AnyCancellable> = []

    /// Le tap clavier exige l'Accessibilité : on réessaie toutes les 2 s tant
    /// qu'elle n'est pas accordée (aucune relance de l'app nécessaire).
    private func startHotkey() {
        // Sans l'Accessibilité, macOS crée quand même le tap… mais ne lui envoie
        // aucune touche, et il resterait sourd après l'autorisation. On attend
        // donc qu'elle soit accordée pour le créer.
        if AXIsProcessTrusted(), hotkey.start() {
            hotkeyRetry?.invalidate()
            hotkeyRetry = nil
            Permissions.shared.refresh()
            return
        }
        guard hotkeyRetry == nil else { return }
        Log.info("touche de dictée en attente de l'autorisation Accessibilité")
        hotkeyRetry = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.startHotkey() }
        }
    }

    /// Spotlight (ou un double-clic) sur Plume déjà lancée → la fenêtre.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindowController.shared.show()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        // On ne laisse jamais derrière nous un moteur que NOUS avons lancé.
        SpeechEngine.killOwnedNow()
        Log.info("Plume quitte")
    }

    /// `kill`, déconnexion, arrêt du Mac : macOS envoie SIGTERM, et
    /// `applicationWillTerminate` n'est PAS appelé. Sans ça, le moteur lancé
    /// par Plume resterait orphelin.
    private var signalSources: [DispatchSourceSignal] = []
    private func installTerminationSignals() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                SpeechEngine.killOwnedNow()
                Log.info("Plume arrêtée par un signal (\(sig))")
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: Menus

    @objc private func openSettings() { MainWindowController.shared.show(section: .settings) }
    @objc private func reportIssue() { IssueReporter.open() }
    @objc private func checkUpdates() {
        MainWindowController.shared.show(section: .settings)
        Task { await Updater.shared.check(userInitiated: true) }
    }
    @objc private func openHistory() { MainWindowController.shared.show(section: .history) }

    /// Menu refait quand on change la langue de l'interface.
    func rebuildMenu() { NSApp.mainMenu = buildMenu() }

    private func buildMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("À propos de Plume", "About Plume"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        if Updater.shared.isSupported {
            let update = appMenu.addItem(withTitle: L("Rechercher les mises à jour…", "Check for Updates…"), action: #selector(checkUpdates), keyEquivalent: "")
            update.target = self
        }
        let report = appMenu.addItem(withTitle: L("Signaler un problème…", "Report a Problem…"), action: #selector(reportIssue), keyEquivalent: "")
        report.target = self
        appMenu.addItem(.separator())
        let settings = appMenu.addItem(withTitle: L("Réglages…", "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("Masquer Plume", "Hide Plume"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("Quitter Plume", "Quit Plume"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: L("Édition", "Edit"))
        edit.addItem(withTitle: L("Annuler", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: L("Rétablir", "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: L("Couper", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: L("Copier", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: L("Coller", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: L("Tout sélectionner", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        let find = edit.addItem(withTitle: L("Rechercher dans l'historique", "Search History"), action: #selector(openHistory), keyEquivalent: "f")
        find.target = self
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: L("Fenêtre", "Window"))
        window.addItem(withTitle: L("Fermer", "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: L("Réduire", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.windowsMenu = window

        return main
    }
}
