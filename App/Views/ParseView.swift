import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 解析 tab: paste a magnet/ed2k link (auto-detected) or import a
/// .torrent file, preview name/size/hash/files/trackers, pick files,
/// then download or stream while downloading.
struct ParseView: View {
    @EnvironmentObject private var store: TaskStore
    @State private var text = ""
    @State private var torrentPreview: (name: String, data: Data, meta: TorrentMetainfo)?
    @State private var selectedIndexes: Set<Int> = []
    @State private var errorMessage: String?
    @State private var showingTorrentImporter = false
    @State private var streamItem: StreamItem?
    @State private var preparingStream = false

    private var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var magnet: MagnetLink? {
        guard trimmed.lowercased().hasPrefix("magnet:") else { return nil }
        return try? MagnetLinkParser.parse(trimmed)
    }

    private var ed2k: Ed2kLink? {
        guard trimmed.lowercased().hasPrefix("ed2k://") else { return nil }
        guard let link = try? Ed2kLinkParser.parse(trimmed), link.kind == .file else { return nil }
        return link
    }

    private var hasPreview: Bool {
        magnet != nil || ed2k != nil || torrentPreview != nil
    }

    private var inputError: String? {
        guard !trimmed.isEmpty, torrentPreview == nil else { return nil }
        if trimmed.lowercased().hasPrefix("magnet:") {
            if magnet == nil { return "磁力链接解析失败：请检查链接是否完整（需包含 xt=urn:btih: 哈希）。" }
            return nil
        }
        if trimmed.lowercased().hasPrefix("ed2k://") {
            if ed2k == nil { return "ed2k 链接解析失败：只支持 ed2k 文件链接，请检查链接是否完整。" }
            return nil
        }
        return "无法识别：请粘贴 magnet: 或 ed2k:// 链接，或导入 .torrent 文件。"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    inputSection
                    if let inputError {
                        Label(inputError, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .pbCard()
                    }
                    if let magnet { magnetPreview(magnet) }
                    if let ed2k { ed2kPreview(ed2k) }
                    if let torrentPreview { torrentPreviewSection(torrentPreview.meta) }
                    if hasPreview { actionSection }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "xmark.octagon.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .pbCard()
                    }
                }
                .padding(16)
            }
            .background(PBTheme.background)
            .navigationTitle("解析")
            .onAppear { consumePending() }
            .onChange(of: store.pendingParseText) { _ in consumePending() }
            .onChange(of: store.pendingTorrent?.name) { _ in consumePending() }
            .fileImporter(
                isPresented: $showingTorrentImporter,
                allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data]
            ) { result in
                switch result {
                case .success(let url):
                    loadTorrent(at: url)
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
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
        }
    }

    // MARK: - Sections

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("链接").font(.headline)
            TextEditor(text: $text)
                .frame(minHeight: 96)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.callout.monospaced())
                .padding(8)
                .background(PBTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .onChange(of: text) { _ in
                    if !trimmed.isEmpty { torrentPreview = nil }
                    errorMessage = nil
                }
            HStack(spacing: 10) {
                Button {
                    if let pasted = UIPasteboard.general.string {
                        text = pasted
                    } else {
                        errorMessage = "剪贴板里没有文本。"
                    }
                } label: {
                    Label("粘贴", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(PBTheme.accent)

                Button {
                    showingTorrentImporter = true
                } label: {
                    Label("导入 .torrent", systemImage: "doc.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button(role: .destructive) {
                    text = ""
                    torrentPreview = nil
                    selectedIndexes = []
                    errorMessage = nil
                } label: {
                    Label("清空", systemImage: "trash")
                }
                .buttonStyle(.bordered)
            }
            Text("支持 magnet: 磁力链接、ed2k:// 文件链接和 .torrent 种子文件，粘贴后自动识别。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func magnetPreview(_ magnet: MagnetLink) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("磁力链接", systemImage: "magnet")
                .font(.headline)
                .foregroundStyle(PBTheme.accent)
            infoRow("名称", magnet.displayName ?? "（链接未带名称，下载后显示）")
            infoRow("哈希", magnet.primaryInfoHash ?? "-")
            infoRow("大小", magnet.exactLength.map {
                ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
            } ?? "未知（元数据到达后显示）")
            infoRow("Tracker", "\(magnet.trackers.count) 个")
            Text("磁力链接的文件列表要在开始下载、连接 peer 交换元数据后才能看到；届时可在任务详情里勾选文件、边下边播。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .pbCard()
    }

    private func ed2kPreview(_ ed2k: Ed2kLink) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("ed2k 文件链接", systemImage: "link")
                .font(.headline)
                .foregroundStyle(PBTheme.accent)
            infoRow("名称", ed2k.fileName ?? "-")
            infoRow("大小", ed2k.fileSize.map {
                ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
            } ?? "-")
            infoRow("文件哈希", ed2k.fileHash ?? "-")
            if let chunks = ed2k.chunkCount {
                infoRow("分块", "\(chunks) 块")
            }
            if let name = ed2k.fileName, let size = ed2k.fileSize {
                fileSelectionRow(index: 0, path: name, length: size)
            }
        }
        .pbCard()
        .onAppear { if selectedIndexes.isEmpty { selectedIndexes = [0] } }
    }

    private func torrentPreviewSection(_ meta: TorrentMetainfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("torrent 种子文件", systemImage: "doc.fill")
                .font(.headline)
                .foregroundStyle(PBTheme.accent)
            infoRow("名称", meta.name)
            infoRow("大小", ByteCountFormatter.string(
                fromByteCount: meta.totalLength, countStyle: .file))
            infoRow("哈希", meta.infoHashV1)
            infoRow("Tracker", "\(meta.trackers.count) 个")
            HStack {
                Text("文件（\(meta.files.count)）").font(.subheadline.bold())
                Spacer()
                Button("全选") {
                    selectedIndexes = Set(meta.files.indices)
                }
                .font(.subheadline)
                Button("全不选") { selectedIndexes = [] }
                    .font(.subheadline)
            }
            ForEach(Array(meta.files.enumerated()), id: \.offset) { index, file in
                fileSelectionRow(index: index, path: file.path, length: file.length)
            }
            Text("已选 \(selectedIndexes.count) 个文件，未勾选的文件不会下载。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .pbCard()
    }

    private var actionSection: some View {
        VStack(spacing: 10) {
            Button {
                startDownload(stream: false)
            } label: {
                Label("开始下载", systemImage: "arrow.down.circle.fill")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(PBTheme.accent)
            .disabled(torrentPreview != nil && selectedIndexes.isEmpty)

            Button {
                startDownload(stream: true)
            } label: {
                Label(preparingStream ? "正在准备播放…" : "边下边播",
                      systemImage: "play.circle.fill")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
            .disabled(preparingStream
                      || (torrentPreview != nil && selectedIndexes.isEmpty))
            if magnet != nil {
                Text("磁力边下边播：先开始下载，元数据到达后在任务详情里点视频文件的「在线播放」。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Rows

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.callout)
                .textSelection(.enabled)
            Spacer()
        }
    }

    private func fileSelectionRow(index: Int, path: String, length: Int64) -> some View {
        Button {
            if selectedIndexes.contains(index) {
                selectedIndexes.remove(index)
            } else {
                selectedIndexes.insert(index)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selectedIndexes.contains(index)
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selectedIndexes.contains(index)
                                     ? PBTheme.accent : .secondary)
                Image(systemName: isMedia(path) ? "film" : "doc")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(path).lineLimit(2).multilineTextAlignment(.leading)
                    Text(ByteCountFormatter.string(fromByteCount: length, countStyle: .file))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func isMedia(_ path: String) -> Bool {
        ["mp4", "m4v", "mov", "mkv", "avi", "mp3", "m4a", "aac", "flac", "wav"]
            .contains((path as NSString).pathExtension.lowercased())
    }

    // MARK: - Actions

    private func consumePending() {
        if let pending = store.pendingParseText {
            text = pending
            torrentPreview = nil
            store.pendingParseText = nil
        }
        if let pending = store.pendingTorrent {
            store.pendingTorrent = nil
            text = ""
            do {
                let meta = try TorrentFileParser.parse(pending.data)
                torrentPreview = (name: pending.name, data: pending.data, meta: meta)
                selectedIndexes = Set(meta.files.indices)
                errorMessage = nil
            } catch {
                errorMessage = "种子文件解析失败：\(error.localizedDescription)"
            }
        }
    }

    private func loadTorrent(at url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let meta = try TorrentFileParser.parse(data)
            text = ""
            torrentPreview = (name: url.lastPathComponent, data: data, meta: meta)
            selectedIndexes = Set(meta.files.indices)
            errorMessage = nil
        } catch {
            errorMessage = "种子文件解析失败：\(error.localizedDescription)"
        }
    }

    private func startDownload(stream: Bool) {
        do {
            let task: DownloadTask
            if let torrentPreview {
                let allSelected = selectedIndexes.count == torrentPreview.meta.files.count
                task = try store.addTorrent(
                    data: torrentPreview.data,
                    fileName: torrentPreview.name,
                    selectedFileIndexes: allSelected ? nil : Array(selectedIndexes).sorted())
            } else {
                task = try store.addLink(trimmed)
            }
            errorMessage = nil
            if stream, let file = playableFile(in: task) {
                preparingStream = true
                Task {
                    defer { preparingStream = false }
                    do {
                        let url = try await store.streamURL(for: task, file: file)
                        streamItem = StreamItem(url: url)
                    } catch {
                        errorMessage = "边下边播准备失败：\(error.localizedDescription)（任务已开始下载，可到任务页继续）"
                        store.requestedTab = 2
                    }
                }
            } else {
                store.requestedTab = 2
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// First selected AVPlayer-playable media file, for stream-while-downloading.
    private func playableFile(in task: DownloadTask) -> TaskFile? {
        let files = task.files.isEmpty
            ? (torrentPreview?.meta.files.enumerated().map {
                TaskFile(index: $0.offset, path: $0.element.path, length: $0.element.length)
            } ?? [])
            : task.files
        return files.first {
            $0.isAVPlayerPlayable
                && (selectedIndexes.isEmpty || selectedIndexes.contains($0.index ?? -1))
        }
    }
}

private struct StreamItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
