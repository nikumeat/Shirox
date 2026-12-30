#if os(iOS)
import Foundation
import Combine
import UIKit
import WebKit
import SwiftUI
import UniformTypeIdentifiers

// The user interacts directly with the official HTTPS site. A transient WebKit
// session owns its cookies, never copied to the app, URLSession or disk.
@MainActor
final class NCOAccount: NSObject, ObservableObject, WKNavigationDelegate {
    static let shared = NCOAccount()
    @Published private(set) var connected = false
    @Published private(set) var host = ""
    @Published private(set) var problem = ""
    private(set) var web: WKWebView?
    private let allowed = Set(["www.nicovideo.jp","nicovideo.jp","account.nicovideo.jp","secure.nicovideo.jp","oauth.nicovideo.jp"])

    func start() {
        disconnect()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = .all
        let page = WKWebView(frame:.zero,configuration:config)
        page.navigationDelegate = self
        web = page
        page.load(URLRequest(url:URL(string:"https://account.nicovideo.jp/login")!))
    }

    func disconnect() {
        web?.stopLoading()
        web?.navigationDelegate = nil
        web = nil
        connected = false
        host = ""
        problem = ""
    }

    func useSession() -> Bool {
        guard let web else { return false }
        guard web.url?.host == "www.nicovideo.jp", !web.isLoading else {
            web.load(URLRequest(url:URL(string:"https://www.nicovideo.jp/")!))
            problem = "ニコニコのトップでログイン状態を確認後、もう一度「使用」を押してください"
            return false
        }
        connected = true
        return true
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.targetFrame?.isMainFrame == false { decisionHandler(.allow); return }
        guard let url = action.request.url, url.scheme == "https", let name = url.host, allowed.contains(name),
              url.port == nil || url.port == 443 else {
            problem = "公式サイト以外への移動はこの画面では利用できません"
            decisionHandler(.cancel)
            return
        }
        host = name
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        host = webView.url?.host ?? ""
    }

    // A same-origin request is made only on the official www site and only
    // after consent. The password form, cookies and user profile are never read.
    func watch(_ id: String) async throws -> Data {
        guard connected, let page = web, page.url?.host == "www.nicovideo.jp",
              page.url?.scheme == "https" else { throw NCOError.service("一時セッションが終了しました") }
        try await NCOPacer.shared.check("www.nicovideo.jp")
        let script = """
        if (location.origin !== "https://www.nicovideo.jp") return null;
        const r = await fetch("/watch/" + encodeURIComponent(video), {credentials:"same-origin",cache:"no-store",redirect:"error"});
        if (!r.ok) return String(r.status);
        const html = await r.text();
        const tag = new DOMParser().parseFromString(html,"text/html").querySelector('meta[name="server-response"]');
        if (!tag) return null;
        const a = JSON.parse(tag.content)?.data?.response;
        const b = a?.$watchV4?.data ?? a;
        const v = b?.video ?? a?.video;
        const c = b?.comment ?? a?.comment;
        if (v?.id !== video || !c?.nvComment) return null;
        const nv = c.nvComment;
        const threads = (c.threads ?? []).map(({forkLabel,label,id})=>({forkLabel,label,id}));
        return JSON.stringify({data:{response:{video:{id:v.id},comment:{threads,
          nvComment:{server:nv.server,params:nv.params,threadKey:nv.threadKey}}}}});
        """
        let value = try? await page.callAsyncJavaScript(script, arguments:["video":id], in:nil, contentWorld:.defaultClient)
        guard page === web, connected, let text = value as? String else {
            throw NCOError.service("公式サイトの視聴情報を確認できません。一時ログインをやり直してください")
        }
        if let status = Int(text) {
            if status == 429 { await NCOPacer.shared.throttle("www.nicovideo.jp",retry:nil) }
            throw NCOError.service("視聴ページ HTTP \(status)")
        }
        return Data(text.utf8)
    }
}

private struct NCOSiteView: UIViewRepresentable {
    let page: WKWebView
    func makeUIView(context: Context) -> WKWebView { page }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

@MainActor
struct NCOLoginControls: View {
    @ObservedObject private var account = NCOAccount.shared
    @State private var showing = false
    var body: some View {
        if account.connected {
            Button("一時セッションを終了", role:.destructive) { account.disconnect() }
        } else {
            Button("ニコニコ公式サイトで一時ログイン") {
                account.start()
                showing = true
            }
            .sheet(isPresented:$showing, onDismiss:{
                if !account.connected { account.disconnect() }
            }) {
                VStack {
                    HStack {
                        Button("キャンセル") { showing = false }
                        Spacer()
                        Text(account.host).font(.caption).lineLimit(1)
                        Spacer()
                        Button("使用") { if account.useSession() { showing = false } }
                    }.padding(.horizontal)
                    Text("公式サイトにログイン後「使用」を押してください。アプリの終了でセッションは失われます。")
                        .font(.caption).padding(.horizontal)
                    if !account.problem.isEmpty { Text(account.problem).font(.caption) }
                    if let page = account.web { NCOSiteView(page:page) }
                }.padding(.top)
            }
        }
    }
}

private struct NCOFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let url: URL
    init(url: URL) { self.url = url }
    init(configuration: ReadConfiguration) throws { throw NCOError.invalid }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents:try Data(contentsOf:url,options:.mappedIfSafe))
    }
}

