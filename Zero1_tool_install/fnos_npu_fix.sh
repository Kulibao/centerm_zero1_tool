#!/usr/bin/env bash
# ============================================================
# FnOS RK3568 NPU Repair Script (v7)
# Device: T-NAS Zero1 (RK3568, NanoPi R5S base image) + fnOS
#
# 与 fnos_kernel_fix.sh 的分工：
#   fnos_kernel_fix.sh 只负责内核 / DTB 还原 / initramfs / GPU，不包含任何 NPU 逻辑。
#   需要 NPU 的机器再单独运行本脚本。
#   注意：fnos_kernel_fix.sh 会用 rk3568-nanopi-r5s-new.dtb 覆盖 /boot 的 DTB，
#   每次跑完它（或升级内核）之后，NPU 配置都会回到关闭状态，需要重新运行本脚本。
#   如果希望内核更新后自动保留 NPU 配置，可加 --with-kernel-hook（默认不加）。
#
# v6 解决的“能显示不能调用”：
#   v5 关闭了 NPU 的 IOMMU。rknpu 0.9.8 在非 IOMMU 模式下只支持“物理连续”内存，
#   而飞牛 AI 引擎的模型是 174MB / 341MB / 613MB / 826MB，256MB CMA 放不下：
#     RKNPU: failed to allocate 181448704 buffer.
#   现在改为 IOMMU 模式（非连续内存），并补上两个必要条件：
#     1. /npu@fde40000 的 reg 从 0x10000 收窄到 0xb000，让开 0xfde4b000 的 IOMMU 窗口，
#        否则 rknpu 申请资源会 -EBUSY: can't request region for resource。
#     2. vdd_npu（PMIC DCDC_REG4）加 always-on / boot-on / 900mV，
#        否则 PD_NPU 上电拿不到 ack，OPP 也可能不可用。
#
# v7 追加：飞牛 AI 服务的 core_mask 兼容修复。
#   fnOS 的 ai_manager 在 RK3568 上也给模型传 --rknn_core_mask 1，而 librknnrt 2.3.2
#   只在 RK3588/RK3576 上支持该参数，RKNN 初始化必然失败，模块随后退回 CPU：
#     E The core_mask is only supported by ['RK3588', 'RK3576'].
#     RuntimeError: failed to init RKNN runtime: core_mask=1 (ret=-1)
#     ... model_format:ONNX / Selected provider: CPUExecutionProvider
#   本脚本给 face_det / img2vec / txt2vec 三个模块加一层参数过滤包装器，
#   去掉 --rknn_core_mask 后模块用默认值 0，RKNN 即可正常工作。
#   原文件备份为 <bin>.orig；重复运行会识别出“已经是包装器”并跳过，
#   不会把包装器当成官方文件写进备份（卸载脚本据此判断，只还原真正的包装器）。
#
# 用法：
#   sudo bash fnos_npu_fix.sh                    # 打补丁并重启
#   sudo bash fnos_npu_fix.sh --no-reboot        # 只打补丁，稍后自己重启
#   sudo bash fnos_npu_fix.sh --with-kernel-hook # 额外安装内核更新钩子（可选）
#   sudo bash fnos_npu_fix.sh --verify           # 重启后验证（不改任何文件）
# ============================================================
set -euo pipefail

DO_REBOOT=true
VERIFY_ONLY=false
WITH_KERNEL_HOOK=false

for arg in "$@"; do
    case "$arg" in
        --no-reboot|-n)          DO_REBOOT=false ;;
        --verify|-v)             VERIFY_ONLY=true ;;
        --with-kernel-hook|-k)   WITH_KERNEL_HOOK=true ;;
        --help|-h)
            echo "用法: sudo bash $0 [--no-reboot] [--verify] [--with-kernel-hook]"
            echo "  --no-reboot         只修 DTB 与 AI 模块，不自动重启"
            echo "  --verify            不修改文件，只验证 NPU / IOMMU / 模型加载"
            echo "  --with-kernel-hook  安装 13-zero1-npu 钩子，内核更新后自动保留 NPU 配置"
            echo "                      （默认不安装：内核修复与 NPU 修复保持独立）"
            exit 0
            ;;
    esac
