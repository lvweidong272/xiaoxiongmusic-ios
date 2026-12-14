import SwiftUI
import UniformTypeIdentifiers

struct SourceSettingsView: View {
    @EnvironmentObject private var store: MusicStore
    @Environment(\.dismiss) private var dismiss
    @State private var showingFiles = false
    @State private var showingAddress = false
    @State private var address = ""
    @State private var endpoint = ""
    @State private var pending: SourceImport?
    @State private var approved: SourceImport?
    @State private var confirm: DestructiveAction?
    @State private var activity: Activity?
    @State private var work: Task<Void, Never>?
    @State private var usage: Double?
    @FocusState private var addressFocused: Bool

    private enum DestructiveAction { case clear, remove }
    private enum Activity: String {
        case reading = "正在读取文件"
        case fetching = "正在下载配置"
        case installing = "正在验证音源"
        case testing = "正在测试线路"
        case updating = "正在检查更新"
        case clearing = "正在清理缓存"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 25) {
                    overview
                    importSection
                    endpointSection
                    lineSection
                    playbackSection
                    cacheSection
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .disabled(activity != nil)
            }
            .scrollDismissesKeyboard(.interactively)
            .background {
                ZStack(alignment: .top) {
                    Color.midnight
                    LinearGradient(colors: [.auroraLilac.opacity(0.15), .clear],
                                   startPoint: .topLeading, endPoint: .bottom)
                        .frame(height: 380)
                }.ignoresSafeArea()
            }
            .safeAreaInset(edge: .bottom) {
                if let activity {
                    HStack(spacing: 13) {
                        ProgressView().controlSize(.small)
                        Text(activity.rawValue).font(.subheadline)
                        Spacer()
                        Button("取消", action: cancel)
                    }
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                    .padding(.horizontal)
                }
            }
            .navigationTitle("音源与播放")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { cancel(); dismiss() }
                }
            }
            .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.json, .javaScript, .plainText, .data]) { result in
                switch result {
                case .success(let url):
                    run(.reading) {
                        let text = try await SourceImport.read(url)
                        try review(text, from: nil)
                    }
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled { store.message = "无法打开所选文件，请重新选择。" }
                }
            }
            .sheet(item: $pending, onDismiss: {
                guard let approved else { return }
                self.approved = nil
                install(approved)
            }) { item in
                SourceImportReview(item: item) {
                    approved = item
                    pending = nil
                }
            }
            .alert("音源与播放", isPresented: Binding(
                get: { store.message != nil && pending == nil },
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
                    case .remove:
                        store.lx.remove()
                        store.sourceChanged()
                    }
                }
                Button("取消", role: .cancel) {}
            } message: { action in
                Text(action == .clear ? "已导入的本地音乐和歌词会保留。" : "线路配置会保留。依赖该脚本的歌曲可能无法再次播放。")
            }
        }
        .preferredColorScheme(.dark)
        .tint(.polarMint)
        .task {
            endpoint = store.settings.audioEndpoint ?? ""
            usage = await AudioCache.shared.sizeMB()
        }
        .onDisappear { cancel() }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 43))
                    .foregroundStyle(Color.polarMint)
                    .shadow(color: .polarMint.opacity(0.3), radius: 12)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(store.settings.title).font(.headline).lineLimit(2)
                    Text("版本 \(store.settings.version) · \(store.settings.active.count) 条线路已开启")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if let subscription = store.settings.subscription, let host = URL(string: subscription)?.host {
                Label(host, systemImage: "link").font(.footnote).lineLimit(1).truncationMode(.middle)
            }
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.settings.subscription == nil ? "本地配置" : "订阅配置").font(.subheadline.weight(.semibold))
                    if let date = store.settings.lastCheck {
                        Text(date, format: .dateTime.month().day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    run(.updating) {
                        let summary = try await store.checkUpdates()
                        try Task.checkCancellation()
                        store.message = summary
                    }
                } label: {
                    Label(store.settings.subscription == nil ? "检查更新" : "刷新订阅", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .font(.subheadline.weight(.medium))
            }
            Divider()
            SourceScriptSummary(lx: store.lx) { confirm = .remove }
        }
        .padding(18)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(LinearGradient(colors: [.polarMint.opacity(0.14), .auroraLilac.opacity(0.14)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay { RoundedRectangle(cornerRadius: 24).stroke(.white.opacity(0.1)) }
        }
    }

    private var importSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("导入音源", "square.and.arrow.down")
            HStack(spacing: 10) {
                Button {
                    addressFocused = false
                    showingFiles = true
                } label: {
                    Label("选择文件", systemImage: "folder")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                Button {
                    showingAddress.toggle()
                    addressFocused = showingAddress
                } label: {
                    Label(showingAddress ? "收起链接" : "使用链接", systemImage: "link")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
            }
            .buttonStyle(.bordered)
            .font(.subheadline.weight(.medium))
            if showingAddress {
                HStack(spacing: 10) {
                    TextField("https://…", text: $address)
                        .focused($addressFocused)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.go)
                        .onSubmit(download)
                        .padding(12)
                        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                    Button("读取", action: download)
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(Color.midnight)
                        .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                note("只填写公开 HTTPS 地址，请勿粘贴密码或登录凭据。导入 JSON 链接后会保存订阅地址。")
            }
            note("支持 Windows 版线路配置（JSON）和 LX 脚本（JS），文件不超过 1 MB。配置更新不会自动安装或执行新脚本。")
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
                    .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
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
                    }.buttonStyle(.borderedProminent).foregroundStyle(Color.midnight)
                        .disabled(endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Spacer()
                    if store.settings.audioEndpoint != nil {
                        Button("移除接口", role: .destructive) {
                            var settings = store.settings
                            settings.audioEndpoint = nil
                            store.configure(settings)
                            endpoint = ""
                        }.buttonStyle(.bordered)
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
        }.padding(16).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
    }

    private var lineSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                heading("搜索线路", "antenna.radiowaves.left.and.right")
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
                    if line.id != availableLines.first?.id { Divider() }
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
        VStack(alignment: .leading, spacing: 11) {
            heading("播放偏好", "slider.horizontal.3")
            card {
                HStack {
                    Text("默认音质")
                    Spacer()
                    Picker("默认音质", selection: binding(\.quality)) {
                        ForEach(SoundQuality.allCases) { option in
                            Text(qualityTitle(option)).tag(option)
                        }
                    }
                    .labelsHidden()
                    .accessibilityLabel("默认音质")
                }
                note(store.settings.quality == .auto
                     ? "自动模式优先高品质，网络受限时改用标准音质。"
                     : "按所选音质优先播放，提供方没有该音质时尝试较低音质。")
                note("音质选项用于支持分级的音源。固定直链显示「源端音质」，无法强制提高码率。")
                Divider()
                Toggle("智能预加载", isOn: binding(\.preload))
                note("先保证当前歌曲播放，再准备下一首。低数据模式或离线时只预加载本地和已缓存歌曲。")
                Divider()
                Toggle("自动补全歌曲信息", isOn: binding(\.repair))
                note("允许使用歌名、歌手等信息向在线服务查询缺失的歌曲资料。")
            }
        }
    }

    private var cacheSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            heading("音频缓存", "internaldrive")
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
                            .tint(.auroraLilac)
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
                note("非计费网络下连续播放后自动缓存，在「我的 → 已缓存」离线听。关闭后停止新增，清空不会删除本地音乐。iOS 可回收缓存。")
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

    private func heading(_ text: String, _ icon: String) -> some View {
        Label {
            Text(text).font(.headline)
        } icon: {
            Image(systemName: icon).foregroundStyle(Color.auroraLilac)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 13, content: content)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func download() {
        let link = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else { return }
        addressFocused = false
        run(.fetching) {
            let request = LXRequest(url: link, method: "GET", headers: [:], body: nil, timeout: 10_000)
            let response = try await LXTransport.live.perform(request)
            try Task.checkCancellation()
            guard (200..<300).contains(response.statusCode) else { throw SourceImport.Failure.unavailable }
            try review(response.body, from: link)
            address = ""
            showingAddress = false
        }
    }

    private func review(_ text: String, from link: String?) throws {
        try Task.checkCancellation()
        pending = try SourceImport(text: text, link: link, settings: store.settings)
    }

    private func install(_ item: SourceImport) {
        run(.installing) {
            switch item.kind {
            case .script:
                try await store.lx.install(item.text)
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
        work = nil
        activity = nil
    }
}

private struct SourceScriptSummary: View {
    @ObservedObject var lx: LXSource
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "curlybraces").foregroundStyle(Color.auroraLilac).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(lx.name ?? "未安装 LX 脚本").font(.subheadline.weight(.semibold)).lineLimit(2)
                Text(lx.name == nil ? "可导入自行信任的 JS 音源" : "脚本支持 \(lx.sources.count) 个平台")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if lx.name != nil {
                Button("移除", role: .destructive, action: remove).font(.subheadline)
            }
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
                Text(line.name).font(.body.weight(.medium)).lineLimit(2)
                if hasEndpoint {
                    Text("\(provider) · 已配置取音接口").font(.caption).foregroundStyle(Color.polarMint)
                } else if let qualities = lx.sources[line.id] {
                    let names = qualities.compactMap { quality in
                        SoundQuality.allCases.first { $0 != .auto && $0.lx == quality }?.name
                    }
                    Text("\(provider) · LX · \(names.joined(separator: " / "))")
                        .font(.caption).foregroundStyle(Color.polarMint)
                } else {
                    Text(line.id == "wy" ? "\(provider) · 搜索与公开音频" : "\(provider) · 目录搜索")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if enabled, let status, !status.isEmpty {
                    Text(status).font(.caption.monospacedDigit()).foregroundStyle(Color.auroraLilac)
                }
            }
        }
    }
}

private struct SourceImport: Identifiable {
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

    init(text: String, link: String?, settings: SourceConfig) throws {
        guard text.utf8.count <= 1_048_576 else { throw SourceConfig.Issue.tooLarge }
        self.text = text
        self.link = link
        let body = SourceConfig.body(text)
        if (try? JSONSerialization.jsonObject(with: Data(body.json.utf8))) != nil {
            let config = try settings.importing(text, from: link, keepSwitches: false)
            kind = .config
            name = config.title
            detail = "版本 \(config.version) · \(config.lines.count) 条线路"
        } else {
            let script = try LXDefinition(script: text)
            kind = .script
            name = script.metadata["name"] ?? "LX 脚本"
            detail = [script.metadata["author"], script.metadata["version"]].compactMap { $0 }.joined(separator: " · ")
        }
    }

    static func read(_ url: URL) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var data = Data()
            while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                guard data.count + chunk.count <= 1_048_576 else { throw SourceConfig.Issue.tooLarge }
                data.append(chunk)
            }
            guard let text = String(data: data, encoding: .utf8) else { throw Failure.encoding }
            return text
        }.value
    }
}

