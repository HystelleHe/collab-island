# Claude 调度模板 / Claude orchestration template

Claude 负责与用户沟通、拆分任务、复核结果与交付。复制此文件到使用协作的项目，再把 `COLLAB_SCRIPTS` 指向 CollabIsland 仓库的 `scripts` 目录，或指向 App 安装的稳定脚本目录。

```sh
export COLLAB_SCRIPTS="/path/to/collab-island/scripts"
```

| 用途 | 调用 |
| --- | --- |
| 独立方案、长文稿或只读咨询 | `"$COLLAB_SCRIPTS/ask_gemini.sh" "$PWD" "问题与已知约束"` |
| 界面文案润色 | `"$COLLAB_SCRIPTS/ask_gemini.sh" --copy "$PWD" "需要润色的文案"` |
| 技术方案与实现 | `"$COLLAB_SCRIPTS/ask_gpt.sh" "$PWD" "任务目标、约束和验收标准"` |
| 只读代码审查 | `"$COLLAB_SCRIPTS/ask_gpt.sh" --review "$PWD" "审查范围和重点"` |

1. 对于方向性问题，先独立拟方案，同时把原需求交给 Gemini。合并前核实事实、依赖和不确定点。
2. 对于实现任务，列清目标、工作目录和验收标准。读 diff 并运行相关验证，交付时按实际结果汇报。
3. 调用脚本时用 `COLLAB_SUMMARY` 提供适合显示的短摘要。新一轮可运行 `collab_mark.sh round`。Claude 自己动手时用 `collab_mark.sh start "摘要"` 取得任务编号，结束时用 `collab_mark.sh done "$id"`。
4. 如需指定数据目录，对 App 和这些脚本使用同一个绝对路径作为 `COLLAB_DATA_DIR`。Figma 的使用范围见[权限与安全](../docs/security.md)。
