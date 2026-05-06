#!/usr/bin/env bash
# ============================================================================
#  Lab Server Security Check Script  (read-only, non-destructive)
#  ----------------------------------------------------------------------------
#  作用 : 对实验室 Linux 服务器做全方位安全体检，重点检测：
#         - frp / ngrok / 反向 SSH 隧道 等"打洞"工具
#         - 挖矿木马 / 已知恶意进程
#         - SSH 后门、authorized_keys 异常
#         - 持久化机制（cron / systemd / profile / rc.local 等）
#         - SUID 提权、库劫持、Rootkit 痕迹
#         - 异常网络连接、监听端口、可疑用户
#  使用 : sudo bash security_check.sh  [--quick]
#         报告会同时输出到终端，并保存到 /var/log/security_check_<时间>.log
#  特点 : 只读，不修改任何文件，可放心在生产环境运行
#  作者 : Lab Admin Toolkit
# ============================================================================

set -u
LANG=C.UTF-8

# ---------- 颜色 ----------
if [[ -t 1 ]]; then
    RED='\033[1;31m'; YELLOW='\033[1;33m'; GREEN='\033[1;32m'
    BLUE='\033[1;34m'; CYAN='\033[1;36m'; BOLD='\033[1m'; NC='\033[0m'
else
    RED=''; YELLOW=''; GREEN=''; BLUE=''; CYAN=''; BOLD=''; NC=''
fi

# ---------- 日志 ----------
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOG_DIR="/var/log"
[[ -w "$LOG_DIR" ]] || LOG_DIR="/tmp"
LOG_FILE="${LOG_DIR}/security_check_${TIMESTAMP}.log"
exec > >(tee -a "$LOG_FILE") 2>&1

# ---------- 计数 ----------
HIGH=0; MED=0; LOW=0
FINDINGS_HIGH=()
FINDINGS_MED=()

# ---------- 工具函数 ----------
section() { echo; echo -e "${BLUE}${BOLD}==== [$1] $2 ====${NC}"; }
ok()      { echo -e "  ${GREEN}[OK]${NC} $1"; }
info()    { echo -e "  ${CYAN}[INFO]${NC} $1"; }
warn()    { echo -e "  ${YELLOW}[WARN]${NC} $1"; MED=$((MED+1)); FINDINGS_MED+=("$1"); }
high()    { echo -e "  ${RED}[HIGH]${NC} $1"; HIGH=$((HIGH+1)); FINDINGS_HIGH+=("$1"); }
low()     { echo -e "  ${CYAN}[NOTE]${NC} $1"; LOW=$((LOW+1)); }

QUICK=0
[[ "${1:-}" == "--quick" ]] && QUICK=1

# ---------- 权限检查 ----------
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}该脚本需要 root 权限运行: sudo bash $0${NC}"
    exit 1
fi

# ============================================================================
echo -e "${BOLD}${BLUE}"
cat <<'EOF'
+============================================================+
|             Lab Server Security Check Script               |
|               (read-only / non-destructive)                |
+============================================================+
EOF
echo -e "${NC}"
echo "Hostname : $(hostname)"
echo "Kernel   : $(uname -r)"
echo "OS       : $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "Time     : $(date)"
echo "Uptime   : $(uptime -p 2>/dev/null || uptime)"
echo "LogFile  : $LOG_FILE"

# ============================================================================
section 1 "用户与账号审计"
# ============================================================================

# 1.1 UID=0 的账号（应只有 root）
section_uid0=$(awk -F: '$3==0 {print $1}' /etc/passwd)
count_uid0=$(echo "$section_uid0" | wc -l)
if [[ "$section_uid0" != "root" ]]; then
    high "存在非 root 的 UID=0 账号: $section_uid0  (这是后门常见手法)"
else
    ok "UID=0 仅 root"
fi

# 1.2 空密码账号
empty_pw=$(awk -F: '($2=="" || $2=="!" || $2=="*"){next} {print $1}' /etc/shadow 2>/dev/null \
           | xargs -I{} sh -c 'getent shadow {} | awk -F: "\$2==\"\" {print \$1}"' 2>/dev/null)
if awk -F: '$2=="" {found=1; print $1} END {exit !found}' /etc/shadow >/dev/null 2>&1; then
    high "存在空密码账号: $(awk -F: '$2=="" {print $1}' /etc/shadow | tr '\n' ' ')"
