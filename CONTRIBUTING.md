# Contributing 贡献指南

感谢你想为 `lab-server-security` 贡献代码！

## 提交 Issue

发现 bug / 想要新功能时，请在 GitHub Issues 提交，包含：
- **OS 版本**：`cat /etc/os-release` 的输出
- **复现步骤**：完整的命令序列
- **期望结果 vs 实际结果**
- **相关日志**：`/var/log/lab-sec/install_*.log` 的关键片段

## 提交 Pull Request

1. **Fork 本仓库**
2. **建立分支**：`git checkout -b feature/xxx` 或 `fix/xxx`
3. **遵循代码风格**（见下）
4. **测试**：在干净的 Ubuntu 22.04 VM 上至少跑过 `--dry-run`
5. **提交 PR**，描述变更内容

## 代码风格

### Bash 脚本

- **始终** 使用 `set -euo pipefail`（在新模块中）
- **始终** 引用变量：`"$var"` 而不是 `$var`
- **使用** `lib/common.sh` 提供的函数（`log_*`、`backup_file`、`run_or_dry`、`ensure_pkg`）
- **不要** 直接调 `apt-get install` 等破坏性命令——通过 `run_or_dry` 包装以支持 dry-run
- **幂等**：每个模块运行 N 次结果相同
- **缩进**：4 空格

### 模块结构

每个 `modules/NN_xxx.sh` 必须：

```bash
#!/usr/bin/env bash
# Module: NN_xxx
# Description: <一句话描述>
# Idempotent: yes
# Reboot required: no/maybe/yes
# ============================================================================

hard_module() {
    log_step "..."
    # 主要逻辑
    return 0
}
```

### 命名约定

| 类型 | 约定 | 示例 |
|---|---|---|
| 模块文件 | `NN_underscore_case.sh` | `09_user_restrictions.sh` |
| 函数 | `snake_case` | `hard_module` |
| 全局变量 | `UPPER_SNAKE` 或 `LAB_SEC_*` | `LAB_SEC_BACKUP_DIR` |
| 局部变量 | `lower_snake` | `local admin_user` |

## 添加新模块

1. **选择编号**（避免冲突）：
   - `00-19`：核心加固
   - `20-49`：可选加固
   - `50-89`：监控/审计扩展
   - `90-99`：特殊场景（如 99 给阿里云堡垒）

2. **创建文件**：复制一个简单模块（如 `modules/05_unattended_upgrades.sh`）作为骨架

3. **更新 `install.sh`**：在 `level_modules()` 中决定它属于哪个等级

4. **更新 `README.md`**：在模块表中加一行

5. **测试**：
   ```bash
   sudo bash install.sh --modules=NN --dry-run
   sudo bash install.sh --modules=NN
   sudo bash install.sh --rollback /root/lab-sec-backup_<时间戳>
   ```

## 添加新发行版支持

目前仅支持 Debian/Ubuntu。要支持 RHEL/CentOS/Rocky：

1. **修改 `lib/common.sh`**：
   - `is_rhel_family` 已经存在，无需添加
   - `ensure_pkg` 改为根据 OS 调用 `dnf` 或 `apt`
   - 配置文件路径：`/etc/audit/rules.d`、`/etc/security/pwquality.conf` 等通常一致

2. **修改 `modules/02_firewall.sh`**：UFW 改用 firewalld

3. **修改 `modules/05_unattended_upgrades.sh`**：改用 `dnf-automatic`

4. **修改 `modules/11_apparmor.sh`**：RHEL 系用 SELinux，需要重写

5. **测试**：在 Rocky 9 / Alma 9 / RHEL 9 上验证

欢迎以 PR 形式提交！

## 安全披露

发现安全问题，请**不要**在公开 Issue 中提，而是邮件联系 `<your-email>`。

## 行为准则

- 互相尊重
- 友好回应新人
- 拒绝攻击性语言
