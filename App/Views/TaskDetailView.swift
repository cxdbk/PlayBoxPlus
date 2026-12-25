import SwiftUI

struct TaskDetailView: View {
    @EnvironmentObject private var store: TaskStore
    let task: DownloadTask
    @State private var streamItem: StreamItem?
    @State private var streamError: String?
    @State private var preparingStream = false

    /// Always read the freshest copy from the store so status updates show.
    private var current: DownloadTask {
        store.tasks.first(where: { $0.id == task.id }) ?? task
    }

    private var engine: DownloadEngine {
        EngineRegistry.shared.engine(for: current.kind)
    }

    var body: some View {
        List {
            if !engine.isAvailable {
                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(engine.displayName) 引擎尚未链接")
                                .font(.headline)
                            Text(engine.unavailableReason ?? "")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("链接已解析并保存；链接引擎后即可开始下载。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }

            Section("任务") {
                LabeledContent("名称", value: current.title)
                LabeledContent("类型", value: current.kind.label)
                LabeledContent("大小", value: current.formattedSize)
                LabeledContent("状态", value: current.status.label)
                if let hash = current.infoHash {
                    LabeledContent("哈希") {
                        Text(hash)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if current.status == .downloading {
                    ProgressView(value: current.progress) {
                        Text("进度 \(Int(current.progress * 100))%")
                    }
                    if let stats = store.liveStats[current.id] {
                        LabeledContent("速度", value: Self.rateText(stats.downloadRate))
                        LabeledContent("连接", value: "\(stats.peers) 个 peer · \(stats.seeds) 个种子")
                        if stats.peers == 0 {
                            Text("还没连上任何 peer：正在通过 DHT 和公共 Tracker 找资源。冷门资源可能要等几分钟；一直为 0 通常是这个磁力已经没人做种了，换一个热门链接试试。保持 App 在前台、连 Wi-Fi 更容易连上。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let error = current.lastError {
                    Text(error).foregroundStyle(.red).font(.caption)
                }
            }

            Section {
                if current.status == .downloading {
                    Button("暂停", systemImage: "pause.circle") {
                        Task { await store.pause(current) }
                    }
                } else {
                    Button("开始下载", systemImage: "play.circle") {
                        Task { await store.start(current) }
                    }
                }
            }

            if !current.files.isEmpty {
                Section("文件（\(current.files.count)）") {
                    ForEach(current.files) { file in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                if current.kind != .ed2k {
                                    Button {
                                        toggleSelection(file)
                                    } label: {
                                        Image(systemName: isSelected(file)
                                              ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isSelected(file)
                                                             ? PBTheme.accent : .secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                                Image(systemName: file.isMedia ? "film" : "doc")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading) {
                                    Text(file.path).lineLimit(2)
                                    Text(fileProgressText(file))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if file.isMedia {
                                    if file.isAVPlayerPlayable {
                                        Button {
                                            playOnline(file)
                                        } label: {
                                            Label("在线播放", systemImage: "play.circle.fill")
                                        }
                                        .buttonStyle(.bordered)
                                        .disabled(preparingStream)
                                    } else {
                                        Text("需 VLCKit")
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }
                            if file.length > 0 && file.downloadedBytes > 0
                                && file.downloadedBytes < file.length {
                                ProgressView(
                                    value: Double(file.downloadedBytes),
                                    total: Double(file.length))
                            }
                        }
                    }
                    if current.kind != .ed2k {
                        Text("取消勾选的文件不会下载（已下载部分保留）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("在线播放为边下边播：引擎优先下载文件头尾与播放位置附近的数据。MKV/AVI 等容器 AVPlayer 不支持，需集成 VLCKit 后才能播放。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if current.kind == .magnet {
                Section("文件") {
                    Text("磁力链接的文件列表需要先开始下载、连接 peer 交换元数据后显示；元数据到达后视频文件可直接在线播放。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button("删除任务（保留文件）", role: .destructive) {
                    Task { await store.remove(current, deleteFiles: false) }
                }
                Button("删除任务和已下载文件", role: .destructive) {
                    Task { await store.remove(current, deleteFiles: true) }
                }
            }

            if !current.trackers.isEmpty {
                Section("Tracker（\(current.trackers.count)）") {
                    ForEach(current.trackers, id: \.self) { tracker in
                        Text(tracker)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }

            Section("原始链接") {
                Text(current.source)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
        .scrollContentBackground(.hidden)
        .background(PBTheme.background)
        .navigationTitle(current.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $streamItem) { item in
            NavigationStack {
                PlayerView(url: item.url)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { streamItem = nil }
                        }
                    }
            }
        }
        .alert("在线播放失败", isPresented: .constant(streamError != nil)) {
            Button("好") { streamError = nil }
        } message: {
            Text(streamError ?? "")
        }
    }

    private func isSelected(_ file: TaskFile) -> Bool {
        guard let selected = current.selectedFileIndexes else { return true }
        return selected.contains(file.index ?? -1)
    }

    private func toggleSelection(_ file: TaskFile) {
        let all = current.files.compactMap(\.index)
        var selected = Set(current.selectedFileIndexes ?? all)
        let index = file.index ?? -1
        if selected.contains(index) { selected.remove(index) } else { selected.insert(index) }
        store.setSelectedFiles(
            taskID: current.id,
            indexes: selected.count == all.count ? nil : Array(selected).sorted())
    }

    private static func rateText(_ bytesPerSecond: Int64) -> String {
        let value = ByteCountFormatter.string(fromByteCount: bytesPerSecond, countStyle: .file)
        return "\(value)/s"
    }

    private func fileProgressText(_ file: TaskFile) -> String {
        let total = ByteCountFormatter.string(fromByteCount: file.length, countStyle: .file)
        guard file.downloadedBytes > 0, file.length > 0 else { return total }
        let done = ByteCountFormatter.string(
            fromByteCount: file.downloadedBytes, countStyle: .file)
        let percent = Int(Double(file.downloadedBytes) / Double(file.length) * 100)
        return "\(done) / \(total)（\(percent)%）"
    }

    private func playOnline(_ file: TaskFile) {
        preparingStream = true
        Task {
            defer { preparingStream = false }
            do {
                streamItem = StreamItem(url: try await store.streamURL(for: current, file: file))
            } catch {
                streamError = error.localizedDescription
            }
        }
    }
}

private struct StreamItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
