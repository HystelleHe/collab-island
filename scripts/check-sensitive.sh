#!/usr/bin/env bash
# 扫描会被发布的文件，不打印命中的内容。已追踪的文件即使命中 .gitignore 也会检查。
set -euo pipefail
cd -- "$(dirname "$0")/.."
export LC_ALL=C

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1 && [[ -d .collab-git ]]; then
  export GIT_DIR="$PWD/.collab-git" GIT_WORK_TREE="$PWD"
fi

case "${1:-}" in
  "") list=(--cached --others --exclude-standard) ;;
  --staged)
    list=(--stage)
    mkdir -p app/.build
    buffer="$(mktemp app/.build/sensitive.XXXXXX)"
    trap 'rm -f -- "$buffer"' EXIT
    ;;
  *) printf '用法: %s [--staged]\n' "$0" >&2; exit 2 ;;
esac

private_names='[h]yst[e]lle|[w]en[d]y'
identity="[/]Users/[^/[:space:]\"']+|$private_names|[[:alnum:]_.%+-]+@[[:alnum:].-]+\.[[:alpha:]]{2,}"
device='[[:alnum:]_][[:alnum:]_-]*\.local([^[:alnum:]_/-]|$)|[[:alnum:]_]+[-_](MacBook([-_]?Pro|[-_]?Air)?|iMac|Mac[-_]?mini|Mac[-_]?Studio|Mac[-_]?Pro)([^[:alnum:]_/-]|$)'
identifier='[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}|(^|[^[:alnum:]_])[[:xdigit:]]{32,}([^[:alnum:]_]|$)|session[-_][[:alnum:]_-]{18,}'
credentials='sk-[[:alnum:]_-]{12,}|(gh[pousr]_|github_pat_|glpat-|xox[baprs]-|AIza|gsk_|figd_|hf_|ya29\.)[[:alnum:]_.-]{12,}|(AKIA|ASIA)[[:alnum:]]{16}|eyJ[[:alnum:]_-]{8,}\.[[:alnum:]_-]{8,}\.[[:alnum:]_-]{8,}|-----BEGIN ([A-Z]+ )?PRIVATE KEY-----|Bearer[[:space:]]+[[:alnum:]_+/.-]{16,}'
assignments="(api[_ -]?key|access[_ -]?token|refresh[_ -]?token|client[_ -]?secret|password|session[_ -]?id|job[_ -]?id)[\"']?[[:space:]]*[:=][[:space:]]*[\"']?[[:alnum:]_+/-]{18,}"
filename='(^|/)([^/]*(events\.jsonl|quota\.json)|\.env([^/]*|$)|credentials?\.json|auth\.json|project-grants\.json|claude_desktop_config\.json|id_(rsa|ed25519)|[^/]+\.iconset)(/|$)|\.(jsonl|log|pem|p12|pfx|key|sqlite[[:alnum:]-]*|png|jpe?g|gif|webp|svg|ico|icns|pdf|mp4|mov|zip|tar|gz|dmg)(/|$)'
# 拆分校验值，避免把公开的图标校验值当成凭据。
icon_sha='7db3f1e4a18d2b8a2a598f6c'
icon_sha+='fc21250aed701248ce33458b'
icon_sha+='03901f4a15427944'

# 管道保留 Git 清单或 blob 读取的错误退出码。
git ls-files "${list[@]}" -z | (
  scanned=0
  failures=0
  while IFS= read -r -d '' record; do
    scanned=$((scanned + 1))
    file="$record"
    if [[ -n "${buffer:-}" ]]; then file="${record#*$'\t'}"; fi
    if printf '%s\n' "$file" | grep -Eiq -e "$identity" -e "$device" -e "$identifier" -e "$credentials"; then
      printf 'FAIL 文件 #%d 的路径含敏感模式\n' "$scanned" >&2
      failures=$((failures + 1))
      continue
    fi
    if [[ -n "${buffer:-}" ]]; then
      read -r mode blob stage <<< "${record%%$'\t'*}"
      if [[ "$stage" != 0 || ( "$mode" != 100644 && "$mode" != 100755 ) ]]; then
        printf 'FAIL %s（暂存项未合并或并非普通文件）\n' "$file" >&2
        failures=$((failures + 1))
        continue
      fi
      git cat-file blob "$blob" > "$buffer" || exit 2
      source="$buffer"
    elif [[ -L "$file" || ! -f "$file" ]]; then
      printf 'FAIL %s（符号链接、非普通文件或工作树缺失）\n' "$file" >&2
      failures=$((failures + 1))
      continue
    else
      source="$file"
    fi
    if [[ "$file" == app/Resources/AppIcon.icns ]]; then
      if [[ "$(shasum -a 256 < "$source")" == "$icon_sha  -" ]]; then continue; fi
      printf 'FAIL %s（自制图标校验值不符）\n' "$file" >&2
      failures=$((failures + 1))
      continue
    fi
    if printf '%s\n' "$file" | grep -Eiq "$filename" || [[ "$(file -b --mime-encoding -- "$source")" == binary ]]; then
      printf 'FAIL %s（用户数据、媒体或二进制文件）\n' "$file" >&2
      failures=$((failures + 1))
      continue
    fi
    # 只豁免根 MIT 许可证要求保留的一行公开署名。
    if matches="$(grep -aniE -e "$identity" -e "$device" -e "$identifier" -e "$credentials" -e "$assignments" -- "$source")"; then
      if [[ "$file" == LICENSE && "$matches" == "3:Copyright (c) 2026 Hyst"[e]"lleHe" ]]; then continue; fi
      # 公开仓库地址里的 GitHub 用户名本身是公开信息，豁免这一种写法。
      matches="$(printf '%s\n' "$matches" | grep -v 'github\.com/Hyst[e]lleHe/collab-island' || true)"
      if [[ -z "$matches" ]]; then continue; fi
      printf 'FAIL %s（敏感模式，行 %s）\n' "$file" "$(printf '%s\n' "$matches" | cut -d: -f1 | paste -sd, -)" >&2
      failures=$((failures + 1))
    elif [[ $? != 1 ]]; then
      printf 'FAIL %s（扫描失败）\n' "$file" >&2
      failures=$((failures + 1))
    fi
  done
  if (( failures > 0 || scanned == 0 )); then
    printf '敏感检查未通过（扫描 %d，问题 %d）\n' "$scanned" "$failures" >&2
    exit 1
  fi
  printf '敏感检查通过（扫描 %d 个文件，0 项命中）\n' "$scanned"
)
