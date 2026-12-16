#!/usr/bin/env bash
# mtg (MTProto FakeTLS proxy) installer - reviewed/fixed version
#
# Alpine note: vanilla Alpine has no bash. Run this first:
#   apk add --no-cache bash
# then: bash install-fixed.sh
set -euo pipefail

# ================= 配置区 =================
MTG_VERSION=""            # 留空自动获取最新版；也可手动指定如 "2.3.0"（带不带 v 都行）
FAKE_DOMAIN=""            # 留空则安装时询问输入；直接回车使用下面的默认域名
                          # 建议填自己指向本机 IP 的子域名，如 tg.example.com
                          # （A 记录直连本机公网 IP，Cloudflare 请用灰云/DNS only）
DEFAULT_FAKE_DOMAIN="www.cloudflare.com"
BIND_PORT="443"           # 若 443 被 nginx/caddy 占用，请改为其他端口（如 8443）
REGENERATE_SECRET="0"     # 1 = 强制生成新密钥（旧连接链接全部失效）；0 = 重跑时复用旧密钥
OPEN_LOCAL_FIREWALL="1"   # 1 = 自动放行 ufw/firewalld；云厂商安全组仍需手动放行
# ==========================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "请使用 root 权限运行此脚本"

# ---------- 参数校验 ----------
MTG_VERSION="${MTG_VERSION#v}"
if [[ -n "$MTG_VERSION" ]]; then
    [[ "$MTG_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || die "MTG_VERSION 格式应为 x.y.z，当前: $MTG_VERSION"
fi
[[ "$BIND_PORT" =~ ^[0-9]+$ ]] || die "BIND_PORT 非法: $BIND_PORT"
BIND_PORT=$((10#$BIND_PORT))   # 去掉前导零，避免八进制误读
(( BIND_PORT >= 1 && BIND_PORT <= 65535 )) || die "BIND_PORT 超出范围: $BIND_PORT"

# ---------- 读取已有密钥（重跑/升级时复用，避免旧链接失效）----------
EXISTING_SECRET=""
if [[ -f /etc/mtg.toml ]]; then
    EXISTING_SECRET=$(sed -n 's/^[[:space:]]*secret[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' \
        /etc/mtg.toml | head -n1 || true)
fi

NEED_NEW_SECRET=1
if [[ "$REGENERATE_SECRET" != "1" && "$EXISTING_SECRET" =~ ^ee[0-9a-fA-F]+$ ]]; then
    NEED_NEW_SECRET=0
    log "检测到已有密钥，重跑将复用它（旧连接链接继续有效，FAKE_DOMAIN 本次忽略）"
fi

if [[ $NEED_NEW_SECRET -eq 1 ]]; then
    if [[ -z "$FAKE_DOMAIN" ]]; then
        # 从终端读取，这样 curl | bash 方式运行也能交互输入
        if [[ -r /dev/tty ]]; then
            echo "请输入 FakeTLS 伪装域名（建议用自己指向本机 IP 的子域名，如 tg.example.com）"
            IFS= read -r -p "直接回车使用默认 [${DEFAULT_FAKE_DOMAIN}]: " FAKE_DOMAIN < /dev/tty || FAKE_DOMAIN=""
        else
            warn "当前不是交互式终端，无法询问伪装域名，将使用默认域名"
        fi
        # 去掉误填的协议头、路径和空白
        FAKE_DOMAIN="${FAKE_DOMAIN//[[:space:]]/}"
        FAKE_DOMAIN="${FAKE_DOMAIN#https://}"
        FAKE_DOMAIN="${FAKE_DOMAIN#http://}"
        FAKE_DOMAIN="${FAKE_DOMAIN%%/*}"
        [[ -n "$FAKE_DOMAIN" ]] || FAKE_DOMAIN="$DEFAULT_FAKE_DOMAIN"
    fi
    [[ "$FAKE_DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
        || die "伪装域名格式非法: $FAKE_DOMAIN"
    log "伪装域名: ${FAKE_DOMAIN}"
    case "$FAKE_DOMAIN" in
        www.cloudflare.com|cloudflare.com|www.google.com|google.com|www.microsoft.com)
            warn "该域名与本机 IP 无关，SNI 与 IP 不一致更容易被识别；介意的话重跑并填自己的子域名（同时需 REGENERATE_SECRET=1 换新密钥）"
            ;;
    esac
fi

# ---------- 识别正在运行的服务管理器 ----------
# 注意：只看 systemctl 是否存在不够，容器/WSL 里也可能有但 systemd 并未运行
HAS_SYSTEMD=0
HAS_OPENRC=0
if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    HAS_SYSTEMD=1
elif command -v rc-update >/dev/null 2>&1 && [[ -d /etc/init.d ]]; then
    HAS_OPENRC=1
else
    die "未检测到正在运行的 systemd 或 OpenRC，无法配置开机自启"
fi
log "服务管理器: $( [[ $HAS_SYSTEMD -eq 1 ]] && echo systemd || echo openrc )"

# ---------- 安装基础依赖 ----------
log "检查并安装基础依赖..."
if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq \
        || warn "apt-get update 失败，尝试继续..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        curl wget tar ca-certificates iproute2 libcap2-bin coreutils \
        || die "依赖安装失败 (apt)，请看上面的报错"
elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q curl wget tar ca-certificates iproute libcap coreutils \
        || die "依赖安装失败 (dnf)，请看上面的报错"
elif command -v yum >/dev/null 2>&1; then
    yum install -y -q curl wget tar ca-certificates iproute libcap coreutils \
        || die "依赖安装失败 (yum)，请看上面的报错"
elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache bash curl wget tar ca-certificates iproute2 libcap-utils coreutils \
        || die "依赖安装失败 (apk)，请看上面的报错"
elif command -v zypper >/dev/null 2>&1; then
    zypper --non-interactive install curl wget tar ca-certificates iproute2 libcap-progs coreutils \
        || die "依赖安装失败 (zypper)，请看上面的报错"
elif command -v pacman >/dev/null 2>&1; then
    pacman -S --noconfirm --needed curl wget tar ca-certificates iproute2 libcap coreutils \
        || die "依赖安装失败 (pacman)，请看上面的报错"
else
    warn "未识别包管理器，请确保 curl/wget/tar/ss/sha256sum 已安装"
fi

# ---------- 获取版本号（留空自动查最新版）----------
if [[ -z "$MTG_VERSION" ]]; then
    log "正在查询 mtg 最新版本..."
    MTG_VERSION=$(curl -fsSL --max-time 10 \
        -H "Accept: application/vnd.github+json" \
        https://api.github.com/repos/9seconds/mtg/releases/latest 2>/dev/null \
        | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' | head -n1 || true)
    if [[ "$MTG_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        log "获取到最新版本: v${MTG_VERSION}"
    else
        # 仅作兜底：GitHub API 被限流时下载本身通常仍可用，不至于装不上
        warn "自动获取版本失败（可能被 GitHub API 限流），回退到 v2.3.0"
        MTG_VERSION="2.3.0"
    fi
else
    log "使用指定版本: v${MTG_VERSION}"
fi

# ---------- 端口占用检查（被其他程序占用则在改动系统前退出）----------
if command -v ss >/dev/null 2>&1; then
    LISTENERS=$(ss -ltnp "sport = :${BIND_PORT}" 2>/dev/null | grep LISTEN || true)
    if [[ -n "$LISTENERS" ]]; then
        # 容器里 ss -p 可能不显示进程名，再用进程列表兜底判断是不是现有 mtg
        if grep -q '"mtg"' <<<"$LISTENERS" \
                || ps aux 2>/dev/null | grep -q '[m]tg run'; then
            warn "端口 ${BIND_PORT} 正被现有 mtg 使用，将升级/重启它"
        else
            echo "$LISTENERS" >&2
            die "端口 ${BIND_PORT} 已被其他程序占用，请修改 BIND_PORT 后再运行（尚未改动 mtg 配置）"
        fi
    fi
else
    warn "没有 ss 命令，跳过端口占用检查"
fi

# ---------- 时间同步提示（FakeTLS 对时钟偏差敏感）----------
if command -v timedatectl >/dev/null 2>&1; then
    if ! timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -qx yes; then
        warn "系统时间可能未同步（NTP），FakeTLS 连接可能失败，请先开启时间同步"
    fi
fi

# ---------- 架构 ----------
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)         MTG_ARCH="amd64" ;;
    aarch64|arm64)  MTG_ARCH="arm64" ;;
    armv7l)         MTG_ARCH="armv7" ;;
    armv6l)         MTG_ARCH="armv6" ;;
    i386|i686)      MTG_ARCH="386" ;;
    *) die "不支持的架构: $ARCH" ;;
esac
log "检测到架构: $ARCH -> mtg-${MTG_VERSION}-linux-${MTG_ARCH}"

# ---------- 下载并校验 SHA256（上游提供 checksums 文件）----------
TARBALL="mtg-${MTG_VERSION}-linux-${MTG_ARCH}.tar.gz"
CHECKSUMS="mtg-${MTG_VERSION}-checksums.txt"
BASE_URL="https://github.com/9seconds/mtg/releases/download/v${MTG_VERSION}"
TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"; rm -f "/etc/.mtg.toml.tmp.$$"' EXIT

log "正在下载 mtg v${MTG_VERSION}..."
wget -q --tries=3 --timeout=20 -O "${TMPDIR}/${TARBALL}" "${BASE_URL}/${TARBALL}" \
    || die "下载失败，请检查网络或版本号"
wget -q --tries=3 --timeout=20 -O "${TMPDIR}/${CHECKSUMS}" "${BASE_URL}/${CHECKSUMS}" \
    || die "下载 checksums 失败，拒绝安装未经校验的二进制"

EXPECTED_SHA=$(awk -v f="$TARBALL" '$2 == f || $2 == "*" f {print $1; exit}' \
    "${TMPDIR}/${CHECKSUMS}")
[[ "$EXPECTED_SHA" =~ ^[0-9a-f]{64}$ ]] || die "checksums 文件里找不到 ${TARBALL} 的校验值"
ACTUAL_SHA=$(sha256sum "${TMPDIR}/${TARBALL}" | awk '{print $1}')
[[ "$ACTUAL_SHA" == "$EXPECTED_SHA" ]] \
    || die "SHA256 校验失败！期望 ${EXPECTED_SHA}，实际 ${ACTUAL_SHA}，拒绝安装"
log "SHA256 校验通过"

tar -xzf "${TMPDIR}/${TARBALL}" -C "$TMPDIR"
MTG_BIN="${TMPDIR}/mtg-${MTG_VERSION}-linux-${MTG_ARCH}/mtg"
if [[ ! -f "$MTG_BIN" ]]; then
    MTG_BIN=$(find "$TMPDIR" -type f -name "mtg" 2>/dev/null | head -n1 || true)
    [[ -n "$MTG_BIN" ]] || die "解压后依然找不到 mtg 二进制文件"
fi

# ---------- 备份旧文件（便于回滚）----------
BACKUP_DIR=""
for f in /etc/mtg.toml /etc/systemd/system/mtg.service /etc/init.d/mtg /usr/local/bin/mtg; do
    if [[ -e "$f" ]]; then
        if [[ -z "$BACKUP_DIR" ]]; then
            BACKUP_DIR="/root/mtg-backup-$(date +%Y%m%d%H%M%S)"
            mkdir -p "$BACKUP_DIR"
            chmod 700 "$BACKUP_DIR"
        fi
        cp -a "$f" "${BACKUP_DIR}/$(echo "$f" | tr '/' '_')" || true
    fi
done
[[ -n "$BACKUP_DIR" ]] && log "旧文件已备份到 ${BACKUP_DIR}"

# ---------- 创建专用低权限用户（服务不再以 root 运行）----------
if ! id mtg >/dev/null 2>&1; then
    log "创建系统用户 mtg..."
    if command -v useradd >/dev/null 2>&1; then
        NOLOGIN_SHELL=/usr/sbin/nologin
        [[ -x "$NOLOGIN_SHELL" ]] || NOLOGIN_SHELL=/sbin/nologin
        useradd --system --no-create-home --shell "$NOLOGIN_SHELL" mtg \
            || die "创建用户 mtg 失败"
    elif command -v adduser >/dev/null 2>&1; then
        adduser -S -D -H -s /sbin/nologin mtg || die "创建用户 mtg 失败"
    else
        die "找不到 useradd/adduser，无法创建专用用户"
    fi
fi
MTG_GROUP=$(id -gn mtg)

install -m 755 "$MTG_BIN" /usr/local/bin/mtg
log "mtg 已安装: $(/usr/local/bin/mtg --version 2>/dev/null | head -n1)"

# OpenRC 下非 root 绑定低端口需要文件能力（systemd 用 AmbientCapabilities，不需要这步）
if [[ $HAS_OPENRC -eq 1 && $BIND_PORT -lt 1024 ]]; then
    PORT_START=$(sysctl -n net.ipv4.ip_unprivileged_port_start 2>/dev/null || echo 1024)
    if [[ "$PORT_START" =~ ^[0-9]+$ ]] && (( BIND_PORT < PORT_START )); then
        if command -v setcap >/dev/null 2>&1; then
            setcap 'cap_net_bind_service=+ep' /usr/local/bin/mtg \
                || die "setcap 失败，非 root 用户无法绑定 ${BIND_PORT} 端口"
        else
            die "缺少 setcap（libcap-utils），非 root 用户无法绑定 ${BIND_PORT} 端口；请安装后重试或改用 1024 以上端口"
        fi
    fi
fi

# ---------- 密钥 ----------
if [[ $NEED_NEW_SECRET -eq 1 ]]; then
    log "生成 FakeTLS 密钥 (域名: ${FAKE_DOMAIN})..."
    SECRET=$(/usr/local/bin/mtg generate-secret --hex "$FAKE_DOMAIN")
    [[ "$SECRET" =~ ^ee[0-9a-fA-F]+$ ]] || die "密钥生成异常"
else
    SECRET="$EXISTING_SECRET"
fi

# ---------- 写配置（先写临时文件再原子替换，权限 640 root:mtg）----------
log "生成配置文件 /etc/mtg.toml ..."
CONFIG_TMP="/etc/.mtg.toml.tmp.$$"
( umask 077
  cat > "$CONFIG_TMP" <<EOF
secret = "${SECRET}"
bind-to = "0.0.0.0:${BIND_PORT}"
EOF
)
chown "root:${MTG_GROUP}" "$CONFIG_TMP"
chmod 640 "$CONFIG_TMP"
mv -f "$CONFIG_TMP" /etc/mtg.toml

# ---------- 本机防火墙（云厂商安全组仍需手动放行）----------
if [[ "$OPEN_LOCAL_FIREWALL" == "1" ]]; then
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        log "ufw 放行 TCP ${BIND_PORT}..."
        ufw allow "${BIND_PORT}/tcp" >/dev/null || warn "ufw 放行失败，请手动检查"
    elif command -v firewall-cmd >/dev/null 2>&1 \
            && [[ "$(firewall-cmd --state 2>/dev/null || true)" == "running" ]]; then
        log "firewalld 放行 TCP ${BIND_PORT}..."
        firewall-cmd --permanent --add-port="${BIND_PORT}/tcp" >/dev/null \
            && firewall-cmd --reload >/dev/null \
            || warn "firewalld 放行失败，请手动检查"
    fi
fi

# ---------- 配置服务 ----------
if [[ $HAS_SYSTEMD -eq 1 ]]; then
    log "配置 systemd 服务..."
    cat > /etc/systemd/system/mtg.service <<EOF
[Unit]
Description=mtg MTProto proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=mtg
Group=${MTG_GROUP}
ExecStart=/usr/local/bin/mtg run /etc/mtg.toml
Restart=always
RestartSec=3
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable mtg >/dev/null
    if ! systemctl restart mtg; then
        journalctl -u mtg -n 20 --no-pager || true
        die "mtg 启动失败，请查看上面的日志"
    fi
else
    log "配置 OpenRC 服务 (Alpine)..."
    touch /var/log/mtg.log
    chown "mtg:${MTG_GROUP}" /var/log/mtg.log
    chmod 640 /var/log/mtg.log
    # respawn_* 只在 supervisor=supervise-daemon 时生效，原脚本漏了这一行，崩溃不会自动拉起
    cat > /etc/init.d/mtg <<EOF
#!/sbin/openrc-run
description="mtg MTProto proxy"
supervisor=supervise-daemon
command="/usr/local/bin/mtg"
command_args="run /etc/mtg.toml"
command_user="mtg:${MTG_GROUP}"
pidfile="/run/\${RC_SVCNAME}.pid"
output_log="/var/log/mtg.log"
error_log="/var/log/mtg.log"
respawn_delay=3
respawn_max=0

depend() {
    use net
    after firewall
}
EOF
    chmod 755 /etc/init.d/mtg
    rc-update add mtg default >/dev/null 2>&1 || true
    # 容器里 OpenRC 往往不是 PID 1，没有 softlevel 时 rc-service 会拒绝启动服务
    if [[ ! -e /run/openrc/softlevel ]]; then
        warn "未检测到 OpenRC 正常启动（可能是容器环境），使用兼容模式启动；容器重启后服务可能不会自动拉起"
        mkdir -p /run/openrc
        touch /run/openrc/softlevel
    fi
    if ! rc-service mtg restart && ! rc-service mtg start; then
        tail -n 20 /var/log/mtg.log 2>/dev/null || true
        die "mtg 启动失败，请查看上面的日志"
    fi
fi

# ---------- 健康检查：服务 active 且确实在监听，间隔复查防崩溃重启假阳性 ----------
service_active() {
    if [[ $HAS_SYSTEMD -eq 1 ]]; then
        systemctl is-active --quiet mtg
    else
        local out
        out=$(rc-service mtg status 2>&1 || true)
        grep -q "status: started" <<<"$out"
    fi
}
port_listening() {
    command -v ss >/dev/null 2>&1 || return 0   # 没有 ss 时只靠服务状态判断
    # 只确认端口在监听即可：容器里 ss -p 可能拿不到进程名，按进程名匹配会误判
    # （安装前已确认该端口空闲或被 mtg 占用）
    ss -ltn "sport = :${BIND_PORT}" 2>/dev/null | grep -q LISTEN
}

RUNNING=0
for _ in $(seq 1 15); do
    if service_active && port_listening; then
        sleep 3
        if service_active && port_listening; then
            RUNNING=1
            break
        fi
    fi
    sleep 1
done

if [[ $RUNNING -eq 1 ]]; then
    log "mtg 服务已成功启动并监听 TCP ${BIND_PORT}（IPv4）"
else
    warn "健康检查未通过，输出诊断信息（不含密钥）："
    if [[ $HAS_SYSTEMD -eq 1 ]]; then
        systemctl status mtg --no-pager 2>&1 | head -n 20 || true
        journalctl -u mtg -n 20 --no-pager || true
    else
        rc-service mtg status 2>&1 || true
        echo "--- /var/log/mtg.log (最后 20 行) ---"
        tail -n 20 /var/log/mtg.log 2>/dev/null || true
        echo "--- 日志结束 ---"
    fi
    echo "--- 端口 ${BIND_PORT} 监听情况 ---"
    ss -ltnp "sport = :${BIND_PORT}" 2>&1 || true
    echo "--- mtg 进程 ---"
    ps aux 2>/dev/null | grep '[m]tg' || echo "(无 mtg 进程)"
    echo "--- 文件与用户 ---"
    ls -l /etc/mtg.toml /usr/local/bin/mtg 2>&1 || true
    [[ $HAS_OPENRC -eq 1 ]] && { ls -l /var/log/mtg.log 2>&1 || true; }
    id mtg 2>&1 || true
    command -v getcap >/dev/null 2>&1 && { getcap /usr/local/bin/mtg 2>&1 || true; }
    die "mtg 启动失败或未监听端口，请把上面的诊断输出发出来排查"
fi

# mtg 自带诊断：时钟、Telegram DC 连通性、伪装域名 DNS 是否指向本机等
log "运行 mtg doctor 诊断（有警告不一定是故障，请结合输出判断）..."
if command -v timeout >/dev/null 2>&1; then
    timeout 30 /usr/local/bin/mtg doctor /etc/mtg.toml \
        || warn "mtg doctor 报告了问题，常见原因是伪装域名 DNS 未指向本机、时钟未同步或出站被拦截"
else
    /usr/local/bin/mtg doctor /etc/mtg.toml \
        || warn "mtg doctor 报告了问题，常见原因是伪装域名 DNS 未指向本机、时钟未同步或出站被拦截"
fi

# ---------- 输出连接信息 ----------
log "正在获取公网 IP..."
IP=$(curl -4 -fsS --max-time 5 https://ifconfig.me/ip 2>/dev/null \
    || curl -4 -fsS --max-time 5 https://icanhazip.com 2>/dev/null \
    || true)
IP=$(echo "$IP" | tr -d '[:space:]')

valid_ipv4() {
    [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    local IFS=.
    # shellcheck disable=SC2206
    local parts=($1)
    [[ ${#parts[@]} -eq 4 ]] || return 1
    local p
    for p in "${parts[@]}"; do
        [[ "$p" =~ ^[0-9]+$ ]] && (( 10#$p <= 255 )) || return 1
    done
}

echo -e "\n${GREEN}================= 搭建完成 =================${NC}"
echo -e "端口 : ${BIND_PORT}"
echo -e "密钥 : ${SECRET}"

if valid_ipv4 "$IP"; then
    echo -e "服务器 IP : ${IP}"
    echo -e "\n${YELLOW}Telegram 快捷连接链接:${NC}"
    echo -e "tg://proxy?server=${IP}&port=${BIND_PORT}&secret=${SECRET}"
else
    warn "未能自动获取公网 IP，请手动将下面链接中的 <YOUR_IP> 替换为服务器 IP："
    echo -e "tg://proxy?server=<YOUR_IP>&port=${BIND_PORT}&secret=${SECRET}"
fi
echo -e "${GREEN}============================================${NC}"
warn "连接链接等同于密码，泄露后任何人都能用你的代理（耗流量、可能连累 IP），请勿公开分享"
warn "如果无法连接，请检查云服务商安全组是否放行 TCP ${BIND_PORT}；NAT 型 VPS 还需确认端口映射，且上面 IP 是出口 IP、未必是入站 IP"
warn "本脚本只监听 IPv4（0.0.0.0），IPv6-only 服务器需改 bind-to 并用 IPv6 地址连接"
