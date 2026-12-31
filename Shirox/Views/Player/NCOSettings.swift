#if os(iOS)
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
                Text("再生中は吹き出しをタップして表示切替、長押しで検索・設定。自動取得は作品情報をAniListと取得元に送信します。一致しない時は「保存と検索」で候補を選択してください。")
            }
            NCOLoginControls()
            NCOAmountControls()
            if let episode {
                NCOBoostControls(episode: episode).id("boost-" + episode.key)
                NCOEpisodeControls(episode: episode).id(episode.key)
            }
            NCODensity()
            NCODisplayControls()
            NCOPerformanceControls()
            NCOPiPControls()
            Section("表示") {
                slider("透明度", $opacity, 0.1...1)
                slider("文字サイズ", $scale, 0.5...2)
                slider("表示速度", $speed, 0.5...2)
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

private struct NCOAmountControls: View {
    @AppStorage("nco.plan") private var plan = 0
    @AppStorage("nco.multiplier") private var multiple = 5
    @AppStorage("nco.custom") private var custom = 1
    @AppStorage("nco.amount") private var amount = 30000
    @AppStorage("nco.boost") private var boost = false
    @AppStorage("nco.easy") private var easy = true
    @AppStorage("nco.mix") private var mix = true
    @AppStorage("nco.editions") private var editions = false

    var body: some View {
        Section {
            Toggle("コメント増量モード", isOn:$boost).switchTint()
            Picker("読み込み方法",selection:$plan) {
                Text("件数").tag(0)
                Text("倍率").tag(1)
                Text("ALL").tag(2)
            }.pickerStyle(.segmented)
            if plan == 1 {
                Picker("読み込み倍率",selection:$multiple) {
                    ForEach(NCOLoadPlan.multipliers,id:\.self) { value in Text("\(value)倍").tag(value) }
                    Text("カスタム").tag(0)
                }
                if multiple == 0 {
                    HStack {
                        Text("カスタム倍率")
                        TextField("1〜10000",value:$custom,format:.number.grouping(.never))
                            .multilineTextAlignment(.trailing).keyboardType(.numberPad)
                            .onChange(of:custom) { n in custom = max(1,min(10000,n)) }
                        Text("倍")
                    }
                }
                Text("PC版と同じく各スレッドの読み込みページ数を指定します。件数は動画の長さに基づく目安です。").font(.caption)
            } else if plan == 0 {
                Picker("取得上限（1話合計）", selection: $amount) {
                    ForEach([1000, 5000, 10000, 30000, 50000, 100000, 300000, 500000], id: \.self) { n in
                        Text("\(n) 件").tag(n)
                    }
                    Text("取得可能な全件").tag(0)
                }
            }
            Toggle("かんたんコメント", isOn: $easy).switchTint()
            Toggle("同じ話のコメントを合成", isOn: $mix).switchTint()
            if mix {
                Toggle("公式の再放送・リミックス版も含める", isOn: $editions).switchTint()
                if editions { Text("リミックス版では声優や場面のタイミングが異なる場合があります。").font(.caption) }
            }
        } footer: {
            Text("増量モードは自動取得や動画の保存時にも適用します。通常保存は最大20万件、増量分は別に保存します。上限を下げても既存の投稿は削除しません。ログイン後の視聴情報取得はニコニコの履歴に反映される場合があります。")
        }
    }
}

private struct NCODisplayControls: View {
    @AppStorage("nco.quality") private var quality = 3
    @AppStorage("nco.fps") private var fps = 0
    @AppStorage("nco.font") private var font = 0
    @AppStorage("nco.weight") private var weight = 2
    @AppStorage("nco.outline") private var outline = 6.0
    @AppStorage("nco.shadow") private var shadow = 0.0

    var body: some View {
        Section {
            Picker("画質",selection:$quality) {
                Text("省電力").tag(0)
                Text("標準").tag(1)
                Text("高画質").tag(2)
                Text("最高画質（端末ネイティブ）").tag(3)
            }
            Picker("フレームレート",selection:$fps) {
                Text("自動（端末の最大）").tag(0)
                ForEach([30,60,90,120].filter { $0 <= UIScreen.main.maximumFramesPerSecond },id:\.self) { n in
                    Text("\(n) fps").tag(n)
                }
            }
            Picker("フォント",selection:$font) {
                Text("システム").tag(0)
                Text("丸ゴシック").tag(1)
                Text("ヒラギノ角ゴ").tag(2)
                Text("ヒラギノ明朝").tag(3)
            }
            Picker("太さ",selection:$weight) {
                Text("標準").tag(0)
                Text("太字").tag(1)
                Text("極太").tag(2)
            }
            Stepper("縁取り \(Int(outline)) %",value:$outline,in:0...20,step:1)
            Stepper("影 \(Int(shadow)) pt",value:$shadow,in:0...6,step:1)
        } header: { Text("コメントの描画") } footer: {
            Text("高密度でも解像度は維持します。実際のFPSは画面、電力設定や負荷により変わります。自動負荷調整は同時表示数と描画処理量を抑えます。")
        }
    }
}

private struct NCODiagnosticDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { throw NCOError.invalid }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents:data)
    }
}

