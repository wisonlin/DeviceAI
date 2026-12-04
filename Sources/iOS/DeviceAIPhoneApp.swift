import SwiftUI
import UIKit

enum PhoneStyle {
    static let ink = Color(red: 0.08, green: 0.14, blue: 0.20)
    static let accent = Color(red: 0.13, green: 0.42, blue: 0.37)
    static let canvas = Color(red: 0.96, green: 0.97, blue: 0.96)
}

@main
struct DeviceAIPhoneApp: App {
    @StateObject private var store = DeviceAIPhoneApp.makeStore()
    @StateObject private var models = MobileModelLibrary()
    var body: some Scene {
        WindowGroup {
            PhoneRoot()
                .environmentObject(store).environmentObject(models)
                .tint(PhoneStyle.accent)
                .preferredColorScheme(.light)
        }
    }

    private static func makeStore() -> MobileStore {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--photo-startup-fixture") {
            let name = ProcessInfo.processInfo.environment["DEVICEAI_ALBUM_LIFECYCLE_FIXTURE"] ?? UUID().uuidString
            let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("photo-startup-\(name)", isDirectory: true)
            return MobileStore(albumIndexDirectory: fixture, albumIndexPacing: .milliseconds(200))
        }
        if ProcessInfo.processInfo.arguments.contains("--photo-speed-fixture") {
            let isolated = FileManager.default.temporaryDirectory.appendingPathComponent("photo-speed-\(UUID())", isDirectory: true)
            return MobileStore(albumIndexDirectory: isolated, automaticallyPrepareAlbum: false)
        }
        #endif
        return MobileStore()
    }
}

struct PhoneRoot: View {
    @EnvironmentObject private var store: MobileStore
    @EnvironmentObject private var models: MobileModelLibrary
    @Environment(\.scenePhase) private var phase
    var body: some View {
        TabView(selection: $store.tab) {
            VideoLibrary().tabItem { Label("视频", systemImage: "play.rectangle") }.tag(0)
            PhonePhotos().tabItem { Label("搜图", systemImage: "photo.on.rectangle.angled") }.tag(1)
            PhoneCreation().tabItem { Label("生图", systemImage: "sparkles.rectangle.stack") }.tag(3)
            PhoneSpeech().tabItem { Label("配音", systemImage: "waveform") }.tag(4)
        }
        .overlay(alignment: .topLeading) {
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("--photo-startup-fixture") {
                Text(store.albumLifecycleTestSnapshot)
                    .font(.caption2).padding(4)
                    .background(.regularMaterial)
                    .accessibilityIdentifier("albumLifecycleSnapshot")
                    .allowsHitTesting(false)
            }
            #endif
        }
        .sheet(isPresented: $store.showModels) { PhoneModels() }
        .sheet(item: $store.share) { item in ShareSheet(url: item.url).presentationDetents([.medium, .large]) }
        .alert("没有完成", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("知道了", role: .cancel) { store.error = nil }
        } message: { Text(store.error ?? "") }
        .overlay(alignment: .top) {
            if let notice = store.notice {
                Text(notice).font(.subheadline.weight(.medium)).padding(.horizontal, 18).padding(.vertical, 12)
                    .background(.regularMaterial, in: Capsule()).padding(.top, 6)
                    .onTapGesture { store.notice = nil }
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(4))
                        if store.notice == notice { store.notice = nil }
                    }
            }
        }
        .onChange(of: phase, initial: true) { previous, value in
            if value == .background { store.enteredBackground() }
            else { store.setPhotoSceneActive(value == .active) }
            if value == .inactive && previous == .active { store.saveProjects(); store.saveWriting() }
            UIApplication.shared.isIdleTimerDisabled = value == .active && ((store.busy != nil && !store.backgroundCanContinue) || models.installing != nil)
        }
        .onChange(of: store.tab, initial: true) { _, tab in
            store.setPhotoTabVisible(tab == 1)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in store.handleMemoryWarning() }
        .onChange(of: store.busy) { _, _ in UIApplication.shared.isIdleTimerDisabled = phase == .active && ((store.busy != nil && !store.backgroundCanContinue) || models.installing != nil) }
        .onChange(of: store.backgroundCanContinue) { _, _ in UIApplication.shared.isIdleTimerDisabled = phase == .active && ((store.busy != nil && !store.backgroundCanContinue) || models.installing != nil) }
        .onChange(of: models.installing) { _, _ in UIApplication.shared.isIdleTimerDisabled = phase == .active && ((store.busy != nil && !store.backgroundCanContinue) || models.installing != nil) }
        .onOpenURL { url in Task { await store.importMedia(url) } }
    }
}

struct ModelToolbar: ToolbarContent {
    @EnvironmentObject private var store: MobileStore
    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button { store.showModels = true } label: { Image(systemName: "cpu") }
                .accessibilityLabel("本地模型").accessibilityIdentifier("modelsButton")
        }
    }
}

struct TaskProgressCard: View {
    @EnvironmentObject private var store: MobileStore
    var body: some View {
        if store.busy != nil {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(store.status).font(.subheadline.weight(.medium))
                    Spacer()
                    Button("停止", role: .cancel) { store.cancel() }.font(.subheadline)
                }
                if let fraction = store.fraction {
                    HStack {
                        Text(store.progressStage.isEmpty ? "处理进度" : store.progressStage)
                        Spacer()
                        Text("\(Int(min(1, max(0, fraction)) * 100))%")
                            .monospacedDigit().accessibilityIdentifier("taskPercentage")
                    }.font(.caption.weight(.semibold))
                    ProgressView(value: fraction)
                }
                Text(store.backgroundMessage).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("backgroundProtection")
            }
            .padding(16).background(PhoneStyle.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
            .accessibilityIdentifier("taskProgress")
        }
    }
}

struct EmptyScene: View {
    var icon: String
    var title: String
    var detail: String
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: icon).font(.system(size: 42, weight: .light)).foregroundStyle(PhoneStyle.accent)
                .frame(width: 100, height: 100).background(PhoneStyle.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 28))
            Text(title).font(.title2.bold()).foregroundStyle(PhoneStyle.ink)
            Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(4)
        }.frame(maxWidth: .infinity).padding(.vertical, 24).padding(.horizontal, 16)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