else
    ok "无空密码账号"
fi

# 1.3 sudo 组成员
sudo_users=$(getent group sudo 2>/dev/null | awk -F: '{print $4}')
wheel_users=$(getent group wheel 2>/dev/null | awk -F: '{print $4}')
info "sudo 组成员 : ${sudo_users:-(无)}"
[[ -n "$wheel_users" ]] && info "wheel 组成员: $wheel_users"

# 1.4 可登录 shell 的用户列表
echo "  可登录用户列表:"
awk -F: '($7 ~ /(bash|sh|zsh|fish)$/) {printf "    %-20s UID=%-6s HOME=%s\n",$1,$3,$6}' /etc/passwd

# 1.5 最近 30 天内创建的账号
recent_users=$(find /home -maxdepth 1 -type d -mtime -30 2>/dev/null | tail -n +2)
if [[ -n "$recent_users" ]]; then
    warn "最近 30 天内创建/修改的家目录:"
    echo "$recent_users" | sed 's/^/      /'
fi

# 1.6 sudoers 文件异常
section 1.6 "sudoers 配置审计"
if [[ -f /etc/sudoers ]]; then
    echo "  /etc/sudoers 中含 NOPASSWD 的条目:"
    grep -RnE 'NOPASSWD' /etc/sudoers /etc/sudoers.d/ 2>/dev/null \
        | grep -v '^\s*#' | sed 's/^/    /' || echo "    (无)"
fi

# ============================================================================
section 2 "SSH 服务与密钥审计"
# ============================================================================
SSHD_CONF=/etc/ssh/sshd_config
if [[ -f "$SSHD_CONF" ]]; then
    get_sshd() { grep -iE "^[[:space:]]*$1" "$SSHD_CONF" | awk '{print $2}' | tail -1; }
    PRoot=$(get_sshd PermitRootLogin)
    PassA=$(get_sshd PasswordAuthentication)
    PubkA=$(get_sshd PubkeyAuthentication)
    PortV=$(get_sshd Port)
    EmptyP=$(get_sshd PermitEmptyPasswords)

    [[ "$PRoot" == "yes" || -z "$PRoot" ]] && warn "SSH 允许 root 直接登录 (PermitRootLogin=$PRoot)" \
        || ok "PermitRootLogin = $PRoot"
    [[ "$PassA" == "yes" || -z "$PassA" ]] && warn "SSH 允许密码登录 (建议改为密钥-only)" \
        || ok "PasswordAuthentication = $PassA"
    [[ "$EmptyP" == "yes" ]] && high "SSH 允许空密码登录 (PermitEmptyPasswords=yes)"
    info "SSH 监听端口 : ${PortV:-22 (默认)}"
fi

# 2.2 列出所有用户的 authorized_keys
echo "  各用户的 authorized_keys (注意未知公钥):"
for ak in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    [[ -f "$ak" ]] || continue
    owner=$(stat -c '%U' "$ak")
    keys=$(grep -cE '^(ssh-|ecdsa-|sk-)' "$ak" 2>/dev/null || echo 0)
    echo "    $ak  (owner=$owner, keys=$keys)"
    awk '/^(ssh-|ecdsa-|sk-)/ {print "      "substr($0,1,80)"..." }' "$ak"
done

# 2.3 ssh-rsa key 弱长度检查（仅信息）
echo "  公钥指纹 (按主机 root 算):"
for ak in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    [[ -f "$ak" ]] || continue
    while read -r line; do
        [[ -z "$line" ]] && continue
        echo "$line" | ssh-keygen -lf - 2>/dev/null | sed "s|^|      |;s|$| <- $ak|"
    done < "$ak"
done

# ============================================================================
section 3 "★ frp / 反向隧道 / 打洞工具 检测  (本次重点)"
# ============================================================================

# 黑名单：常见的反向代理 / 内网穿透 / 隧道工具
TUNNEL_BINS=(frpc frps frp ngrok gost nps npc rathole chisel cloudflared \
             tailscaled zerotier-one socat ssf wstunnel proxychains stunnel)

found_any=0
echo "  检查正在运行的隧道类进程:"
for bin in "${TUNNEL_BINS[@]}"; do
    procs=$(pgrep -af "(^|/)$bin( |$|\\.)" 2>/dev/null)
    if [[ -n "$procs" ]]; then
        high "发现 $bin 进程在运行!"
        echo "$procs" | sed 's/^/      /'
        found_any=1
    fi
