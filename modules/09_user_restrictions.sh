#!/usr/bin/env bash
# Module: 09_user_restrictions
# Description: 学生用户限制 - 资源 / 权限 / 家目录 / 登录提示
# Idempotent: yes
# Reboot required: no
# ============================================================================
# 行为说明:
#   1. 创建 'students' 和 'no-tunnel' 组(给模块 10 用)
#   2. 把所有"非系统用户、非 sudo 用户"加入这两个组
#   3. 通过 /etc/security/limits.d/99-lab-sec.conf 限制 学生 资源
#   4. chmod 700 /home/<student>(家目录互不可读)
#   5. 安装登录提示(MOTD)显示使用守则
#   6. 可选(LAB_SEC_STRIP_SUDO=1):剥离非管理员的 sudo 权限
#
# 自定义配置(可选):
#   /etc/lab-sec/users.conf 格式:
#       ADMIN_USERS=alice bob
#       STUDENT_USERS=carol dave
#       PROTECTED_USERS=root jenkins   # 这些不会被分类
# ============================================================================

LAB_SEC_CONF_DIR=/etc/lab-sec
LAB_SEC_USERS_CONF="${LAB_SEC_CONF_DIR}/users.conf"

# 资源限制默认值(可在 /etc/lab-sec/limits.conf 覆盖)
: "${LIMIT_NPROC:=1024}"            # 最大进程数(防 fork bomb)
: "${LIMIT_NOFILE:=8192}"           # 最大打开文件数
: "${LIMIT_FSIZE:=unlimited}"       # 单个文件最大尺寸
: "${LIMIT_CPU:=unlimited}"         # 单进程最大 CPU 时间(秒)
: "${LIMIT_AS:=unlimited}"          # 虚拟内存
: "${LIMIT_MAXLOGINS:=10}"          # 同一用户最大同时登录数

hard_module() {
    log_step "用户限制模块开始..."

    # ---- 1. 准备配置目录 ----
    run_or_dry "mkdir -p ${LAB_SEC_CONF_DIR}"
    run_or_dry "chmod 755 ${LAB_SEC_CONF_DIR}"

    # ---- 2. 加载用户配置(如果已有)----
    local admin_users=""
    local student_users=""
    local protected_users="root daemon bin sys sync games man lp mail news uucp proxy www-data backup list irc gnats nobody systemd-network systemd-resolve systemd-timesync messagebus sshd _apt syslog tss landscape pollinate fwupd-refresh tcpdump uuidd ubuntu admin tunnel"

    if [[ -f "$LAB_SEC_USERS_CONF" ]]; then
        log_info "加载用户分类配置: $LAB_SEC_USERS_CONF"
        # shellcheck disable=SC1090
        source "$LAB_SEC_USERS_CONF"
        admin_users="${ADMIN_USERS:-}"
        student_users="${STUDENT_USERS:-}"
        protected_users="${PROTECTED_USERS:-$protected_users}"
    fi

    # ---- 3. 自动识别学生用户(如果配置文件未指定)----
    if [[ -z "$student_users" ]]; then
        log_info "自动识别用户..."
        # 选取条件: UID >= 1000 且 < 65534, 有 shell, 不在保护列表
        while IFS=: read -r username _ uid _ _ home shell; do
            [[ "$uid" -lt 1000 || "$uid" -ge 65534 ]] && continue
            [[ "$shell" =~ (nologin|false) ]] && continue
            # 跳过保护用户
            if [[ " $protected_users " =~ \ $username\  ]]; then
                continue
            fi
            # 是否在 sudo 组?是则归入 admin
            if id -nG "$username" 2>/dev/null | grep -qw sudo; then
                admin_users="${admin_users} $username"
            else
                student_users="${student_users} $username"
            fi
        done < /etc/passwd
        admin_users="$(echo "$admin_users" | xargs)"
        student_users="$(echo "$student_users" | xargs)"
    fi

    log_info "管理员用户: ${admin_users:-(无)}"
    log_info "学生用户  : ${student_users:-(无)}"

    # 保存识别结果(下次复用)
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > "$LAB_SEC_USERS_CONF" <<EOF
# lab-server-security :: users.conf
# Generated: $(date)
# 修改后重新运行 install.sh 来应用

ADMIN_USERS="$admin_users"
STUDENT_USERS="$student_users"
PROTECTED_USERS="$protected_users"
EOF
        chmod 644 "$LAB_SEC_USERS_CONF"
    fi

    # ---- 4. 创建 students 和 no-tunnel 组 ----
    for grp in students no-tunnel; do
        if ! getent group "$grp" &>/dev/null; then
            log_info "创建组: $grp"
            run_or_dry "groupadd --system $grp"
        else
            log_debug "组已存在: $grp"
        fi
    done

    # ---- 5. 把学生加入这两个组 ----
    for u in $student_users; do
        if id "$u" &>/dev/null; then
            log_info "添加 $u 到 students, no-tunnel 组"
            run_or_dry "usermod -aG students,no-tunnel $u"
        fi
    done

    # ---- 6. 配置 limits.conf ----
    log_step "配置资源限制..."
    backup_file /etc/security/limits.conf
    backup_dir /etc/security/limits.d

    local limits_file=/etc/security/limits.d/99-lab-sec.conf
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > "$limits_file" <<EOF
# ============================================================================
# lab-server-security :: 学生资源限制
# 生成时间: $(date)
# 此文件会被 install.sh 重新生成,请勿手工编辑
# 自定义请编辑 /etc/lab-sec/limits.conf 后重新运行 install.sh
# ============================================================================

# 学生组的硬限制
@students    hard    nproc       ${LIMIT_NPROC}
@students    hard    nofile      ${LIMIT_NOFILE}
@students    hard    fsize       ${LIMIT_FSIZE}
@students    hard    maxlogins   ${LIMIT_MAXLOGINS}

# 学生组的软限制(用户可以临时提高到 hard 上限)
@students    soft    nproc       $((LIMIT_NPROC / 2))
@students    soft    nofile      $((LIMIT_NOFILE / 2))

# 阻止 core dump(防止泄露内存内容)
@students    hard    core        0

EOF
        chmod 644 "$limits_file"
    fi
    log_success "资源限制写入: $limits_file"

    # ---- 7. 修复家目录权限(700 确保互不可读)----
    log_step "修复学生家目录权限..."
    for u in $student_users; do
        local home
        home=$(getent passwd "$u" | cut -d: -f6)
        if [[ -n "$home" ]] && [[ -d "$home" ]]; then
            local current_mode
            current_mode=$(stat -c '%a' "$home")
            if [[ "$current_mode" != "700" ]] && [[ "$current_mode" != "750" ]]; then
                log_info "$home: $current_mode -> 700"
                run_or_dry "chmod 700 '$home'"
            else
                log_debug "$home: 权限已是 $current_mode,跳过"
            fi
        fi
    done

    # ---- 8. 安装登录提示(MOTD)----
    log_step "安装登录提示..."
    backup_file /etc/profile.d/lab-welcome.sh
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > /etc/profile.d/lab-welcome.sh <<'EOF'
#!/bin/sh
# lab-server-security :: 登录提示
# 此文件会在每次用户 SSH 登录时执行

# 仅交互式 shell 显示
case "$-" in
    *i*) ;;
    *) return 0 ;;
