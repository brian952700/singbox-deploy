#!/usr/bin/env bash
# 保留旧 SS 入口与 SINGBOX_PORT、SINGBOX_PASSWORD，用同一套校验和安装流程。
set -euo pipefail
umask 077
if (( EUID != 0 )); then printf '请以 root 运行\n' >&2; exit 1; fi
if [[ -e /etc/sing-box/config.json ]]; then
    printf '检测到已有配置，未执行安装。管理现有服务请运行 sb。\n' >&2
    exit 1
fi
url=https://raw.githubusercontent.com/brian952700/singbox-deploy/main/install-singbox-yyds.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
curl -fsSL --retry 2 --max-time 90 "$url" -o "$tmp/installer.sh"
[[ -s "$tmp/installer.sh" ]]
bash -n "$tmp/installer.sh"
bash "$tmp/installer.sh" --ss-only