done
[[ $found_any -eq 0 ]] && ok "未发现常见隧道工具进程"

# 3.2 全盘搜索 frp/ngrok 等二进制（不含 /proc /sys /run）
echo "  在文件系统中搜索隧道二进制 (可能耗时 30 秒~2 分钟):"
if [[ $QUICK -eq 0 ]]; then
    found_files=$(find / -xdev -type f \
        \( -iname 'frpc' -o -iname 'frps' -o -iname 'frpc.ini' -o -iname 'frps.ini' \
           -o -iname 'frpc.toml' -o -iname 'frps.toml' \
           -o -iname 'ngrok' -o -iname 'gost' -o -iname 'nps' -o -iname 'npc' \
           -o -iname 'rathole' -o -iname 'chisel' -o -iname 'cloudflared' \) \
        -not -path '/proc/*' -not -path '/sys/*' -not -path '/run/*' \
        -not -path '/var/lib/docker/*' 2>/dev/null)
    if [[ -n "$found_files" ]]; then
        high "文件系统中发现隧道工具相关文件:"
        echo "$found_files" | while read -r f; do
            echo "      $(ls -la "$f" 2>/dev/null)"
        done
    else
        ok "文件系统中未发现 frp/ngrok 等工具"
    fi
else
    info "(--quick 模式跳过全盘搜索)"
fi

# 3.3 反向 SSH 隧道检测  (ssh -R)
rev_ssh=$(ps -eo pid,user,cmd | grep -E 'ssh.*-R[[:space:]]+[0-9]+' | grep -v grep)
if [[ -n "$rev_ssh" ]]; then
    high "发现反向 SSH 隧道 (ssh -R) 进程:"
    echo "$rev_ssh" | sed 's/^/      /'
else
    ok "无 ssh -R 反向隧道进程"
fi

# 3.4 autossh 进程
auto_ssh=$(pgrep -af autossh)
if [[ -n "$auto_ssh" ]]; then
    high "发现 autossh 进程 (常用于持久反向隧道):"
    echo "$auto_ssh" | sed 's/^/      /'
fi

# 3.5 检查 .ssh/config 里的 RemoteForward 条目
echo "  搜索用户 ~/.ssh/config 中的 RemoteForward / DynamicForward:"
for cfg in /root/.ssh/config /home/*/.ssh/config; do
    [[ -f "$cfg" ]] || continue
    bad=$(grep -iE 'RemoteForward|DynamicForward' "$cfg")
    if [[ -n "$bad" ]]; then
        warn "$cfg 含端口转发配置:"
        echo "$bad" | sed 's/^/        /'
    fi
done

# ============================================================================
section 4 "进程审计 (挖矿/可疑进程)"
# ============================================================================

# 4.1 已知矿机/恶意软件名单
MINERS=(xmrig xmr-stak minerd cpuminer ethminer t-rex phoenixminer nbminer \
        teamredminer lolminer kdevtmpfsi kinsing dbused crypto-pool \
        masscan zmap nmap_scan)
echo "  扫描已知矿机/扫描器进程:"
miners_hit=0
for m in "${MINERS[@]}"; do
    p=$(pgrep -af "(^|/)$m( |$)" 2>/dev/null)
    if [[ -n "$p" ]]; then
        high "发现可疑进程 $m:"
        echo "$p" | sed 's/^/      /'
        miners_hit=1
    fi
done
[[ $miners_hit -eq 0 ]] && ok "未发现已知矿机/扫描器进程"

# 4.2 高 CPU 进程 Top 5
echo "  CPU 占用 Top 5 进程:"
ps -eo pid,user,%cpu,%mem,cmd --sort=-%cpu | head -6 | sed 's/^/    /'

# 4.3 隐藏进程检测（/proc 和 ps 对比）
proc_pids=$(ls /proc 2>/dev/null | grep -E '^[0-9]+$' | sort -n)
ps_pids=$(ps -eo pid --no-headers | tr -d ' ' | sort -n)
hidden=$(comm -23 <(echo "$proc_pids") <(echo "$ps_pids"))
if [[ -n "$hidden" ]]; then
    warn "存在 /proc 中可见但 ps 不可见的 PID (可能 Rootkit):"
    echo "$hidden" | sed 's/^/      /'
else
    ok "ps 与 /proc 一致，未见明显隐藏进程"
fi

# 4.4 路径异常的进程（在 /tmp /dev/shm /var/tmp 中执行）
echo "  搜索从可写临时目录执行的进程 (高度可疑):"
suspicious_path=0
for pid in $(ps -eo pid --no-headers); do
    exe=$(readlink "/proc/$pid/exe" 2>/dev/null)
    if [[ "$exe" =~ ^/(tmp|var/tmp|dev/shm|run/user)/ ]]; then
        high "PID $pid 从临时目录运行: $exe ($(ps -p $pid -o cmd= 2>/dev/null))"
        suspicious_path=1
    fi
done
[[ $suspicious_path -eq 0 ]] && ok "无进程从 /tmp /dev/shm 等可写目录运行"

# 4.5 已删除但仍在运行的二进制
deleted=$(ls -l /proc/*/exe 2>/dev/null | grep -E '\(deleted\)' | awk '{print $9, $11}')
if [[ -n "$deleted" ]]; then
    warn "发现已删除但仍在运行的进程二进制 (常见于木马):"
    echo "$deleted" | sed 's/^/      /'