esac

# 颜色
__C_R=$'\033[0;31m'
__C_G=$'\033[0;32m'
__C_Y=$'\033[0;33m'
__C_C=$'\033[0;36m'
__C_B=$'\033[1m'
__C_N=$'\033[0m'

# 主机信息
echo ""
echo "${__C_C}${__C_B}===================================================================${__C_N}"
echo "${__C_C}${__C_B}  $(hostname) -- 实验室共享服务器${__C_N}"
echo "${__C_C}${__C_B}===================================================================${__C_N}"
echo ""
echo "  当前时间 : $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo "  当前用户 : $(whoami)"
echo "  来源 IP  : ${SSH_CLIENT%% *}"

# 系统状态
__loadavg=$(awk '{print $1, $2, $3}' /proc/loadavg 2>/dev/null)
__memused=$(free -h 2>/dev/null | awk '/^Mem:/{printf "%s/%s", $3, $2}')
__diskuse=$(df -h / 2>/dev/null | awk 'NR==2 {printf "%s/%s (%s)", $3, $2, $5}')
echo "  系统负载 : ${__loadavg}"
echo "  内存使用 : ${__memused}"
echo "  根分区   : ${__diskuse}"

# GPU 状态(如果有)
if command -v nvidia-smi >/dev/null 2>&1; then
    __gpu_info=$(nvidia-smi --query-gpu=index,name,utilization.gpu,memory.used,memory.total \
        --format=csv,noheader,nounits 2>/dev/null)
    if [ -n "$__gpu_info" ]; then
        echo ""
        echo "  ${__C_Y}GPU 状态:${__C_N}"
        echo "$__gpu_info" | while IFS=, read -r idx name util mem_used mem_total; do
            printf "    GPU%s [%s] util=%s%%  mem=%sMB/%sMB\n" \
                "$idx" "$name" "$util" "$mem_used" "$mem_total"
        done
    fi
fi

# 使用守则简要(完整版见 docs/USER_POLICY.md)
echo ""
echo "${__C_Y}${__C_B}使用守则(简要):${__C_N}"
echo "  ${__C_R}*${__C_N} 严禁安装 frp / ngrok / 任何反向隧道工具"
echo "  ${__C_R}*${__C_N} 严禁运行挖矿程序 / 加密货币软件"
echo "  ${__C_R}*${__C_N} 严禁未经允许使用其他同学的资源"
echo "  ${__C_G}*${__C_N} 完整规定: cat /etc/lab-sec/USER_POLICY.md"
echo "  ${__C_G}*${__C_N} 问题反馈 : <你的联系方式>"
echo ""
echo "  本服务器所有操作均被审计,违规将依规处理。"
echo "${__C_C}${__C_B}===================================================================${__C_N}"
echo ""

