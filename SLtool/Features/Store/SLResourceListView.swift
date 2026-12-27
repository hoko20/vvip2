import SwiftUI

/// APP 资源列表页：分类 Tab 对应独立 SLResourceSpec，搜索走 .searchable。
/// 布局用手工两列 HStack 分行（不依赖 LazyVGrid 的列宽猜测），封面图放在 overlay 中，
/// 图片原始像素尺寸不参与列宽计算，彻底避免卡片横向漂移/裁切。
/// 所有加载入口统一走 startLoad（串行取消 + generation 校验），避免切 Tab / 开关 Tab 栏 / 下拉刷新时竞态。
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
    @State private var lastStartedRevision = -1
    @State private var loadedSpecID = ""
    @State private var loadTask: Task<Void, Never>?

    private var currentSpec: SLResourceSpec { resources.currentSpec ?? SLResourceSpec() }
    private var visibleSpecs: [SLResourceSpec] { resources.visibleSpecs }
    private var displayFields: SLCardFields { currentSpec.display }

    private func coverKey(_ item: SLResourceItem) -> String {
        "\(currentSpec.id)|\(item.id)"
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

    /// 两列手工分行：每行最多两个卡片，宽度由 HStack 等分，绝不受图片理想宽度影响。
    private var cardRows: [[SLResourceItem]] {
        guard !filtered.isEmpty else { return [] }
        return stride(from: 0, to: filtered.count, by: 2).map { i in
            Array(filtered[i..<min(i + 2, filtered.count)])
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if resources.showTabs {
                if visibleSpecs.isEmpty {
                    noTabHint
                } else {
                    tabBar
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let errorMessage, items.isEmpty {
                        errorCard(errorMessage)
                    } else if let errorMessage {
                        inlineError(errorMessage)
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
                                .foregroundStyle(Color.primary.opacity(0.35))
                            Text("没有匹配的结果").font(.system(size: 13)).foregroundStyle(.secondary)
                            Text("试试其它关键词").font(.system(size: 11)).foregroundStyle(Color.primary.opacity(0.35))
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 56)
                    } else if filtered.isEmpty && !loading {
                        VStack(spacing: 10) {
                            Image(systemName: "tray")
                                .font(.system(size: 28, weight: .light))
                                .foregroundStyle(Color.primary.opacity(0.35))
                            Text("暂无内容").font(.system(size: 13)).foregroundStyle(.secondary)
                            Button { startLoad(reset: true) } label: {
                                Label("重新加载", systemImage: "arrow.clockwise")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(theme.accent)
                            }
                            .buttonStyle(.plain)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 56)
                    } else {
                        ForEach(Array(cardRows.enumerated()), id: \.offset) { _, row in
                            HStack(alignment: .top, spacing: 12) {
                                ForEach(row) { item in
                                    NavigationLink {
                                        SLResourceDetailView(item: item, spec: currentSpec)
                                    } label: {
                                        resourceCard(item)
                                    }
                                    .buttonStyle(.plain)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .task { await loadMoreIfNeeded(current: item) }
                                }
                                if row.count == 1 {
                                    Color.clear.frame(maxWidth: .infinity)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        loadMoreFooter
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
        }
        .slPageBackground()
        .navigationTitle("APP资源")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索标题 / 标记")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { startLoad(reset: true) } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新列表")
                NavigationLink { SLResourceSettingsView() } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("资源设置")
            }
        }
        .task(id: resources.revision) {
            guard lastStartedRevision != resources.revision else { return }
            lastStartedRevision = resources.revision
            let clear = loadedSpecID != currentSpec.id
            startLoad(reset: true, clear: clear)
        }
        .refreshable {
            await startLoad(reset: true).value
        }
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
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(SLTheme.background)
    }

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(visibleSpecs) { spec in
                    let selected = spec.id == resources.selectedSpecID
                    Button { selectSpec(spec) } label: {
                        Text(spec.name.isEmpty ? "未命名" : spec.name)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .lineLimit(1)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(selected ? theme.accent : SLTheme.card, in: Capsule())
                            .overlay(
                                Capsule().stroke(Color.primary.opacity(selected ? 0 : 0.08), lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                }
                NavigationLink { SLResourceSettingsView() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .frame(width: 30, height: 30)
                        .background(SLTheme.card, in: Capsule())
                        .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("添加分类")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // 显式高度，避免横向 ScrollView 在 VStack 中高度塌陷导致 Tab 栏空白不可见
        .frame(height: 50)
        .background(SLTheme.background)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 0.5)
        }
    }

    private func selectSpec(_ spec: SLResourceSpec) {
        guard spec.enabled, spec.id != resources.selectedSpecID else { return }
        resources.select(spec: spec)
        lastStartedRevision = resources.revision
        startLoad(reset: true, clear: true)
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
            Button { startLoad(reset: false) } label: {
                Text("加载更多")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.accent)
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        } else if !items.isEmpty && searchText.isEmpty {
            Text("已加载全部 · 共 \(items.count) 个")
                .font(.system(size: 11)).foregroundStyle(Color.primary.opacity(0.35))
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
                Button { startLoad(reset: true) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                        Text("重试")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity)
    }

    private func inlineError(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(SLTheme.danger)
            Text(message).font(.system(size: 11)).foregroundStyle(SLTheme.danger).lineLimit(1)
            Spacer(minLength: 0)
            Button { startLoad(reset: true) } label: {
                Text("重试").font(.system(size: 11, weight: .medium)).foregroundStyle(theme.accent)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(SLTheme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 卡片

    @ViewBuilder
    private func resourceCard(_ item: SLResourceItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            coverArea(item)

            VStack(alignment: .leading, spacing: 7) {
                Text(item.title.isEmpty ? "未命名" : item.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .topLeading)

                HStack(spacing: 10) {
                    if displayFields.showViews {
                        statChip(systemImage: "eye", value: item.views)
                    }
                    if displayFields.showDownloads {
                        statChip(systemImage: "arrow.down.to.line", value: item.downloads)
                    }
                    Spacer(minLength: 0)
                    if displayFields.showTime && !item.updatedAt.isEmpty {
                        Text(item.updatedAt)
                            .font(.system(size: 9.5))
                            .foregroundStyle(Color.primary.opacity(0.35))
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
                  let url = SLResourceService.mediaURL(item.cover, spec: currentSpec) else { return }
            let img = await SLResourceCoverCache.load(key: key, from: url)
            guard let img else { return }
            if coverImages.count > 40 {
                let valid = Set(items.prefix(60).map(coverKey))
                coverImages = coverImages.filter { valid.contains($0.key) }
            }
            coverImages[key] = img
        }
    }

    /// 封面基准是 Rectangle（理想宽度 0），图片只作为 overlay 绘制，
    /// 因此 UIImage 的原始像素宽度不会参与父级列宽计算。
    private func coverArea(_ item: SLResourceItem) -> some View {
        Rectangle()
            .fill(
                LinearGradient(colors: [theme.accent.opacity(0.30), theme.accent.opacity(0.08)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if let image = cover(for: item) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                } else {
                    Image(systemName: "apps.iphone")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(theme.accent.opacity(0.55))
                }
            }
            .overlay(alignment: .topLeading) {
                LinearGradient(colors: [.black.opacity(0.32), .clear],
                               startPoint: .top, endPoint: .bottom)
            }
            .overlay(alignment: .topLeading) {
                if displayFields.showNotice && !item.subtitle.isEmpty {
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
            .clipped()
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 18,
                                              topTrailingRadius: 18,
                                              style: .continuous))
    }

    private func statChip(systemImage: String, value: Int) -> some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage)
            Text(value >= 10000 ? String(format: "%.1f万", Double(value) / 10000.0) : "\(value)")
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
    }

    // MARK: - 加载调度

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    /// 所有加载入口统一入口：先取消上一次任务，再按 generation 启动单次请求。
    @discardableResult
    private func startLoad(reset: Bool, clear: Bool = false) -> Task<Void, Never> {
        if !reset {
            guard !loading, !loadingMore, hasMore else { return Task {} }
        }
        loadTask?.cancel()
        loadGeneration += 1
        let gen = loadGeneration
        let spec = currentSpec
        let specID = spec.id

        if reset {
            loading = true
            loadingMore = false
            errorMessage = nil
            if clear {
                items = []
                coverImages = [:]
            }
            page = 1
            hasMore = false
        } else {
            loadingMore = true
        }

        let task = Task {
            await performLoad(reset: reset, gen: gen, spec: spec, specID: specID)
        }
        loadTask = task
        return task
    }

    private func performLoad(reset: Bool, gen: Int, spec: SLResourceSpec, specID: String) async {
        let target = reset ? 1 : page + 1
        do {
            let result = try await SLResourceService.shared.loadList(page: target, spec: spec)
            guard gen == loadGeneration, specID == currentSpec.id else { return }
            errorMessage = nil
            if reset {
                items = result.items
                let validKeys = Set(result.items.map(coverKey))
                coverImages = coverImages.filter { validKeys.contains($0.key) }
            } else {
                var seen = Set(items.map(\.id))
                items += result.items.filter { seen.insert($0.id).inserted }
            }
            page = target
            hasMore = result.hasMore
            loadedSpecID = specID
        } catch {
            guard gen == loadGeneration, specID == currentSpec.id else { return }
            guard !Self.isCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
        if gen == loadGeneration {
            loading = false
            loadingMore = false
        }
    }

    private func loadMoreIfNeeded(current item: SLResourceItem) async {
        guard !loading, !loadingMore, hasMore,
              filtered.last?.id == item.id else { return }
        startLoad(reset: false)
    }
}
