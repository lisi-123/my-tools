
#!/usr/bin/env bash
set -Eeuo pipefail

# ==========================================
# VPS IP SSL 证书自动签发脚本
# Debian / Ubuntu
# CA: Let's Encrypt
# Profile: shortlived
# ==========================================

ACME_HOME="/root/.acme.sh"
ACME="$ACME_HOME/acme.sh"

CERT_DIR="/etc/ssl/acme-ip"
CERT="$CERT_DIR/server.crt"
KEY="$CERT_DIR/server.key"

LOG="/var/log/acme-ip-issue.log"
CRON_FILE="/etc/cron.d/acme-ip-renew"

HOOK_DIR="/usr/local/lib/acme-ip"
PRE_HOOK="$HOOK_DIR/pre-hook.sh"
POST_HOOK="$HOOK_DIR/post-hook.sh"
HOOK_STATE="$HOOK_DIR/stopped-services"

IP=""

# ==========================================
# 基础函数
# ==========================================

log() {
    echo -e "\n[$(date '+%F %T')] $*" | tee -a "$LOG"
}

fail() {
    log "错误：$*"
    echo
    echo "最近 60 行日志："
    tail -n 60 "$LOG"
    exit 1
}

[[ $EUID -eq 0 ]] || {
    echo "请使用 root 用户运行。"
    exit 1
}

mkdir -p "$CERT_DIR" "$HOOK_DIR"
touch "$LOG"
chmod 600 "$LOG"

# ==========================================
# 安装依赖
# ==========================================

log "检查系统依赖..."

export DEBIAN_FRONTEND=noninteractive

apt-get update -qq || fail "apt 软件源更新失败。"

apt-get install -y curl openssl iproute2 python3 ca-certificates \
    >>"$LOG" 2>&1 || fail "依赖安装失败。"

# ==========================================
# 用户输入公网 IPv4
# ==========================================

echo
echo "=========================================="
echo "       VPS IP SSL 证书自动签发"
echo "=========================================="
echo

while true; do
    read -rp "请输入需要签发证书的公网 IPv4：" IP

    if [[ -z "$IP" ]]; then
        echo "IP 不能为空。"
        continue
    fi

    if ! python3 -c '
import ipaddress, sys
try:
    ip = ipaddress.ip_address(sys.argv[1])
    sys.exit(0 if ip.version == 4 and ip.is_global else 1)
except ValueError:
    sys.exit(1)
' "$IP"; then
        echo "IP 无效或不是公网 IPv4，请重新输入。"
        continue
    fi

    break
done

log "用户指定 IP：$IP"

# ==========================================
# 检查证书
# ==========================================

check_cert() {
    local file="$1"

    [[ -s "$file" ]] || return 1

    openssl x509 -in "$file" -noout -checkend 0 \
        >/dev/null 2>&1 || return 1

    openssl x509 -in "$file" -noout -ext subjectAltName \
        2>/dev/null | grep -Fq "IP Address:$IP"
}

show_existing() {
    local cert="$1"

    echo
    echo "=========================================="
    echo "       IP 证书已经存在"
    echo "=========================================="
    echo "IP 地址：$IP"
    echo "证书路径：$cert"

    if [[ "$cert" == "$CERT" ]]; then
        echo "私钥路径：$KEY"
    fi

    openssl x509 -in "$cert" -noout -dates
    echo
}

# 优先检查统一安装目录
if check_cert "$CERT"; then
    show_existing "$CERT"
    exit 0
fi

# 检查 acme.sh 内部证书目录
for dir in "$ACME_HOME/$IP" "$ACME_HOME/${IP}_ecc"; do
    for file in "$dir/fullchain.cer" "$dir/$IP.cer"; do
        if check_cert "$file"; then
            show_existing "$file"
            exit 0
        fi
    done
done

log "没有发现该 IP 的有效证书，准备签发。"

# ==========================================
# 安装 acme.sh
# ==========================================

if [[ ! -x "$ACME" ]]; then
    log "没有检测到 acme.sh，正在安装..."

    curl -fsSL https://get.acme.sh | sh \
        >>"$LOG" 2>&1 || fail "acme.sh 安装失败。"
fi

[[ -x "$ACME" ]] || fail "找不到 acme.sh 执行文件。"

log "当前 acme.sh 版本："
"$ACME" --version 2>&1 | tee -a "$LOG"

log "更新 acme.sh..."

"$ACME" --upgrade >>"$LOG" 2>&1 ||
    fail "acme.sh 更新失败。"

# 确认 IP 证书相关参数
if ! "$ACME" --help 2>&1 | grep -q -- '--certificate-profile'; then
    fail "当前 acme.sh 不支持 certificate-profile，请检查版本。"
fi

