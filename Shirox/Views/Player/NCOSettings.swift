#if os(iOS)
import Foundation
import SwiftUI

struct NCOButton: View {
    let open: () -> Void
    let size: CGFloat
    @AppStorage("nco.on") private var enabled = true

    var body: some View {
        Menu {
            Button("検索・同期・設定", action: open)
            Toggle("コメント表示", isOn: $enabled)
        } label: {
            Image(systemName: enabled ? "text.bubble.fill" : "text.bubble")
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        } primaryAction: {
            enabled.toggle()
        }
        .accessibilityLabel("コメント表示")
        .accessibilityValue(enabled ? "オン" : "オフ")
        .accessibilityHint("長押しで検索と設定")
        .accessibilityAction(named: Text("検索・同期・設定")) { open() }
    }
}

struct NCOSettings: View {
    var episode: NCOEpisode?
    @AppStorage("nco.on") private var enabled = true
    @AppStorage("nco.auto") private var auto = true
    @AppStorage("nco.source") private var source = NCOSource.video
    @AppStorage("nco.opacity") private var opacity = 0.9
    @AppStorage("nco.scale") private var scale = 1.0
    @AppStorage("nco.speed") private var speed = 1.0
    @AppStorage("nco.limit") private var limit = 32
    @AppStorage("nco.words") private var words = ""
    @AppStorage("nco.users") private var users = ""
    @AppStorage("nco.linkDelete") private var linkDelete = true
    @AppStorage("nco.revision") private var revision = 0
    @State private var bytes: Int64 = 0