private struct NCOPerformanceControls: View {
    @AppStorage("nco.showFPS") private var showFPS = false
    @AppStorage("nco.v8.monitor") private var monitor = -1
    @AppStorage("nco.adaptive") private var adaptive = true
    @AppStorage("nco.v8.policy") private var priority = 0
    @AppStorage("nco.v8.memory") private var memory = 0
    @AppStorage("nco.v8.mb") private var mb = 128
    @State private var document: NCODiagnosticDocument?
    @State private var exporting = false
    @State private var message = ""

    var body: some View {
        Section {
            Picker("メモリ管理",selection:$memory) {
                Text("自動").tag(0)
                Text("省メモリ").tag(1)
                Text("標準").tag(2)
                Text("高性能").tag(3)
                Text("最大性能").tag(4)
                Text("カスタム").tag(5)
            }
            if memory == 5 {
                Stepper("画像キャッシュ上限 \(mb) MiB",value:$mb,in:16...512,step:16)
                Slider(value:Binding(get:{ Double(mb) },set:{ mb = Int($0) }),in:16...512,step:16)
            }
            Picker("自動負荷調整",selection:Binding(get:{ adaptive ? priority : 4 },set:{ choice in
                adaptive = choice != 4
                if adaptive { priority = choice }
            })) {
                Text("バランス優先").tag(0)
                Text("FPS優先").tag(1)
                Text("画質優先").tag(2)
                Text("コメント表示数優先").tag(3)
                Text("自動負荷調整OFF").tag(4)
            }
            Picker("実測FPSと表示件数",selection:Binding(get:{ monitor < 0 ? (showFPS ? 1 : 0) : monitor },
                    set:{ monitor = $0; showFPS = $0 > 0 })) {
                Text("非表示").tag(0)
                Text("簡易表示").tag(1)
                Text("詳細表示").tag(2)
                Text("開発者向け表示").tag(3)
            }
            Button("診断結果をJSONで書き出す") {
                guard let data = NCODiagnostics.shared.export() else {
                    message = "モニターを有効にして、数秒間再生してからお試しください。"
                    return
                }
                message = ""
                document = NCODiagnosticDocument(data)
                exporting = true
            }
            .fileExporter(isPresented:$exporting,document:document,contentType:.json,
                          defaultFilename:"Shirox-v10-diagnostics") { result in
                document = nil
                if case .failure = result { message = "診断ファイルを保存できませんでした。" }
                else { message = "診断ファイルを保存しました。" }
            }
            Button("診断履歴を消去") {
                NCODiagnostics.shared.clear()
                message = "診断履歴を消去しました。"
            }
            if !message.isEmpty { Text(message).font(.caption) }
        } header: { Text("パフォーマンス") } footer: {
            Text("PC版準拠の画像予算は端末とプロセスの余裕に合わせて制限します。負荷調整OFFでもメモリ保護は有効です。表示中のみ毎秒計測し、直近300サンプルを保管します。投稿本文、作品名、認証情報は記録しません。— は未計測です。")
        }
    }
}