# ==========================================
# 配置 Let's Encrypt
# ==========================================

"$ACME" --set-default-ca --server letsencrypt \
    >>"$LOG" 2>&1 || fail "设置 Let's Encrypt 失败。"

# ==========================================
# 创建服务停止和恢复钩子
# ==========================================

cat > "$PRE_HOOK" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail

STATE="/usr/local/lib/acme-ip/stopped-services"
mkdir -p "$(dirname "$STATE")"
: > "$STATE"

PORT_INFO=$(ss -H -ltnp 'sport = :80' 2>/dev/null || true)

[[ -n "$PORT_INFO" ]] || exit 0

for service in nginx caddy; do
    if echo "$PORT_INFO" | grep -q "\"$service\"" &&
       systemctl is-active --quiet "$service"; then

        echo "$service" >> "$STATE"
        systemctl stop "$service"
    fi
done

if [[ -n "$(ss -H -ltnp 'sport = :80' 2>/dev/null)" ]]; then
    echo "无法释放 TCP 80 端口。" >&2
    exit 1
fi
HOOK

cat > "$POST_HOOK" <<'HOOK'
#!/usr/bin/env bash
set -u

STATE="/usr/local/lib/acme-ip/stopped-services"

if [[ -f "$STATE" ]]; then
    while IFS= read -r service; do
        [[ -n "$service" ]] || continue
        systemctl start "$service" || {
            echo "警告：无法恢复 $service 服务。" >&2
        }
    done < "$STATE"

    rm -f "$STATE"
fi
HOOK

chmod 700 "$PRE_HOOK" "$POST_HOOK"

# ==========================================
# 检查 80 端口占用
# ==========================================

PORT_INFO=$(ss -H -ltnp 'sport = :80' 2>/dev/null || true)

echo
if [[ -n "$PORT_INFO" ]]; then
    log "检测到 TCP 80 端口被占用："
    echo "$PORT_INFO" | tee -a "$LOG"

    if echo "$PORT_INFO" | grep -Eq '"(nginx|caddy)"'; then
        log "识别到 Nginx/Caddy，将临时停止相关服务进行验证。"
    else
        fail "80 端口被其他程序占用，无法安全自动处理。"
    fi
else
    log "TCP 80 端口空闲，使用 Standalone 模式。"
fi

# ==========================================
# Caddy/Nginx 恢复保护
# ==========================================

RESTORE_NEEDED=1

restore_services() {
    if [[ "$RESTORE_NEEDED" == "1" ]]; then
        "$POST_HOOK" || true
    fi
}

trap restore_services EXIT INT TERM

# ==========================================
# 签发证书
# ==========================================

log "开始签发 IP 证书：$IP"

log "使用 HTTP-01 Standalone 验证方式。"

if ! "$ACME" --issue \
    --server letsencrypt \
    -d "$IP" \
    --standalone \
    --certificate-profile shortlived \
    --days 3 \
    --pre-hook "$PRE_HOOK" \
    --post-hook "$POST_HOOK" \
    >>"$LOG" 2>&1; then

    fail "Let's Encrypt IP 证书签发失败。"
fi

# 签发完成，恢复服务
"$POST_HOOK" || log "警告：服务恢复钩子执行异常。"

# 防止退出时重复执行
RESTORE_NEEDED=0

# ==========================================
# 安装证书
# ==========================================

log "安装证书到固定目录..."

if ! "$ACME" --install-cert \
    -d "$IP" \
    --key-file "$KEY" \
    --fullchain-file "$CERT" \
    >>"$LOG" 2>&1; then

    fail "证书安装失败。"
fi

# ==========================================
# 验证证书
# ==========================================

check_cert "$CERT" || fail "安装后的证书无效，或 SAN 不匹配。"

chmod 600 "$KEY"
chmod 644 "$CERT"

# ==========================================
# 配置自动续签
# ==========================================

log "配置自动续签任务..."

cat > "$CRON_FILE" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
0 */6 * * * root "$ACME" --cron --home "$ACME_HOME" >> "$LOG" 2>&1
EOF

chmod 644 "$CRON_FILE"

# ==========================================
# 输出结果
# ==========================================

echo
echo "=========================================="
echo "          IP 证书签发成功"
echo "=========================================="
echo
echo "公网 IPv4：$IP"
echo
echo "证书路径：$CERT"
echo "私钥路径：$KEY"
echo
echo "证书有效期："
openssl x509 -in "$CERT" -noout -dates

echo
echo "证书 SAN："
openssl x509 -in "$CERT" -noout -ext subjectAltName

echo
echo "自动续签：每 6 小时检查一次"
echo "续签阈值：剩余 3 天"
echo "ACME 日志：$LOG"
echo "定时任务：$CRON_FILE"
echo
echo "=========================================="
