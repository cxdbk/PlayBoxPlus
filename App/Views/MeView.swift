import SwiftUI

/// 我的 tab: storage, engine status, cleanup, about (v1 scope).
struct MeView: View {
    @EnvironmentObject private var store: TaskStore
    @State private var downloadsBytes: Int64 = 0
    @State private var confirmingClearFiles = false
    @State private var confirmingClearCompleted = false

    var body: some View {
        NavigationStack {
            List {
                Section("存储") {
                    LabeledContent("下载占用", value: ByteCountFormatter.string(
                        fromByteCount: downloadsBytes, countStyle: .file))
                    LabeledContent("任务数", value: "\(store.tasks.count)")
                    NavigationLink("本地文件") { LocalFilesView() }
                }

                Section("引擎状态") {
                    engineRow(EngineRegistry.shared.bitTorrent)
                    engineRow(EngineRegistry.shared.ed2k)
                    Text("BitTorrent 由 libtorrent 驱动，ed2k 为自研协议层（暂无 Kad/LowID）；两者均支持边下边播。MKV/AVI 需 VLCKit 才能播放。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("清理") {
                    Button("清除已完成任务记录") {
                        confirmingClearCompleted = true
                    }
                    Button("清空已下载文件", role: .destructive) {
                        confirmingClearFiles = true
                    }
                    Text("清空文件会删除 Downloads 里的下载内容，保留任务记录和 .torrent 副本，可重新下载。建议先暂停正在下载的任务。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("关于") {
                    LabeledContent("应用", value: "PlayBox+ 解析版")
                    LabeledContent("版本", value: "1.0.0 (v1)")
                    LabeledContent("最低系统", value: "iOS 16.0")
                    Text("v1 范围：磁力 / ed2k / torrent 解析、下载与边下边播、任务与本地文件管理。原 PlayBox 的视频源未在本版复刻，后续版本再逐步补。本应用只处理你自己提供的链接和文件，不内置任何资源站或片源。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(PBTheme.background)
            .navigationTitle("我的")
            .onAppear { downloadsBytes = store.downloadsSize() }
            .confirmationDialog("清除已完成任务记录？",
                                isPresented: $confirmingClearCompleted,
                                titleVisibility: .visible) {
                Button("清除", role: .destructive) { store.clearCompletedTasks() }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("清空已下载文件？",
                                isPresented: $confirmingClearFiles,
                                titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    store.clearDownloadedFiles()
                    downloadsBytes = store.downloadsSize()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    @ViewBuilder
    private func engineRow(_ engine: DownloadEngine) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: engine.isAvailable
                      ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(engine.isAvailable ? .green : .orange)
                Text(engine.displayName)
                Spacer()
                Text(engine.isAvailable ? "已链接" : "尚未链接")
                    .foregroundStyle(.secondary)
            }
            if let reason = engine.unavailableReason {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