private struct SourceImportReview: View {
    let item: SourceImport
    let install: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Image(systemName: item.kind == .script ? "exclamationmark.shield.fill" : "list.bullet.rectangle")
                        .font(.largeTitle)
                        .foregroundStyle(item.kind == .script ? Color.berry : Color.polarMint)
                    Text(item.name).font(.title2.bold()).lineLimit(3)
                    if !item.detail.isEmpty { Text(item.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(3) }
                    Label(item.link.flatMap { URL(string: $0)?.host } ?? "所选本地文件", systemImage: "doc.text")
                        .lineLimit(2).truncationMode(.middle)
                    if item.kind == .script {
                        Text("确认后会立即运行脚本，并在请求播放地址或歌词时再次运行。脚本可以读取当前歌曲的公开资料，向第三方 HTTPS 服务发送请求。")
                        Text("名称和作者由脚本自行声明。仅导入你信任的脚本，成功后会替换当前脚本。部分依赖特殊加密或登录的脚本无法使用。")
                            .foregroundStyle(.secondary)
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
                    Text(item.kind == .script ? "我信任此脚本，运行并安装" : "确认导入配置")
                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 7)
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(Color.midnight)
                .padding()
            }
            .background(Color.midnight.ignoresSafeArea())
            .navigationTitle(item.kind == .script ? "确认脚本来源" : "检查线路配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        .tint(.polarMint)
    }
}
