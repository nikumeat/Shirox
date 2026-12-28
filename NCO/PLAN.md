# iOS 統合設計
- Shirox f0ab857 の PlayerView は AVPlayerEngine と MPVEngine を切り替える。既存の字幕・操作・拡張機能には手を加えず、画面内に読み取り専用の描画レイヤーを置く。半秒間隔の SwiftUI 時計による再描画を避け、エンジンの現在時刻を直接参照する。
- NCOverlay 07aef36 の searcher、getNiconicoComment、filterNvComment、getJikkyoKakolog、getNicologComment と @midra/nco-utils 1.5.2 の API を Swift へ移植する。ブラウザ DOM、拡張の Cookie、描画用 JS は持ち込まない。
- DownloadManager の完了と削除に連動し、動画とは別に Application Support に保存する。再生と保存のネットワーク要求は再生処理を待たせない。候補変更・削除前の遅延応答を破棄する。
- 取得・照合・キャッシュの Swift テストと実 API 試験を行い、既存 buildipa.sh を macos-26 で実行する。自動リリースは使わない。
