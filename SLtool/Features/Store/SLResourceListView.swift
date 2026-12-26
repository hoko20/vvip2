import SwiftUI

/// APP 资源列表页。
/// - 顶部分类 Tab 可自定义添加/显隐/排序，每个 Tab 可绑定独立接口。
/// - 搜索走导航栏 .searchable，刷新 + 设置放右上角 toolbar。
/// - 配置版本号 revision 驱动 .task(id:)，配合 loadGeneration 防止旧请求覆盖新结果。
struct SLResourceListView: View {
    @EnvironmentObject private var theme: AppTheme
    @ObservedObject private var resources = SLResourceStore.shared

    @State private var items: [SLResourceItem] = []
    @State private var coverImages: [String: UIImage] = [:]
    @State private var page = 1
    @State private var hasMore = false
    @State private var loading = false
    @State private var loadingMore = false
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var loadGeneration = 0

    private var config: SLResourceConfig { resources.config }
    private var currentTab: SLResourceTab? {
        config.tabs.first { $0.id == config.selectedTabID }
    }
    private var visibleTabs: [SLResourceTab] { config.tabs.filter(\.enabled) }

    private func coverKey(_ item: SLResourceItem) -> String {
        "\(currentTab?.id ?? "default")|\(item.id)"
    }

    private func cover(for item: SLResourceItem) -> UIImage? {
        let key = coverKey(item)
        return coverImages[key] ?? SLResourceCoverCache.cached(key: key)
    }