fi

# ============================================================================
section 5 "网络连接与监听端口"
# ============================================================================

echo "  当前监听端口:"
ss -tunlp 2>/dev/null | sed 's/^/    /'

echo "  当前 ESTABLISHED 出站连接 (前 30 条):"
ss -tunap state established 2>/dev/null | head -31 | sed 's/^/    /'

# 5.2 出站到公网的可疑连接
echo "  检查出站到公网 IP 的连接:"
public_conn=$(ss -tunap state established 2>/dev/null \
    | awk 'NR>1 {print $5, $6, $7}' \
    | grep -vE '127\.|::1|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.')
if [[ -n "$public_conn" ]]; then
    info "出站公网连接 (请人工核实是否合理):"
    echo "$public_conn" | head -20 | sed 's/^/      /'
fi

# 5.3 /etc/hosts 异常条目
if grep -vE '^\s*(#|$|127\.|::1|::ffff)' /etc/hosts | grep -qE '\S'; then
    info "/etc/hosts 中的非默认条目:"
    grep -vE '^\s*(#|$)' /etc/hosts | sed 's/^/      /'
fi

# 5.4 iptables / nftables 规则（信息）
if [[ $QUICK -eq 0 ]]; then
    echo "  iptables 规则摘要 (filter 表):"
    iptables -L -n 2>/dev/null | head -20 | sed 's/^/    /'
fi

# ============================================================================
section 6 "持久化机制审计"
# ============================================================================

# 6.1 cron
echo "  系统级 crontab:"
[[ -f /etc/crontab ]] && grep -vE '^\s*(#|$)' /etc/crontab | sed 's/^/    /'
echo "  /etc/cron.* 目录非默认脚本:"
ls -la /etc/cron.{hourly,daily,weekly,monthly,d}/ 2>/dev/null \
    | grep -vE '^total|^\.|^\.\.|^d' | sed 's/^/    /'

echo "  各用户 crontab:"
for u in $(cut -f1 -d: /etc/passwd); do
    out=$(crontab -u "$u" -l 2>/dev/null)
    if [[ -n "$out" ]] && ! echo "$out" | grep -qE '^no crontab'; then
        warn "用户 $u 有 crontab:"
        echo "$out" | grep -vE '^\s*(#|$)' | sed 's/^/        /'
    fi
done

# 6.2 systemd 用户单元（这是 frp 持久化的常见手法）
echo "  systemd 系统单元 (最近 60 天修改的非系统包文件):"
find /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system \
    -maxdepth 2 -type f -name '*.service' -mtime -60 2>/dev/null \
    | xargs -I{} ls -la {} 2>/dev/null | sed 's/^/    /' | head -30

