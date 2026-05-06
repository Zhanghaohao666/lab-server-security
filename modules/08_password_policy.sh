#!/usr/bin/env bash
# Module: 08_password_policy
# Description: 密码强度策略 + 失败锁定(pwquality + faillock)
# Idempotent: yes
# Reboot required: no
# ============================================================================

hard_module() {
    log_step "密码策略加固..."

    ensure_pkg libpam-pwquality

    # ---- 1. pwquality 强度策略 ----
    log_step "配置密码强度要求..."
    backup_file /etc/security/pwquality.conf

    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > /etc/security/pwquality.conf <<'EOF'
# ============================================================================
# lab-server-security :: 密码强度策略
# ============================================================================

# 最小长度
minlen = 12

# 必须包含的字符类型(每类至少 N 个,负数=必须)
dcredit = -1   # 至少 1 个数字
ucredit = -1   # 至少 1 个大写
lcredit = -1   # 至少 1 个小写
ocredit = -1   # 至少 1 个特殊字符

# 最少不同字符数
minclass = 3

# 不允许包含用户名
usercheck = 1

# 不允许重复字符
maxrepeat = 3

# 检查字典(常见密码)
dictcheck = 1

# 不允许的连续字符数
maxsequence = 4

# 禁止 GECOS 字段(全名等)出现在密码里
gecoscheck = 1

# 强制策略也对 root 生效
enforce_for_root = 1
EOF
    fi

    # ---- 2. PAM 集成 ----
    log_step "集成 pwquality 到 PAM..."
    backup_file /etc/pam.d/common-password
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        # 仅在没启用时启用
        if ! grep -qE '^password.*pam_pwquality' /etc/pam.d/common-password; then
            sed -i 's|^password.*requisite.*pam_unix.*$|password requisite pam_pwquality.so retry=3\n&|' /etc/pam.d/common-password 2>/dev/null || true
        fi
        # 让 pam_unix 知道历史(remember=5 不让重复用过去 5 个密码)
        if ! grep -qE 'remember=' /etc/pam.d/common-password; then
            sed -i 's|^\(password.*pam_unix.*sha512.*\)$|\1 remember=5|' /etc/pam.d/common-password
        fi
    fi

    # ---- 3. login.defs 老化策略 ----
    log_step "调整 /etc/login.defs..."
    backup_file /etc/login.defs
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        # 密码最长有效期(强制 180 天换密码 - 学生用户)
        sed -i 's/^PASS_MAX_DAYS.*/PASS_MAX_DAYS\t180/' /etc/login.defs
        # 密码最短间隔(防止学生快速换密码绕过 history)
        sed -i 's/^PASS_MIN_DAYS.*/PASS_MIN_DAYS\t1/' /etc/login.defs
        # 过期前 7 天提示
        sed -i 's/^PASS_WARN_AGE.*/PASS_WARN_AGE\t7/' /etc/login.defs
        # 默认家目录权限
        sed -i 's/^UMASK.*/UMASK\t\t027/' /etc/login.defs
    fi

    # ---- 4. faillock 失败锁定 ----
    log_step "配置失败登录锁定(faillock)..."
    backup_file /etc/security/faillock.conf
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        # Ubuntu 22.04+ 用 faillock 替代了 tally2
        if [[ -f /etc/security/faillock.conf ]] || command -v faillock &>/dev/null; then
            cat > /etc/security/faillock.conf <<'EOF'
# ============================================================================
# lab-server-security :: 失败登录锁定
# ============================================================================

# 锁定计数(本地存储)
dir = /var/run/faillock

# 失败 N 次后锁定
deny = 5

# 失败计数过期时间(秒)
fail_interval = 900

# 锁定时长(秒)- 15 分钟
unlock_time = 900

# 不锁定 root(防自锁)
even_deny_root
root_unlock_time = 60
EOF

            # 集成到 PAM
            if ! grep -q 'pam_faillock' /etc/pam.d/common-auth 2>/dev/null; then
                sed -i '/pam_unix.so/i auth required pam_faillock.so preauth' /etc/pam.d/common-auth
                sed -i '/pam_unix.so/a auth [default=die] pam_faillock.so authfail\nauth sufficient pam_faillock.so authsucc' /etc/pam.d/common-auth
            fi
            if ! grep -q 'pam_faillock' /etc/pam.d/common-account 2>/dev/null; then
                sed -i '/pam_unix.so/i account required pam_faillock.so' /etc/pam.d/common-account
            fi
        else
            log_warn "faillock 不可用,跳过(系统较老)"
        fi
    fi

    log_success "密码策略加固完成"
    log_info ""
    log_info "测试密码强度(以普通用户):"
    log_info "  passwd"
    log_info ""
    log_info "查看用户失败计数:"
    log_info "  sudo faillock --user <username>"
    log_info ""
    log_info "解锁某用户(误锁时):"
    log_info "  sudo faillock --user <username> --reset"

    return 0
}