@MainActor
struct NCOBoostControls: View {
    let episode: NCOEpisode
    @AppStorage("nco.revision") private var revision = 0
    @State private var status = NCOProgress()
    @State private var info = NCOArchiveInfo()
    @State private var picking = false
    @State private var exporting = false
    @State private var document: NCOFile?
    @State private var busy = false
    @State private var message = ""
    @State private var confirm = false
    @State private var clear = false
    @State private var name = "comments"

    var body: some View {
        Section {
            if status.running {
                if status.target > 0 {
                    ProgressView(value:Double(min(status.total,status.target)), total:Double(status.target))
                } else { ProgressView() }
                Button("取得を中断") { Task { await NCOStore.shared.pause(episode) } }
            } else {
                HStack {
                    Button(info.resumable ? "続きから再開" : "指定件数まで増量") { run(all:false) }
                    Spacer()
                    Button("ALL") { run(all:true) }.font(.headline)
                }.buttonStyle(.borderless).disabled(busy)
            }
            if !status.message.isEmpty {
                VStack(alignment:.leading,spacing:4) {
                    Text(status.message).font(.caption)
                    Text("過去分 \(status.pages) ページ ・ 今回追加 \(status.added) 件 ・ 保存計 \(status.total) 件").font(.caption)
                }
            }
            if info.total > 0 {
                Text("増量・JSONの追加保存分 \(info.total) 件")
                ForEach(info.sources.keys.sorted(),id:\.self) { source in
                    Text("\(source) ・ \(info.sources[source] ?? 0) 件").font(.caption)
                }
            }
            if busy { ProgressView() }
            Group {
                Button("コメント増量のJSONを読み込む") { confirm = true }
                Button("JSONを書き出す") { export() }
                if info.total > 0 || info.resumable {
                    Button("増量分と再開位置を削除",role:.destructive) { clear = true }
                }
            }.disabled(busy || status.running)
            if !message.isEmpty { Text(message).font(.caption) }
        } header: {
            Text("コメント増量 ・ 第\(episode.number)話")
        } footer: {
            Text("ALLは件数指定なしで保存済みの続きから取得します。日時指定が拒否された場合は一時ログインまたはPCのJSONを使用してください。元の投稿時刻を保持します。")
        }
        .task(id:revision) {
            let store = NCOStore.shared
            info = await store.archiveInfo(episode)
            if let record = await store.read(episode) { name = record.candidate.source == .video ? record.candidate.id : "comments" }
            while !Task.isCancelled {
                let next = await store.state(episode)
                if status.running && !next.running { info = await store.archiveInfo(episode) }
                status = next
                try? await Task.sleep(nanoseconds:800_000_000)
            }
        }
        .confirmationDialog("「\(episode.title)」第\(episode.number)話に追加します。同じ話だけのファイルを選んでください。引用分の出典はJSONから確認できません。",isPresented:$confirm,titleVisibility:.visible) {
            Button("同じ話のJSONを選択") { picking = true }
        }
        .confirmationDialog("増量分と読み込んだJSONを削除しますか？",isPresented:$clear) {
            Button("削除",role:.destructive) {
                Task {
                    do {
                        try await NCOStore.shared.removeArchive(episode)
                        message = "追加分を削除しました"
                        revision += 1
                    } catch { message = error.localizedDescription }
                }
            }
        }
        .fileImporter(isPresented:$picking,allowedContentTypes:[.json]) { result in
            guard case .success(let url) = result else { return }
            busy = true
            message = "JSONを確認中"
            Task {
                defer { busy = false }
                do {
                    message = try await NCOStore.shared.importFile(url,episode:episode)
                    revision += 1
                } catch { message = "読込失敗 ・ " + error.localizedDescription }
            }
        }
        .fileExporter(isPresented:$exporting,document:document,contentType:.json,defaultFilename:name) { result in
            if let file = document { try? FileManager.default.removeItem(at:file.url) }
            document = nil
            switch result {
            case .success: message = "JSONを書き出しました"
            case .failure: message = "書き出しを完了できませんでした"
            }
        }
    }

    private func export() {
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do {
                let file = try await NCOStore.shared.exportFile(episode)
                document = NCOFile(url:file)
                exporting = true
            } catch { message = error.localizedDescription }
        }
    }

    private func run(all: Bool) {
        busy = true
        message = ""
        var opts = NCOFetchOptions.preferences
        opts.boost = true
        if all { opts.limit = 0 }
        Task {
            defer { busy = false; revision += 1 }
            do {
                let ep = await NCODownloads.measured(episode)
                _ = try await NCOStore.shared.refresh(ep,source:.video,latest:true,options:opts)
            } catch { message = error.localizedDescription }
        }
    }
}
#endif
