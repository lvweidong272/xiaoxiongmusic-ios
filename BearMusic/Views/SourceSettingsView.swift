import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SourceSettingsView: View {
    @EnvironmentObject private var store: MusicStore
    @State private var showingFiles = false
    @State private var showingPaste = false
    @State private var pastedReview: SourceImport?
    @State private var initialized = false
    @State private var address = ""
    @State private var endpoint = ""
    @State private var pending: SourceImport?
    @State private var reviewVisible = false
    @State private var confirm: DestructiveAction?
    @State private var activity: Activity?
    @State private var work: Task<Void, Never>?
    @State private var usage: Double?
    @State private var diagnostics: [String: String] = [:]
    @FocusState private var addressFocused: Bool

    private enum DestructiveAction: Equatable { case clear, remove(UUID) }
    private enum Activity: String {
        case reading = "正在读取文件"
        case fetching = "正在下载配置"
        case installing = "正在验证音源"
        case testing = "正在测试线路"
        case updating = "正在检查更新"
        case probing = "正在逐路检查脚本与音频"
        case clearing = "正在清理缓存"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 25) {
                playbackSection
                scriptsSection
                importSection
                overview
                lineSection
                endpointSection
                cacheSection
            }
            .padding(.horizontal, MusicStyle.gutter)
            .padding(.vertical, 16)
            .disabled(activity != nil)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.settingsBase.ignoresSafeArea())
        .safeAreaInset(edge: .top, spacing: 0) {
            if let activity {
                HStack(spacing: 13) {
                    ProgressView().controlSize(.small)
                    Text(activity.rawValue).font(.subheadline)
                    Spacer()
                    Button("取消", action: cancel)
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 48)
                .background(Color.raised)
            }
        }
        .navigationTitle("音源与播放")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.javaScript, .json, .plainText, .sourceCode, .item]) { result in
            switch result {
            case .success(let url):
                readFile(url)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { store.message = "无法打开所选文件，请重新选择。" }
            }
        }
        .sheet(isPresented: $showingPaste, onDismiss: {
            // Wait for the editor to finish dismissing before presenting the review.
            if let pastedReview {
                pending = pastedReview
                self.pastedReview = nil
            }
        }) {
            ScriptEditor { code in
                let review = try store.lx.preview(code, from: nil)
                pastedReview = SourceImport(reviews: [review], subscription: nil, failed: [])
            }
        }
        .sheet(item: $pending, onDismiss: {
            reviewVisible = false
            store.sourceFiles.finish()
        }) { item in
            NavigationStack {
                SourceImportReview(item: item) {
                    guard pending?.id == item.id else { return }
                    pending = nil
                    install(item)
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { pending = nil }
                    }
                }
            }
            .preferredColorScheme(.dark)
            .onAppear { reviewVisible = true }
        }
        .onChange(of: readySourceFile, initial: true) { _, url in
            guard let url, store.sourceFiles.begin(url) else { return }
            readFile(url)
        }
        .alert("音源与播放", isPresented: Binding(
            get: { store.message != nil && pending == nil && !reviewVisible && activity != .reading },
            set: { if !$0 { store.message = nil } }
        )) {
            Button("好") { store.message = nil }
        } message: {
            Text(store.message ?? "")
        }
        .confirmationDialog(
            confirm == .clear ? "清空音频缓存？" : "移除当前 LX 脚本？",
            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
            titleVisibility: .visible,
            presenting: confirm
        ) { action in
            Button(action == .clear ? "清空缓存" : "移除脚本", role: .destructive) {
                switch action {
                case .clear:
                    run(.clearing) {
                        await store.clearAudioCache()
                        usage = await AudioCache.shared.sizeMB()
                    }
                case .remove(let id):
                    editScript { try store.lx.edit(id, remove: true) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(action == .clear ? "仅清理临时缓存，已下载的歌曲、本地音乐和歌词会保留。" : "线路配置会保留。依赖该脚本的歌曲可能无法再次播放。")
        }
        .preferredColorScheme(.dark)
        .tint(.paper)
        .task {
            if !initialized {
                endpoint = store.settings.audioEndpoint ?? ""
                initialized = true
            }
            guard usage == nil else { return }
            usage = await AudioCache.shared.sizeMB()
        }
        .onDisappear {
            if store.path.last != .sources && activity != .installing { cancel() }
        }
    }

    private var readySourceFile: URL? {
        guard store.path.last == .sources, !showingFiles, !showingPaste, pastedReview == nil,
              pending == nil, !reviewVisible, confirm == nil, activity == nil, store.message == nil else { return nil }
        return store.pendingSourceFile
    }

    private func readFile(_ url: URL) {
        addressFocused = false
        run(.reading) {
            do {
                let text = try await SourceImport.read(url)
                try await review(text, from: nil)
            } catch {
                if !Task.isCancelled { store.sourceFiles.finish() }
                throw error
            }
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("目录订阅")
            card {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(store.settings.title).lineLimit(1)
                        Text("版本 \(store.settings.version) · 已启用 \(store.settings.active.count) 条线路")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(store.settings.subscription == nil ? "检查更新" : "刷新订阅") {
                        run(.updating) {
                            let summary = try await store.checkUpdates()
                            try Task.checkCancellation()
                            store.message = summary
                        }
                    }.font(.subheadline)
                }.frame(minHeight: 52)
                if let subscription = store.settings.subscription, let host = URL(string: subscription)?.host {
                    note(host)
                }
            }
        }
    }

    private var scriptsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("音源与脚本")
            SourceScriptList(lx: store.lx, edit: { id, enabled, move in
                editScript { try store.lx.edit(id, enabled: enabled, move: move) }
            }, remove: { confirm = .remove($0) }, check: checkScripts, synchronize: { link in
                address = link
                download()
            }, probe: probeScripts, diagnostics: diagnostics)
            note("按从上到下的顺序尝试已开启的脚本。实测使用「晴天」检查各平台的取音和音频开头。")
        }
    }

    private func editScript(_ operation: () throws -> Void) {
        do {
            try operation()
            diagnostics = [:]
            store.sourceChanged()
        } catch { store.message = "脚本设置保存失败，请检查设备空间。" }
    }

    private func probeScripts() {
        diagnostics = [:]
        run(.probing) {
            let active = Set(store.settings.active.map(\.id))
            for key in ["kw", "kg", "wy", "tx", "qs"] {
                try Task.checkCancellation()
                guard active.contains(key) else { diagnostics[key] = "线路未开启"; continue }
                diagnostics[key] = "检查中…"
                let result = try await store.lx.diagnose(key)
                try Task.checkCancellation()
                diagnostics[key] = result
            }
        }
    }

    private func checkScripts() {
        run(.updating) {
            let links = store.lx.scripts.compactMap(\.sourceURL)
            let batch = try await store.lx.reviews(for: links)
            try Task.checkCancellation()
            let changes = batch.items.filter(\.changed)
            guard !changes.isEmpty else {
                store.message = batch.failed.isEmpty ? "所有链接脚本均已是最新版本。" : "部分链接检查失败。其余脚本没有更新。"
                return
            }
            pending = SourceImport(reviews: changes, subscription: nil, failed: batch.failed)
        }
    }

    private var importSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("音源链接")
            note("粘贴 HTTPS 链接，可预览 LX 脚本、脚本合集或 music.json 目录。")
            HStack(spacing: 10) {
                TextField("https://…", text: $address)
                    .focused($addressFocused)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.go)
                    .onSubmit(download)
                    .padding(12)
                    .charcoalCard(radius: 10)
                Button("预览", action: download)
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(Color.black)
                    .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            note("请勿粘贴密码或登录凭据。脚本仅在确认信任后运行。")
            Button {
                addressFocused = false
                showingFiles = true
            } label: {
                Label("从文件导入 JSON 或 JS", systemImage: "folder")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(minHeight: 44)
            }
            .buttonStyle(PlayerPressStyle(haptic: true, pressedScale: 0.97))
            Button {
                addressFocused = false
                showingPaste = true
            } label: {
                Label("粘贴 JS 脚本代码", systemImage: "doc.on.clipboard")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(minHeight: 44)
            }
            .buttonStyle(PlayerPressStyle(haptic: true, pressedScale: 0.97))
            note("支持 Windows 版线路配置。文件不超过 1 MB，配置更新不会自动安装或运行新脚本。")
        }
    }

    private var endpointSection: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 12) {
                note("仅在你有权使用独立取音服务时填写。服务会接收所选线路、歌曲 ID 和请求音质。普通线路配置和 LX 脚本无需填写。")
                TextField("https://…/music/resolve-url", text: $endpoint)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(12)
                    .background(Color.black, in: RoundedRectangle(cornerRadius: 10))
                HStack {
                    Button("保存接口") {
                        let value = endpoint
                        run(.installing) {
                            let link = try AudioEndpoint.endpoint(value)
                            let approved = try await LXTransport.live.checkedURL(link.absoluteString)
                            try Task.checkCancellation()
                            var settings = store.settings
                            settings.audioEndpoint = approved.absoluteString
                            store.configure(settings)
                            if store.message == nil { store.message = "已保存接口，播放歌曲时会检查服务响应。" }
                        }
                    }.buttonStyle(.borderedProminent).foregroundStyle(Color.black)
                        .disabled(endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Spacer()
                    if store.settings.audioEndpoint != nil {
                        Button("移除接口", role: .destructive) {
                            var settings = store.settings
                            settings.audioEndpoint = nil
                            store.configure(settings)
                            endpoint = ""
                        }.buttonStyle(.borderless)
                    }
                }
                note("只接受完整 HTTPS 接口地址。客户端不发送账号、登录票据或设备签名。需要专有客户端认证的服务无法直接使用。")
            }.padding(.top, 8)
        } label: {
            Label("Windows 兼容取音接口", systemImage: "network")
                .font(.subheadline.weight(.semibold))
            Spacer()
            Text(store.settings.audioEndpoint == nil ? "可选" : "已设置")
                .foregroundStyle(.secondary).font(.caption)
        }.padding(16).charcoalCard()
    }

    private var lineSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                heading("搜索线路")
                Spacer()
                Button {
                    run(.testing) { await store.checkLines() }
                } label: {
                    Label("测试线路", systemImage: "speedometer")
                }
                .font(.subheadline.weight(.medium))
                .disabled(store.settings.active.isEmpty)
            }
            card {
                ForEach(availableLines) { line in
                    SourceLineRow(line: line, lx: store.lx, hasEndpoint: store.settings.endpointSources.contains(line.id),
                                  status: store.lineStatus[line.id],
                                  enabled: lineBinding(line))
                }
            }
            if store.settings.active.isEmpty {
                note("已关闭所有线路。开启至少一条线路后才能在线搜索。")
            } else {
                note("测试的是目录搜索。没有直接音频的线路会尝试匹配其他已开启线路的同一录音。完整播放取决于提供方授权。")
            }
        }
    }

    private var playbackSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("播放设置")
            VStack(spacing: 0) {
                Toggle("显示音频波形", isOn: binding(\.showWaveform)).frame(minHeight: 52)
                Toggle("打开应用时自动播放", isOn: binding(\.autoplay)).frame(minHeight: 52)
                Toggle("智能预加载", isOn: binding(\.preload)).frame(minHeight: 52)
                Toggle("自动补全歌曲信息", isOn: binding(\.repair)).frame(minHeight: 52)
                HStack {
                    Text("默认音质")
                    Spacer()
                    Picker("默认音质", selection: binding(\.quality)) {
                        ForEach(SoundQuality.allCases) { option in
                            Text(qualityTitle(option)).tag(option)
                        }
                    }
                    .labelsHidden().tint(.paper).accessibilityLabel("默认音质")
                }.frame(minHeight: 52)
            }
            .font(.system(size: 16))
            .tint(.sodaMint)
            .padding(.horizontal, 16)
            .charcoalCard()
            note("自动音质会根据网络情况调整。开启资料补全后，会用歌名和歌手在线查找歌词与封面。")
        }
    }

    private var cacheSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            heading("临时缓存")
            card {
                HStack {
                    Text("缓存上限")
                    Spacer()
                    Picker("缓存上限", selection: binding(\.cacheMB)) {
                        ForEach([0, 128, 256, 512, 1024, 2048, 4096], id: \.self) { mb in
                            Text(mb == 0 ? "关闭" : mb < 1024 ? "\(mb) MB" : "\(mb / 1024) GB").tag(mb)
                        }
                    }
                    .labelsHidden()
                    .accessibilityLabel("缓存上限")
                }
                if let usage {
                    if store.settings.cacheMB > 0 {
                        ProgressView(value: min(usage / Double(store.settings.cacheMB), 1))
                            .tint(.muted)
                    }
                    HStack {
                        Text("已使用 \(usage, specifier: "%.1f") MB")
                            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        Button("清空缓存", role: .destructive) { confirm = .clear }
                            .font(.subheadline)
                            .disabled(usage <= 0)
                    }
                } else {
                    ProgressView("正在计算占用空间").controlSize(.small)
                }
            note("非计费网络下连续播放后自动暂存，可在「我的 → 临时缓存」查看。关闭后停止新增。iOS 可能回收缓存，清空不会删除已下载或导入的歌曲。")
            }
        }
    }

    private var availableLines: [SourceLine] {
        let configured = store.settings.lines
        let missing = SourceLine.defaults.filter { line in !configured.contains { $0.id == line.id } }
        return configured + missing.map { line in
            var item = line
            item.enabled = false
            return item
        }
    }

    private func lineBinding(_ line: SourceLine) -> Binding<Bool> {
        Binding {
            store.settings.lines.first { $0.id == line.id }?.enabled ?? false
        } set: { value in
            var config = store.settings
            if let index = config.lines.firstIndex(where: { $0.id == line.id }) {
                config.lines[index].enabled = value
            } else if value {
                var item = line
                item.enabled = true
                config.lines.append(item)
            }
            store.configure(config)
        }
    }

    private func binding<T>(_ key: WritableKeyPath<SourceConfig, T>) -> Binding<T> {
        Binding {
            store.settings[keyPath: key]
        } set: { value in
            var config = store.settings
            config[keyPath: key] = value
            store.configure(config)
        }
    }

    private func qualityTitle(_ value: SoundQuality) -> String {
        switch value {
        case .standard: return "标准 · 128k"
        case .exhigh: return "高品质 · 320k"
        case .lossless: return "无损 · FLAC"
        case .hires: return "Hi-Res · 24 bit"
        case .auto: return value.name
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 14)).foregroundStyle(Color.muted)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5, content: content)
            .font(.system(size: 16))
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .charcoalCard()
    }

    private func download() {
        let link = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else { return }
        addressFocused = false
        run(.fetching) {
            let text = try await store.lx.fetch(link)
            try await review(text, from: link)
            address = ""
        }
    }

    private func review(_ text: String, from link: String?) async throws {
        try Task.checkCancellation()
        guard text.utf8.count <= 1_048_576 else { throw SourceConfig.Issue.tooLarge }
        if let links = try LXManifest.links(text) {
            let batch = try await store.lx.reviews(for: links)
            try Task.checkCancellation()
            guard !batch.items.isEmpty else { throw SourceImport.Failure.unavailable }
            pending = SourceImport(reviews: batch.items, subscription: link, failed: batch.failed)
        } else if (try? JSONSerialization.jsonObject(with: Data(SourceConfig.body(text).json.utf8))) != nil {
            pending = try SourceImport(text: text, link: link, settings: store.settings)
        } else {
            let item = try store.lx.preview(text, from: link)
            pending = SourceImport(reviews: [item], subscription: nil, failed: [])
        }
    }

    private func install(_ item: SourceImport) {
        run(.installing) {
            switch item.kind {
            case .script:
                try await store.lx.install(item.reviews, subscription: item.link)
                diagnostics = [:]
                store.sourceChanged()
            case .config:
                try store.installConfig(item.text, from: item.link)
            }
            if store.message == nil { store.message = "已导入「\(item.name)」。" }
        }
    }

    private func run(_ operation: Activity, action: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        activity = operation
        work = Task { @MainActor in
            defer {
                if !Task.isCancelled {
                    activity = nil
                    work = nil
                }
            }
            do {
                try Task.checkCancellation()
                try await action()
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                // Networking and file errors can contain the full URL or path. Only surface controlled text.
                if error is LXError || error is SourceConfig.Issue || error is SourceImport.Failure || error is AudioEndpoint.Failure {
                    store.message = error.localizedDescription
                } else {
                    store.message = operation == .reading ? "无法读取文件，请确认文件已下载并可访问。" : "操作失败，请检查网络连接或稍后重试。"
                }
            }
        }
    }

    private func cancel() {
        work?.cancel()
        if activity == .reading { store.sourceFiles.finish() }
        diagnostics = diagnostics.filter { $0.value != "检查中…" }
        work = nil
        activity = nil
    }
}

