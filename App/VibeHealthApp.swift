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
        WindowGroup { SyncView().environmentObject(syncer).preferredColorScheme(.dark).tint(.vibe).fontDesign(.rounded) }
    }
}

struct SyncView: View {
    @EnvironmentObject private var syncer: Syncer
    @ObservedObject private var garmin = Garmin.shared
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            List {
                Group {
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
                            ForEach(syncer.problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.vibe) }
                        }
                    }
                    if syncer.running || syncer.finished {
                        Section(syncer.running ? "Syncing" : "Just synced") {
                            if syncer.running {
                                let type = HealthType.all[syncer.step]
                                if syncer.garmin {
                                    ProgressView { Text("Garmin: \(garmin.status)") }.progressViewStyle(.linear)
                                } else {
                                    ProgressView(value: Double(syncer.step), total: Double(HealthType.all.count)) { Text(type.name) }
                                }
                            }
                            ForEach(HealthType.all.filter { syncer.progress[$0.id] != nil }) { TypeRow(type: $0, progress: syncer.progress[$0.id]!) }
                            if syncer.finished && syncer.progress.isEmpty && syncer.problems.isEmpty { Text("Nothing new").foregroundStyle(.secondary) }
                        }
                    }
                }.listRowBackground(Color.white.opacity(0.06))
            }
            .scrollContentBackground(.hidden)
            .background { Aurora() }
            .navigationTitle("Vibe Health")
            .toolbar { NavigationLink { SettingsView() } label: { Label("Settings", systemImage: "gearshape") }.tint(.white) }
            .safeAreaInset(edge: .bottom) {
                Button { Task { await syncer.sync() } } label: {
                    Text(syncer.running ? "Syncing…" : "Sync now").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(.vibeDeep)
                .disabled(syncer.running || syncer.mac == nil)
                .padding()
                .background { LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .center).padding(.top, -26).ignoresSafeArea() }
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

/// What to copy from, and where to.
struct SettingsView: View {
    @EnvironmentObject private var syncer: Syncer
    @ObservedObject private var garmin = Garmin.shared
    @Environment(\.openURL) private var openURL
    @State private var disconnecting = false

    var body: some View {
        List {
            Group {
                Section {
                    Toggle("Sync Apple Health", isOn: $syncer.apple).disabled(syncer.running)
                    if syncer.needsPermission { Button("Allow access") { Task { await syncer.allow() } } }
                    Button("Open the Health app") { openURL(URL(string: "x-apple-health://")!) }
                } header: { Text("Apple Health") } footer: {
                    Text("To choose what Vibe Health may read, open the Health app, tap your picture, then Apps. Apple doesn't tell apps when you've refused something.")
                }
                Section {
                    if garmin.connected {
                        LabeledContent("Account", value: "Connected")
                        if !garmin.status.isEmpty { LabeledContent("Status", value: garmin.status) }
                        Button("Sign in again") { garmin.connect() }.disabled(syncer.running)
                        Button("Disconnect Garmin", role: .destructive) { disconnecting = true }.disabled(syncer.running)
                    } else {
                        Button("Connect Garmin") { garmin.connect() }.disabled(syncer.running || syncer.mac == nil)
                    }
                } header: { Text("Garmin Connect") } footer: {
                    Text("You sign in on Garmin's own page, and your password stays there. This isn't an official connection, so it can stop working when Garmin changes its site. Garmin syncs only while the app is open.")
                }
                Section("Mac") {
                    LabeledContent("Sends to", value: syncer.mac?.url.host()?.components(separatedBy: ".").first ?? "Not set up")
                }
            }.listRowBackground(Color.white.opacity(0.06))
        }
        .scrollContentBackground(.hidden)
        .background { Aurora() }
        .navigationTitle("Settings")
        .sheet(isPresented: $garmin.signingIn) { GarminSignIn(garmin: garmin) }
        .confirmationDialog("Disconnect Garmin?", isPresented: $disconnecting, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await garmin.disconnect() } }
        } message: { Text("What's already on your Mac stays there.") }
    }
}
