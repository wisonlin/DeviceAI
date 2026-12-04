import SwiftUI

@main
struct DeviceAIApp: App {
    @StateObject private var store = StudioStore()

    var body: some Scene {
        WindowGroup {
            StudioView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .frame(minWidth: 1060, minHeight: 700)
                .onOpenURL { store.openMedia($0) }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in store.save() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1360, height: 860)
        .commands {
            CommandGroup(after: .newItem) {
                Button("打开视频或音频…") { store.chooseVideo() }.keyboardShortcut("o")
                Button("导入字幕…") { store.importSubtitles() }.disabled(store.project == nil || store.busy)
                Button("导出 SRT 字幕…") { store.export("srt") }.keyboardShortcut("e").disabled(store.project?.subtitles.isEmpty ?? true)
                Button("重新关联视频…") { store.relink() }.disabled(store.project == nil || store.busy)
            }
            CommandMenu("播放") {
                Button("播放 / 暂停") { store.togglePlayback() }.keyboardShortcut("p", modifiers: [.command])
                Button("后退 5 秒") { store.seek(max(0, store.currentTime - 5)) }.keyboardShortcut(.leftArrow, modifiers: [.command])
                Button("前进 5 秒") { store.seek(store.currentTime + 5) }.keyboardShortcut(.rightArrow, modifiers: [.command])
            }
        }
    }
}