private struct SourceScriptList: View {
    @ObservedObject var lx: LXSource
    let edit: (UUID, Bool?, Int) -> Void
    let remove: (UUID) -> Void
    let check: () -> Void
    let synchronize: (String) -> Void
    let probe: () -> Void
    let diagnostics: [String: String]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if lx.scripts.isEmpty {
                Text("尚未安装 LX 脚本").foregroundStyle(.secondary).frame(minHeight: 52)
            }
            ForEach(lx.scripts) { item in
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(get: { item.enabled }, set: { edit(item.id, $0, 0) })) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.name).lineLimit(1)
                            Text(item.version + " · " + item.definition.sources.keys.sorted().joined(separator: " / "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }.tint(.sodaMint)
                    Menu {
                        Button("提高优先级", systemImage: "arrow.up") { edit(item.id, nil, -1) }
                            .disabled(item.id == lx.scripts.first?.id)
                        Button("降低优先级", systemImage: "arrow.down") { edit(item.id, nil, 1) }
                            .disabled(item.id == lx.scripts.last?.id)
                        Button("移除脚本", systemImage: "trash", role: .destructive) { remove(item.id) }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 40, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel("管理\(item.name)")
                }.frame(minHeight: 56)
            }
            if let link = lx.manifest.subscription {
                action("同步合集 · " + (URL(string: link)?.host ?? ""), perform: { synchronize(link) })
            }
            action("检查脚本更新", perform: check)
                .disabled(!lx.scripts.contains(where: { $0.sourceURL != nil }))
            action("实测当前脚本", perform: probe)
            ForEach(["kw", "kg", "wy", "tx", "qs"], id: \.self) { id in
                if let result = diagnostics[id] {
                    HStack(alignment: .firstTextBaseline) {
                        Text(id.uppercased()).font(.caption.monospaced()).frame(width: 28, alignment: .leading)
                        Text(result).font(.footnote)
                            .foregroundStyle(result.hasPrefix("可用") ? Color.sodaMint : Color.secondary)
                    }.padding(.vertical, 7)
                }
            }
        }
        .font(.system(size: 16))
        .padding(.horizontal, 16).padding(.vertical, 3)
        .charcoalCard()
    }

    private func action(_ title: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack {
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.white.opacity(0.25))
            }.frame(minHeight: 52).contentShape(Rectangle())
        }
    }
}

