#!/usr/bin/env bash
# 卸载 Minecraft 基岩版服务器 + 面板
set -euo pipefail

MC_SERVICE="${MC_SERVICE:-bedrock}"
PANEL_SERVICE="${PANEL_SERVICE:-mcpanel}"
SERVER_DIR="${SERVER_DIR:-/opt/bedrock}"
PANEL_DIR="${PANEL_DIR:-/opt/mcpanel}"

[ "$(id -u)" = "0" ] || { echo "请用 root 运行"; exit 1; }

echo "将要删除："
echo "  服务 ${MC_SERVICE} / ${PANEL_SERVICE}"
echo "  目录 ${SERVER_DIR}（含世界存档！）/ ${PANEL_DIR}"
read -r -p "确认卸载？世界存档也会被删除，建议先备份。[y/N] " ans
[[ "$ans" =~ ^[Yy]$ ]] || { echo "已取消"; exit 0; }

systemctl stop "$MC_SERVICE" 2>/dev/null || true
systemctl stop "$PANEL_SERVICE" 2>/dev/null || true
systemctl disable "$MC_SERVICE" 2>/dev/null || true
systemctl disable "$PANEL_SERVICE" 2>/dev/null || true
rm -f "/etc/systemd/system/${MC_SERVICE}.service" "/etc/systemd/system/${PANEL_SERVICE}.service"
systemctl daemon-reload

rm -rf "$SERVER_DIR" "$PANEL_DIR"
echo "已卸载。glibc 兼容层（/opt/glibc-compat）按需保留，可手动删除。"
