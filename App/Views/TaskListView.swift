import SwiftUI

/// 任务 tab: download list with progress/speed/status, pause/resume,
/// swipe-to-delete, and navigation into task detail (playback there).
struct TaskListView: View {
    @EnvironmentObject private var store: TaskStore

    var body: some View {
        NavigationStack {
            Group {
                if store.tasks.isEmpty {
                    EmptyStateView(
                        title: "暂无任务",
                        systemImage: "arrow.down.circle",
                        message: "到「解析」页粘贴 magnet: 或 ed2k:// 链接，或导入 .torrent 文件。")
                } else {
                    List {
                        ForEach(store.tasks) { task in
                            NavigationLink(value: task.id) {
                                TaskRow(task: task)
                            }
                            .listRowBackground(PBTheme.card)
                        }
                        .onDelete { offsets in
                            for index in offsets {
                                let task = store.tasks[index]
                                Task { await store.remove(task, deleteFiles: false) }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .background(PBTheme.background)
            .navigationTitle("任务")
            .navigationDestination(for: UUID.self) { id in
                if let task = store.task(id: id) {
                    TaskDetailView(task: task)
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        store.requestedTab = 1
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
    }
}

struct TaskRow: View {
    @EnvironmentObject private var store: TaskStore
    let task: DownloadTask

    private var live: DownloadTask {
        store.task(id: task.id) ?? task
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(live.title)
                .lineLimit(2)
                .font(.headline)
            HStack(spacing: 8) {
                Text(live.kind.label)
                Text(live.formattedSize)
                Text(live.status.label)
                    .foregroundStyle(live.status == .waitingEngine ? .orange : .secondary)
                if let stats = store.liveStats[live.id],
                   live.status == .downloading, stats.downloadRate > 0 {
                    Text("\(ByteCountFormatter.string(fromByteCount: stats.downloadRate, countStyle: .file))/s")
                        .foregroundStyle(PBTheme.accent)
                }
                Spacer()
                if live.status == .downloading {
                    Button {
                        Task { await store.pause(live) }
                    } label: {
                        Image(systemName: "pause.circle.fill")
                    }
                    .buttonStyle(.plain)
                } else if live.status == .paused || live.status == .failed
                            || live.status == .waitingEngine {
                    Button {
                        Task { await store.start(live) }
                    } label: {
                        Image(systemName: "play.circle.fill")
                            .foregroundStyle(PBTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if live.status == .downloading || live.progress > 0 {
                ProgressView(value: min(max(live.progress, 0), 1))
                    .tint(PBTheme.accent)
                Text("已下载 \(Int(live.progress * 100))%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let error = live.lastError, live.status == .failed {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}
