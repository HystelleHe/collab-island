# 协同岛 CollabIsland

[English](README.md) · 中文

**让几个 AI 一起干活时，你能在刘海上一眼看清：谁在干活、活交给了谁、还剩多少额度。**

协同岛是一个 macOS 小工具。它住在刘海两侧（没有刘海的屏幕上是一条悬浮条），用来配合 Claude、GPT（Codex）、Gemini（Antigravity）这些 AI 编程助手一起使用。

<!-- 这里放演示视频或 GIF -->

## 它能做什么

- **一眼看状态**：刘海两侧是各个 AI 的图标，用不同的动效表示状态：写代码、等别人、审查、出错、失联。没事的时候图标安静地暗着。
- **看见交接**：一个 AI 把活派给另一个时，图标会"飞"过刘海；活交回来时再飞回去。
- **悬停看详情**：鼠标停在刘海上，展开这一轮的步骤链（谁先做、谁并行、各花了多久）和每家的额度。
- **额度一目了然**：有 5 小时额度的显示成 5 格，只有周额度的显示成一整条；旁边是下次重置的时间。数据过期会自动变淡，不会拿旧数字冒充现在。
- **让 Claude 当主控**：Claude 可以把技术活派给 GPT、把方案和设计派给 Gemini。在 Claude Code 里，交接会通过钩子自动记录。
- **Claude 桌面端也能用**：内置一个本地连接器（MCP），在 Claude 桌面端的普通对话和项目里也能调用 GPT 和 Gemini。耗时长的任务先提交、再取结果，不怕超时。
- **改文件先过你这关**：项目授权分两档：只读和协作。协作模式下，GPT、Gemini 的改动先在副本里完成，协同岛弹窗给你看逐文件的差异，你点"应用改动"才会写进项目，应用后也能一键撤销。

## 使用前提

- macOS 14 及以上，需要 Swift 5.9+（安装 Xcode 或 Command Line Tools 即可）来编译。
- **需要在本机安装并登录各家的命令行版**，协同岛的交接记录和额度都从这些命令行版读取：
  - GPT：[Codex CLI](https://github.com/openai/codex)
  - Gemini：Antigravity CLI（`agy`）
  - Claude：终端版 [Claude Code](https://docs.claude.com/en/docs/claude-code)
- 没装的那一家不会显示额度，也不能被派活。
- 各家的图标需要你自己提供（可以直接从本机已安装的 App 里提取）。协同岛不附带任何厂商图标。

## 安装

```bash
git clone https://github.com/HystelleHe/collab-island.git
cd collab-island/app
./build.sh
```

`build.sh` 会编译并安装到 `~/Applications/CollabIsland.app`，然后运行 `open ~/Applications/CollabIsland.app` 打开。只想打包不安装，用 `./build.sh --no-install`，包在 `app/build/` 里。

## 上手三步

1. **设置图标和顺序**：右键刘海 → 设置 → Agent。为每个 AI 选择图标（从已安装的 App 提取或上传图片），拖动调整左右顺序，点星标选出主控。
2. **接入 Claude Code**：设置 → 接入 → Claude Code → 接入。之后在任何终端里用 Claude Code，刘海都能看到它在干活和派活。
3. **接入 Claude 桌面端（可选）**：在同一页点"接入 Claude"。Claude 正开着时，会等你下次退出 Claude 时生效，也可以点"现在重启 Claude"。然后把要让 AI 访问的项目文件夹拖进"项目授权"，默认只读，需要它们改文件时再切到"协作"。

想先看效果：设置 → 通用 → 播放演示。

## Claude 额度自动更新

在 `~/.claude/settings.json` 里加上下面这段，终端版 Claude Code 每次回复后都会把额度同步给协同岛：

```json
{
  "statusLine": {
    "type": "command",
    "command": "<仓库路径>/scripts/collab_quota.sh --claude-statusline"
  }
}
```

如果你已经有自己的 statusLine，可以在你的脚本里把同一份输入也转给这个命令。

## 让 Claude 当主控（可选）

`examples/CLAUDE.md` 是一份调度规则模板：Claude 负责拆任务和验收，把技术方案和写代码交给 GPT，把方向性方案、设计和文案交给 Gemini。复制到你的项目里，按自己的习惯改就行。`scripts/` 里的 `ask_gpt.sh`、`ask_gemini.sh` 是对应的调用脚本，它们会自动记录交接，让刘海显示出来。

## 安全

- 桌面端调用 GPT、Gemini 时，它们运行在 macOS 沙箱里，只能读你授权的项目副本，不能运行任意命令、联网下载或写授权目录之外的文件。
- 协作模式下的改动必须由你在协同岛的窗口里确认，AI 自己无法批准；应用前会核对文件是否被别人改过，有冲突就停下。
- 接入或断开时，协同岛只增删自己的配置项，改之前会先备份。

更多细节见 [docs/](docs/)。

## 开发

见 [docs/development.md](docs/development.md)。

## 致谢与许可

- 刘海窗口基于 [DynamicNotchKit](https://github.com/MrKai77/DynamicNotchKit)（MIT，© Kai Azim），有修改，详见 THIRD_PARTY_NOTICES。
- 协同岛以 MIT 许可开源。
- Claude、GPT、Codex、Gemini、Antigravity 等名称为其各自所有者的商标，本项目与它们无关联。