done

if [[ "${EUID}" -ne 0 ]]; then
    echo "请用 root 运行: sudo bash $0"
    exit 1
fi

BOOT_DTB="/boot/dtb/rockchip/rk3568-nanopi-r5s.dtb"
NPU_NODE="/npu@fde40000"
BUS_NPU_NODE="/bus-npu"
NPU_IOMMU_NODE="/iommu@fde4b000"
NPU_REG_BASE="0xfde40000"
# 44KB：0xfde40000 - 0xfde4afff，正好让开 0xfde4b000 的 NPU IOMMU。
# （社区在同类 RK3568 上用 0x8000 验证过；0xb000 覆盖更全，边界仍是 IOMMU 基址。）
NPU_REG_SIZE="0xb000"
REG_NPU="/i2c@fdd40000/pmic@20/regulators/DCDC_REG4"
MODULES_LOAD_CONF="/etc/modules-load.d/zero1-npu.conf"
HOOK="/etc/kernel/postinst.d/13-zero1-npu"
PENV="/var/apps/trim.ai-runtime-rk3568/target/penv/bin/python3"
NPU_MODULES=(
    "rockchip_pvtm"
    "rockchip_sip"
    "rockchip_opp_select"
    "rockchip_system_monitor"
    "rknpu"
)
# 飞牛 AI 服务会在这三个模块上错误地传 --rknn_core_mask（RK3568 不支持）
AI_MODULE_BINS=(
    "/usr/trim/lib/ai_manager/com.trim.face_det/cp311/face_det.bin"
    "/usr/trim/lib/ai_manager/com.trim.img2vec/cp311/img2vec.bin"
    "/usr/trim/lib/ai_manager/com.trim.txt2vec/cp311/txt2vec.bin"
)
WRAPPER_MARKER="ZERO1_NPU_WRAPPER"

# ------------------------------------------------------------------
# 公共函数
# ------------------------------------------------------------------
dtb_get() { fdtget -t "$1" "${BOOT_DTB}" "$2" "$3" 2>/dev/null || true; }
# 布尔属性（always-on / boot-on）值是空字符串，不能用内容判断，只能看属性是否存在
dtb_has_prop() { fdtget -t s "${BOOT_DTB}" "$1" "$2" >/dev/null 2>&1; }

apply_npu_patch() {
    local dtb="$1"
    fdtput -t s "$dtb" "$NPU_NODE" status okay
    fdtput -t s "$dtb" "$BUS_NPU_NODE" status okay
    fdtput -t s "$dtb" "$NPU_IOMMU_NODE" status okay
    fdtput -t s "$dtb" "$NPU_NODE" interrupt-names npu_irq
    fdtput -t x "$dtb" "$NPU_NODE" reg 0 "$NPU_REG_BASE" 0 "$NPU_REG_SIZE"
    # 空字符串属性 = 设备树里的 boolean 属性，驱动用 of_property_read_bool 读取
    fdtput -t s "$dtb" "$REG_NPU" regulator-always-on ""
    fdtput -t s "$dtb" "$REG_NPU" regulator-boot-on ""
    fdtput -t x "$dtb" "$REG_NPU" regulator-init-microvolt 0xdbba0   # 900000 uV
}

