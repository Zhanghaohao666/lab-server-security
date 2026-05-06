#!/usr/bin/env bash
# Module: 10_anti_tunnel
# Description: 反 frp / 反挖矿守护进程 + 出站防火墙策略
# Idempotent: yes
# Reboot required: no
# ============================================================================
# 部署内容:
#   1. /usr/local/sbin/lab-tunnel-watchdog.sh   - 监控脚本
#   2. /etc/systemd/system/lab-tunnel-watchdog.service
#   3. /etc/systemd/system/lab-tunnel-watchdog.timer
#   4. /etc/lab-sec/anti-tunnel.conf            - 配置文件(白名单)
#   5. iptables OUTPUT 规则(限制 no-tunnel 组用户的出站连接)
#   6. /var/log/lab-sec/anti-tunnel.log         - 日志
# ============================================================================

LAB_SEC_CONF_DIR=/etc/lab-sec
WATCHDOG_BIN=/usr/local/sbin/lab-tunnel-watchdog.sh
WATCHDOG_CONF="${LAB_SEC_CONF_DIR}/anti-tunnel.conf"
WATCHDOG_SERVICE=/etc/systemd/system/lab-tunnel-watchdog.service
WATCHDOG_TIMER=/etc/systemd/system/lab-tunnel-watchdog.timer
WATCHDOG_LOG=/var/log/lab-sec/anti-tunnel.log

