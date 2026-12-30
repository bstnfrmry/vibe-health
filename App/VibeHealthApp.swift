import SwiftUI

/// Runs even when iOS starts the app in the background, without a window.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        Syncer.shared.watch()
        return true
    }
}

@main
struct VibeHealthApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var syncer = Syncer.shared
    var body: some Scene {
        WindowGroup { SyncView().environmentObject(syncer).preferredColorScheme(.dark).tint(.vibe) }
    }
}

extension Color { static let vibe = Color(red: 1, green: 0.32, blue: 0.47) }

struct SyncView: View {
    @EnvironmentObject private var syncer: Syncer
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Last sync") {
                        if let d = syncer.lastSync { Text(d, format: .dateTime.day().month().hour().minute()) } else { Text("Never") }
                    }
                    LabeledContent("Mac", value: syncer.mac?.url.host()?.components(separatedBy: ".").first ?? "Not set up")
                } footer: {
                    if syncer.mac == nil { Text("Run tools/install.sh on your Mac to connect this iPhone.") }
                }
                if !syncer.problems.isEmpty {
                    Section {
                        ForEach(syncer.problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    }
                }
                if syncer.running || syncer.finished {
                    Section(syncer.running ? "Syncing" : "Just synced") {
                        if syncer.running {
                            let type = HealthType.all[syncer.step]
                            ProgressView(value: Double(syncer.step), total: Double(HealthType.all.count)) { Text(type.name) }
                        }
                        ForEach(HealthType.all.filter { syncer.progress[$0.id] != nil }) { TypeRow(type: $0, progress: syncer.progress[$0.id]!) }
                        if syncer.finished && syncer.progress.isEmpty { Text("Nothing new").foregroundStyle(.secondary) }
                    }
                }
                Section {
                    if syncer.needsPermission { Button("Allow access to Health") { Task { await syncer.allow() } } }
                } footer: {
                    Text("If something is missing, check that Vibe Health may read it, in your Health app's sharing settings. Apple doesn't tell apps when you've refused.")
                }
            }
            .navigationTitle("Vibe Health")
            .safeAreaInset(edge: .bottom) {
                Button { Task { await syncer.sync() } } label: {
                    Text(syncer.running ? "Syncing…" : "Sync now").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .disabled(syncer.running || syncer.mac == nil)
                .padding()
                .background(.bar)
            }
        }
        .onChange(of: phase, initial: true) { if phase == .active { Task { await syncer.opened() } } }
    }
}

struct TypeRow: View {
    let type: HealthType, progress: Syncer.Progress

    var body: some View {
        LabeledContent(type.name) {
            Text("\(progress.added) added" + (progress.deleted > 0 ? ", \(progress.deleted) deleted" : "")).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}