echo "  systemd 用户级单元 (~/.config/systemd/user/):"
for d in /home/*/.config/systemd/user /root/.config/systemd/user; do
    [[ -d "$d" ]] || continue
    files=$(find "$d" -type f 2>/dev/null)
    if [[ -n "$files" ]]; then
        warn "发现用户级 systemd 单元 (可被普通用户用于持久化):"
        echo "$files" | sed 's/^/        /'
    fi
done

# 6.3 启动脚本
for f in /etc/rc.local /etc/init.d/* /etc/profile /etc/bash.bashrc /etc/profile.d/*.sh; do
    [[ -f "$f" ]] || continue
    if [[ $(stat -c %Y "$f") -gt $(date -d '60 days ago' +%s) ]]; then
        info "$f 最近 60 天有改动: $(date -d @$(stat -c %Y "$f"))"
    fi
done

# 6.4 用户家目录的 .bashrc / .profile / .bash_profile
echo "  用户 shell 配置文件 (检查是否被注入):"
for u in $(awk -F: '$3>=1000 && $7~/(bash|sh|zsh)/{print $1":"$6}' /etc/passwd) \
         "root:/root"; do
    user=${u%%:*}; home=${u#*:}
    for rc in "$home/.bashrc" "$home/.profile" "$home/.bash_profile" "$home/.zshrc"; do
        [[ -f "$rc" ]] || continue
        # 可疑模式: curl|wget 管道执行、base64 解码执行、奇怪域名
        sus=$(grep -nE 'curl.+\|.*sh|wget.+\|.*sh|base64 -d|eval.*base64|/dev/tcp/' "$rc" 2>/dev/null)
        if [[ -n "$sus" ]]; then
            high "$rc 含可疑命令:"
            echo "$sus" | sed 's/^/        /'
        fi
    done
done

# ============================================================================
section 7 "文件系统异常 / SUID / 隐藏目录"
# ============================================================================

# 7.1 SUID/SGID 文件清单
echo "  非系统包的 SUID 文件 (可能是提权后门):"
suid_unusual=$(find / -xdev -type f -perm -4000 \
    -not -path '/proc/*' -not -path '/sys/*' \
    -not -path '/snap/*' -not -path '/var/lib/docker/*' 2>/dev/null \
    | xargs -I{} sh -c 'dpkg -S {} >/dev/null 2>&1 || echo {}' 2>/dev/null)
if [[ -n "$suid_unusual" ]]; then
    warn "未被任何 deb 包管理的 SUID 文件:"
    echo "$suid_unusual" | head -20 | sed 's/^/      /'
else
    ok "所有 SUID 文件都属于已安装的包"
fi

# 7.2 /tmp /dev/shm /var/tmp 中的可执行文件
echo "  /tmp /dev/shm /var/tmp 中的可执行文件:"
sus_tmp=$(find /tmp /var/tmp /dev/shm -xdev -type f \
    \( -perm -100 -o -perm -010 -o -perm -001 \) 2>/dev/null \
    | head -30)
if [[ -n "$sus_tmp" ]]; then
    warn "临时目录有可执行文件 (常用于 dropper):"
    ls -la $sus_tmp 2>/dev/null | sed 's/^/      /'
fi

# 7.3 家目录里的隐藏可执行文件
echo "  /home /root 下的隐藏可执行文件 (深度 4):"
hidden_exec=$(find /home /root -maxdepth 4 -xdev -type f -name '.*' \
    \( -perm -100 -o -perm -010 -o -perm -001 \) 2>/dev/null \
    | grep -vE '\.(git|cache|local|config|cargo|rustup|nvm|npm|conda|gnupg|ssh|m2)/' \
    | head -20)
[[ -n "$hidden_exec" ]] && warn "发现隐藏可执行文件:" && echo "$hidden_exec" | sed 's/^/      /'

# 7.4 最近修改的 /etc 文件
echo "  /etc 下最近 14 天修改的文件:"
find /etc -xdev -type f -mtime -14 2>/dev/null | head -30 | sed 's/^/    /'

# ============================================================================
section 8 "库劫持 / LD_PRELOAD / Rootkit 痕迹"
# ============================================================================

# 8.1 /etc/ld.so.preload
if [[ -s /etc/ld.so.preload ]]; then
    high "/etc/ld.so.preload 非空 (高度可疑，常见 Rootkit 持久化):"
    cat /etc/ld.so.preload | sed 's/^/      /'
else
    ok "/etc/ld.so.preload 为空"
fi

# 8.2 全局 LD_PRELOAD 环境变量
if grep -RE '^[^#]*LD_PRELOAD' /etc/environment /etc/profile /etc/profile.d/ 2>/dev/null; then
    high "环境变量中设置了 LD_PRELOAD (高度可疑)"
fi

# 8.3 已知 Rootkit 路径检查
ROOTKIT_PATHS=(
    /tmp/.ICE-unix/.X
    /usr/include/.../
    /dev/.udev/...
    /lib/libkeyutils.so.1.9
    /lib64/libkeyutils.so.1.9
    /usr/lib/.../...
    /etc/cron.daily/.....
)
for p in "${ROOTKIT_PATHS[@]}"; do
    if [[ -e "$p" ]]; then
        high "发现已知 Rootkit 痕迹路径: $p"
    fi
done

# 8.4 推荐运行 chkrootkit / rkhunter
if command -v chkrootkit >/dev/null 2>&1 && [[ $QUICK -eq 0 ]]; then
    echo "  运行 chkrootkit (摘要):"
    chkrootkit 2>/dev/null | grep -iE 'INFECTED|warning' | sed 's/^/      /' || ok "chkrootkit 无告警"
fi

# ============================================================================
section 9 "包完整性校验 (debsums)"
# ============================================================================
if command -v debsums >/dev/null 2>&1 && [[ $QUICK -eq 0 ]]; then
    echo "  正在运行 debsums (可能耗时 1~3 分钟)..."
    bad=$(debsums -c 2>/dev/null)
    if [[ -n "$bad" ]]; then
        high "以下系统文件被篡改:"
        echo "$bad" | head -30 | sed 's/^/      /'
    else
        ok "所有 deb 包文件完整"
    fi
else
    info "未安装 debsums  (建议: sudo apt install debsums) 或使用了 --quick"
fi

# ============================================================================
section 10 "日志与登录审计"
# ============================================================================

echo "  最近 10 次成功登录:"
last -a -n 10 2>/dev/null | sed 's/^/    /'

echo "  最近 10 次失败登录:"
lastb -a -n 10 2>/dev/null | sed 's/^/    /' || echo "    (lastb 不可用)"

# 10.1 SSH 暴力破解尝试统计
if [[ -f /var/log/auth.log ]]; then
    fail_count=$(grep -c 'Failed password' /var/log/auth.log 2>/dev/null || echo 0)
    if [[ $fail_count -gt 1000 ]]; then
        warn "/var/log/auth.log 中失败登录 $fail_count 次 (建议启用 CrowdSec/fail2ban)"
    else
        info "/var/log/auth.log 失败登录次数: $fail_count"
    fi

    echo "  Top 10 暴力破解来源 IP:"
    grep 'Failed password' /var/log/auth.log 2>/dev/null \
        | grep -oE 'from [0-9.]+' | sort | uniq -c | sort -rn | head -10 | sed 's/^/    /'
fi

# 10.2 sudo 命令历史
if [[ -f /var/log/auth.log ]]; then
    echo "  最近 sudo 调用 (Top 20):"
    grep -E 'sudo.*COMMAND' /var/log/auth.log 2>/dev/null \
        | tail -20 | sed 's/^/    /'
fi

# 10.3 是否有 bash history 被清空
echo "  各用户 bash history 状态:"
for h in /root/.bash_history /home/*/.bash_history; do
    [[ -e "$h" ]] || continue
    sz=$(stat -c %s "$h" 2>/dev/null)
    if [[ "$sz" == "0" ]]; then
        warn "$h 大小为 0 (可能被清空)"
    fi
    # 检查是否被指向 /dev/null
    if [[ "$(readlink -f "$h")" == "/dev/null" ]]; then
        high "$h 被软链到 /dev/null (攻击者抹除痕迹的常见手法)"
    fi
