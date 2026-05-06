#!/usr/bin/env bash
# ============================================================================
#  Lab Server Quick Security Check  (轻量、可放入 cron 每天跑)
#  ----------------------------------------------------------------------------
#  作用 : 快速扫描最关键的几项风险，5~10 秒内完成
#         - 隧道/挖矿进程
#         - 反向 SSH
#         - authorized_keys 变化
#         - /etc/passwd 变化
#         - 高危持久化文件
#  使用 : sudo bash quick_check.sh
#         配合 cron: 0 */6 * * * /opt/lab-sec/quick_check.sh > /var/log/quick_check.log 2>&1
# ============================================================================

set -u
LANG=C.UTF-8

if [[ -t 1 ]]; then
    RED='\033[1;31m'; YELLOW='\033[1;33m'; GREEN='\033[1;32m'; NC='\033[0m'
else
    RED=''; YELLOW=''; GREEN=''; NC=''
fi

[[ $EUID -ne 0 ]] && { echo "需要 root 权限"; exit 1; }

ALERT=0
alert() { echo -e "${RED}[ALERT]${NC} $1"; ALERT=$((ALERT+1)); }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
ok()    { echo -e "${GREEN}[OK]${NC} $1"; }

echo "===== Quick Check on $(hostname) at $(date) ====="

# 1. 隧道/挖矿进程
TUNNEL=(frpc frps ngrok gost npc nps rathole chisel cloudflared autossh \
        xmrig xmr-stak minerd kdevtmpfsi kinsing)
for b in "${TUNNEL[@]}"; do
    if pgrep -f "(^|/)$b( |$)" >/dev/null 2>&1; then
        alert "进程 $b 正在运行: $(pgrep -af "(^|/)$b( |$)" | head -3)"
    fi
done

# 2. 反向 SSH 隧道
if ps -eo cmd | grep -E 'ssh.*-R[[:space:]]+[0-9]+' | grep -v grep >/dev/null; then
    alert "发现 ssh -R 反向隧道进程"
    ps -eo pid,user,cmd | grep -E 'ssh.*-R' | grep -v grep
fi

# 3. /tmp /dev/shm 中执行的进程
for pid in $(ps -eo pid --no-headers); do
    exe=$(readlink "/proc/$pid/exe" 2>/dev/null)
    [[ "$exe" =~ ^/(tmp|var/tmp|dev/shm)/ ]] && \
        alert "PID $pid 从临时目录运行: $exe"
done

# 4. /etc/ld.so.preload
[[ -s /etc/ld.so.preload ]] && alert "/etc/ld.so.preload 非空 (Rootkit 嫌疑)"

# 5. UID=0 的非 root 用户
extra_root=$(awk -F: '$3==0 && $1!="root" {print $1}' /etc/passwd)
[[ -n "$extra_root" ]] && alert "存在非 root 的 UID=0 用户: $extra_root"

# 6. 空密码
if awk -F: '$2=="" {found=1} END {exit !found}' /etc/shadow >/dev/null 2>&1; then
    alert "存在空密码账号"
fi

# 7. authorized_keys / passwd 变化对比 (基于上次快照)
SNAP_DIR=/var/lib/lab-sec
mkdir -p "$SNAP_DIR" && chmod 700 "$SNAP_DIR"

snapshot_diff() {
    local label=$1; local current=$2
    local prev="$SNAP_DIR/${label}.prev"
    if [[ -f "$prev" ]]; then
        if ! diff -q "$prev" <(echo "$current") >/dev/null 2>&1; then
            alert "$label 发生变化:"
            diff "$prev" <(echo "$current") | head -30
        else
            ok "$label 无变化"
        fi
    else
        warn "$label 首次扫描，建立基线"
    fi
    echo "$current" > "$prev"
}

# 7.1 /etc/passwd
snapshot_diff "etc_passwd" "$(cat /etc/passwd)"
# 7.2 sudoers
snapshot_diff "sudoers" "$(cat /etc/sudoers /etc/sudoers.d/* 2>/dev/null)"
# 7.3 所有 authorized_keys
ak_dump=$(for f in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    [[ -f "$f" ]] && echo "### $f" && cat "$f"
done)
snapshot_diff "authorized_keys" "$ak_dump"
# 7.4 监听端口
snapshot_diff "listen_ports" "$(ss -tunlp 2>/dev/null | sort)"

# 8. crontab 变化
cron_dump=$(for u in $(cut -f1 -d: /etc/passwd); do
    out=$(crontab -u "$u" -l 2>/dev/null)
    [[ -n "$out" && ! "$out" =~ ^no\ crontab ]] && echo "### $u" && echo "$out"
done)
snapshot_diff "crontabs" "$cron_dump"

echo
if [[ $ALERT -eq 0 ]]; then
    echo -e "${GREEN}===== 全部正常 =====${NC}"
    exit 0
else
    echo -e "${RED}===== 发现 $ALERT 项告警，请立即检查! =====${NC}"
    exit 2
fi