hard_module() {
    log_step "反隧道模块开始..."

    # ---- 1. 准备目录 ----
    run_or_dry "mkdir -p ${LAB_SEC_CONF_DIR} /var/log/lab-sec"
    run_or_dry "chmod 755 ${LAB_SEC_CONF_DIR}"

    # ---- 2. 写默认配置 ----
    if [[ ! -f "$WATCHDOG_CONF" ]]; then
        log_info "写入默认配置: $WATCHDOG_CONF"
        if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
            cat > "$WATCHDOG_CONF" <<'EOF'
# ============================================================================
# lab-tunnel-watchdog :: 配置文件
# ----------------------------------------------------------------------------
# 修改后重启服务: systemctl restart lab-tunnel-watchdog.timer
# ============================================================================

# 运行模式: enforce(发现即处置) / monitor(仅记录,不处置)
WATCHDOG_MODE=enforce

# 是否在发现时杀进程
KILL_BAD_PROCESSES=1

# 是否将 /tmp /dev/shm 中的可执行文件隔离
QUARANTINE_TMPFS_BINARIES=1

# 隔离目录
QUARANTINE_DIR=/var/quarantine

# 邮件告警(留空则不发)
ALERT_EMAIL=""

# Webhook 告警(钉钉/飞书/Slack/Server酱,留空则不发)
ALERT_WEBHOOK=""

# 已知坏进程名(以下进程发现即视为恶意)
BAD_PROCESS_NAMES=(
    # 反向代理 / 隧道工具
    frpc frps ngrok gost nps rathole chisel cloudflared
    natapp tunnel-client zerotier-one wireguard-go
    # 已知矿机
    xmrig kdevtmpfsi kinsing dbus-systemd kthrotlds
    # 远控
    netcat-traditional ncat socat-tunnel
)

# 白名单进程(即使匹配 BAD_PROCESS_NAMES 也不处置)
# 格式: 一行一个进程绝对路径
WHITELIST_BINARIES=(
    # 系统级 wireguard(管理员部署的 VPN 不算违规)
    /usr/bin/wg-quick
    /usr/bin/wireguard
)

# 白名单 systemd 服务(这些服务启动的子进程不视为违规)
WHITELIST_SYSTEMD_UNITS=(
    aliyun-tunnel.service
    aliyun-tunnel-*.service
    wg-quick@*.service
    tailscaled.service
    headscale.service
)

# 白名单家目录用户(管理员可以跑特殊工具)
WHITELIST_USERS=(
    root
    admin
)

# /tmp /dev/shm 中允许的可执行文件名前缀
TMPFS_WHITELIST_PREFIXES=(
    systemd-private-
    snap-private-
)
EOF
            chmod 644 "$WATCHDOG_CONF"
        fi
    else
        log_info "配置已存在,保留: $WATCHDOG_CONF"
    fi

    # ---- 3. 写 watchdog 脚本 ----
    log_step "部署 watchdog 脚本..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > "$WATCHDOG_BIN" <<'WATCHDOG_EOF'
#!/usr/bin/env bash
# ============================================================================
# lab-tunnel-watchdog
# ----------------------------------------------------------------------------
# 由 lab-server-security 部署,每 N 分钟扫描一次系统:
#   - 隧道工具进程(frpc/ngrok/gost/...)
#   - 矿机进程
#   - 异常的 ssh -R 反向隧道
#   - /tmp /dev/shm 中的可执行文件
# 详见: /etc/lab-sec/anti-tunnel.conf
# ============================================================================

set -uo pipefail

CONF=/etc/lab-sec/anti-tunnel.conf
LOG=/var/log/lab-sec/anti-tunnel.log
LOCK=/run/lab-tunnel-watchdog.lock

# 默认值
WATCHDOG_MODE=enforce
KILL_BAD_PROCESSES=1
QUARANTINE_TMPFS_BINARIES=1
QUARANTINE_DIR=/var/quarantine
ALERT_EMAIL=""
ALERT_WEBHOOK=""
BAD_PROCESS_NAMES=()
WHITELIST_BINARIES=()
WHITELIST_SYSTEMD_UNITS=()
WHITELIST_USERS=(root admin)
TMPFS_WHITELIST_PREFIXES=()

# 加载配置
[[ -r "$CONF" ]] && source "$CONF"

# 锁(防止 timer 重叠)
exec 9>"$LOCK"
flock -n 9 || exit 0

# 准备目录
mkdir -p "$(dirname "$LOG")" "$QUARANTINE_DIR" 2>/dev/null
chmod 700 "$QUARANTINE_DIR" 2>/dev/null

# 工具函数
ts() { date '+%Y-%m-%d %H:%M:%S'; }
log() { echo "$(ts) [$1] $2" >> "$LOG"; }
alert() {
    local level="$1" msg="$2"
    log "$level" "$msg"
    # 邮件
    if [[ -n "$ALERT_EMAIL" ]] && command -v mail &>/dev/null; then
        echo "$msg" | mail -s "[lab-sec][$level] $(hostname)" "$ALERT_EMAIL" 2>/dev/null || true
    fi
    # Webhook(简单 POST,适配大多数)
    if [[ -n "$ALERT_WEBHOOK" ]] && command -v curl &>/dev/null; then
        curl -sf -m 5 -X POST -H 'Content-Type: application/json' \
            -d "{\"msgtype\":\"text\",\"text\":{\"content\":\"[lab-sec][$level] $(hostname): $msg\"}}" \
            "$ALERT_WEBHOOK" >/dev/null 2>&1 || true
    fi
}

# 判断进程是否在白名单
is_whitelisted() {
    local pid="$1"
    [[ -d "/proc/$pid" ]] || return 0   # 进程已退出,放过

    local exe user unit
    exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || echo "")
    user=$(stat -c '%U' "/proc/$pid" 2>/dev/null || echo "")

    # 用户白名单
    for u in "${WHITELIST_USERS[@]}"; do
        [[ "$user" == "$u" ]] && return 0
    done

    # 二进制白名单
    for b in "${WHITELIST_BINARIES[@]}"; do
        [[ "$exe" == "$b" ]] && return 0
    done

    # systemd 单元白名单(检查父级 cgroup)
    if [[ -r "/proc/$pid/cgroup" ]]; then
        local cg
        cg=$(grep -E 'name=systemd|^0::' "/proc/$pid/cgroup" 2>/dev/null | head -1)
        for unit_pattern in "${WHITELIST_SYSTEMD_UNITS[@]}"; do
            # 把 glob 转成 regex
            local re="${unit_pattern//\*/.*}"
            if [[ "$cg" =~ $re ]]; then
                return 0
            fi
        done
    fi

    return 1
}