private struct NCOPiPControls: View {
    @AppStorage("nco.pip.inherit") private var inherit = true
    @AppStorage("nco.pip.autoReturn") private var autoReturn = true
    @AppStorage("nco.pip.auto") private var autoPiP = true
    @AppStorage("nco.pip.enabled") private var enabled = true
    @AppStorage("nco.pip.scale") private var scale = 1.0
    @AppStorage("nco.pip.opacity") private var opacity = 0.92
    @AppStorage("nco.pip.limit") private var limit = 80
    @AppStorage("nco.pip.placement") private var mode = NCOPlacementMode.dense
    @AppStorage("nco.pip.fps") private var fps = 0
    var body: some View {
        Section {
            Toggle("アプリ復帰時に自動でPiPを終了",isOn:$autoReturn).switchTint()
            Toggle("PiPにコメントを合成",isOn:$enabled).switchTint()
            if enabled {
                Toggle("自動コメント付きPiP",isOn:$autoPiP).switchTint()
                Toggle("通常再生のコメント設定を引き継ぐ",isOn:$inherit).switchTint()
                if !inherit {
                    NCOPercent(title:"文字サイズ",value:$scale,maximum:2,minimum:0.5)
                    NCOPercent(title:"透明度",value:$opacity)
                    Stepper("同時表示 \(limit) 件",value:$limit,in:1...1000)
                    Slider(value:Binding(get:{Double(limit)},set:{limit = Int($0)}),in:1...1000,step:1)
                    NCOModePicker(mode:$mode)
                }
                Picker("描画FPS",selection:$fps) {
                    Text("自動").tag(0)
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
            }
        } header: { Text("ピクチャインピクチャ（PiP）") } footer: {
            Text("自動復帰は通常PiPとコメント付きPiPの両方に適用されます。ホームや他のアプリから戻ると、同じプレイヤーで続きを再生します。自動開始にはiOSの「ピクチャインピクチャを自動的に開始」も有効にしてください。合成の準備中は電力消費が増えます。PiPのFPSは独立設定です。")
        }
    }
}

private struct NCOPercent: View {
    let title: String
    @Binding var value: Double
    var maximum = 1.0
    var minimum = 0.0
    var body: some View {
        VStack {
            HStack { Text(title); Spacer(); Text("\(Int((value * 100).rounded())) %").monospacedDigit() }
            Slider(value:$value,in:minimum...maximum,step:0.01)
        }
    }
}

private struct NCOModePicker: View {
    @Binding var mode: NCOPlacementMode
    var body: some View {
        Picker("配置モード",selection:$mode) {
            ForEach([NCOPlacementMode.pc,.standard,.random,.dense,.chaos],id:\.rawValue) { choice in
                Text(choice.label).tag(choice)
            }
        }
    }
}

private struct NCODensity: View {
    @AppStorage("nco.v7.placement") private var mode = NCOPlacementMode.pc
    @AppStorage("nco.upper") private var upper = 0.22
    @AppStorage("nco.lower") private var lower = 0.22
    @AppStorage("nco.fixedOverlap") private var fixedOverlap = true
    @AppStorage("nco.bars") private var bars = false
    @AppStorage("nco.keepCA") private var keepCA = false
    @AppStorage("nco.stroke") private var stroke = 0.35
    @AppStorage("nco.randomness") private var randomness = 0.8
    @AppStorage("nco.tolerance") private var tolerance = 1.0
    @AppStorage("nco.coverage") private var coverage = 1.0
    @AppStorage("nco.limit") private var limit = 50
    @AppStorage("nco.overlap") private var overlap = false
    @AppStorage("nco.full") private var full = false
    @AppStorage("nco.spacing") private var spacing = 3.0
    @AppStorage("nco.preset") private var preset = 50

