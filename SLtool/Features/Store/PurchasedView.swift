import SwiftUI

/// 已购项目：用下载账号同步 Apple 购买历史（含已下架 App），点击进详情下载 IPA。
/// 同步走 SLStorePurchaseService（Commerce Purchase History），与签名账号完全隔离。
struct PurchasedView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var accountStore = StoreAccountStore.shared

    @State private var items: [SLStorePurchaseService.PurchasedApp] = []
    @State private var loading = false
    @State private var message: String?
    @State private var searchText = ""
    @State private var showLogin = false

    private var filtered: [SLStorePurchaseService.PurchasedApp] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return items }
        return items.filter {
            $0.name.lowercased().contains(query) || $0.id.contains(query) ||
            $0.bundleID.lowercased().contains(query)
        }
    }

    var body: some View {
        Group {
            if accountStore.isSignedIn {
                List {
                    Section {
                        Button { Task { await load(force: true) } } label: {
                            HStack {
                                Label(loading ? "同步中…" : "同步已购项目", systemImage: "arrow.triangle.2.circlepath")
                                Spacer()
                                if loading { ProgressView() }
                            }
                        }
                        .buttonStyle(.plain).tint(SLTheme.accent)
                        .disabled(loading)

                        if items.isEmpty {
                            Button {
                                Task { await load(force: false) }
                            } label: {
                                Label("读取本地缓存", systemImage: "internaldrive")
                            }
                            .buttonStyle(.plain).tint(SLTheme.accent)
                        }
                    } footer: {
                        Text("当前下载账号：\(accountStore.active?.displayName ?? "未登录")。只列出这个账号购买过的 App（含已下架），同步结果按账号隔离存在本机。")
                            .font(.system(size: 11))
                    }

                    if !items.isEmpty {
                        Section {
                            TextField("筛选名称 / App ID / Bundle ID", text: $searchText)
                                .font(.system(size: 13))
                        }
                        Section("已购 \(filtered.count)") {
                            ForEach(filtered) { app in
                                NavigationLink {
                                    StoreAppDetailView(app: app.storeApp).environmentObject(model)
                                } label: {
                                    purchasedRow(app)
                                }
                            }
                        }
                    } else if !loading {
                        Section {
                            VStack(spacing: 8) {
                                Image(systemName: "bag").font(.system(size: 30)).foregroundStyle(SLTheme.tertiary)
                                Text(message ?? "点上方「同步已购项目」开始拉取")
                                    .font(.system(size: 12)).foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                        }
                    }
                }
                .refreshable { await load(force: true) }
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "bag").font(.system(size: 40)).foregroundStyle(SLTheme.tertiary)
                    Text("需要登录下载账号").font(.system(size: 15, weight: .semibold))
                    Text("已购项目属于商店账号数据，请先登录下载账号。此账号与签名/续签账号互不干扰。")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button { showLogin = true } label: {
                        Label("登录下载账号", systemImage: "person.crop.circle.badge.plus")
                    }
                    .buttonStyle(.borderedProminent).controlSize(.small).tint(SLTheme.accent)
                }
                .padding(40)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("已购项目")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showLogin) {
            StoreSignInView().environmentObject(model)
        }
        // 切换下载账号后立即换成本账号的缓存；不再把上一个账号的已购留在列表里。
        .task(id: accountStore.activeID) {
            searchText = ""
            message = nil
            if let account = accountStore.active {
                items = SLStorePurchaseService.shared.cachedApps(account: account)
                if items.isEmpty { await load(force: true) }
            } else {
                items = []
            }
        }
    }

    @ViewBuilder
    private func purchasedRow(_ app: SLStorePurchaseService.PurchasedApp) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11).fill(SLTheme.accent.opacity(0.10))
                Image(systemName: "app.fill").foregroundStyle(SLTheme.accent.opacity(0.6))
            }
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                HStack(spacing: 6) {
                    Text("ID \(app.id)").font(.system(size: 10.5, design: .monospaced))
                    if !app.version.isEmpty { Text("· v\(app.version)") }
                }
                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                .lineLimit(1)
                if let date = app.purchaseDate {
                    Text("购于 \(Self.dateFormatter.string(from: date))")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 2)
            Image(systemName: "arrow.down.circle").foregroundStyle(SLTheme.accent.opacity(0.7))
        }
        .padding(.vertical, 3)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        return f
    }()

    private func load(force: Bool) async {
        guard !loading else { return }
        guard let account = accountStore.active, account.hasValidSession else {
            message = "请先登录下载账号"
            return
        }
        let targetID = account.id
        loading = true
        message = nil
        defer { loading = false }
        do {
            let result = try await SLStorePurchaseService.shared.sync(account: account)
            // 同步期间用户可能切了账号，旧结果不能覆盖当前账号列表。
            guard accountStore.active?.id == targetID else { return }
            items = result
            model.banner = "已同步 \(result.count) 个已购项目"
        } catch is CancellationError {
            guard accountStore.active?.id == targetID else { return }
            message = "同步已取消"
        } catch {
            guard accountStore.active?.id == targetID else { return }
            let cached = SLStorePurchaseService.shared.cachedApps(account: account)
            if cached.isEmpty {
                message = error.localizedDescription
            } else {
                items = cached
                message = "同步失败，已显示本地缓存：\(error.localizedDescription)"
            }
        }
    }
}