private struct SourceLineRow: View {
    let line: SourceLine
    @ObservedObject var lx: LXSource
    let hasEndpoint: Bool
    let status: String?
    @Binding var enabled: Bool

    private var provider: String {
        switch line.id {
        case "kw": return "酷我音乐"
        case "kg": return "酷狗音乐"
        case "wy": return "网易云音乐"
        case "tx": return "QQ 音乐"
        case "qs": return "汽水音乐"
        case "bili": return "哔哩哔哩"
        case "mg": return "咪咕音乐"
        default: return line.id
        }
    }

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 5) {
                Text(line.name).font(.system(size: 16)).lineLimit(2)
                    .foregroundStyle(enabled ? Color.white : .white.opacity(0.66))
                if hasEndpoint {
                    Text("\(provider) · 已配置取音接口").font(.caption).foregroundStyle(Color.paper)
                } else if let qualities = lx.sources[line.id] {
                    let names = qualities.compactMap { quality in
                        SoundQuality.allCases.first { $0 != .auto && $0.lx == quality }?.name
                    }
                    Text("\(provider) · LX · \(names.joined(separator: " / "))")
                        .font(.caption).foregroundStyle(Color.paper)
                } else {
                    Text(line.id == "wy" ? "\(provider) · 搜索与公开音频" : "\(provider) · 目录搜索")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if enabled, let status, !status.isEmpty {
                    Text(status).font(MusicStyle.digits).foregroundStyle(Color.muted)
                }
            }
        }
        .frame(minHeight: 52)
        .tint(.sodaMint)
        .sensoryFeedback(.selection, trigger: enabled)
    }
}