    private var filtered: [SLResourceItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.title.localizedCaseInsensitiveContains(q)
                || $0.mark.localizedCaseInsensitiveContains(q)
                || $0.subtitle.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if config.showTabs {
                if visibleTabs.isEmpty {
                    noTabHint
                } else {
                    tabBar
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let errorMessage {
                        errorCard(errorMessage)
                    }

                    if loading && items.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("加载中…").font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 56)
                    } else if filtered.isEmpty && !searchText.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 28, weight: .light))
                                .foregroundStyle(.tertiary)
                            Text("没有匹配的结果").font(.system(size: 13)).foregroundStyle(.secondary)
                            Text("试试其它关键词").font(.system(size: 11)).foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 56)
                    } else if filtered.isEmpty && !loading {
                        VStack(spacing: 10) {
                            Image(systemName: "tray")
                                .font(.system(size: 28, weight: .light))
                                .foregroundStyle(.tertiary)
                            Text("暂无内容").font(.system(size: 13)).foregroundStyle(.secondary)
                            Button { Task { await load(reset: true) } } label: {
                                Label("重新加载", systemImage: "arrow.clockwise")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(theme.accent)
                            }
                            .buttonStyle(.plain)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 56)
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                            GridItem(.flexible(), spacing: 14)], spacing: 14) {
                            ForEach(filtered) { item in
                                NavigationLink { SLResourceDetailView(item: item) } label: {
                                    resourceCard(item)
                                }
                                .buttonStyle(.plain)
                                .task { await loadMoreIfNeeded(current: item) }
                            }
                        }
                        loadMoreFooter
                    }
                }
                .padding(16)
            }
        }
        .slPageBackground()
        .navigationTitle("APP资源")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索标题 / 标记")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { Task { await load(reset: true) } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新列表")
                NavigationLink { SLResourceSettingsView() } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("资源设置")
            }
        }
        // 仅配置版本变化时触发一次加载；切 Tab / 保存接口都由此统一驱动
        .task(id: resources.revision) { await load(reset: true) }
        .refreshable { await load(reset: true) }
    }

    // MARK: - 分类 Tab

    private var noTabHint: some View {
        HStack(spacing: 8) {
            Text("暂无启用的分类")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            NavigationLink { SLResourceSettingsView() } label: {
                Text("去添加").font(.system(size: 12, weight: .medium)).foregroundStyle(theme.accent)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(SLTheme.background)
    }

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(visibleTabs) { tab in
                    let selected = tab.id == config.selectedTabID
                    Button { selectTab(tab) } label: {
                        Text(tab.title.isEmpty ? "未命名" : tab.title)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(selected ? theme.accent : SLTheme.card, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                NavigationLink { SLResourceSettingsView() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .frame(width: 30, height: 30)
                        .background(SLTheme.card, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("添加分类")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(SLTheme.background)
    }

    private func selectTab(_ tab: SLResourceTab) {
        guard tab.id != config.selectedTabID else { return }
        // 先递增代次再改配置，封堵旧任务取消回调与新配置之间的竞态窗口
        loadGeneration += 1
        items = []
        coverImages = [:]
        page = 1
        hasMore = false
        errorMessage = nil
        resources.select(tab: tab)
        // revision 变化使 .task(id:) 触发唯一一次新 Tab 加载
    }

    // MARK: - 底部加载状态

    @ViewBuilder
    private var loadMoreFooter: some View {
        if loadingMore {
            HStack(spacing: 8) {
                ProgressView()
                Text("加载更多…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 12)
        } else if hasMore {
            Button { Task { await load(reset: false) } } label: {
                Text("加载更多")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.accent)
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        } else if !items.isEmpty && searchText.isEmpty {
            Text("已加载全部 · 共 \(items.count) 个")
                .font(.system(size: 11)).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity).padding(.vertical, 10)
        }
    }

    private func errorCard(_ message: String) -> some View {
        SLCard(padding: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Label("加载失败", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SLTheme.danger)
                Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
                Button { Task { await load(reset: true) } } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                        Text("重试")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.accent)
                }
            }
        }
    }

    // MARK: - 卡片

    @ViewBuilder
    private func resourceCard(_ item: SLResourceItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                if let image = cover(for: item) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    LinearGradient(
                        colors: [theme.accent.opacity(0.30), theme.accent.opacity(0.08)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                    .overlay {
                        Image(systemName: "apps.iphone")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(theme.accent.opacity(0.55))
                    }
                }

                LinearGradient(colors: [.black.opacity(0.40), .clear],
                               startPoint: .top, endPoint: .bottom)

                if config.cardFields.showNotice && !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(8)
                }
            }
            .frame(height: 118)
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 18,
                                              topTrailingRadius: 18,
                                              style: .continuous))

            VStack(alignment: .leading, spacing: 7) {
                Text(item.title.isEmpty ? "未命名" : item.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .topLeading)

                HStack(spacing: 10) {
                    if config.cardFields.showViews {
                        statChip(systemImage: "eye", value: item.views)
                    }
                    if config.cardFields.showDownloads {
                        statChip(systemImage: "arrow.down.to.line", value: item.downloads)
                    }
                    Spacer(minLength: 0)
                    if config.cardFields.showTime && !item.updatedAt.isEmpty {
                        Text(item.updatedAt)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
        .shadow(color: theme.isDark ? Color.black.opacity(0.28) : Color.black.opacity(0.06),
                radius: 8, x: 0, y: 4)
        .task {
            let key = coverKey(item)
            guard coverImages[key] == nil, SLResourceCoverCache.cached(key: key) == nil,
                  let url = SLResourceService.mediaURL(item.cover, config: config, tab: currentTab) else { return }
            let img = await SLResourceCoverCache.load(key: key, from: url)
            if let img { coverImages[key] = img }
        }
    }

    private func statChip(systemImage: String, value: Int) -> some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage)
            Text(value >= 10000 ? String(format: "%.1f万", Double(value) / 10000.0) : "\(value)")
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
    }

    // MARK: - 加载

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private func load(reset: Bool) async {
        let gen: Int
        if reset {
            loadGeneration += 1
            gen = loadGeneration
            loading = true
            errorMessage = nil
        } else {
            guard !loading, !loadingMore, hasMore else { return }
            gen = loadGeneration
            loadingMore = true
        }
        defer {
            if gen == loadGeneration {
                loading = false
                loadingMore = false
            }
        }

        let target = reset ? 1 : page + 1
        do {
            let result = try await SLResourceService.shared.loadList(page: target,
                                                                     config: config, tab: currentTab)
            guard gen == loadGeneration else { return }
            errorMessage = nil
            if reset {
                items = result.items
                let validKeys = Set(result.items.map(coverKey))
                coverImages = coverImages.filter { validKeys.contains($0.key) }
            } else {
                var seen = Set(items.map(\.id))
                items += result.items.filter { seen.insert($0.id).inserted }
            }
            page = result.currentPage
            hasMore = result.hasMore
        } catch {
            guard gen == loadGeneration else { return }
            // 切 Tab / 刷新导致的任务取消不是接口错误，不显示红色失败卡
            guard !Self.isCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func loadMoreIfNeeded(current item: SLResourceItem) async {
        guard !loading, !loadingMore, hasMore,
              filtered.last?.id == item.id else { return }
        await load(reset: false)
    }
}
