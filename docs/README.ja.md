# <img src="../Resources/Assets.xcassets/AppIcon.appiconset/icon_128x128.png" width="48" alt="" align="center"> Read Text

[English](../README.md) · [简体中文](README.zh-CN.md) · **日本語**

Mac でテキストを選択し、<kbd>Control</kbd> + <kbd>Option</kbd> + <kbd>R</kbd> を押すと、読み上げが始まります。英語と中国語では、元の画面で読み上げ中の単語や文をハイライトで追えます。クリップボードの内容は変わりません。

## Mac にインストールする

**Apple シリコン · macOS 27 以降** · [リリースノート](https://github.com/jiediking/ReadText/releases/tag/v0.1.9) · [SHA-256 チェックサム](https://github.com/jiediking/ReadText/releases/download/v0.1.9/SHA256SUMS.txt)

**[DMG をダウンロード（v0.1.9）](https://github.com/jiediking/ReadText/releases/download/v0.1.9/Read-Text-0.1.9-macOS-arm64.dmg)** して開き、**Read Text** を「アプリケーション」フォルダにドラッグします。

**ターミナルからインストール・更新** · 同じコマンドをもう一度実行すると更新できます。最新ビルドなら DMG のダウンロードを省略します。[インストーラ](https://github.com/jiediking/ReadText/releases/latest/download/install.sh)は DMG をダウンロードし、チェックサムとアプリの署名を検証してから、Read Text を `/Applications` にコピーします。

```sh
curl -fsSL https://github.com/jiediking/ReadText/releases/latest/download/install.sh | bash
```

「アプリケーション」から **Read Text** を開きます。このバージョンは Apple の公証を受けていません。macOS のセキュリティに関するメッセージを確認してください。

<details>
<summary><strong>更新とアンインストール</strong></summary>

**v0.1.8 から更新する場合**は、上記の DMG またはターミナルのコマンドをお使いください。アプリ内での更新確認は v0.1.9 から利用できます。

波形アイコンのメニューで「アップデートを確認…」（**Check for Updates…**）を選ぶと、GitHub で最新の安定版を確認できます。新しいバージョンがある場合は「リリースを表示」（**View Release**）から公式リリースページを開けます。インストーラだけの変更は更新通知の対象外です。バックグラウンドでの更新確認や自動インストールは行いません。

必要な音声を保存してから更新してください。起動中のアプリは更新時に終了し、更新後に再び開きます。インストーラの対象はシステムの「アプリケーション」と旧版の `~/Applications` です。別の場所にあるコピーは先に終了してください。

**アプリだけを削除**します。設定、キーチェーン項目、音声の実行環境、モデル、音声は再インストール時に使えます。

```sh
curl -fsSL https://github.com/jiediking/ReadText/releases/latest/download/install.sh | bash -s -- uninstall
```

**アプリと管理データを削除**します。通常のアンインストール後でも実行できます。現在のアカウントの設定、ローカルに保存した OpenAI キー、管理対象の実行環境、キャッシュ、音声、MLX Audio と Voicebox の共有モデルも削除されます。別のコピーで使用中の場合はキャンセルしてください。

**音声をバックアップし、一覧にあるすべてのフォルダから個人ファイルを移動してください。** パスと容量の目安を確認してから、ターミナルで `PURGE` と入力してください。一覧にあるフォルダの中身も削除されます。`Local Speech/tools/` 内で識別できないファイルは残ることがあります。古いインストーラでは Python 環境全体が残る場合があります。書き出した MP3 と外部モデルは一覧にない場所に保存してください。アクセシビリティの許可はシステム設定で別途削除できます。

```sh
curl -fsSL https://github.com/jiediking/ReadText/releases/latest/download/install.sh | bash -s -- purge
```

</details>

![再生イメージ。読み上げ中の単語がオレンジ色でハイライトされ、メニューバーの波形の下にミニプレーヤーが表示されています](reading.svg)

*再生イメージ · 読み上げ中は青い波形が動きます。ページを開いたまま、一時停止、先頭からの再生、再生位置の変更ができます。*

<details>
<summary><strong>Mac でテスト版をビルドする</strong></summary>

Xcode 27 とそのコマンドラインツール、Python 3.12、インターネット接続が必要です。ターミナルで Git からクローンしたプロジェクトのルートディレクトリに移動し、次のコマンドを実行します。

```sh
/bin/zsh -f Scripts/package.sh --candidate && open .build/private-candidate
```

DMG を開き、書き込み可能な専用フォルダにアプリをコピーして、そこから起動します。これで既存のアプリの上書きを防げます。テスト版の表示名は **Read Text Candidate** です。ローカル音声のデータは、初期設定ではアプリと同じフォルダに保存されます。DMG 内のアプリにはアドホック署名が付いていますが、Apple の公証は受けていません。詳しくは[ビルドガイド](CONTRIBUTING.md)をご覧ください。

</details>

## はじめての読み上げ

### 1. 読み上げサービスを選ぶ

初回起動時に「設定」の「読み上げ」（**Settings → Reading**）が開きます。表示されない場合は、メニューバーの波形アイコンをクリックし、「読み上げサービスを選択」（**Choose a Reading Source**）を選びます。既定の表示言語は英語です。設定の先頭にある「表示言語」（**App Language**）で「日本語」または「简体中文」を選ぶと、すぐに表示が切り替わります。次回の起動時も選んだ言語で表示されます。

日本語表示は現在のソースからビルドしたアプリで利用できます。配布中の v0.1.9 の表示言語は英語と簡体字中国語です。表示言語を変えても、選択した声は変わりません。ハイライトは英語と中国語に対応しています。

| やりたいこと | 選ぶ項目 | 最初の操作 |
| --- | --- | --- |
| API キーを使わずに Mac 上で読み上げる | 「ローカル」（**Local**）→ **MLX Audio** | 「MLX Audio をインストール」（**Install MLX Audio**）をクリックします。 |
| API キーを使わずに Voicebox の音声を使う | 「ローカル」（**Local**）→ **Voicebox** | 「Voicebox をインストール」（**Install Voicebox**）をクリックします。 |
| モデルをダウンロードせずにクラウドの音声を使う | **OpenAI** | 「接続とアクセス権」（**Connection & Permissions**）の「プロジェクトの API キー」（**Project API Key**）にキーを入力し、「キーを保存」（**Save Key**）をクリックします。 |

**ローカルで読み上げる**なら、まずは MLX Audio がおすすめです。サービスは 1 つで十分です。実行環境は自動でダウンロードされます。サービスごとに 6 GB の空き容量と、モデルの保存領域を確保してください。

接続後に「おすすめのモデルを確認…」（**Review recommended model…**）をクリックし、**Qwen3-TTS 0.6B CustomVoice** をダウンロードします。準備ができたら、テキストの言語に合う声を選び、手順 2 に進んでください。どちらのローカルサービスも試聴は不要です。

**OpenAI** を選ぶと、Read Text が Mac のキーチェーンにキーを保存します。試聴用の例文や読み上げるテキストは OpenAI に送信され、API の利用料金が発生する場合があります。

### 2. 選択したテキストへのアクセスを許可する

「設定」→「接続とアクセス権」（**Settings → Connection & Permissions**）の「アクセシビリティ」（**Accessibility**）で、「アクセスをリクエスト」（**Request Permission**）をクリックします。Mac の「システム設定」→「プライバシーとセキュリティ」→「アクセシビリティ」で、起動中のアプリをオンにします。テスト版では **Read Text Candidate** を選んでください。このアクセス権を使って、選択したテキストと画面上の位置を取得します。

これでローカルでの読み上げを始められます。OpenAI を選んだ場合は、波形アイコンのメニューで「試聴をスキップ」（**Skip Sample**）を選ぶか、「サンプルを再生」（**Play Sample**）で試聴して「はじめる」（**Get Started**）をクリックします。

### 3. 読み上げとハイライトを試す

**日本語で聴く。** 日本語に対応した音声を選び、次の例文を試してください。日本語のハイライトにはまだ対応していません。

> 朝の光が水面に揺れています。一羽の白鷺が翼を広げ、飛び立ちます。

**英語でハイライトを試す。** 英語に対応した音声を選び、次の例文を試してください。

> Morning light ripples across the water. A white heron lifts its wings and takes flight.

ブラウザかテキストエディットで、試したい例文を選択します。**Control + Option + R** を押すか、波形アイコンのメニューで「選択範囲を読み上げ」（**Read Selection**）を選びます。元のウインドウを最前面にしておきます。英語の例文でハイライトが表示されたら、選択を解除してもハイライトは続きます。

## 再生中にできること

- **文ごとに追う。** 「設定」→「読み上げ」→「読み上げ時のハイライト」（**Settings → Reading → Reading Highlight**）で「単語ごと」（**Word by Word**）から「文ごと」（**Sentence by Sentence**）に切り替えると、すぐに反映されます。
- **もう一度聴く。** 一時停止中もミニプレーヤーは表示されたままです。スライダーで聴きたい位置に戻れます。丸い矢印をクリックすると先頭から再生します。
- **音声を保存する。** 停止時や再生終了時にはミニプレーヤーが閉じます。アプリを終了するまでは、波形アイコンのメニューから再生し直したり、「MP3 を保存」（**Save MP3**）で音声を保存したりできます。保存後に「Finder に表示」（**Show in Finder**）を選ぶとファイルの場所がわかります。

## よくある質問

**音声は聞こえるのにハイライトが表示されないときは？** ハイライトは英語と中国語に対応しています。元のウインドウを最前面にしてください。初回は macOS が音声認識用のデータをダウンロードすることがあります。アプリによってはテキストの位置を取得できないので、上の英語の例文をテキストエディットで試してください。

**ショートカットが反応しないときは？** 起動中のアプリにアクセシビリティのアクセス権があるかを確認し、「設定」→「キーボードショートカット」（**Settings → Keyboard Shortcuts**）を確認してください。「選択範囲を読み上げ」（**Read Selection**）から読み上げられる場合は、ショートカットがほかのアプリと競合している可能性があります。

**MP3 を保存できないときは？** 書き出しには libmp3lame を組み込んだ FFmpeg が必要です。`/opt/homebrew/bin/ffmpeg` または `/usr/local/bin/ffmpeg` にインストールしてください。

<details>
<summary><strong>サービスの切り替え、モデルの管理、実行環境の修復</strong></summary>

波形アイコンのメニューからサービスを切り替えられます。初期設定では、選択中のサービスだけが自動で起動します。起動に失敗した場合は、案内に従って「起動を再試行」（**Retry Startup**）または「実行環境を修復」（**Repair Runtime**）を試してください。「実行環境を更新…」（**Update Runtime…**）を使うとモデルや声のデータを残したまま実行環境を更新できます。

モデルの追加や削除には「モデルを管理…」（**Manage Models…**）を使います。同じリポジトリの同じバージョンのモデルは、両方のサービスで共有できます。共有ファイルを削除すると両方のサービスに影響する場合があります。通常版の保存先は `~/Library/Application Support/Read Text/Local Speech/` です。テスト版は上記の別の場所を使います。

</details>

## 関連情報

[プライバシーとデータの削除](PRIVACY.md) · [セキュリティ上の問題の報告](../SECURITY.md) · [変更履歴](CHANGELOG.md) · [開発への参加](CONTRIBUTING.md)

## ライセンス

Copyright © 2026 jiediking. Read Text 独自のコードには [MIT ライセンス](../LICENSE)が適用されます。[アプリアイコン](../Resources/LocalSpeech/THIRD-PARTY-NOTICES.txt)は Read Text のソフトウェアやソースコードと一緒に再配布できます。アイコン単独での使用には別途許可が必要です。[第三者のコンポーネント、モデル、音声](THIRD-PARTY-NOTICES.md)には、それぞれの利用条件が適用されます。