private struct ScriptEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var problem: String?
    let preview: (String) throws -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Button {
                    guard let text = UIPasteboard.general.string else {
                        problem = "剪贴板中没有可读取的文本。"
                        return
                    }
                    guard text.utf8.count <= 1_048_576 else {
                        problem = SourceConfig.Issue.tooLarge.localizedDescription
                        return
                    }
                    code = text
                    problem = nil
                } label: {
                    Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                }
                TextEditor(text: $code)
                    .font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .charcoalCard(radius: 12)
                    .accessibilityLabel("JS 脚本代码")
                    .onChange(of: code) { problem = nil }
                if let problem { Text(problem).font(.footnote).foregroundStyle(.orange) }
                Button("预览") {
                    do {
                        try preview(code)
                        dismiss()
                    } catch {
                        problem = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(.black)
                .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding()
            .background(Color.settingsBase.ignoresSafeArea())
            .navigationTitle("粘贴 JS 脚本代码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct SourceImport: Identifiable {

    enum Kind { case script, config }
    enum Failure: LocalizedError {
        case unavailable, encoding
        var errorDescription: String? {
            switch self {
            case .unavailable: return "无法下载音源，请检查链接是否为可直接访问的文件。"
            case .encoding: return "请选择 UTF-8 编码的 JS 或 JSON 文件。"
            }
        }
    }

    let id = UUID()
    let text: String
    let link: String?
    let kind: Kind
    let name: String
    let detail: String

    let reviews: [LXReview]
    let failed: [String]

    init(text: String, link: String?, settings: SourceConfig) throws {
        let config = try settings.importing(text, from: link, keepSwitches: false)
        self.text = text
        self.link = link
        kind = .config
        name = config.title
        detail = "版本 \(config.version) · \(config.lines.count) 条线路"
        reviews = []
        failed = []
    }

    init(reviews: [LXReview], subscription: String?, failed: [String]) {
        self.reviews = reviews
        self.failed = failed
        text = ""
        link = subscription
        kind = .script
        name = subscription == nil ? "LX 脚本" : "脚本合集"
        detail = "共 \(reviews.count) 个脚本 · \(reviews.filter(\.changed).count) 个新增或更新"
    }

    static func read(_ url: URL) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var coordinationError: NSError?
            var result: Result<String, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
                result = Result { try readContents(readable) }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw CocoaError(.fileReadUnknown) }
            return try result.get()
        }.value
    }

    private static func readContents(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(65_536, 1_048_577 - data.count)), !chunk.isEmpty {
            guard data.count + chunk.count <= 1_048_576 else { throw SourceConfig.Issue.tooLarge }
            data.append(chunk)
        }
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.encoding }
        return text
    }
}

