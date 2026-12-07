import AppKit
import Foundation

/// Autotest mémoire des dictées, dans une vraie app :
/// `Plume --dictation-selftest <son.wav> <nombre> <rapport.json>`.
///
/// Chaque dictée prend le vrai chemin (pastille, enregistreur, moteur,
/// historique), avec le micro remplacé par le son livré en temps réel. Rien ne
/// se voit ni ne s'entend : pas de vrai micro, pas de son, **aucun collage**
/// dans les apps ouvertes, pastille hors de l'écran, historique dans un dossier
/// temporaire (`PLUME_DATA_DIR`, posé dans `PlumeMain` avant tout le reste).
///
/// Le rapport donne, après chaque dictée, l'empreinte mémoire et la mémoire
/// vraiment utilisée : sur une longue série, les deux doivent rester plates.
/// `PLUME_SELFTEST_POLISH=1` fait aussi passer chaque dictée par le lissage.
/// `PLUME_SELFTEST_MIC=1` prend le **vrai micro** (le son n'est alors qu'une
/// durée) : à lancer depuis l'app installée, qui a déjà l'autorisation.
enum DictationSelfTest {
    @MainActor
    static func run(wav: String, count: Int, report: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        DictationController.selfTest = true
        DictationController.selfTestPolish = ProcessInfo.processInfo.environment["PLUME_SELFTEST_POLISH"] == "1"
        PillPanel.offscreenForTests = true

        guard let data = FileManager.default.contents(atPath: wav), let samples = SpeechGate.readWav(data) else {
            print("❌ \(wav) : WAV illisible")
            exit(1)
        }
        let realMic = ProcessInfo.processInfo.environment["PLUME_SELFTEST_MIC"] == "1"
        if !realMic { MicrophoneHub.shared.replaceWithTestSignal(samples) }
        let seconds = max(Double(samples.count) / AudioRecorder.sampleRate, 1)
        let controller = DictationController.shared
        var rows: [[String: Double]] = []
        let started = Date()

        func write(_ extra: [String: Any] = [:]) {
            var out: [String: Any] = ["rows": rows, "count": count, "audioSeconds": seconds, "realMic": realMic]
            out.merge(extra) { $1 }
            if let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: report))
            }
        }
        func measure(_ n: Int) {
            let m = Memory.now()
            rows.append(["n": Double(n), "t": Date().timeIntervalSince(started),
                         "footprintMB": m.footprintMB, "liveMB": m.liveMB, "allocations": Double(m.allocations)])
            print(String(format: "dictée %3d : empreinte %.1f Mo · utilisé %.1f Mo · %d allocations",
                         n, m.footprintMB, m.liveMB, m.allocations))
            fflush(stdout)
            write()
        }

        Task { @MainActor in
            measure(0)
            var failures = 0
            for n in 1...max(count, 1) {
                controller.toggleFromMenu()                       // début
                try? await Task.sleep(for: .seconds(seconds))
                controller.toggleFromMenu()                       // fin → traitement
                let deadline = Date().addingTimeInterval(90)
                while (controller.isBusy || controller.phase != .hidden), Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if Date() >= deadline { failures += 1 }
                try? await Task.sleep(for: .milliseconds(300))
                measure(n)
            }
            let history = HistoryStore.shared.items.count
            write(["history": history, "failures": failures])
            print("✅ \(count) dictées, \(history) dans l'historique de test, \(failures) bloquée(s)")
            SpeechEngine.killOwnedNow()
            exit(failures == 0 ? 0 : 1)
        }
        app.run()
    }
}

/// La mémoire du processus, comme la compte le Moniteur d'activité (empreinte)
/// et comme la voit l'allocateur (ce qui est vraiment utilisé).
enum Memory {
    static func now() -> (footprintMB: Double, liveMB: Double, allocations: Int) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return (kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0,
                Double(stats.size_in_use) / 1_048_576, Int(stats.blocks_in_use))
    }
}