    var body: some View {
        Section {
            Picker("表示プリセット", selection: $preset) {
                Text("標準 ・ 50").tag(50)
                Text("高密度 ・ 150").tag(150)
                Text("弾幕 ・ 300").tag(300)
                Text("超弾幕 ・ 500").tag(500)
                Text("限界 ・ 1,000").tag(1000)
                Text("カスタム").tag(0)
            }
            .onChangeOf(preset) { value in
                guard value > 0 else { return }
                limit = value
                overlap = value >= 150
                full = value >= 150
                spacing = value == 50 ? 3 : 0
            }
            if preset == 0 {
                Slider(value: Binding(get: { Double(limit) }, set: { limit = Int($0) }), in: 1...1000, step: 1)
                Stepper("同時表示 \(limit) 件", value: $limit, in: 1...1000)
            }
            NCOModePicker(mode:$mode)
            if mode == .pc {
                Toggle("コメントアートを保持（keepCA）",isOn:$keepCA).switchTint()
                NCOPercent(title:"PC版の縁取り濃度",value:$stroke)
            } else {
                Toggle("黒帯を含む画面全体に表示",isOn:$bars).switchTint()
                Text(bars ? "画面全体" : "動画領域のみ").font(.caption)
                NCOPercent(title:"上固定の使用範囲",value:$upper)
                NCOPercent(title:"下固定の使用範囲",value:$lower)
                Toggle("上下固定コメントの重なりを許可",isOn:$fixedOverlap).switchTint()
            }
            if mode == .standard {
                Toggle("空き行がなくても重ねる", isOn: $overlap).switchTint()
                Toggle("映像の全高を使う", isOn: $full).switchTint()
                Stepper("行間 \(Int(spacing)) pt", value: $spacing, in: 0...20, step: 1)
            } else if mode != .pc {
                NCOPercent(title:"位置のランダム度",value:$randomness)
                if mode == .chaos {
                    Text("カオスでは重なりを制限しません。").font(.caption)
                } else {
                    NCOPercent(title:"重なり許容度",value:$tolerance)
                }
                NCOPercent(title:"画面使用率",value:$coverage)
            }
        } header: {
            Text("表示密度")
        } footer: {
            Text("同時表示の上限です。投稿の少ない区間でコメントを複製しません。全高表示では字幕に重なることがあります。")
        }
    }
}

private struct NCOTrackInfo: View {
    let track: NCOTrack
    @AppStorage private var shift: Int
    @AppStorage("nco.shiftRevision") private var revision = 0

