#if os(iOS)
import Foundation
import Combine
import UIKit
import WebKit
import SwiftUI
import UniformTypeIdentifiers

// Separate first-party WebKit profile. The app never reads login form fields,
// cookies or callback parameters. Only a verified site response enables reuse.
@MainActor
final class NCOAccount: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = NCOAccount()
    @Published private(set) var connected = false
    @Published private(set) var problem = ""
    @Published private(set) var host = ""
    @Published private(set) var name = ""
    @Published private(set) var icon: URL?
    @Published private(set) var premium: Bool?
    @Published private(set) var checking = false
    @Published private(set) var clearing = false
    @Published private(set) var persistent = UserDefaults.standard.object(forKey:"nco.account.persist") as? Bool ?? true
    @Published private(set) var web: WKWebView?
    @Published private(set) var popup: WKWebView?
    private var worker: WKWebView?
    private var storage: WKWebsiteDataStore?
    private(set) var generation = UUID()
    private var lastCheck = Date.distantPast
    private var workerFailure = false
    var unverified: Bool { !connected && persistent && UserDefaults.standard.bool(forKey:"nco.account.reuse") }
    private var wanted: Bool { web != nil || connected || (persistent && UserDefaults.standard.bool(forKey:"nco.account.reuse")) }

    var canPersist: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    private func store() -> WKWebsiteDataStore {
        if let storage { return storage }
        let data: WKWebsiteDataStore
        if #available(iOS 17.0, *), persistent {
            // Stable app-specific profile, distinct from extension providers' default store.
            data = WKWebsiteDataStore(forIdentifier: UUID(uuidString:"73F9057D-F740-473F-9CF1-34D2618E46ED")!)
        } else {
            data = .nonPersistent()
        }
        storage = data
        return data
    }

    private func page() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store()
        config.mediaTypesRequiringUserActionForPlayback = .all
        let page = WKWebView(frame:.zero,configuration:config)
        page.navigationDelegate = self
        page.uiDelegate = self
        return page
    }

    private func release(_ page: WKWebView?) {
        page?.navigationDelegate = nil
        page?.uiDelegate = nil
        page?.stopLoading()
    }

    func closePopup() {
        release(popup)
        popup = nil
        host = web?.url?.host ?? ""
    }
    func finishLogin() {
        closePopup()
        release(web)
        web = nil
        host = ""
    }
    func start() {
        guard !clearing else { return }
        finishLogin()
        problem = ""
        let view = page()
        web = view
        view.load(URLRequest(url:URL(string:"https://account.nicovideo.jp/login")!))
    }

    private func resetProfile() {
        connected = false
        name = ""
        icon = nil
        premium = nil
        UserDefaults.standard.removeObject(forKey:"nco.account.reuse")
    }

    func clear(persist: Bool? = nil) async {
        guard !clearing else { return }
        clearing = true
        generation = UUID()
        finishLogin()
        release(worker)
        worker = nil
        resetProfile()
        lastCheck = .distantPast
        let data = store()
        await data.removeData(ofTypes:WKWebsiteDataStore.allWebsiteDataTypes(),modifiedSince:.distantPast)
        storage = nil
        if let persist {
            persistent = persist
            UserDefaults.standard.set(persist,forKey:"nco.account.persist")
        }
        clearing = false
        problem = ""
    }

    // Interactive browsing is independent of the authenticated background worker.
    private func browsingURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        if url.absoluteString == "about:blank" || url.absoluteString == "about:srcdoc" { return true }
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        return url.host?.isEmpty == false
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let interactive = webView === web || webView === popup
        let url = action.request.url
        if interactive {
            guard browsingURL(url) else {
                if action.targetFrame?.isMainFrame != false { problem = "このリンクはWebページではありません" }
                decisionHandler(.cancel)
                return
            }
        } else if action.targetFrame?.isMainFrame == false {
            decisionHandler(url?.scheme == "https" || url?.absoluteString == "about:blank" ? .allow : .cancel)
            return
        } else if !NCOLoginPolicy.allows(url,interactive:false) {
            workerFailure = true
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard webView === (popup ?? web) else { return }
        let prefix = webView.url?.scheme == "http" ? "HTTP · " : ""
        host = prefix + (webView.url?.host ?? "")
        problem = ""
    }

    // Validate the destination of server redirects as well as user actions.
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let interactive = webView === web || webView === popup
        guard response.isForMainFrame else { decisionHandler(.allow); return }
        let url = response.response.url
        guard (interactive ? browsingURL(url) : NCOLoginPolicy.allows(url,interactive:false)) else {
            if !interactive { workerFailure = true }
            problem = "許可されていない認証先への転送を停止しました"
            decisionHandler(.cancel)
            return
        }
        if let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            problem = "ページのエラー（HTTP \(http.statusCode)）"
            if !interactive { workerFailure = true }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard webView === web, action.targetFrame == nil,
              browsingURL(action.request.url) else {
            if webView !== worker { problem = "認証用ウィンドウの遷移先を確認できません" }
            return nil
        }
        closePopup()
        // WebKit's supplied configuration preserves window.opener and form POST callbacks.
        let child = WKWebView(frame:.zero,configuration:configuration)
        child.navigationDelegate = self
        child.uiDelegate = self
        popup = child
        return child
    }

    func webViewDidClose(_ webView: WKWebView) {
        if webView === popup { closePopup() }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === (popup ?? web) else { return }
        if webView.url?.scheme == "https", webView.url?.host == "www.nicovideo.jp" {
            Task { _ = await verify(force:true) }
        }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(webView,error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(webView,error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === worker { workerFailure = true; lastCheck = .distantPast }
        problem = "WebKitの処理が停止しました。ログイン状態を再確認してください"
    }
    private func failed(_ view: WKWebView, _ error: Error) {
        let code = (error as NSError).code
        guard code != NSURLErrorCancelled else { return }
        if view === worker { workerFailure = true }
        problem = "ページの読み込みに失敗しました（\(code)）。通信状態を確認してください"
    }

    private func profile(_ data: [String:Any]) {
        if let text = data["name"] as? String, !text.isEmpty { name = String(text.prefix(100)) }
        if let value = data["premium"] as? Bool { premium = value }
        if let address = data["icon"] as? String, let url = URL(string:address),
           url.scheme == "https", let host = url.host, host.hasSuffix(".nimg.jp"),
           url.user == nil, url.password == nil, url.query == nil || url.query?.allSatisfy(\.isNumber) == true {
            icon = url
        }
    }

    func verify(force: Bool = false) async -> Bool {
        guard !clearing, force || wanted else { return false }
        if checking {
            for _ in 0..<100 where checking {
                if Task.isCancelled { return false }
                try? await Task.sleep(nanoseconds:200_000_000)
            }
            return connected && !checking && !clearing && !workerFailure && Date().timeIntervalSince(lastCheck) < 120
        }
        if !force, connected, !workerFailure, Date().timeIntervalSince(lastCheck) < 120 { return true }
        checking = true
        defer { checking = false }
        let attempt = generation
        lastCheck = .distantPast
        release(worker)
        let view = page()
        worker = view
        workerFailure = false
        let request = URLRequest(url:URL(string:"https://www.nicovideo.jp/")!,
                                 cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:16)
        view.load(request)
        // Check the first-party header supplied by the server. Never infer login from a URL.
        let js = """
        if (location.origin !== 'https://www.nicovideo.jp') return null;
        const parse = (id,key) => JSON.parse(document.getElementById(id)?.getAttribute(key) || 'null');
        const u = parse('CommonHeader','data-common-header')?.initConfig?.user;
        const login = u?.isLogin ?? parse('js-initial-top-page-data','data-environment')?.isLogin;
        if (typeof login !== 'boolean') return null;
        return {login, name:u?.nickname ?? u?.name ?? null, premium:u?.isPremium ?? null,
          icon:u?.iconUrl ?? u?.thumbnailUrl ?? document.querySelector('#CommonHeader img[src*="usericon"]')?.src ?? null};
        """
        for _ in 0..<80 {
            try? await Task.sleep(nanoseconds:200_000_000)
            guard attempt == generation, !Task.isCancelled, worker === view else { return false }
            if workerFailure { break }
            guard view.url?.host == "www.nicovideo.jp" else { continue }
            guard let value = try? await view.callAsyncJavaScript(js,arguments:[:],in:nil,contentWorld:.defaultClient),
                  let reply = value as? [String:Any], let loggedIn = reply["login"] as? Bool else { continue }
            guard attempt == generation else { return false }
            if !loggedIn {
                let previous = wanted && web == nil
                resetProfile()
                problem = previous ? "セッションが失効しました。ログインしてください" : "現在は未ログインです"
                return false
            }
            profile(reply)
            connected = true
            problem = ""
            lastCheck = Date()
            if persistent && canPersist { UserDefaults.standard.set(true,forKey:"nco.account.reuse") }
            return true
        }
        if attempt == generation {
            lastCheck = .distantPast
            if !workerFailure { problem = "公式サイトのログイン状態を確認できませんでした。時間をおいて再確認してください" }
        }
        return false
    }

    // Only request the selected video, in a separate WebKit content world on www.
    func watch(_ id: String) async throws -> Data {
        guard connected, !clearing, let page = worker, page.url?.host == "www.nicovideo.jp",
              page.url?.scheme == "https", id.range(of:#"^(?:so|sm)[0-9]+$"#,options:.regularExpression) != nil else {
            throw NCOError.service("ログイン状態を確認してください")
        }
        try await NCOPacer.shared.check("www.nicovideo.jp")
        let script = """
        if (location.origin !== 'https://www.nicovideo.jp') return null;
        const r = await fetch('/watch/'+encodeURIComponent(video),{credentials:'same-origin',cache:'no-store',redirect:'error'});
        if (!r.ok) return {status:r.status};
        const tag = new DOMParser().parseFromString(await r.text(),'text/html').querySelector('meta[name="server-response"]');
        if (!tag) return null;
        const a=JSON.parse(tag.content)?.data?.response, b=a?.$watchV4?.data ?? a;
        const v=b?.video ?? a?.video, c=b?.comment ?? a?.comment, u=b?.viewer ?? a?.viewer;
        if (v?.id !== video || !c?.nvComment) return null;
        if (!u?.id) return {guest:true};
        const nv=c.nvComment, o=(b.metadata ?? a.metadata)?.jsonLd?.owner;
        const threads=(c.threads ?? []).map(({forkLabel,label,id})=>({forkLabel,label,id}));
        const response={video:{id:v.id,title:v.title,duration:v.duration,count:{comment:v.count?.comment}},
          genre:{label:(b.genre ?? a.genre)?.label},metadata:{jsonLd:{owner:{id:o?.id,type:o?.type}}},
          comment:{threads,nvComment:{server:nv.server,params:nv.params,threadKey:nv.threadKey}}};
        return {name:u.nickname ?? null,premium:u.isPremium ?? null,body:JSON.stringify({data:{response}})};
        """
        let value = try? await page.callAsyncJavaScript(script,arguments:["video":id],in:nil,contentWorld:.defaultClient)
        guard page === worker, connected, let reply = value as? [String:Any] else {
            lastCheck = .distantPast
            throw NCOError.service("認証した視聴情報を確認できません")
        }
        if let status = reply["status"] as? Int {
            if status == 429 { await NCOPacer.shared.throttle("www.nicovideo.jp",retry:nil) }
            if status == 401 { lastCheck = .distantPast }
            throw NCOError.service("視聴ページ HTTP \(status)")
        }
        if reply["guest"] as? Bool == true {
            lastCheck = .distantPast
            _ = await verify(force:true)
            throw NCOError.service("動画の視聴権限またはログイン状態を確認してください")
        }
        profile(reply)
        guard let body = reply["body"] as? String else { throw NCOError.invalid }
        return Data(body.utf8)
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
    @State private var changeMode = false
    @State private var delete = false

    var body: some View {
        Section {
            HStack {
                if let icon = account.icon {
                    AsyncImage(url:icon) { image in image.resizable().scaledToFill() }
                        placeholder: { Image(systemName:"person.crop.circle") }
                        .frame(width:40,height:40).clipShape(Circle())
                } else { Image(systemName:"person.crop.circle").font(.title) }
                VStack(alignment:.leading) {
                    Text(account.connected ? "ログイン済み" : account.unverified ? "保存済み・未確認" : "未ログイン")
                    if !account.name.isEmpty { Text(account.name).font(.subheadline) }
                    if let premium = account.premium { Text(premium ? "プレミアム会員" : "一般会員").font(.caption) }
                }
                Spacer()
                if account.checking || account.clearing { ProgressView() }
            }
            if account.canPersist {
                Toggle("ログイン状態を維持",isOn:Binding(get:{account.persistent},set:{_ in changeMode = true})).switchTint()
            }
            if !account.problem.isEmpty { Text(account.problem).font(.caption).foregroundStyle(.secondary) }
            Button("ログイン状態を確認") { Task { _ = await account.verify(force:true) } }
            if account.connected {
                Button("アカウントを切り替える") {
                    Task { await account.clear(); account.start(); showing = true }
                }
                Button("この端末からログアウト",role:.destructive) { Task { await account.clear() } }
            } else {
                Button("ニコニコ公式サイトでログイン") { account.start(); showing = true }
            }
            Button("ログイン情報を削除",role:.destructive) { delete = true }
        } header: { Text("ニコニコアカウント") } footer: {
            Text(account.canPersist && account.persistent ? "ニコニコ専用のWebKit領域で、公式の有効期限までセッションを再利用します。" : "一時モードではアプリ終了後に再ログインが必要です。")
        }
        .disabled(account.clearing || account.checking)
        .task { _ = await account.verify() }
        .confirmationDialog("保存モードを変更すると現在のログイン情報を削除します",isPresented:$changeMode) {
            Button("変更",role:.destructive) { Task { await account.clear(persist:!account.persistent) } }
        }
        .confirmationDialog("このアプリのニコニコ専用ブラウザから認証データを削除しますか？",isPresented:$delete) {
            Button("削除",role:.destructive) { Task { await account.clear() } }
        }
        .sheet(isPresented:$showing,onDismiss:{
            account.finishLogin()
            if !account.connected { Task { _ = await account.verify(force:true) } }
        }) {
            VStack {
                HStack {
                    Button("閉じる") { showing = false }
                    Spacer()
                    Text(account.host).font(.caption).lineLimit(1)
                    Spacer()
                    Button("確認") {
                        Task { if await account.verify(force:true) { showing = false } }
                    }.disabled(account.checking)
                }.padding(.horizontal)
                if account.popup != nil { Button("認証ウィンドウを閉じる") { account.closePopup() } }
                if account.checking { ProgressView() }
                if !account.problem.isEmpty { Text(account.problem).font(.caption) }
                Text("公式ページで認証後、「確認」を押してください。").font(.caption)
                ZStack {
                    if let page = account.web { NCOSiteView(page:page).id(ObjectIdentifier(page)) }
                    if let child = account.popup { NCOSiteView(page:child).id(ObjectIdentifier(child)) }
                }
            }.padding(.top)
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

private struct NCOBoostStatistics: View {
    let status: NCOProgress
    var body: some View {
        Group {
            Text("動画の通常取得 \(status.normal) 件 ・ 現在 \(status.videoTotal) 件")
            if let ratio = status.achieved {
                Text("動画の実効倍率 \(String(format:"%.2f",ratio)) 倍（現在 ÷ 通常）")
            }
            if let percent = status.percent {
                if status.multiplier > 0 {
                    Text("\(status.multiplier)倍 ・ 動画の目標目安 \(status.target) 件 ・ \(percent) %")
                } else {
                    Text("合計目標 \(status.target) 件 ・ \(percent) %")
                }
            } else {
                Text("ALL ・ 目標上限なし（進捗率は算出不可）")
            }
            ForEach(status.sources.keys.sorted(),id:\.self) { key in
                Text("\(key) ・ 保存 \(status.sources[key] ?? 0) 件")
            }
        }.font(.caption).monospacedDigit()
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
                    ProgressView(value:Double(min(status.measured,status.target)), total:Double(status.target))
                } else { ProgressView() }
                Button("取得を中断") { Task { await NCOStore.shared.pause(episode) } }
            } else {
                HStack {
                    Button(info.resumable ? "続きから再開" : "設定に従って増量") { run(all:false) }
                    Spacer()
                    Button("ALL") { run(all:true) }.font(.headline)
                }.buttonStyle(.borderless).disabled(busy)
            }
            if !status.message.isEmpty {
                VStack(alignment:.leading,spacing:4) {
                    Text(status.running ? status.message : "終了理由 ・ " + status.message).font(.caption)
                    if status.normal > 0 { NCOBoostStatistics(status:status) }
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
            Text("ALLは件数指定なしで保存済みの続きから取得します。日時指定が拒否された場合は公式ログインまたはPCのJSONを使用してください。元の投稿時刻を保持します。")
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
        if all { opts.limit = 0; opts.multiplier = 0 }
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