is_wrapper() {
    # 同时识别 v7 带标记的包装器，以及早期手工安装、没有标记行的旧包装器
    local f="$1"
    [ -f "$f" ] || return 1
    head -n 1 "$f" 2>/dev/null | grep -q '^#!/usr/bin/python3' || return 1
    grep -q -- '--rknn_core_mask' "$f" 2>/dev/null || return 1
    grep -q 'os.execv' "$f" 2>/dev/null || return 1
    return 0
}
is_elf() {
    [ "$(head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]
}

write_ai_wrapper() {
    local bin="$1"
    cat > "$bin" << 'WRAPEOF'
#!/usr/bin/python3
# ZERO1_NPU_WRAPPER v1
# 飞牛 ai_manager 在 RK3568 上会传 --rknn_core_mask，rknn 运行时只允许 RK3588/RK3576
# 使用该参数，这里把参数去掉，让模块用默认值 0。
import os, sys
real = os.path.realpath(__file__) + ".orig"
src = sys.argv[1:]
out = []
i = 0
while i < len(src):
    a = src[i]
    if a == "--rknn_core_mask":
        i += 2
        continue
    if a.startswith("--rknn_core_mask="):
        i += 1
        continue
    out.append(a)
    i += 1
os.execv(real, [real] + out)
WRAPEOF
    chmod 755 "$bin"
}

# 给 AI 模块加参数过滤包装器。幂等规则：
#   · 当前已是包装器、且 .orig 是 ELF  -> 只补齐/升级包装器本身，绝不覆盖 .orig
#   · 当前是官方 ELF（含 fnOS 更新后的新版本） -> 先刷新 .orig，再替换成包装器
#   · 当前是包装器但 .orig 丢失/损坏 -> 报警并跳过（需重装 AI 引擎恢复）
install_ai_wrapper() {
    local bin="$1"
    [ -f "$bin" ] || return 0                      # 未安装该模块则跳过

    if is_wrapper "$bin"; then
        if [ ! -f "$bin.orig" ] || ! is_elf "$bin.orig"; then
            echo "  警告: $(basename "$bin") 是包装器但备份缺失或损坏，已跳过"
            echo "        如需恢复，请重装飞牛“AI 引擎 (RK356X)”后重新运行本脚本"
            return 0
        fi
        if grep -q "$WRAPPER_MARKER" "$bin"; then
            echo "  已处理: $(basename "$bin")（跳过，保留现有备份）"
        else
            # 早期无标记的包装器：升级成带标记版本，.orig 保持不动
            write_ai_wrapper "$bin"
            echo "  已升级: $(basename "$bin")（保留原有备份）"
        fi
        return 0
    fi

    if ! is_elf "$bin"; then
        echo "  警告: $(basename "$bin") 不是可执行 ELF，已跳过"
        return 0
    fi

    cp -a "$bin" "$bin.orig"
    rm -f "$bin"
    write_ai_wrapper "$bin"
    echo "  已处理: $(basename "$bin")（原文件备份为 $(basename "$bin").orig）"
}

run_model_test() {
    # 加载 174MB 的 img2vec_medium：v5 时正是它报
    # "failed to malloc npu memory, size: 181446912"。
    # 能 init 成功就说明非连续（IOMMU）分配已经生效。
    "${PENV}" - << 'PYEOF'
import sys
from rknnlite.api import RKNNLite
model = "/var/apps/trim.ai-runtime-rk3568/target/models/img2vec_medium.rk3568.rknn"
rknn = RKNNLite(verbose=False)
if rknn.load_rknn(model) != 0:
    print("load_rknn 失败"); sys.exit(2)
try:
    rc = rknn.init_runtime()
except Exception as exc:
    print("init_runtime 异常:", exc)
    rc = -1
print("img2vec_medium init_runtime =", rc)
rknn.release()
sys.exit(0 if rc == 0 else 1)
PYEOF
}

# ------------------------------------------------------------------
# --verify：只验证，不改文件
# ------------------------------------------------------------------
if [[ "${VERIFY_ONLY}" == "true" ]]; then
    echo "=============================================="
    echo " NPU 验证（不修改任何文件）"
    echo "=============================================="
    echo ""
    echo "[1] 设备树状态"
    echo "  npu status:        $(dtb_get s "$NPU_NODE" status)"
    echo "  npu reg:           $(dtb_get x "$NPU_NODE" reg)"
    echo "  iommu status:      $(dtb_get s "$NPU_IOMMU_NODE" status)"
    echo "  vdd_npu always-on: $(dtb_has_prop "$REG_NPU" regulator-always-on && echo yes || echo no)"
    echo ""
    echo "[2] AI 模块包装器"
    for bin in "${AI_MODULE_BINS[@]}"; do
        if [[ -f "$bin" ]]; then
            if is_wrapper "$bin"; then
                echo "  $(basename "$bin"): 已启用"
            else
                echo "  $(basename "$bin"): 未启用"
            fi
        fi
    done
    echo ""
    echo "[3] 内核日志"
    dmesg | grep -E "rknpu|RKNPU|fde40000" | tail -12 || true
    echo ""
    echo "[4] 模型加载测试（174MB）"
    if [[ -x "${PENV}" ]]; then
        if run_model_test; then
            echo "  PASS: 大模型初始化成功（IOMMU 非连续分配可用）"
        else
            echo "  FAIL: 仍无法分配模型内存"
            echo "        检查 dmesg 是否还有 'failed to allocate ... buffer' 或 -EBUSY"
        fi
    else
        echo "  SKIP: 未找到 ${PENV}，请先在应用商店安装 AI 引擎 (RK356X)"
    fi
    echo ""
    echo "提示：AI 模块是否真正跑在 NPU 上，可在相册扫描时执行"
    echo "  cat /sys/kernel/debug/rknpu/load"
    echo "并查看 /usr/trim/logs/ai_manager/com.trim.face_det/stdout.log 是否出现"
    echo "  model_format:RKNN 且没有 core_mask 报错"
    echo ""
    exit 0
fi

# ------------------------------------------------------------------
# 前置检查
# ------------------------------------------------------------------
echo "=============================================="
echo " FnOS RK3568 NPU Repair Script v7"
echo "=============================================="
echo ""

if [[ ! -f "${BOOT_DTB}" ]]; then
    echo "错误: 找不到启动 DTB: ${BOOT_DTB}"
    exit 1
fi
if ! command -v fdtput >/dev/null 2>&1 || ! command -v fdtget >/dev/null 2>&1; then
    echo "错误: 缺少 fdtput/fdtget（device-tree-compiler）"
    echo "  请先执行: sudo apt update && sudo apt install -y device-tree-compiler"
    exit 1
fi
if ! fdtget -t s "${BOOT_DTB}" "${NPU_NODE}" compatible >/dev/null 2>&1; then
    echo "错误: DTB 中没有 ${NPU_NODE} 节点"
    exit 1
fi
if ! fdtget -t s "${BOOT_DTB}" "${NPU_IOMMU_NODE}" compatible >/dev/null 2>&1; then
    echo "错误: DTB 中没有 ${NPU_IOMMU_NODE} 节点，无法启用 IOMMU 模式"
    exit 1
fi
if [[ ! -f "${PENV}" ]]; then
    echo "错误: 未找到飞牛 AI 引擎的运行环境: ${PENV}"
    echo "  请先在飞牛应用商店安装 “AI 引擎 (RK356X)”，再运行本脚本。"
    exit 1
fi

KERNEL="$(uname -r)"
if [[ -z "${KERNEL}" || ! -d "/lib/modules/${KERNEL}" ]]; then
    echo "错误: 当前内核模块目录不存在: /lib/modules/${KERNEL}"
    exit 1
fi

# ------------------------------------------------------------------
# [1/7] 备份并修补 DTB
# ------------------------------------------------------------------
echo "[1/7] 备份并修补 DTB ..."
BACKUP="${BOOT_DTB}.bak_npu_$(date +%Y%m%d_%H%M%S)"
cp -a "${BOOT_DTB}" "${BACKUP}"
echo "  备份: ${BACKUP}"

apply_npu_patch "${BOOT_DTB}"
echo "  NPU/BUS/IOMMU 已启用，reg=${NPU_REG_SIZE}，vdd_npu 已设为常开 900mV"

# ------------------------------------------------------------------
# [2/7] 刷新内核模块索引
# ------------------------------------------------------------------
echo "[2/7] 刷新内核模块索引 ..."
if [[ -x /sbin/depmod ]]; then
    /sbin/depmod -a "${KERNEL}" >/tmp/zero1-npu-depmod.log 2>&1 || true
    if grep -q '/rknpu\.ko:' "/lib/modules/${KERNEL}/modules.dep" 2>/dev/null; then
        echo "  rknpu 模块索引就绪"
    else
        cat /tmp/zero1-npu-depmod.log 2>/dev/null || true
        echo "  警告: modules.dep 中没有 rknpu 条目（开机仍可通过绝对路径加载）"
    fi
else
    echo "  警告: 未找到 /sbin/depmod"
fi

# ------------------------------------------------------------------
# [3/7] 配置 NPU 驱动栈开机加载
# ------------------------------------------------------------------
echo "[3/7] 配置 NPU 驱动栈开机加载 ..."
mkdir -p "$(dirname "${MODULES_LOAD_CONF}")"
# 清掉旧版 GPU 脚本可能残留的 rknpu 条目，避免启动时重复加载
sed -i '/^rknpu$/d' /etc/modules-load.d/zero1-gpu.conf 2>/dev/null || true
sed -i '/^rknpu$/d' /etc/initramfs-tools/modules 2>/dev/null || true
{
    echo "# RK3568 NPU driver stack for T-NAS Zero1"
    printf '%s\n' "${NPU_MODULES[@]}"
} > "${MODULES_LOAD_CONF}"
echo "  模块: ${NPU_MODULES[*]}"

# ------------------------------------------------------------------
# [4/7] 修复飞牛 AI 模块的 core_mask 参数（RK3568 不支持）
# ------------------------------------------------------------------
echo "[4/7] 处理 AI 模块 core_mask 兼容 ..."
for bin in "${AI_MODULE_BINS[@]}"; do
    install_ai_wrapper "$bin"
done

# ------------------------------------------------------------------
# [5/7] 内核更新钩子（可选，默认不安装）
# ------------------------------------------------------------------
echo "[5/7] 内核更新钩子 ..."
if [[ "${WITH_KERNEL_HOOK}" == "true" ]]; then
    mkdir -p /etc/kernel/postinst.d
    # 必须排在 11-restore-dtb 之后：那个钩子会把 DTB 还原成原始文件
    cat > "${HOOK}" << HOOKEOF
#!/bin/sh
# 由 fnos_npu_fix.sh v7 安装（--with-kernel-hook）。
# 11-restore-dtb 会在每次内核更新后把 DTB 还原成原始文件（NPU/IOMMU 全禁用），
# 这里用同样的完整补丁再打一遍，避免升级内核后又变成“能显示不能调用”。
set +e
version="\$1"
[ -n "\$version" ] || exit 0
DTB="${BOOT_DTB}"
[ -f "\$DTB" ] || exit 0
command -v fdtput >/dev/null 2>&1 || exit 0
fdtput -t s "\$DTB" "${NPU_NODE}" status okay >/dev/null 2>&1
fdtput -t s "\$DTB" "${BUS_NPU_NODE}" status okay >/dev/null 2>&1
fdtput -t s "\$DTB" "${NPU_IOMMU_NODE}" status okay >/dev/null 2>&1
fdtput -t s "\$DTB" "${NPU_NODE}" interrupt-names npu_irq >/dev/null 2>&1
fdtput -t x "\$DTB" "${NPU_NODE}" reg 0 ${NPU_REG_BASE} 0 ${NPU_REG_SIZE} >/dev/null 2>&1
fdtput -t s "\$DTB" "${REG_NPU}" regulator-always-on "" >/dev/null 2>&1
fdtput -t s "\$DTB" "${REG_NPU}" regulator-boot-on "" >/dev/null 2>&1
fdtput -t x "\$DTB" "${REG_NPU}" regulator-init-microvolt 0xdbba0 >/dev/null 2>&1
exit 0
HOOKEOF
    chmod +x "${HOOK}"
    echo "  已安装: ${HOOK}"
else
    # v5 安装过旧钩子：它会把 IOMMU 重新关掉，必须删除，否则下次内核更新又坏。
    if [[ -f "${HOOK}" ]]; then
        rm -f "${HOOK}"
        echo "  已移除 v5 遗留的 ${HOOK}（旧钩子会关闭 IOMMU）"
    else
        echo "  未安装（保持“内核修复”与“NPU 修复”独立）"
    fi
fi

# ------------------------------------------------------------------
# [6/7] 校验
# ------------------------------------------------------------------
echo "[6/7] 校验 ..."
echo "  npu status:     $(dtb_get s "$NPU_NODE" status)"
echo "  npu reg:        $(dtb_get x "$NPU_NODE" reg)"
echo "  irq-names:      $(dtb_get s "$NPU_NODE" interrupt-names)"
echo "  iommu status:   $(dtb_get s "$NPU_IOMMU_NODE" status)"
echo "  bus-npu status: $(dtb_get s "$BUS_NPU_NODE" status)"
echo "  vdd_npu:        always-on=$(dtb_has_prop "$REG_NPU" regulator-always-on && echo yes || echo no) boot-on=$(dtb_has_prop "$REG_NPU" regulator-boot-on && echo yes || echo no) init=$(dtb_get x "$REG_NPU" regulator-init-microvolt)"
for bin in "${AI_MODULE_BINS[@]}"; do
    [[ -f "$bin" ]] || continue
    if is_wrapper "$bin"; then
        echo "  $(basename "$bin"): wrapper 已启用"
    else
        echo "  $(basename "$bin"): 未启用（模块可能由系统更新覆盖）"
    fi
done
if grep -q '/rknpu\.ko:' "/lib/modules/${KERNEL}/modules.dep" 2>/dev/null; then
    echo "  rknpu 模块索引: present"
else
    echo "  rknpu 模块索引: MISSING（见上面 depmod 日志）"
fi

# ------------------------------------------------------------------
# [7/7] 完成
# ------------------------------------------------------------------
echo "[7/7] 完成"
echo ""
echo "说明："
echo "  · v6 起用 IOMMU 模式，模型走非连续内存，不再依赖 cma=。"
echo "  · v7 起自动处理飞牛 AI 的 core_mask 兼容问题，AI 模块会跑在 NPU 上。"
echo "  · 本机 eFuse 仍是旧式布局，开机日志里的 soc version=0 / leakage 读取失败"
echo "    只影响 AVS 精调，不影响 NPU 推理，可忽略。"
echo "  · 以后每次运行 fnos_kernel_fix.sh 或升级内核，DTB 会被还原，"
echo "    需要重新运行本脚本；飞牛升级 AI 引擎后模块文件若被覆盖，也重跑本脚本即可。"
echo ""
echo "重启后验证："
echo "  sudo bash $0 --verify"
echo "  sudo dmesg | grep -E 'rknpu iommu|EBUSY'"
echo "    期望: RKNPU: rknpu iommu is enabled, using iommu mode"
echo "    不应出现: error -EBUSY: can't request region for resource"
echo ""
echo "实际调用 NPU 时（相册扫描/智能搜索）："
echo "  watch -n1 'cat /sys/kernel/debug/rknpu/load'"
echo ""

sync
if [[ "${DO_REBOOT}" == "true" ]]; then
    echo "NPU 修复完成，设备将在 5 秒后自动重启。请先保存正在编辑的文件。"
    sleep 5
    if command -v reboot >/dev/null 2>&1; then
        reboot
    else
        /sbin/shutdown -r now
    fi
else
    echo "已跳过自动重启。请手动执行: sudo reboot"
fi