private struct SourceImportReview: View {
    let item: SourceImport
    let install: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: item.kind == .script ? "exclamationmark.shield.fill" : "list.bullet.rectangle")
                    .font(.largeTitle)
                    .foregroundStyle(Color.paper)
                Text(item.name).font(.title2.bold()).lineLimit(3)
                if !item.detail.isEmpty { Text(item.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(3) }
                if let host = item.link.flatMap({ URL(string: $0)?.host }) {
                    Label(host, systemImage: "link").lineLimit(2).truncationMode(.middle)
                }
                if item.kind == .script {
                    Text("确认后会立即运行脚本，并在请求播放地址或歌词时再次运行。脚本可以读取当前歌曲的公开资料，向第三方 HTTPS 服务发送请求。")
                    Text("只安装你信任的脚本。来源和作者由脚本自行声明。更新保留原优先级和开关，新增脚本排在末尾。")
                        .foregroundStyle(.secondary)
                    if !item.failed.isEmpty {
                        Text("读取失败，将跳过：" + item.failed.joined(separator: "、")).foregroundStyle(.orange)
                    }
                    ForEach(item.reviews) { review in
                        reviewRow(review)
                    }
                } else {
                    Text("将替换当前线路配置，保留已安装的 LX 脚本。该配置不提供账号、会员或额外播放权限。")
                    Text(item.link == nil ? "导入本地配置会取消当前链接订阅。" : "该链接会保存为订阅地址。刷新订阅时会重新下载线路配置。")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(22)
        }
        .safeAreaInset(edge: .bottom) {
            Button(action: install) {
                Text(item.kind == .script ? "确认信任并安装或同步" : "确认导入配置")
                    .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 7)
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(Color.black)
            .padding()
        }
        .background(Color.settingsBase.ignoresSafeArea())
        .navigationTitle(item.kind == .script ? "确认脚本来源" : "检查线路配置")
        .navigationBarTitleDisplayMode(.inline)
        .tint(.paper)
    }

    private func reviewRow(_ review: LXReview) -> some View {
        let script = review.script
        return VStack(alignment: .leading, spacing: 7) {
            Text(script.name).font(.system(size: 16, weight: .medium))
            Text(script.sourceURL.flatMap { URL(string: $0) }.map { ($0.host ?? "") + $0.path } ?? "本地文件")
                .font(.footnote).textSelection(.enabled)
            if let old = review.previous {
                Text(review.changed ? "更新 · \(old.version) → \(script.version)" : "已是最新 · \(script.version)")
                Text("旧 SHA-256 · \(old.sha256)").font(.caption2.monospaced()).foregroundStyle(.secondary)
            } else { Text("新增 · \(script.version)") }
            Text("SHA-256 · \(script.sha256)").font(.caption2.monospaced()).textSelection(.enabled)
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading).padding(14).charcoalCard()
    }
}