done

# ============================================================================
section 11 "Docker / 容器审计"
# ============================================================================
if command -v docker >/dev/null 2>&1; then
    info "Docker 已安装"
    echo "  运行中的容器:"
    docker ps --format 'table {{.ID}}\t{{.Image}}\t{{.Names}}\t{{.Ports}}' 2>/dev/null | sed 's/^/    /'

    echo "  以 --privileged 运行或挂载了宿主机敏感路径的容器:"
    for cid in $(docker ps -q 2>/dev/null); do
        info_json=$(docker inspect "$cid" 2>/dev/null)
        if echo "$info_json" | grep -q '"Privileged": true'; then
            warn "容器 $cid 以 privileged 模式运行"
        fi
        if echo "$info_json" | grep -qE '"/":|"/etc":|"/root":|"/var/run/docker.sock"'; then
            warn "容器 $cid 挂载了宿主机敏感路径"
        fi
    done

    # docker 组成员（拥有等价 root 权限）
    docker_users=$(getent group docker 2>/dev/null | awk -F: '{print $4}')
    [[ -n "$docker_users" ]] && info "docker 组成员 (等价 root): $docker_users"
else
    info "未安装 Docker"
fi

# ============================================================================
section 12 "GPU 状态 (实验室服务器特有)"
# ============================================================================
if command -v nvidia-smi >/dev/null 2>&1; then
    echo "  GPU 占用情况:"
    nvidia-smi --query-gpu=index,name,utilization.gpu,memory.used,memory.total \
        --format=csv 2>/dev/null | sed 's/^/    /'
    echo "  GPU 上运行的进程 (核对是否为已知用户):"
    nvidia-smi --query-compute-apps=pid,process_name,used_memory \
        --format=csv 2>/dev/null | sed 's/^/    /'

    # 列出 GPU 进程的所属用户
    for pid in $(nvidia-smi --query-compute-apps=pid --format=csv,noheader 2>/dev/null); do
        [[ -n "$pid" ]] && ps -o user=,cmd= -p "$pid" 2>/dev/null | sed "s/^/    PID $pid : /"
    done
