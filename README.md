# Argus-Custom

[Argus](https://github.com/Ray-lea/Argus)（上流ベース `0.10.0` / 表示 `21.0` / ライセンス: `AGPL-3.0-or-later`）に、動的背景画像・透過 UI、リモート監視サーバー、iOS クライアント、読み取り専用 CLI / MCP サーバーなどを追加した改造版リポジトリです。

> 本リポジトリは上流 [Ray-lea/Argus](https://github.com/Ray-lea/Argus) を改変した非公式のカスタム版です（改変日: 2026-12-29）。元の著作権表示およびライセンスを継承しています。

---

## ライセンス

- 本リポジトリ全体（`Argus/`・`Argus-iOS/`）は **[GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`)](LICENSE)** の下で公開されています。
- 上流のサードパーティコンポーネント一覧およびライセンス本文は [Argus/THIRD-PARTY-NOTICES.txt](Argus/THIRD-PARTY-NOTICES.txt) にあります。
- 本カスタム版で追加した Rust クレート（`tokio-tungstenite`, `tungstenite`, `qrcode`）のライセンス一覧は [THIRD-PARTY-NOTICES-CUSTOM.txt](THIRD-PARTY-NOTICES-CUSTOM.txt) を参照してください。
- 無保証（AS IS）で提供されます。詳細は [LICENSE](LICENSE) 第 15・16 条をご確認ください。

---

## ディレクトリ構成

| パス | 内容 |
| --- | --- |
| `Argus/` | PC 版 Rust + GPUI ソース一式（`crates/argus-cli/` を含む） |
| `Argus-iOS/` | SwiftUI / Swift Charts 製 iOS リモート監視クライアント |
| `LICENSE` | `AGPL-3.0-or-later` ライセンス本文 |
| `THIRD-PARTY-NOTICES-CUSTOM.txt` | 本カスタム版で追加した依存クレートのライセンス一覧 |
| `scripts/sync-from-workspace.ps1` / `sync-sources.bat` | 上流作業フォルダからクリーンなソースのみを同期するスクリプト |

---

## 主な改変・追加内容

- **動的背景画像・透過 UI**（`Argus/src-gpui/src/frontend/bg_image.rs` 等）
  - 実行ファイルと同階層の `bg/` フォルダから画像（`png` / `jpg` / `jpeg` / `gif` / `bmp` / `webp`）と `config.json` を読み込み、背景表示・透過 UI・自動リロードに対応します。
- **リモート監視・操作サーバー**（`Argus/src-gpui/src/remote.rs`、`Argus/src-gpui/src/frontend/pages/settings/remote.rs`）
  - 既定ポート `19420` で HTTP / WebSocket を待ち受け、Tailscale IP 自動検出・トークン認証・設定画面の QR コード接続に対応します。
  - AGPL 第 13 条に基づき、ネットワーク経由で利用する方も本リポジトリから対応するソースコードを取得できます。
- **iOS クライアント**（`Argus-iOS/`）
  - 上記リモートサーバーに接続して PC の稼働状況やプロセス・ネットワークを閲覧・操作できる SwiftUI アプリです。外部パッケージ依存はありません。
- **読み取り専用 CLI / MCP サーバー**（`Argus/crates/argus-cli/`）
  - GUI を起動せずに CPU・メモリ・GPU・プロセス・ウィンドウ・ハンドル・I/O・ネットワーク情報を JSON / MCP で出力します。
- **表示中・非アクティブ時の自動メモリトリム**
  - ウィンドウが非アクティブなまま 10 秒経過すると、グラフ更新を止めずに未使用メモリを OS へ返却します。
- **公式版との共存・表示バージョン調整**
  - 既定のアプリ識別子を `dev.argus.taskmanager.custom` に変更し、公式版 Argus と競合せずに共存できます。
  - 画面表示バージョンは `21.0`、内部パッケージバージョンは上流の `0.10.0`（特権サービス IPC 第 15 版）を維持しています。
- **v0.10.0 追従**
  - `remote.rs` の CPU コア設定（`cpu_sets`）を、上流の `CoreChange` / `Processors` + `set_cores` API へ適合させました（`"all"` / `"performance"` / `"efficient"` の互換を維持）。
  - 公式 MCP（`argus.exe --mcp`）の強化に伴い、`argus-cli` は詳細センサー・TCP/UDP 接続・ウィンドウ一覧・ハンドル/I/O ランキング・GUI 非起動時の単発診断に補完利用する構成です。

---

## ビルド方法

### PC 版（`argus.exe` / `argus-cli.exe`）

`Argus/` ディレクトリ内で実行します。

```powershell
# 本体（クイックビルド）
node scripts/build.mjs --quick

# 本体（差分ビルド）
node scripts/build.mjs --quick --skip-helpers

# CLI / MCP サーバー
cargo build --profile quick -p argus-cli
```

ビルド成果物は `Argus/target/quick/` に出力されます。初回起動時に実行ファイルと同階層へ `bg/` と `remote/config.json`（ランダム生成トークン付き）が自動作成されます。

### iOS 版（`Argus-iOS/`）

`Argus-iOS/Package.swift` を用いて、xtool または Xcode でビルドします。無署名 IPA を実機へ導入する場合は AltStore / SideStore / Sideloadly 等を利用してください。

---

## 同期スクリプトについて

兄弟ディレクトリに上流作業用フォルダ `Argus/`（中に `Argus/` と `Argus-iOS/` がある構成）を置いている場合、`sync-sources.bat` を実行すると `.git/`・`target/`・`.build/`・ローカル設定ファイルなどを除外したクリーンなソースだけがこのフォルダへ同期されます。

---

## クレジット

- 上流プロジェクト: [Argus](https://github.com/Ray-lea/Argus)（`AGPL-3.0-or-later`）