    var body: some View {
        SettingsList {
            Section {
                Toggle("コメント表示", isOn: $enabled).switchTint()
                Toggle("自動取得", isOn: $auto).switchTint()
                Picker("取得元", selection: $source) {
                    ForEach(NCOSource.allCases, id: \.self) { src in Text(src.rawValue).tag(src) }
                }
            } footer: {
                Text("再生中は吹き出しをタップして表示切替、長押しで検索・設定。自動取得は作品情報をAniListと取得元に送信します。実況は日時指定が必要です。保存済みの話は選択済みの取得元を優先します。")
            }
            if let episode { NCOEpisodeControls(episode: episode).id(episode.key) }
            Section("表示") {
                slider("透明度", $opacity, 0.1...1)
                slider("文字サイズ", $scale, 0.5...2)
                slider("表示速度", $speed, 0.5...2)
                Stepper("同時表示 \(limit) 件", value: $limit, in: 1...80)
            }
            Section("非表示にする項目（1行に1件）") {
                Text("NGワード").font(.caption)
                TextEditor(text: $words).frame(minHeight: 60)
                Text("NGユーザーID").font(.caption)
                TextEditor(text: $users).frame(minHeight: 60)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            Section("オフライン") {
                NavigationLink("保存済み動画のコメント管理") { NCODownloadList() }
                Toggle("動画削除時にコメントも削除", isOn: $linkDelete).switchTint()
                LabeledContent("全コメントの使用容量") { Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
            }
            Section {
                NavigationLink("ライセンス") {
                    ScrollView {
                        Text(verbatim: notices).font(.footnote).padding().textSelection(.enabled)
                    }
                    .navigationTitle("ライセンス")
                }
            }
        }
        .task(id: revision) { bytes = await NCOStore.shared.bytes() }
        .navigationTitle("ニコニココメント")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var notices: String {
        guard let url = Bundle.main.url(forResource: "NCOLicenses", withExtension: "txt") else { return "" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    private func slider(_ title: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack {
            LabeledContent(title) { Text(binding.wrappedValue.formatted(.percent.precision(.fractionLength(0)))) }
            Slider(value: binding, in: range, step: 0.05)
        }
    }
}

private struct NCOEpisodeControls: View {
    let episode: NCOEpisode
    @AppStorage private var delay: Int
    @AppStorage private var seriesDelay: Int
    @AppStorage private var alias: String
    @AppStorage("nco.source") private var source = NCOSource.video
    @AppStorage("nco.revision") private var revision = 0
    @State private var query: String
    @State private var results: [NCOCandidate] = []
    @State private var message = ""
    @State private var saved = ""
    @State private var busy = false
    @State private var historical = false
    @State private var date = Date().addingTimeInterval(-3600)
    @State private var channel = "jk1"
    @State private var minutes = 30
    @State private var confirmDelete = false

    init(episode: NCOEpisode) {
        self.episode = episode
        _delay = AppStorage(wrappedValue: 0, episode.delayKey)
        _seriesDelay = AppStorage(wrappedValue: 0, episode.seriesDelayKey)
        _alias = AppStorage(wrappedValue: "", episode.aliasKey)
        _query = State(initialValue: UserDefaults.standard.string(forKey: episode.aliasKey).flatMap { $0.isEmpty ? nil : $0 } ?? episode.title)
    }

    var body: some View {
        Section {
            adjustment("作品全体", $seriesDelay)
            adjustment("この話", $delay)
            Button("この話の補正をリセット") { delay = 0 }
        } header: {
            Text("\(episode.title) ・ 第\(episode.number)話")
        } footer: {
            Text("2つの補正を合算します。＋でコメントが遅くなります。")
        }
        Section("保存と検索") {
            if !saved.isEmpty { Text(saved).font(.footnote) }
            if busy { ProgressView() }
            if !message.isEmpty { Text(message).font(.footnote).foregroundStyle(.secondary) }
            Group {
                if !saved.isEmpty {
                    Button("最新コメントを取得") { download(latest: true) }
                    Button("コメントを削除", role: .destructive) { confirmDelete = true }
                }
                if source == .live {
                    liveControls
                } else {
                    searchControls
                }
            }
            .disabled(busy)
        }
        .task(id: revision) {
            if let record = await NCOStore.shared.read(episode) {
                let size = await NCOStore.shared.bytes(episode)
                let when = record.candidate.when.map { Date(timeIntervalSince1970: Double($0)).formatted() } ?? ""
                saved = "\(record.candidate.title) \(when)\n\(record.candidate.source.rawValue) ・ \(record.comments.count) 件 ・ " +
                    ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
            } else { saved = "" }
        }
        .onChangeOf(source) { results = []; message = "" }
        .confirmationDialog("保存したコメントを削除しますか？", isPresented: $confirmDelete) {
            Button("削除", role: .destructive) {
                Task {
                    do {
                        try await NCOStore.shared.remove(episode)
                        message = "削除しました。再取得を防ぐには自動取得をオフにしてください。"
                        revision += 1
                    } catch { message = error.localizedDescription }
                }
            }
        }
        if !results.isEmpty {
            Section("候補を選んで保存") {
                ForEach(results) { item in
                    Button {
                        var selection = item
                        if selection.source == .video && historical { selection.when = Int(date.timeIntervalSince1970) }
                        download(selection)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(item.title)
                            if item.source == .video {
                                Text("\(item.id) ・ \(item.seconds / 60)分 ・ \(item.count) 件")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(busy)
                }
            }
        }
    }

    @ViewBuilder private var searchControls: some View {
        TextField("自動照合用の日本語作品名（任意）", text: $alias)
        Button("作品名と話数で再検索して保存") { download(rematch: true) }
        TextField(source == .video ? "検索語・動画ID・URL" : "作品名", text: $query)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
        if source == .video {
            Toggle("過去の日時を指定", isOn: $historical)
            if historical { DatePicker("取得時点", selection: $date, in: ...Date()) }
        }
        Button("候補を検索") {
            busy = true
            results = []
            message = ""
            let requested = source
            Task {
                defer { busy = false }
                do {
                    let found = try await NCOClient.search(query, source: requested)
                    guard requested == source else { return }
                    results = found
                    if results.isEmpty { message = "候補がありません" }
                } catch { message = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private var liveControls: some View {
        TextField("実況チャンネルID（例 jk1）", text: $channel).textInputAutocapitalization(.never)
        DatePicker("放送開始", selection: $date, in: ...Date())
        Stepper("放送時間 \(minutes) 分", value: $minutes, in: 1...360)
        Button("実況過去ログを保存") {
            download(NCOCandidate(id: channel, title: "\(channel) \(date.formatted())", seconds: minutes * 60,
                                  source: .live, start: Int(date.timeIntervalSince1970)))
        }
    }

    private func adjustment(_ title: String, _ value: Binding<Int>) -> some View {
        Stepper(value: value, in: -36000...36000) {
            LabeledContent(title) { Text(String(format: "%+.1f 秒", Double(value.wrappedValue) / 10)) }
        }
    }

    private func download(_ candidate: NCOCandidate? = nil, latest: Bool = false, rematch: Bool = false) {
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do {
                let record = try await NCOStore.shared.refresh(episode, source: source, selection: candidate,
                                                               latest: latest, rematch: rematch)
                message = "\(record.comments.count) 件を保存しました"
                results = []
                revision += 1
            } catch { message = error.localizedDescription }
        }
    }
}

private struct NCODownloadList: View {
    @ObservedObject private var manager = DownloadManager.shared
    @AppStorage("nco.source") private var source = NCOSource.video
    @AppStorage("nco.revision") private var revision = 0
    @State private var selected = Set<String>()
    @State private var busy = false
    @State private var status = ""
    @State private var failures: [String] = []
    @State private var batch: Task<Void, Never>?

    private var episodes: [NCOEpisode] {
        var seen = Set<String>()
        return manager.items.filter { $0.state == .completed }.map { NCOEpisode($0) }
            .filter { seen.insert($0.key).inserted }
            .sorted { ($0.title, $0.number) < ($1.title, $1.number) }
    }

    var body: some View {
        let list = episodes
        SettingsList {
            Section {
                if busy {
                    Button("中止") { batch?.cancel() }
                } else if !list.isEmpty {
                    Button("すべて選択／解除") {
                        selected = selected.isEmpty ? Set(list.map(\.key)) : []
                    }
                    Button("選択した \(selected.count) 話のコメントを取得・更新") {
                        run(list.filter { selected.contains($0.key) })
                    }.disabled(selected.isEmpty)
                } else {
                    Text("ダウンロード済みの動画がありません")
                }
                if !status.isEmpty { Text(status) }
                ForEach(failures, id: \.self) { failure in Text(failure).font(.caption) }
            }
            ForEach(list, id: \.key) { ep in
                HStack {
                    Button {
                        if !selected.insert(ep.key).inserted { selected.remove(ep.key) }
                    } label: {
                        Image(systemName: selected.contains(ep.key) ? "checkmark.circle.fill" : "circle")
                            .frame(width: 36, height: 40)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("選択")
                    NavigationLink("\(ep.title) 第\(ep.number)話") { NCOSettings(episode: ep) }
                }.disabled(busy)
            }
        }
        .navigationTitle("保存済み動画")
        .onDisappear { batch?.cancel() }
    }

    private func run(_ list: [NCOEpisode]) {
        busy = true
        failures = []
        batch = Task {
            defer { busy = false; revision += 1 }
            var success = 0
            for (index, ep) in list.enumerated() {
                guard !Task.isCancelled else { break }
                guard manager.items.contains(where: { NCOEpisode($0).key == ep.key }) else { continue }
                status = "\(index + 1) / \(list.count) ・ \(ep.title) 第\(ep.number)話"
                do {
                    _ = try await NCOStore.shared.refresh(ep, source: source, latest: true)
                    success += 1
                } catch {
                    if !Task.isCancelled { failures.append("\(ep.title) 第\(ep.number)話 ・ \(error.localizedDescription)") }
                }
            }
            status = "\(success) / \(list.count) 話を保存しました"
        }
    }
}
#endif