else
    info "未检测到 NVIDIA GPU"
fi

# ============================================================================
section 13 "其他安全杂项"
# ============================================================================

# 13.1 /etc/passwd 与 /etc/shadow 权限
pp=$(stat -c '%a' /etc/passwd)
sp=$(stat -c '%a' /etc/shadow)
[[ "$pp" != "644" ]] && warn "/etc/passwd 权限异常: $pp (应为 644)" || ok "/etc/passwd 权限 644"
[[ "$sp" != "640" && "$sp" != "600" ]] && warn "/etc/shadow 权限异常: $sp (应为 640 或 600)" \
    || ok "/etc/shadow 权限 $sp"

# 13.2 /etc/sudoers.d/ 中的可疑文件
echo "  /etc/sudoers.d/ 内容:"
ls -la /etc/sudoers.d/ 2>/dev/null | sed 's/^/    /'

# 13.3 防火墙状态
if command -v ufw >/dev/null 2>&1; then
    info "UFW 状态: $(ufw status 2>/dev/null | head -1)"
fi
if command -v firewall-cmd >/dev/null 2>&1; then
    info "firewalld 状态: $(systemctl is-active firewalld 2>/dev/null)"
fi

# 13.4 封禁系统状态 (优先看 CrowdSec, 回落 fail2ban)
if command -v cscli >/dev/null 2>&1; then
    info "CrowdSec: $(systemctl is-active crowdsec 2>/dev/null)"
    info "CrowdSec firewall-bouncer: $(systemctl is-active crowdsec-firewall-bouncer 2>/dev/null)"
    # 统计目前封禁的 IP 数
    local_bans=$(cscli decisions list -o raw 2>/dev/null | tail -n +2 | wc -l)
    info "CrowdSec 当前封禁条目: ${local_bans}"
elif command -v fail2ban-client >/dev/null 2>&1; then
    info "fail2ban 状态: $(systemctl is-active fail2ban 2>/dev/null) (建议升级到 CrowdSec)"
else
    warn "未安装封禁系统 (建议: sudo bash install.sh --modules=04  # 安装 CrowdSec)"
fi

# ============================================================================
section 14 "总结"
# ============================================================================
echo
echo -e "${BOLD}=========================================="
echo -e "  扫描结果汇总"
echo -e "==========================================${NC}"
echo -e "  ${RED}HIGH  风险项: $HIGH${NC}"
echo -e "  ${YELLOW}MED   风险项: $MED${NC}"
echo -e "  ${CYAN}LOW   风险项: $LOW${NC}"
echo

if [[ $HIGH -gt 0 ]]; then
    echo -e "${RED}${BOLD}>> 发现高危项，请立即处置以下问题:${NC}"
    for f in "${FINDINGS_HIGH[@]}"; do echo -e "   ${RED}*${NC} $f"; done
    echo
fi
if [[ $MED -gt 0 ]]; then
    echo -e "${YELLOW}${BOLD}>> 中危项 (建议尽快处理):${NC}"
    for f in "${FINDINGS_MED[@]}"; do echo -e "   ${YELLOW}*${NC} $f"; done
    echo
fi

echo -e "完整日志已保存到: ${BOLD}$LOG_FILE${NC}"
echo

if [[ $HIGH -gt 0 ]]; then
    exit 2
elif [[ $MED -gt 0 ]]; then
    exit 1
else
    exit 0
fi
