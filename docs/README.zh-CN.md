# <img src="../Resources/Assets.xcassets/AppIcon.appiconset/icon_128x128.png" width="48" alt="" align="center"> Read Text

[English](../README.md) · **简体中文** · [日本語](README.ja.md)

在 Mac 上选中文字，按 <kbd>Control</kbd> + <kbd>Option</kbd> + <kbd>R</kbd> 就能听。朗读中文或英文时，可以在原文中逐词或逐句跟读。无需复制粘贴，剪贴板内容保持不变。

## 在 Mac 上安装

**Apple 芯片 · macOS 27 或更高版本** · [发行说明](https://github.com/jiediking/ReadText/releases/tag/v0.1.11) · [SHA-256 校验文件](https://github.com/jiediking/ReadText/releases/download/v0.1.11/SHA256SUMS.txt)

**[下载 DMG（v0.1.11）](https://github.com/jiediking/ReadText/releases/download/v0.1.11/Read-Text-0.1.11-macOS-arm64.dmg)**，打开后将 **Read Text** 拖到「应用程序」文件夹。

**终端安装或升级** · 再次运行同一条命令即可升级。已是最新构建时会跳过 DMG 下载。[安装脚本](https://github.com/jiediking/ReadText/releases/latest/download/install.sh)会自动下载 DMG，核对校验值和应用签名，再将 Read Text 安装到 `/Applications`。

```sh
curl -fsSL https://github.com/jiediking/ReadText/releases/latest/download/install.sh | bash
```

安装后，从「应用程序」打开 **Read Text**。此版本尚未经 Apple 公证，请留意 macOS 的安全提示。

<details>
<summary><strong>升级与卸载</strong></summary>

从 **v0.1.8** 升级时，请使用上面的 DMG 或终端命令。应用内的「检查更新…」功能从 v0.1.9 开始提供。

点波形菜单里的「检查更新…」即可向 GitHub 查询最新稳定版。发现新版后，点「查看发布页面」即可打开官方发布页。仅更新安装脚本时不会提示升级。应用不会在后台检查或自动安装更新。

升级前请先保存需要的录音，退出其他副本。用 DMG 替换应用前，请先退出 Read Text。终端安装脚本只管理 `/Applications` 和旧版的 `~/Applications`。如果应用正在运行，脚本会先退出应用，升级后重新打开。升级后若无法朗读选区，请看[常见问题](#常见问题)。

**普通卸载**只移除应用，保留设置、钥匙串条目、本地运行环境、模型和声线，方便重装。

```sh
curl -fsSL https://github.com/jiediking/ReadText/releases/latest/download/install.sh | bash -s -- uninstall
```

**彻底卸载**在普通卸载后也可以运行。此操作会删除当前账户的 Read Text 设置、保存在本机的 OpenAI 密钥、托管的运行环境、缓存、声线和 MLX Audio 与 Voicebox 共用的模型。其他副本仍需使用时请取消。

**请先备份声线，并把个人文件移出清单中的所有目录。** 核对路径和预计释放的空间后，再在终端输入 `PURGE` 确认。安装器会删除所列目录中的内容。`Local Speech/tools/` 下无法识别的文件可能会保留，旧版安装器可能跳过整个 Python 环境。请把导出的 MP3 和外部模型保存在所列目录之外。辅助功能授权可在系统设置中单独移除。

```sh
curl -fsSL https://github.com/jiediking/ReadText/releases/latest/download/install.sh | bash -s -- purge
```

</details>

![播放示意图，文档中的当前词带有橙色底纹，菜单栏波形下方显示迷你播放器](reading.svg)

*播放示意 · 朗读时，菜单栏的蓝色波形轻轻起伏。在原文上方就能暂停、重播或拖动进度。*

<details>
<summary><strong>如何在 Mac 上构建测试版</strong></summary>

请准备好 Xcode 27 及其命令行工具、Python 3.12 和网络连接。用终端进入通过 Git 克隆的项目根目录，执行以下命令。

```sh
/bin/zsh -f Scripts/package.sh --candidate && open .build/private-candidate
```

打开 DMG，把应用复制到单独的可写文件夹，从那里启动。这样可以避免覆盖已有的应用。测试版显示为 **Read Text Candidate**，本地语音数据默认保存在应用旁边。DMG 内的应用采用临时签名，尚未经 Apple 公证。详见[构建指南](CONTRIBUTING.md)。

</details>

## 第一次朗读

### 1. 选择朗读服务

首次启动时，Read Text 会自动打开「设置」中的「朗读」区域。如果没看到窗口，点菜单栏的波形图标，选择 **Choose a Reading Source**（选择朗读来源）。界面默认使用英文。在设置顶部的「界面语言」（**App Language**）中选择「简体中文」或「日本語」，界面会立即切换，下次启动时保留所选语言。

从 v0.1.10 开始支持日文界面。切换界面语言会保留当前声线，跟读高亮仍支持中文和英文。

| 你想怎么用 | 选择 | 第一步 |
| --- | --- | --- |
| 在 Mac 上朗读，无需 API 密钥 | **本地 → MLX Audio** | 点「安装 MLX Audio」。 |
| 使用 Voicebox 声线，无需 API 密钥 | **本地 → Voicebox** | 点「安装 Voicebox」。 |
| 使用云端声线，无需下载模型 | **OpenAI** | 在「连接与权限」里填入「项目 API Key」，点「保存密钥」。 |

第一次用**本地朗读**，建议先选 MLX Audio。只装一项服务即可，Read Text 会自动下载运行环境。每项服务请预留 6 GB 空间，模型另计。

连接成功后，点「查看推荐模型…」，确认下载 **Qwen3-TTS 0.6B CustomVoice**。模型就绪后，选一条适合原文语种的声线，继续第 2 步授权。两项本地服务都无需先试听。

如果选 **OpenAI**，Read Text 会自动把密钥存入 Mac 钥匙串。试听用的例句和你选择朗读的文字会发送给 OpenAI，可能产生 API 费用。

### 2. 允许读取选区

Read Text 需要辅助功能权限才能读取选中文字并定位高亮。在应用的「设置 → 连接与权限」中查看「辅助功能」。如果显示「已开启」，无需重复授权。否则按以下步骤操作。

1. 如果看到「请求授权」，点它并按系统提示操作。如果没有出现提示，或者之前已经请求过授权，点「打开辅助功能设置」。
2. 在 Mac 的「系统设置 → 隐私与安全」中打开「设备控制和数据访问」。部分系统将此项称为「辅助功能」。只开启你正在使用的副本，正式版是 **Read Text**，测试版是 **Read Text Candidate**。
3. 返回 Read Text。如果仍未显示「已开启」，点「重新检查」。

授权后，本地服务就能朗读了。如果选了 OpenAI，打开波形菜单，点「跳过试听」，或点「试听这句话」，听完再点「开始使用」。

### 3. 选中这段话试试

> 晨光在水面上轻轻荡漾。一只白鹭展开翅膀，飞向远处。

在浏览器中选中上面两句话，也可以在「文本编辑」里试。按 **Control + Option + R**，或点波形菜单里的「朗读选区」。保持原窗口在前台，看到高亮后就可以取消选区，底纹会继续跟读。

## 边听边读

- **想看完整的一句话？** 在「设置 → 朗读 → 跟读高亮」里把「逐词」改为「逐句」，立即生效。
- **想回听刚才那句？** 暂停后迷你播放器会留在原位。拖动进度条可以回听，点回转箭头可以从头重播。
- **想保存录音？** 停止或自然播完后，迷你播放器会收起。退出应用前，打开波形菜单仍可重播或「保存 MP3」。保存后点「在 Finder 显示」就能找到文件。

## 常见问题

**有声音，为什么没有高亮？** 跟读高亮目前支持中文和英文。请保持原文窗口在前台。首次使用时，macOS 可能需要下载语音资源。有些应用只能提供文字，无法提供文字在屏幕上的位置，可以在「文本编辑」里试读上面的例句。

**升级后无法朗读选区怎么办？** 打开 `/Applications/Read Text.app`，按[第 2 步](#2-允许读取选区)检查权限。如果仍显示「未开启」，点「重新检查」查看当前应用的路径。

- 系统设置的列表中没有这份应用时，点「＋」按路径添加。
- 如果开关已经打开，先保存需要的录音，再退出并重新打开这份应用。
- 如果权限仍未生效，先退出 Read Text。只移除能确认属于旧版的授权条目。重新打开新版应用，按第 2 步再次授权。

**按快捷键没反应怎么办？** 确认权限已开启后，选中上面的例句，在波形菜单中点「朗读选区」或「朗读新选区」。如果能朗读，请检查「设置 → 快捷键」中的按键组合。

**为什么不能保存 MP3？** 导出需要带 libmp3lame 编码器的 FFmpeg，路径为 `/opt/homebrew/bin/ffmpeg` 或 `/usr/local/bin/ffmpeg`。

<details>
<summary><strong>切换服务、管理模型和修复本地环境</strong></summary>

点波形菜单可以切换服务。自动管理默认只启动当前所选服务。启动失败时，按提示选择「重试启动」或「修复运行环境」。「更新运行环境…」会保留模型和声线。

更新或修复运行环境前，请保留旧版应用并备份自定义声线。安装程序会替换运行环境中的程序文件，请先将保存在这些目录里的 MP3 等个人文件移到别处。

**已在使用 Voicebox？** 升级应用会保留现有运行环境。如需安装 v0.1.11 对应的新版依赖，请在「设置 → 朗读」中选择 Voicebox，开启自动管理。等朗读和下载结束后，若出现「更新运行环境…」，点按即可更新。

**需要退回旧版应用？** 如果更新运行环境时校验失败，Read Text 会恢复原来的组件。更新成功后，单独换回旧版应用仍会保留新版运行环境。如果更新 Voicebox 后需要退回 v0.1.10，请按下方步骤使用「修复运行环境」。

1. 等朗读、下载和安装完成后，保存需要的录音，退出所有 Read Text 副本，并停止手动启动的服务。用备份或对应版本的 DMG 恢复旧版应用，再检查辅助功能权限。
2. 如果服务无法启动，请在「设置 → 朗读」中选中该服务，确认已开启自动管理。若出现「修复运行环境」，点按即可重新安装与该版本应用匹配的组件。修复需要联网，并预留 6 GB 可用空间。请勿执行 `purge` 或覆盖整个 `Local Speech` 文件夹。

在「管理模型…」中可以添加或删除模型。两个服务可以共用同一仓库、同一版本的模型，删除共享文件可能影响两项服务。正式版默认将数据保存在 `~/Library/Application Support/Read Text/Local Speech/`，测试版使用上文提到的独立位置。

从 v0.1.11 起，「移除模型…」会检查单个模型文件夹，并将其移到废纸篓。如果文件夹中有多个版本、额外文件或音频导出目录，或者其他应用也在使用该服务，应用可能会停止移除。请将个人文件放在模型缓存之外。

</details>

## 了解更多

[隐私与数据删除](PRIVACY.md) · [安全问题反馈](../SECURITY.md) · [更新记录](CHANGELOG.md) · [参与开发](CONTRIBUTING.md)

## 许可范围

Copyright © 2026 jiediking。Read Text 自有代码采用 [MIT 许可](../LICENSE)。[应用图标](../Resources/LocalSpeech/THIRD-PARTY-NOTICES.txt)可随 Read Text 软件和源码一起再分发，独立使用需要另行许可。[第三方组件、模型及声线](THIRD-PARTY-NOTICES.md)适用各自的条款。