    init(_ track: NCOTrack, episode: NCOEpisode) {
        self.track = track
        let legacyKey = "nco.offset." + episode.key + "." + track.candidate.source.rawValue
        let initial = UserDefaults.standard.integer(forKey: legacyKey)
        _shift = AppStorage(wrappedValue: initial, track.offsetKey(episode))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(track.candidate.title).font(.subheadline)
            Text("\(track.candidate.source.rawValue) ・ \(track.candidate.id)").font(.caption).textSelection(.enabled)
            if let added = track.added {
                Text("今回取得 \(track.fetched) 件 ・ 新規 \(added) 件 ・ 累計保存 \(track.rows.count) 件").font(.caption)
            } else {
                Text("前回取得 \(track.fetched) 件 ・ 保存 \(track.rows.count) 件").font(.caption)
            }
            if track.inactive == true { Text("保存のみ ・ 合成オフ").font(.caption) }
            if track.candidate.source == .video {
                if track.candidate.count > 0 {
                    Text("動画側のコメント総数 \(track.candidate.count) 件").font(.caption)
                }
                Text("保存分のうち、かんたん \(track.rows.filter { $0.id.hasPrefix("nv:easy:") }.count) 件").font(.caption)
            }
            if !track.verified { Text("自動照合なし ・ 合成対象外").font(.caption) }
            if let notice = track.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            Stepper(value: $shift, in: -36000...36000) {
                Text("取得元の補正 \(String(format: "%+.1f", Double(shift) / 10)) 秒")
            }.onChangeOf(shift) { revision += 1 }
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
    @State private var tracks: [NCOTrack] = []
    @State private var reports: [String] = []
    @State private var importing = false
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
            ForEach(tracks) { track in NCOTrackInfo(track, episode: episode) }
            ForEach(reports.indices, id: \.self) { i in
                Text(reports[i]).font(.caption).foregroundStyle(.secondary)
            }
            if busy { ProgressView() }
            if !message.isEmpty { Text(message).font(.footnote).foregroundStyle(.secondary) }
            Group {
                if !saved.isEmpty {
                    Button("最新コメントを取得") { download(latest: true) }
                    Button("コメントを削除", role: .destructive) { confirmDelete = true }
                }
                if source == .live {
                    liveControls
                } else if source == .broadcast {
                    Button("ニコ生のコメントXMLを読み込む") { importing = true }
                    Text("ファイル名は「作品名 第1話.xml」などの形式にしてください。vpos付きの保存済みログを使用します。").font(.footnote)
                } else {
                    searchControls
                }
            }
            .disabled(busy)
        }
        .task(id: revision) {
            if let record = await NCOStore.shared.read(episode) {
                let size = await NCOStore.shared.bytes(episode)
                tracks = record.tracks
                reports = record.reports
                let note = record.legacy ? "旧版の保存分 ・ 再照合が必要です" : "通常保存分（増量分は別表示）"
                saved = "\(note) ・ \(record.count) 件 ・ " + ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
            } else { saved = ""; tracks = []; reports = [] }
            let status = await NCOStore.shared.status(episode)
            if !status.0.isEmpty { message = status.0; results = status.1 }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.xml]) { result in
            do {
                let url = try result.get()
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size < 24 * 1024 * 1024 else { throw NCOError.invalid }
                let choice = NCOCandidate(id: url.lastPathComponent, title: url.lastPathComponent, source: .broadcast)
                download(choice, xml: try Data(contentsOf: url))
            } catch { message = error.localizedDescription }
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
                ForEach(results, id: \.resultID) { item in
                    Button {
                        var selection = item
                        if selection.source == .video && historical { selection.when = Int(date.timeIntervalSince1970) }
                        download(selection)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(item.title)
                            if let start = item.start {
                                Text("\(item.id) ・ \(Date(timeIntervalSince1970: Double(start)).formatted())").font(.caption)
                            }
                            if item.source == .video {
                                Text("\(item.id) ・ \(item.seconds)秒 ・ 動画の総数 \(item.count) 件")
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
        Button("保存先を再照合して取得") { download(rematch: true) }
        TextField(source == .video ? "検索語・動画ID・URL" : "作品名", text: $query)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
        if source == .video {
            Toggle("過去の日時を指定", isOn: $historical)
            if historical {
                DatePicker("取得時点", selection: $date, in: ...Date())
                Text("日時指定は未ログイン時に拒否される場合があります。").font(.caption)
            }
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
        Button("番組表で同じ話の実況を探す") {
            busy = true
            Task {
                defer { busy = false }
                do {
                    let target = await NCOStore.shared.query(episode)
                    results = try await NCOPrograms.search(target)
                    message = results.isEmpty ? "一致する放送がありません" : "放送を選択してください"
                } catch { message = error.localizedDescription }
            }
        }
        Text("日時だけで指定した実況は合成できません。").font(.caption)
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

    private func download(_ candidate: NCOCandidate? = nil, latest: Bool = false, rematch: Bool = false, xml: Data? = nil) {
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do {
                var target = episode
                if episode.duration == nil { target = await NCODownloads.measured(episode) }
                let record = try await NCOStore.shared.refresh(target, source: source, selection: candidate,
                                                               latest: latest, rematch: rematch, xml: xml)
                message = "通常分の新規 \(record.added) 件 ・ 累計 \(record.count) 件を保存しました"
                results = []
                revision += 1
            } catch {
                message = (candidate?.source ?? source).rawValue + " ・ " + error.localizedDescription
                if case NCOError.ambiguous(let choices) = error { results = choices }
            }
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
    @State private var rematch = false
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
                    Toggle("保存済みの候補を再照合", isOn: $rematch).switchTint()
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
                    let target = await NCODownloads.measured(ep)
                    _ = try await NCOStore.shared.refresh(target, source: source, latest: true, rematch: rematch)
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
