# v4 の増量処理と検証結果

## ポプテピピック第1話の実測

日本語タイトル、話数1、副題「出会い」、長さ1,422秒を指定し、Swift の自動照合・取得処理を実行した。ID はテストの期待値として使った。**未ログインでは元動画から2,947件。過去の追加取得は0件**。v3 と同数だった。再放送・かんたんコメントを含めた4本の合算は7,769件。

| 公式配信 | 動画側の総数 | 取得・保存 | うち、かんたん |
|---|---:|---:|---:|
| 初回版 [so32488250](https://www.nicovideo.jp/watch/so32488250) | 454,854 | 2,947 | 428 |
| dアニメ版 [so32535121](https://www.nicovideo.jp/watch/so32535121) | 927 | 918 | 8 |
| リミックス版 [so39443625](https://www.nicovideo.jp/watch/so39443625) | 24,988 | 3,169 | 594 |
| dアニメリミックス版 [so39443710](https://www.nicovideo.jp/watch/so39443710) | 740 | 735 | 33 |

初回版単体の取得率は約0.648%。初回版2本を合わせると3,865件。リミックス版は声優・編集が異なるので合成するには明示的にオンにする。合算値を初回版の取得率には含めていない。動画側の総数は視聴時点のカウンターで、利用者が取得できる全投稿の一覧ではない。

Chrome 拡張8.1の手順に合わせて公式視聴ページの HTML から視聴情報を抽出でき、通常要求は成功した。スレッド単位の日時指定では HTTP 400 / INVALID_TOKEN で停止した。v3 の JSON 取得から HTML に切り替えるだけでは匿名時の拒否は解消しなかった。Chrome 拡張のコードもこのエラーではログインを案内している。本人の一般会員・プレミアム会員・チャンネル会員のログイン状態での実測はない。ログイン後に全件取得が可能か、チャンネル契約が必要かは未確認。視聴権限のない動画を再生する機能や制限を迂回する処理は含めていない。

## 参考にした実装

- [Chrome ウェブストア](https://chromewebstore.google.com/detail/eeanibgekifamcnnieknbhjcoocnpipe) は8.1、2026年10月21日更新。[開発者の解説](https://note.com/tanbatu/n/n3837f4137cd9) と [公開リポジトリ](https://github.com/tanbatu/comment-zouryou/tree/79f809ec0202fbc1bb1cff8d0b769408814f8618) を確認した。Chrome 配布版の取得スクリプトと公開コードは改行をそろえて一致した。MIT ライセンス。
- 10月2日版は [Watch v4 への移行](https://github.com/tanbatu/comment-zouryou/commit/7a4397aa5be6fe2712779fee074bd95bee9bb7af)、[新旧両形式への対応](https://github.com/tanbatu/comment-zouryou/commit/b23d2d28be7bf48acc02a364761a4aafa300e379)、[アクセス制限への対応](https://github.com/tanbatu/comment-zouryou/commit/e36b98f1e63c7994106d7cad44c2327df7543be7) を含む。10月20日の [8.1 修正](https://github.com/tanbatu/comment-zouryou/commit/7494b696ea0b0ea0220df9067a06da1a8c81bde9) は視聴ページの server-response メタタグを優先し、従来の JSON を予備にした。
- 拡張の [ALL ボタン](https://github.com/tanbatu/comment-zouryou/blob/79f809ec0202fbc1bb1cff8d0b769408814f8618/scripts/settings.js) は設定パネルを開く。[読み込み処理](https://github.com/tanbatu/comment-zouryou/blob/79f809ec0202fbc1bb1cff8d0b769408814f8618/scripts/comment-loader.js) で指定倍率に応じて対象スレッドを個別に読み込む。過去の日付を始点にでき、最古の投稿日時を次の要求に使う。ログイン情報を使用できるブラウザーの視聴ページで動く。
- [niconicomments 0.4.1 の V1 パーサー](https://github.com/xpadev-net/niconicomments/blob/c0ad6c7d6efaacb7501228ed2b4bdf7b7cfdf9e1/src/input/v1.ts) を確認した。ライセンスは MIT。v4 では同じ動画内時刻とコマンドを扱い、Shirox の Swift 描画を継続する。Chrome の Canvas 描画やコメントアート処理の完全移植はしていない。

## v4 の動作

- 「ALL」はアプリで直接、指定件数による停止を解除して、対象動画の各スレッドを保存済みの続きから取得する。通常の照合で確認済みかつ有効なニコニコ動画が対象。スレッド別に Threads v1 に when と res_from を指定し、投稿日時を過去へ進める。アプリ側で架空のコメントや繰り返し表示用の複製を作らない。
- 個別の投稿 ID を照合して差分を追加する。取得したデータと再開位置は1ページごとに同一トランザクションで確定する。途中のページで件数上限に達した場合、再開時には同じページを読み、保存済みの ID を除外する。時間が進まないときは飛び越えずに停止する。過去分は通常キャッシュと別の SQLite に保存する。
- 通常版の投稿と新たに追加する投稿を合わせて件数指定を判定する。設定を下げても既存の投稿は消さない。日時指定の拒否、通信失敗、HTTP 429、空き容量不足で中断する場合がある。429 はホスト別に待機し、制限解除後に再開する。EXPIRED_TOKEN では視聴情報を取り直して1度だけ再試行する。INVALID_TOKEN でキーの再発行を繰り返さない。
- 一時ログインは利用者が公式ドメインの HTTPS 画面で行う。WebKit の一時セッションを使い、利用者が「使用」を押した後だけ公式サイトの同一オリジンで視聴情報を取得する。アプリからパスワード・Cookie を読み取らず、アカウント認証情報を保存しない。Keychain に長期保存する認証情報もない。スレッドキーは通信処理中のメモリだけで扱う。通常の自動照合・通常取得は匿名のままで、ブラウザーの視聴履歴には増量時のアクセスが反映される場合がある。
- 再生位置の前24秒・後38秒を時刻索引で読み出す。シーク時に新たな範囲をロードする。実際の同時表示は描画上限、NG 条件、端末負荷にも左右される。iOS が停止した場合は最後に確定したページから再開する。常時バックグラウンドで処理を続ける保証はない。

## JSON の相互確認

1. 以前に取得した同話の実投稿2,945件を Chrome 8.1 のフィルター・JSON 組み立て処理に渡した。NG は無効。v4 で2,945件を読み込み、SQLite を開き直して照合すると全件で ID・本文・投稿者 ID・動画内時刻が元データと一致した。再読込の追加は0件。話ごと削除するとテスト用の保存量は1,155,072バイトから0バイトになった。
2. v4 で4本から取得した7,769件を JSON に書き出した。拡張8.1の parseLocalComments で7,769件、ユニーク ID も7,769件。v4 に再インポートすると初回7,769件、2度目の追加は0件。拡張の関数を Node.js で実行した結果で、Chrome の実画面や利用者本人の JSON による試験は未実施。
3. スレッド配列、threads / data.threads のラッパー、投稿の配列を読み込む。1ファイル512 MiBまで。投稿に ID がなければ投稿番号・日時など識別に必要な情報を要求する。破損ファイルで途中まで追加した場合は変更を取り消す。出力は comment-zouryou と owner の配列。元ファイルが通常とかんたんを統合している場合は、後から両者を正確に区別できない。元の通常キャッシュにない投稿日時などの属性は出力時に補作しない。
4. 端末のログイン、数十万件を取得し続けた際の動作、iOS 26 の実機描画、SideStore / LiveContainer での起動は未確認。投稿本文・ユーザー情報を含む実データはリポジトリに含めていない。

## 再検証

macOS のリポジトリ直下で実行する。通常テストは外部通信を行わない。実測用のプログラムは未ログインの公開サービスへリクエストするため、必要なときのみ実行する。

```bash
bash NCO/test.sh
swiftc Shirox/Views/Player/NCO{Client,Match,Store,Archive,Boost}.swift NCO/BoostLive.swift -o build/boost-live
build/boost-live
```

[使い方とインストール手順](README.ja.md) ・ [v3 の比較記録](COVERAGE.ja.md)

## v4 配布物

[実装 e91560b](https://github.com/nikumeat/Shirox/commit/e91560b82d65967513ee1596fa14b11ce39752b7) ・ [Actions 実行結果](https://github.com/nikumeat/Shirox/actions/runs/52674134005) ・ [Artifact](https://github.com/nikumeat/Shirox/actions/runs/52674134005/artifacts/18209957657)

macOS の Xcode 26.6 でテストとビルドが成功した。ダウンロードした ZIP の SHA-256 は GitHub が記録した値と一致した。IPA の圧縮データ、iPhone・iPad の対象設定、arm64 の本体が未署名であること、埋め込みプロビジョニングプロファイルがないこと、増量関連の機能とライセンスの収録を確認した。アプリ内の元のバージョンは 1.0.6 (129)、バンドル ID は com.shirox.app。

- IPA の容量は 27,196,519 バイト。
- IPA の SHA-256 は `2704eccec06fa4e0248c6f73de96529d4fe7c093a80fbc372e16704f3814c13a`。
