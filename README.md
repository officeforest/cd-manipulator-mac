# CD Manipulator Kai for macOS (Apple Silicon / arm64)

Windows 向けの名作光学ディスクイメージングツール **「CD Manipulator」**（オリジナル作者: Y.Kanechika 氏）および、その近代化メンテナンスフォークである **[microom/cd-manipulator-kai](https://github.com/microom/cd-manipulator-kai)** に敬意を表し、設計思想を受け継いで **macOS (Apple Silicon / arm64)** 向けにネイティブ実装したフォーク・移植プロジェクトです。

> **Note**: 本プロジェクトは「ディスクを傷めず正確に吸い出す・ハッシュで検証する・イメージの中身をサッと確認する」というアーカイブ・リッピング用途に特化しています。ディスクへのライティング（焼き込み）機能や CDDB タグ付与は意図的にスコープ外とし、専用ツールとの分業を前提としたシンプルで堅牢な構成を採っています。

---

## 謝辞・リスペクト (Acknowledgments)

* **Original Author**: **Y.Kanechika (金近 慶)** 氏 — *CD Manipulator*
  * 長年にわたり日本の PC ユーザーにとって光学メディアバックアップの定番であり続けたオリジナル版の開発とオープンソース公開に深く感謝いたします。
* **Upstream Maintainer**: **[microom](https://github.com/microom)** 氏 — *[cd-manipulator-kai](https://github.com/microom/cd-manipulator-kai)*
  * オリジナルのソースコードを現代の開発環境向けに整理・継承し、本 macOS 版を着想・設計する大きなきっかけを与えてくださったことに心より敬意を表します。

*(上流リポジトリのライセンス条件が適用される箇所については、上流のライセンス表記および著作権表示に従います。公開時は上流の `LICENSE` ファイルもあわせて同梱・継承してください。)*

---

## 主な特徴

* **マルチメディア認識 & TOC 解析**
  * `IOKit` (`SCSITaskDeviceInterface`) + `DiskArbitration` により物理光学ドライブへ直接 MMC/SCSI コマンドを発行。
  * **ISO9660 データ CD (MODE1)**、**CD-DA 混在ハイブリッド CD (Mixed Mode)**、**音楽 CD (CD-DA)**、**MODE2 / XA**、**データ DVD-ROM / BD-ROM** を自動判別し、トラック構成（MSF / LBA 範囲 / 推定サイズ / Volume ID）を表示。
* **用途に応じた高精度リッピング**
  * データ CD / DVD-ROM / BD-ROM 向けの **`.iso` (2048 bytes/sector)** 吸い出し。
  * 混在 CD / 音楽 CD / MODE2 向けの **`.bin + .cue` (RAW 2352 bytes/sector)** 吸い出し。
  * 読み取り速度制御（`MAX` / `8x` / `4x` / `1x`）および安全な中断・排他ロック解放に対応。
* **整合性の自動検証**
  * 吸い出し完了後にイメージファイルの **SHA-1 / MD5** ハッシュ値を自動計算・出力。
* **カーネル拡張不要の BIN+CUE 仮想マウント**
  * macFUSE や DriverKit、特別な Apple Entitlement を必要とせず、アプリ内蔵のローカル WebDAV サーバー + macOS 標準 `mount_webdav` によってユーザー空間のみで `.cue` を Finder にマウント。
  * データトラック（ISO9660 / Joliet）のファイル展開に加え、CD-DA トラックにはオンザフライで 44 バイトの WAV ヘッダを付与し、**そのままコピー・再生可能な `.wav` ファイル**として表示（混在 CD では `Audio Tracks/` 配下、純粋な音楽 CD ではルート直下に展開）。
* **GUI / CLI ハイブリッドバイナリ**
  * 単一の実行バイナリで、引数なし起動ならネイティブ **SwiftUI GUI**、オプション付きなら **フル機能 CLI** として動作。

---

## アーキテクチャと設計上の選択

macOS（特に近年の SIP 有効環境および Apple Silicon）で個人開発ツールを配布・ビルドしやすくするため、以下のアーキテクチャを採用しています。

| レイヤー | 採用技術 | 選定理由 |
| :--- | :--- | :--- |
| **UI / CLI フロントエンド** | Swift / SwiftUI | macOS ネイティブの軽量な GUI と CLI 引数処理を単一バイナリに統合 |
| **光学ドライブ制御コア** | C++ (Swift-C++ Interop) + `IOKit` | `SCSITaskDeviceInterface` を用いて OS ファイルシステム層を介さず生セクタを取得 |
| **仮想マウント** | 内蔵ローカル WebDAV + `mount_webdav` | **FSKit**（`.appex` 構成や署名制約が Command Line Tools 単体ビルドと相性が重い）や **DriverKit / macFUSE**（特別 Entitlement 承認やカーネル拡張導入が必要）を避け、SIP 有効・アドホック署名のまま単一 `.app` で完結させるため |

> **仮想マウント時の挙動について**: WebDAV ベースの仮想ファイルシステムとしてマウントする設計上、Finder 上ではデータファイルおよび `.wav` ファイルとして見えます（iTunes / ミュージック.app から「物理的な音楽 CD ドライブ」としては認識されません）。なお、出力される `.bin + .cue` ファイル自体は標準的な RAW CD イメージですので、`foobar2000` での直接再生や他社ライティングソフトでの CD-R 焼き込みにそのまま利用できます。

---

## インストール方法 (DMG からの導入)

1. [Releases](../../releases) ページから最新の `CDManipulatorKai-vX.Y.Z-macos-arm64.dmg` をダウンロードして開きます。
2. **`CDManipulatorKai.app`** を **`Applications`（アプリケーション）** フォルダへドラッグ＆ドロップします。

### 初回起動時の注意（アドホック署名について）

本アプリは Apple Developer ID による公証（Notarization）ではなくアドホック署名でビルドされている場合、初回起動時に macOS の Gatekeeper により警告が表示されることがあります。その場合は以下のいずれかで起動してください。

* Finder で `/Applications/CDManipulatorKai.app` を **右クリック（Control + クリック）→「開く」** を選択し、確認ダイアログで「開く」を押す。
* またはターミナルで隔離属性（Quarantine）を解除する：

```bash
xattr -dr com.apple.quarantine /Applications/CDManipulatorKai.app
```

---

## 使い方

### 1. GUI モード

`CDManipulatorKai.app` をダブルクリックして起動します。

1. **ドライブとディスクの認識**: 外付け USB / Blu-ray / DVD / CD ドライブを接続してディスクを入れると、自動的にディスク種別とトラック一覧（MSF / LBA / サイズ）が表示されます（切り替わらない場合は **「再検出」** または **「TOC 再読込」** をクリック）。
2. **吸い出し（リッピング）**:
   * 必要に応じて右上の **「速度」**（`MAX` / `8x` / `4x` / `1x`）を選択します。
   * ディスク種別に応じた推奨ボタン（**「ISOとして吸い出し...」** または **「BIN+CUEとして吸い出し...」**）をクリックし、保存先を指定すると吸い出しが始まります。
   * 完了後、下部ログ欄に **SHA-1** および **MD5** ハッシュが出力されます。
3. **BIN+CUE の仮想マウント**:
   * 右上の **「BIN+CUE マウント...」** をクリックして `.cue` ファイルを選択すると、仮想ボリュームとしてマウントされ Finder が自動で開きます。
   * 使い終わったら同位置のアンマウントボタン（またはアプリ終了）で解除できます。

---

### 2. CLI モード

アプリバンドル内の実行バイナリにオプションを渡すと、ターミナル上で完結する CLI ツールとして動作します。普段使いする場合はシンボリックリンクを作っておくと便利です。

```bash
ln -sf /Applications/CDManipulatorKai.app/Contents/MacOS/CDMulatorKai /usr/local/bin/cdmkai
```

#### オプション一覧

```text
使い方:
  CDMulatorKai [オプション]

ドライブ確認・操作:
  -l, --list                 光学ドライブ一覧を表示
  -t, --toc, --inspect       挿入されているディスクの種別とトラック一覧を表示
  -d, --drive <index>        使用するドライブ番号を指定 (既定: 0)
      --eject                ディスクトレイをイジェクト

吸い出し (リッピング):
      --rip-iso <out.iso>    ISO9660 / DVD-ROM / BD-ROM を .iso として吸い出し
      --rip-bincue <out.cue> CD-DA混在 / 音楽CD / MODE2 を .bin + .cue として吸い出し
  -s, --speed <max|8x|4x|1x> 読み取り速度を指定 (既定: max)
      --no-hash              吸い出し完了後の SHA-1 / MD5 自動計算をスキップ
      --hash <file>          指定ファイルの SHA-1 / MD5 を単体計算して表示

仮想マウント (WebDAV ユーザー空間マウント):
  -m, --mount <file.cue>     BIN+CUE をマウント (Ctrl+C で安全にアンマウントして終了)
      --open                 --mount 時に Finder でマウント先を自動的に開く
      --unmount-all          ~/.cdm-mounts 配下のマウントをすべて解除
```

#### CLI 実行例

```bash
# 接続されている光学ドライブを確認
cdmkai --list

# 挿入中ディスクの TOC とトラック一覧を表示
cdmkai --toc

# 音楽 CD / ハイブリッド CD を 8倍速で BIN+CUE 吸い出し（完了後に SHA-1 / MD5 表示）
cdmkai --speed 8x --rip-bincue ~/Desktop/DISC_IMAGE.cue

# データ CD / DVD-ROM / BD-ROM を ISO 吸い出し
cdmkai --rip-iso ~/Desktop/DISC_IMAGE.iso

# 吸い出した CUE イメージをマウントして Finder で開く（Ctrl+C で自動アンマウント）
cdmkai --mount ~/Desktop/DISC_IMAGE.cue --open
```

---

## ソースからのビルド手順

フル Xcode がなくても、**Xcode Command Line Tools** だけでビルドから `.app` バンドル生成、`.dmg` パッケージ作成まで完結します。

### 必要環境
* **macOS**: macOS 14 Sonoma 以降推奨（Apple Silicon / `arm64`）
* **ツールチェーン**: Xcode Command Line Tools (`xcode-select --install`) — Swift 5.9+ / Clang (C++17+)

### ビルドとパッケージ作成

```bash
# リポジトリのクローン
git clone https://github.com/<your-account>/cd-manipulator-kai-mac.git
cd cd-manipulator-kai-mac

# アプリアイコン生成 + リリースビルド + .app バンドル作成 (dist/CDManipulatorKai.app)
make app

# 動作確認（GUI 起動）
make run

# 配布用 DMG パッケージの作成 (dist/CDManipulatorKai-v1.0.0-macos-arm64.dmg)
make dmg
```

バージョン番号を変えて DMG を切りたい場合は `VERSION=1.1.0 make dmg` のように環境変数で指定できます。

---

## スコープ外の機能（非搭載）

* CD / DVD / BD へのライティング（焼き込み）機能
* 特殊コピープロテクト解析、暗号化・著作権保護（CSS / AACS 等）の解除機能
* CDDB / MusicBrainz メタデータ取得および ID3 タグ・アートワーク埋め込み（取り出した WAV や BIN+CUE を後段の音楽管理ソフト・エンコーダへ渡す運用を想定）