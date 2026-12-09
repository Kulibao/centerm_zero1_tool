#!/usr/bin/env bash
# ============================================================
# Zero1 Tool 一键更新脚本（随更新包发布，放在压缩包根目录）
#
# 由网页后台「一键更新」调用，也可以手动执行：
#   sudo bash /home/anna/Zero1_tool_updata/src/update.sh
#
# 流程：
#   1. 校验新包完整性（Zero1_tool_install/install_all.sh 必须存在）
#   2. 备份旧版本目录（仅代码，便于回滚）
#   3. 运行旧版本的 uninstall_zero1_tool.sh（非交互）
#   4. 用新包替换 /home/anna/Zero1_tool_install
#   5. 运行新版本的 install_all.sh（非交互）
#
# 注意：按设计不保留任何配置。卸载脚本会删除 /etc/zero1-tool，
#       新版本安装后风扇、指示灯、蜂鸣器、自定义 MAC 等设置全部恢复默认。
#
# 不自动重启：更新完成后由用户自行重启（DTB 变更需要重启生效）。
# ============================================================
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "请用 root 运行: sudo bash $0"
    exit 1
fi

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_ROOT="/home/anna/Zero1_tool_install"
STAMP="$(date +%Y%m%d_%H%M%S)"

log() { echo "[$(date '+%F %T')] $*"; }

# ----- 定位新包目录（兼容“根目录直接放”和“外层多一层文件夹”两种压缩方式）-----
PKG=""
for cand in "$SELF_DIR" "$SELF_DIR"/*; do
    if [[ -f "$cand/Zero1_tool_install/install_all.sh" ]]; then
        PKG="$cand/Zero1_tool_install"
        break
    fi
done
if [[ -z "$PKG" ]]; then
    log "错误: 新包中找不到 Zero1_tool_install/install_all.sh"
    exit 1
fi
PKG_ROOT="$(dirname "$PKG")"
log "新包目录: $PKG_ROOT"

NEW_VERSION=""
if [[ -f "$PKG_ROOT/README.md" ]]; then
    NEW_VERSION="$(grep -m1 -o '当前版本号：`[0-9]*`' "$PKG_ROOT/README.md" 2>/dev/null | tr -cd '0-9' || true)"
fi
log "新版本: ${NEW_VERSION:-未知}"

if [[ ! -d "$INSTALL_ROOT" ]]; then
    log "错误: 当前安装目录不存在: $INSTALL_ROOT"
    exit 1
fi
if [[ ! -f "$INSTALL_ROOT/uninstall_zero1_tool.sh" ]]; then
    log "错误: 旧版本缺少卸载脚本，无法继续"
    exit 1
fi

# ----- 1. 备份旧版本目录（仅代码，便于回滚；不备份任何配置）-----
log "[1/5] 备份旧版本目录 ..."
DIR_OWNER="$(stat -c '%u:%g' "$INSTALL_ROOT")"
cp -a "$INSTALL_ROOT" "${INSTALL_ROOT}.bak_${STAMP}"
log "  已备份到 ${INSTALL_ROOT}.bak_${STAMP}"

# ----- 2. 卸载旧版本（非交互，跳过重启提示）-----
log "[2/5] 卸载旧版本（配置将一并清除）..."
printf 'N\n' | bash "$INSTALL_ROOT/uninstall_zero1_tool.sh"

# ----- 3. 替换为新版本 -----
log "[3/5] 安装新版本文件 ..."
TMP_DIR="${INSTALL_ROOT}.new_${STAMP}"
rm -rf "$TMP_DIR"
cp -a "$PKG" "$TMP_DIR"
rm -rf "$INSTALL_ROOT"
mv "$TMP_DIR" "$INSTALL_ROOT"
chown -R "$DIR_OWNER" "$INSTALL_ROOT"
chmod 755 "$INSTALL_ROOT"/*.sh 2>/dev/null || true
log "  已替换为 $INSTALL_ROOT"

# ----- 4. 运行新版本安装脚本（非交互）-----
log "[4/5] 运行新版本安装脚本 ..."
printf 'N\n' | bash "$INSTALL_ROOT/install_all.sh"

# ----- 5. 完成 -----
log "[5/5] 完成"
log "=============================================="
log " 更新完成：${NEW_VERSION:-未知版本}"
log " 旧版本代码备份：${INSTALL_ROOT}.bak_${STAMP}"
log " 所有配置已恢复默认（风扇/指示灯/蜂鸣器/MAC 等）"
log " 请重启设备使 DTB 变更生效：sudo reboot"
log " 如需 NPU：重启后运行 sudo bash ${INSTALL_ROOT}/fnos_npu_fix.sh"
log "=============================================="
exit 0
