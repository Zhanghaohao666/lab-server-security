#!/usr/bin/env bash
# Module: 04_crowdsec
# Description: 安装并配置 CrowdSec (行为检测 + 社区威胁情报) 取代 fail2ban
# Idempotent: yes
# Reboot required: no
# ============================================================================
# 为什么用 CrowdSec 而不是 fail2ban:
#   - fail2ban 仅基于本机日志的 regex, 封禁只在本机
#   - CrowdSec 除 regex 检测外, 还会把你检出的恶意 IP 上报社区 (CAPI),
#     同时从全球黑名单下载 "别人刚检出" 的坏人 IP 提前封掉 (pre-emptive block)
#   - 在单机上和 fail2ban 一样易用 (apt 一键装), 但威胁情报层面强一个数量级
#
# 本模块做的事:
#   1. 通过 lib/common.sh 的 install_crowdsec_and_bouncer() 安装 crowdsec +
#      crowdsec-firewall-bouncer-iptables
#   2. 配置内网白名单 (避免误封自己)
#   3. 启用官方 SSH bruteforce 场景 (crowdsecurity/sshd)
#   4. 自动从 CAPI 同步社区黑名单 (CrowdSec 默认行为, 无需 enroll)
#   5. 如果系统上有旧版 fail2ban, 禁用它避免两套封禁打架
#
# 变量:
#   CROWDSEC_ENROLL_KEY (可选) - 若要把本机接入 CrowdSec Console,
#                                到 https://app.crowdsec.net 生成 enrollment
#                                key 再以 `CROWDSEC_ENROLL_KEY=xxx bash install.sh` 运行
# ============================================================================

hard_module() {
    log_step "安装 CrowdSec + firewall-bouncer..."

    # ---- 1. 调用 lib/common.sh 的共用安装器 ----
    install_crowdsec_and_bouncer

    # ---- 2. 停掉旧的 fail2ban (如果之前版本装过) ----
    if dpkg -s fail2ban &>/dev/null; then
        log_warn "检测到旧版 fail2ban 已安装"
        log_warn "CrowdSec 已接手 SSH 暴破封禁,禁用 fail2ban 避免两套同时工作"
        run_or_dry "systemctl disable --now fail2ban" || true
        log_info "fail2ban 配置保留在 /etc/fail2ban/ 方便下次排查,如需彻底删除:"
        log_info "  sudo apt-get remove --purge fail2ban"
    fi

    # ---- 3. 内网白名单 (避免在线邻机被误封) ----
    log_step "配置内网白名单..."
    backup_file /etc/crowdsec/parsers/s02-enrich/whitelists.yaml
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        mkdir -p /etc/crowdsec/parsers/s02-enrich
        cat > /etc/crowdsec/parsers/s02-enrich/whitelists.yaml <<'EOF'
# ============================================================================
# lab-server-security :: CrowdSec 白名单
# 被本文件列出的 IP/CIDR 永远不会被 CrowdSec 封禁,
# 避免管理员从内网或跳板机被误封后锁死
# ============================================================================
name: lab-sec/whitelists
description: "Never ban my own internal network"
whitelist:
  reason: "lab internal network"
  ip:
    - "127.0.0.1"
    - "::1"
  cidr:
    - "10.0.0.0/8"
    - "172.16.0.0/12"
    - "192.168.0.0/16"
EOF
        log_info "白名单已写入 /etc/crowdsec/parsers/s02-enrich/whitelists.yaml"
    fi

    # ---- 4. 让 CrowdSec 扫 SSH 日志 ----
    # Ubuntu 22.04+ 的 sshd 日志通常在 systemd journal, 不是 /var/log/auth.log
    # crowdsecurity/sshd 集合已经知道怎么挂, 确认下 acquisition 是否包含它
    log_step "检查 SSH 日志采集配置..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        local acq=/etc/crowdsec/acquis.yaml
        if [[ -f "$acq" ]] && ! grep -q 'sshd' "$acq"; then
            log_info "acquis.yaml 未显式收集 sshd journal, 追加"
            backup_file "$acq"
            cat >> "$acq" <<'EOF'

---
source: journalctl
journalctl_filter:
  - "_SYSTEMD_UNIT=ssh.service"
labels:
  type: syslog
EOF
            run_or_dry "systemctl restart crowdsec"
        else
            log_debug "acquis.yaml 已包含 sshd 源"
        fi
    fi

    # ---- 5. 可选: enroll 到 CrowdSec Console ----
    if [[ -n "${CROWDSEC_ENROLL_KEY:-}" ]] && [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        log_step "把本机接入 CrowdSec Console..."
        run_or_dry "cscli console enroll '${CROWDSEC_ENROLL_KEY}' || true"
        log_info "登录 https://app.crowdsec.net 可以看到本机的事件"
    else
        log_info "未提供 CROWDSEC_ENROLL_KEY, 跳过 Console 接入"
        log_info "想要 Web UI 管理, 到 https://app.crowdsec.net 注册(免费), 然后:"
        log_info "  CROWDSEC_ENROLL_KEY=<key> sudo -E bash install.sh --modules=04"
    fi

    # ---- 6. 最终状态 ----
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        log_info ""
        log_info "=== CrowdSec 当前决策 (最近封禁的 IP) ==="
        cscli decisions list 2>/dev/null | head -20 >&2 || true
    fi

    log_success "CrowdSec 配置完成"
    return 0
}