unset __C_R __C_G __C_Y __C_C __C_B __C_N __loadavg __memused __diskuse __gpu_info
EOF
        chmod 755 /etc/profile.d/lab-welcome.sh
    fi
    log_success "登录提示已安装"

    # 复制 USER_POLICY.md 到一个学生能读的位置
    if [[ -f "${LAB_SEC_ROOT}/docs/USER_POLICY.md" ]]; then
        run_or_dry "cp ${LAB_SEC_ROOT}/docs/USER_POLICY.md ${LAB_SEC_CONF_DIR}/USER_POLICY.md"
        run_or_dry "chmod 644 ${LAB_SEC_CONF_DIR}/USER_POLICY.md"
    fi

    # ---- 9. 可选: 移除非管理员的 sudo ----
    if [[ "${LAB_SEC_STRIP_SUDO:-0}" == "1" ]]; then
        log_warn "★ 启用 LAB_SEC_STRIP_SUDO=1,将移除所有非 admin 用户的 sudo 权限"
        if confirm "确认从 sudo 组移除学生用户?" "n"; then
            for u in $student_users; do
                if id -nG "$u" 2>/dev/null | grep -qw sudo; then
                    log_warn "从 sudo 组移除: $u"
                    run_or_dry "gpasswd -d $u sudo"
                fi
                # 同时检查 wheel 组(RHEL 系)
                if id -nG "$u" 2>/dev/null | grep -qw wheel; then
                    log_warn "从 wheel 组移除: $u"
                    run_or_dry "gpasswd -d $u wheel"
                fi
            done
        fi
    else
        # 只是提示
        local sudo_students=""
        for u in $student_users; do
            if id -nG "$u" 2>/dev/null | grep -qw sudo; then
                sudo_students="${sudo_students} $u"
            fi
        done
        if [[ -n "$sudo_students" ]]; then
            log_warn "以下学生当前在 sudo 组(可考虑移除):"
            log_warn "  $sudo_students"
            log_warn "如需自动移除,运行: sudo LAB_SEC_STRIP_SUDO=1 bash install.sh --modules=09"
        fi
    fi

    # ---- 10. 部署 sudoers.d 模板(允许学生只能 sudo 特定命令)----
    log_step "部署受限 sudo 模板..."
    if [[ "$LAB_SEC_DRY_RUN" != "1" ]]; then
        cat > /etc/sudoers.d/99-lab-sec-template <<'EOF'
# ============================================================================
# lab-server-security :: 学生受限 sudo 模板
# ----------------------------------------------------------------------------
# 默认情况下,学生组(@students)没有任何 sudo 权限。
# 如果某些学生确实需要部分 sudo(如重启自己的容器),可在下方添加。
# 修改后用 'sudo visudo -c' 验证语法,确认无误后保存。
# ============================================================================

# 示例(默认全部注释,需要时取消):
# %students ALL=(ALL) NOPASSWD: /bin/systemctl restart docker
# alice ALL=(ALL) NOPASSWD: /usr/bin/nvidia-smi --gpu-reset

# 学生绝对禁止的命令(冗余防护,即使误授权也无法使用)
%students ALL=(ALL) !/bin/su, !/usr/bin/su, !/sbin/visudo, !/usr/sbin/visudo
%students ALL=(ALL) !/bin/passwd root, !/usr/bin/passwd root
%students ALL=(ALL) !/usr/sbin/useradd, !/usr/sbin/userdel, !/usr/sbin/usermod
%students ALL=(ALL) !/usr/sbin/groupadd, !/usr/sbin/groupdel, !/usr/sbin/groupmod
%students ALL=(ALL) !/bin/chown, !/usr/bin/chown
%students ALL=(ALL) !/bin/chmod /etc/*, !/usr/bin/chmod /etc/*
EOF
        chmod 440 /etc/sudoers.d/99-lab-sec-template
        # 验证 sudoers 语法
        if ! visudo -c -f /etc/sudoers.d/99-lab-sec-template; then
            log_error "sudoers 语法错误,移除该文件"
            rm -f /etc/sudoers.d/99-lab-sec-template
            return 1
        fi
    fi

    log_success "用户限制模块完成"
    log_info ""
    log_info "学生用户被加入: students, no-tunnel 组"
    log_info "限制配置: $limits_file"
    log_info "用户分类: $LAB_SEC_USERS_CONF"
    log_info ""
    log_info "如要查看某用户的当前限制,登录后运行: ulimit -a"

    return 0
}
