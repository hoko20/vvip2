import SwiftUI

/// APP 资源详情页：大封面 + 链接清单（可打开或复制）+ 说明 + 图片/文件。
/// 详情模板留空或请求失败时降级为列表项信息，不整页报错。
struct SLResourceDetailView: View {
    @EnvironmentObject private var theme: AppTheme
    @ObservedObject private var resources = SLResourceStore.shared

    let item: SLResourceItem

    @State private var detail: SLResourceDetail?
    @State private var cover: UIImage?
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var toast: String?

    private var config: SLResourceConfig { resources.config }
    private var currentTab: SLResourceTab? {
        config.tabs.first { $0.id == config.selectedTabID }
    }
    private var coverKey: String { "\(item.sourceKey)|\(item.id)" }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                hero
                if loading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("加载详情…").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 28)
                } else if let errorMessage {
                    SLCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("详情加载失败", systemImage: "exclamationmark.triangle")
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(SLTheme.danger)
                            Text(errorMessage).font(.system(size: 11)).foregroundStyle(.secondary)
                            Button("重试") { Task { await load() } }
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(theme.accent)
                        }
                    }
                }
                if let detail {
                    statsCard(detail)
                    if !detail.links.isEmpty { linksSection(detail) }
                    if !detail.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        contentCard(detail.content)
                    }
                    if !detail.images.isEmpty { imagesSection(detail) }
                    if !detail.files.isEmpty { filesSection(detail) }
                }
            }
            .padding(16)
        }
        .slPageBackground()
        .navigationTitle("详情")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: item.id) { await load() }
        .overlay(alignment: .top) {
            if let toast {
                SLToast(text: toast)
                    .padding(.horizontal, 16).padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task {
                        guard (try? await Task.sleep(nanoseconds: 1_600_000_000)) != nil else { return }
                        withAnimation { self.toast = nil }
                    }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toast)
    }

    // MARK: - 顶部

    private var hero: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottomLeading) {
                if let image = cover ?? SLResourceCoverCache.cached(key: coverKey) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Rectangle().fill(theme.accentSoft)
                        .overlay(Image(systemName: "apps.iphone").font(.system(size: 44)).foregroundStyle(theme.accent.opacity(0.5)))
                }
                if config.cardFields.showNotice && !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .padding(12)
                }
            }
            .frame(height: 190)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

            HStack(alignment: .firstTextBaseline) {
                Text(item.title.isEmpty ? "未命名" : item.title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Color.primary)
                if config.cardFields.showMark && !item.mark.isEmpty {
                    SLBadge(text: item.mark, color: theme.accent)
                }
            }
            if !item.updatedAt.isEmpty {
                Text("更新于 \(item.updatedAt)")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
    }

    private func statsCard(_ d: SLResourceDetail) -> some View {
        HStack(spacing: 0) {
            stat(value: "\(d.views)", label: "浏览", icon: "eye")
            Divider().frame(height: 30)
            stat(value: "\(d.downloads)", label: "下载", icon: "arrow.down.to.line")
            Divider().frame(height: 30)
            stat(value: "\(d.links.count)", label: "链接", icon: "square.stack")
        }
        .padding(.vertical, 12)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func stat(value: String, label: String, icon: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 14)).foregroundStyle(theme.accent)
            Text(value).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.primary)
            Text(label).font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 链接

    private func linksSection(_ d: SLResourceDetail) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "版本与链接")
            ForEach(d.links) { link in
                linkRow(link)
            }
        }
    }

    private func linkRow(_ link: SLResourceLink) -> some View {
        let linkURL = Self.openableURL(link.value)
        return SLCard(padding: 13) {
            VStack(alignment: .leading, spacing: 8) {
                Text(link.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "链接" : link.key)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.primary)
                Text(link.value.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)

                HStack(spacing: 10) {
                    Button {
                        UIPasteboard.general.string = link.value.trimmingCharacters(in: .whitespacesAndNewlines)
                        showToast("已复制")
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(theme.accent)

                    if let linkURL {
                        Button {
                            UIApplication.shared.open(linkURL)
                        } label: {
                            Label("打开链接", systemImage: "safari")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(theme.accent)
                    }
                }
            }
        }
    }

    /// 接口里的 value 可能是无协议域名或纯文字说明，只在看起来像网址时才给「打开链接」。
    private static func openableURL(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" "), text.contains(".") else { return nil }
        let withScheme = text.contains("://") ? text : "https://" + text
        guard let encoded = withScheme.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
              let url = URL(string: encoded), url.scheme?.hasPrefix("http") == true else { return nil }
        return url
    }

    // MARK: - 其它区块

    private func contentCard(_ content: String) -> some View {
        SLCard {
            VStack(alignment: .leading, spacing: 6) {
                SLSectionTitle(text: "说明")
                Text(content)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.primary)
                    .textSelection(.enabled)
            }
        }
    }

    private func imagesSection(_ d: SLResourceDetail) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "截图")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(d.images, id: \.self) { path in
                        if let url = SLResourceService.mediaURL(path, config: config, tab: currentTab) {
                            AsyncImage(url: url) { phase in
                                if case .success(let img) = phase {
                                    img.resizable().scaledToFill()
                                } else {
                                    Rectangle().fill(theme.accentSoft)
                                        .overlay(ProgressView())
                                }
                            }
                            .frame(width: 130, height: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    private func filesSection(_ d: SLResourceDetail) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "文件")
            ForEach(d.files, id: \.self) { path in
                SLCard(padding: 12) {
                    HStack {
                        Image(systemName: "doc").foregroundStyle(theme.accent)
                        Text(path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        Spacer()
                        Button {
                            UIPasteboard.general.string = SLResourceService.mediaURL(path, config: config, tab: currentTab)?.absoluteString ?? path
                            showToast("已复制地址")
                        } label: {
                            Image(systemName: "doc.on.doc").foregroundStyle(theme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - 加载与提示

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private func load() async {
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            let loaded = try await SLResourceService.shared.loadDetail(item: item, config: config, tab: currentTab)
            detail = loaded
            if let url = SLResourceService.mediaURL(loaded.cover, config: config, tab: currentTab) {
                cover = await SLResourceCoverCache.load(key: coverKey, from: url)
            }
        } catch {
            guard !Self.isCancellation(error) else { return }
            // 详情失败时仍显示列表已有的标题/封面/统计，不整页空白
            detail = SLResourceParser.mapDetail([:], fallback: item,
                                                aliases: SLResourceParser.mergedAliases(
                                                    SLResourceService.resolve(config: config, tab: currentTab).fieldMap))
            errorMessage = error.localizedDescription
            if cover == nil, let url = SLResourceService.mediaURL(item.cover, config: config, tab: currentTab) {
                cover = await SLResourceCoverCache.load(key: coverKey, from: url)
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toast = text }
    }
}