# 处置(kill 或仅告警)
take_action() {
    local pid="$1" reason="$2"
    local exe user cmdline
    exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || echo "?")
    user=$(stat -c '%U' "/proc/$pid" 2>/dev/null || echo "?")
    cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | head -c 200)

    local msg="$reason: PID=$pid USER=$user EXE=$exe CMD=[$cmdline]"

    if [[ "$WATCHDOG_MODE" == "enforce" ]] && [[ "$KILL_BAD_PROCESSES" == "1" ]]; then
        kill -9 "$pid" 2>/dev/null
        msg="$msg [KILLED]"
        alert HIGH "$msg"
    else
        msg="$msg [MONITOR-only]"
        alert WARN "$msg"
    fi
}

# ============================================================================
# 检测 1: 已知坏进程名
# ============================================================================
detect_bad_processes() {
    for proc_name in "${BAD_PROCESS_NAMES[@]}"; do
        # pgrep 的 -x 精确匹配进程名
        while read -r pid; do
            [[ -z "$pid" ]] && continue
            if is_whitelisted "$pid"; then
                continue
            fi
            take_action "$pid" "BAD_PROCESS($proc_name)"
        done < <(pgrep -x "$proc_name" 2>/dev/null)

        # 也检查 cmdline 中是否有这个名字(防止改名后绕过)
        # 仅当不与系统命令冲突时
        case "$proc_name" in
            ssh|bash|python*|node|perl) continue ;;  # 太通用,跳过
        esac
        while IFS= read -r line; do
            local pid="${line%%:*}"
            [[ -z "$pid" || ! -d "/proc/$pid" ]] && continue
            if is_whitelisted "$pid"; then continue; fi
            take_action "$pid" "BAD_PROCESS_CMDLINE($proc_name)"
        done < <(grep -lE "(^|/)${proc_name}([[:space:]]|\$)" /proc/*/cmdline 2>/dev/null \
                | awk -F/ '{print $3}' | sort -u | head -50 | sed 's/$/:/')
    done
}

# ============================================================================
# 检测 2: 异常的 ssh -R 反向隧道
# ============================================================================
detect_ssh_tunnels() {
    # 找所有 ssh 进程,检查 cmdline 是否含 -R / -L / -D
    while read -r pid; do
        [[ -z "$pid" || ! -d "/proc/$pid" ]] && continue
        local cmdline
        cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
        # 跳过系统级 autossh(已在白名单)
        if is_whitelisted "$pid"; then continue; fi
        # 检测端口转发参数
        if echo "$cmdline" | grep -qE -- ' -[RDL] [0-9]'; then
            take_action "$pid" "SSH_TUNNEL_DETECTED"
        fi
    done < <(pgrep -x ssh 2>/dev/null; pgrep -x autossh 2>/dev/null)
}

# ============================================================================
# 检测 3: /tmp 和 /dev/shm 中的可执行文件
# ============================================================================
detect_tmpfs_executables() {
    local quarantine="${QUARANTINE_TMPFS_BINARIES:-1}"

    for dir in /tmp /dev/shm /var/tmp; do
        [[ -d "$dir" ]] || continue
        find "$dir" -maxdepth 5 -type f -perm /111 2>/dev/null | while read -r f; do
            local fname
            fname=$(basename "$f")
            # 检查白名单前缀
            local skip=0
            for prefix in "${TMPFS_WHITELIST_PREFIXES[@]}"; do
                [[ "$fname" == ${prefix}* ]] && { skip=1; break; }
            done
            [[ "$skip" == "1" ]] && continue

            # 跳过文本脚本(误报多)
            if file -b "$f" 2>/dev/null | grep -qiE 'script|text'; then
                continue
            fi

            # 处置
            local msg="EXECUTABLE_IN_TMPFS: $f"
            if [[ "$WATCHDOG_MODE" == "enforce" ]] && [[ "$quarantine" == "1" ]]; then
                local dest="${QUARANTINE_DIR}/$(date +%Y%m%d_%H%M%S)_$(basename "$f").quarantined"
                mv "$f" "$dest" 2>/dev/null && {
                    chmod 000 "$dest" 2>/dev/null
                    msg="$msg -> $dest [QUARANTINED]"
                }
            fi
            alert HIGH "$msg"
        done
    done
}

# ============================================================================
# 检测 4: /etc/ld.so.preload(库劫持)
# ============================================================================
detect_ldpreload() {
    if [[ -s /etc/ld.so.preload ]]; then
        alert HIGH "LD_SO_PRELOAD_NONEMPTY: $(cat /etc/ld.so.preload | tr '\n' ' ')"
    fi
}

# ============================================================================
# 检测 5: 异常 setuid 二进制
# ============================================================================
detect_new_suid() {
    local baseline=/var/lib/lab-sec/suid.baseline
    mkdir -p "$(dirname "$baseline")"
    local current=/tmp/.lab-sec-suid-current
    find / -xdev -perm -4000 -type f 2>/dev/null | sort > "$current"
    if [[ ! -f "$baseline" ]]; then
        cp "$current" "$baseline"
        log INFO "SUID baseline created"
    else
        local newones
        newones=$(comm -13 "$baseline" "$current")
        if [[ -n "$newones" ]]; then
            alert HIGH "NEW_SUID_BINARIES: $(echo "$newones" | tr '\n' ' ')"
            # 不自动加入 baseline,等管理员审核
        fi
    fi
    rm -f "$current"
}

# ============================================================================
# 主流程
# ============================================================================
log INFO "watchdog scan started (mode=$WATCHDOG_MODE)"

detect_bad_processes
detect_ssh_tunnels
detect_tmpfs_executables
detect_ldpreload
detect_new_suid

log INFO "watchdog scan finished"
WATCHDOG_EOF
        chmod 750 "$WATCHDOG_BIN"
        chown root:root "$WATCHDOG_BIN"
    fi

    # ---- 4. 写 systemd 单元 ----
    log_step "部署 systemd 单元..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > "$WATCHDOG_SERVICE" <<EOF
[Unit]
Description=lab-server-security tunnel/miner watchdog
Documentation=file:${LAB_SEC_ROOT}/README.md

[Service]
Type=oneshot
ExecStart=${WATCHDOG_BIN}
User=root
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/log/lab-sec /var/quarantine /var/lib/lab-sec
ProtectHome=true
PrivateTmp=false
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
StandardOutput=journal
StandardError=journal
EOF

        cat > "$WATCHDOG_TIMER" <<EOF
[Unit]
Description=Run lab-tunnel-watchdog every 2 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=2min
AccuracySec=15s
RandomizedDelaySec=20

[Install]
WantedBy=timers.target
EOF
    fi

    log_step "启动 watchdog timer..."
    run_or_dry "systemctl daemon-reload"
    run_or_dry "systemctl enable --now lab-tunnel-watchdog.timer"

    # ---- 5. 配置 iptables OUTPUT 规则(no-tunnel 组限流出方向)----
    log_step "配置 no-tunnel 组的出站防火墙..."

    # 确保组存在(如果模块 09 未运行,我们也建一个)
    if ! getent group no-tunnel &>/dev/null; then
        run_or_dry "groupadd --system no-tunnel"
        log_warn "no-tunnel 组不存在,已创建。建议先运行模块 09 把学生加进去。"
    fi

    # 检查是否安装了 iptables-persistent
    if ! dpkg -s iptables-persistent &>/dev/null; then
        log_info "安装 iptables-persistent(用于持久化规则)..."
        # 自动接受 prompt
        run_or_dry "echo 'iptables-persistent iptables-persistent/autosave_v4 boolean false' | debconf-set-selections"
        run_or_dry "echo 'iptables-persistent iptables-persistent/autosave_v6 boolean false' | debconf-set-selections"
        ensure_pkg iptables-persistent
    fi

    # 写一个独立的规则文件,避免污染 ufw
    local fw_script=/usr/local/sbin/lab-sec-output-rules.sh
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > "$fw_script" <<'FW_EOF'
#!/usr/bin/env bash
# lab-server-security :: no-tunnel 组出站策略
# 由 systemd 在每次启动时执行

set -e

# 链名
CHAIN=LAB_SEC_NO_TUNNEL

# 创建链(如果不存在)
iptables -N "$CHAIN" 2>/dev/null || iptables -F "$CHAIN"

# 允许已建立的连接(必须最先,否则用户连进来后无法响应)
iptables -A "$CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# 允许本地回环
iptables -A "$CHAIN" -o lo -j ACCEPT

# 允许 DNS
iptables -A "$CHAIN" -p udp --dport 53 -j ACCEPT
iptables -A "$CHAIN" -p tcp --dport 53 -j ACCEPT

# 允许 NTP(系统时间同步)
iptables -A "$CHAIN" -p udp --dport 123 -j ACCEPT

# 允许 HTTP/HTTPS(pip/conda/apt/git 等需要)
iptables -A "$CHAIN" -p tcp --dport 80 -j ACCEPT
iptables -A "$CHAIN" -p tcp --dport 443 -j ACCEPT

# 允许 SSH(连别的服务器、git over ssh)
iptables -A "$CHAIN" -p tcp --dport 22 -j ACCEPT

# 允许 ICMP(ping)
iptables -A "$CHAIN" -p icmp --icmp-type echo-request -j ACCEPT

# 允许局域网(实验室内部互访)
iptables -A "$CHAIN" -d 10.0.0.0/8 -j ACCEPT
iptables -A "$CHAIN" -d 172.16.0.0/12 -j ACCEPT
iptables -A "$CHAIN" -d 192.168.0.0/16 -j ACCEPT

# 记录被拒绝的(供审计)
iptables -A "$CHAIN" -m limit --limit 5/min -j LOG --log-prefix "LAB_SEC_NO_TUNNEL_REJECT: " --log-level 4

# 默认拒绝
iptables -A "$CHAIN" -j REJECT --reject-with icmp-port-unreachable

# 把 no-tunnel 组的所有出站流量送进这个链
# 使用 owner 模块按 GID 匹配
NO_TUNNEL_GID=$(getent group no-tunnel | cut -d: -f3)
if [[ -n "$NO_TUNNEL_GID" ]]; then
    # 先删除可能存在的旧 jump,避免重复
    while iptables -C OUTPUT -m owner --gid-owner "$NO_TUNNEL_GID" -j "$CHAIN" 2>/dev/null; do
        iptables -D OUTPUT -m owner --gid-owner "$NO_TUNNEL_GID" -j "$CHAIN"
    done
    iptables -I OUTPUT 1 -m owner --gid-owner "$NO_TUNNEL_GID" -j "$CHAIN"
fi

echo "lab-sec output rules applied for gid=$NO_TUNNEL_GID"
FW_EOF
        chmod 750 "$fw_script"

        # systemd 服务: 在每次启动时应用规则
        cat > /etc/systemd/system/lab-sec-output-rules.service <<EOF
[Unit]
Description=lab-server-security :: apply no-tunnel output rules
After=network.target
Before=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${fw_script}

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
    fi

    log_step "应用出站规则..."
    run_or_dry "systemctl enable --now lab-sec-output-rules.service"

    # 立即触发一次 watchdog 验证
    log_step "立即跑一次 watchdog 自检..."
    run_or_dry "systemctl start lab-tunnel-watchdog.service"

    log_success "反隧道模块完成"
    log_info ""
    log_info "守护进程: lab-tunnel-watchdog.timer(每 2 分钟)"
    log_info "日志位置: $WATCHDOG_LOG"
    log_info "配置位置: $WATCHDOG_CONF"
    log_info "出站策略: 已对 no-tunnel 组生效"
    log_info ""
    log_info "查看 watchdog 状态:"
    log_info "  systemctl status lab-tunnel-watchdog.timer"
    log_info "  tail -f $WATCHDOG_LOG"
    log_info ""
    log_info "如学生反映被误拦,临时关闭 enforce 模式:"
    log_info "  sudo sed -i 's/WATCHDOG_MODE=.*/WATCHDOG_MODE=monitor/' $WATCHDOG_CONF"
    log_info "  sudo systemctl restart lab-tunnel-watchdog.timer"

    return 0
}
