# CollabIsland

English · [中文](README.zh-CN.md)

**When several AI agents work together, see at a glance — right in your notch — who is working, who handed work to whom, and how much quota is left.**

CollabIsland is a small macOS app that lives on both sides of the notch (or as a floating bar on screens without one). It's built to sit alongside AI coding agents such as Claude, GPT (Codex) and Gemini (Antigravity).

<!-- demo video / GIF goes here -->

## What it does

- **Status at a glance** — each agent's icon sits beside the notch and animates by state: writing, waiting on someone, reviewing, error, lost. Idle icons stay quietly dimmed.
- **See the handoffs** — when one agent hands work to another, the icon flies across the notch, and flies back when the result returns.
- **Hover for details** — hover the notch to expand the step chain for the current round (who went first, what ran in parallel, how long each took) plus every agent's quota.
- **Quota you can trust** — 5-hour limits show as 5 segments, weekly-only plans as a single bar, each with its next reset time. Stale data fades out instead of pretending to be current.
- **Claude as the orchestrator** — Claude can hand technical work to GPT and planning/design to Gemini. In Claude Code, handoffs are recorded automatically via hooks.
- **Works in Claude Desktop too** — a built-in local MCP connector lets regular Claude Desktop chats and Projects call GPT and Gemini. Long jobs are submit-then-fetch, so they don't hit tool timeouts.
- **You approve every file change** — project access has two levels: read-only and collaborate. In collaborate mode, GPT/Gemini edit a copy; CollabIsland shows you a per-file diff, and nothing touches your project until you click *Apply*. Applied changes can be undone.

## Requirements

- macOS 14+, Swift 5.9+ (Xcode or the Command Line Tools) to build.
- **Each agent's CLI installed and signed in** — handoffs and quota are read from them:
  - GPT: [Codex CLI](https://github.com/openai/codex)
  - Gemini: Antigravity CLI (`agy`)
  - Claude: terminal [Claude Code](https://docs.claude.com/en/docs/claude-code)
- Agents whose CLI isn't installed simply show no quota and can't receive work.
- The interface is currently in Chinese; menu names below are translated.
- You supply the agent icons yourself (you can extract them from apps already installed on your Mac). CollabIsland ships no vendor logos.

## Install

```bash
git clone https://github.com/HystelleHe/collab-island.git
cd collab-island/app
./build.sh
```

`build.sh` builds and installs to `~/Applications/CollabIsland.app`; then run `open ~/Applications/CollabIsland.app`. Use `./build.sh --no-install` to only package into `app/build/`.

## Get started in three steps

1. **Icons and order** — right-click the notch → Settings → Agent. Pick an icon for each agent (from an installed app or an image), drag to reorder, and star the orchestrator.
2. **Connect Claude Code** — Settings → Integrations → Claude Code → Connect. From then on, Claude Code in any terminal shows up in the notch.
3. **Connect Claude Desktop (optional)** — click *Connect Claude* on the same page. If Claude is running, the change applies the next time you quit it, or click *Restart Claude now*. Then drag the project folders you want the agents to access into *Project access*. Access is read-only by default; switch a project to *Collaborate* when you want them to edit files.

Want a preview first? Settings → General → Play demo.

## Automatic Claude quota

Add this to `~/.claude/settings.json` and terminal Claude Code will sync its quota to CollabIsland after every reply:

```json
{
  "statusLine": {
    "type": "command",
    "command": "<repo path>/scripts/collab_quota.sh --claude-statusline"
  }
}
```

If you already have a status line, pipe the same input into this command from your script.

## Claude as orchestrator (optional)

`examples/CLAUDE.md` is a routing template: Claude breaks down and accepts work, hands technical design and code to GPT, and hands direction, design and copywriting to Gemini. Copy it into your project and adapt it. `scripts/ask_gpt.sh` and `scripts/ask_gemini.sh` are the matching wrappers; they log handoffs so the notch can show them.

## Security

- When Claude Desktop calls GPT or Gemini, they run inside a macOS sandbox and can only read a copy of the projects you've granted. They can't run arbitrary commands, download from the web, or write outside the granted folder.
- Collaborate-mode changes must be approved by you in CollabIsland's window; agents can't approve their own changes. Before applying, CollabIsland checks whether files changed underneath and stops on conflicts.
- When connecting or disconnecting, CollabIsland only adds or removes its own config entries, and backs up the file first.

More in [docs/](docs/).

## Development

See [docs/development.md](docs/development.md).

## Credits & license

- The notch window is based on [DynamicNotchKit](https://github.com/MrKai77/DynamicNotchKit) (MIT, © Kai Azim), with modifications — see THIRD_PARTY_NOTICES.
- CollabIsland is released under the MIT License.
- Claude, GPT, Codex, Gemini, Antigravity and other names are trademarks of their respective owners. This project is not affiliated with them.
