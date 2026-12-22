#!/usr/bin/env bash
# yamabiko-node-install.sh — 一键在 Debian/Ubuntu（systemd）VPS 部署 tsubasa (Yamabiko) 节点
#
# 用法:
#   bash yamabiko-node-install.sh                          # 交互式菜单（TTY）或默认安装
#   bash yamabiko-node-install.sh [选项]
#   bash yamabiko-node-install.sh --upgrade | --reinstall  # 原地升级 / 强制重装
#   bash yamabiko-node-install.sh --status | --link | --uninstall [--purge-fw] [--dry-run]
#
# 选项:
#   --name NAME         节点名（分享链接 # 后面），默认沿用已装的或 hostname[cite: 1]
#   --port N            UDP 监听端口，默认 15300[cite: 1]
#   --hop A-B           端口跳跃范围，默认 15000-15999；--hop off 关闭[cite: 1]
#   --sni NAME          握手伪装域名（look quic 的 look-site），默认 www.cloudflare.com[cite: 1]
#   --look quic|off     握手伪装，默认 quic；off 改回 -obfs -obfs-prefix none[cite: 1]
#   --tun-addr CIDR     节点 TUN 内网地址，默认 10.9.0.1/24；可逗号加 IPv6[cite: 1]
#   --password PW       连接密钥，默认随机（重跑保留原有密钥）[cite: 1]
#   --wan-if IF         WAN 网卡，默认取默认路由的网卡[cite: 1]
#   --upgrade           已安装时原地升级二进制并保留现有配置
#   --reinstall         已安装时强制覆盖重装
#   --allow-conflict    允许在检测到外部网段/端口冲突时继续（默认安全中止）
#   --purge-fw          卸载时尝试移除本脚本添加的 UFW 放行规则
#   --dry-run           仅做预检与动作预览，不修改系统
#   -h, --help          本帮助[cite: 1]
set -euo pipefail

BIN_BASE="${YAMABIKO_BIN_BASE:-https://dl.1122275.xyz/yamabiko-node}"
VER="310.29"
ENV_DIR=/etc/tsubasa
ENV_FILE="$ENV_DIR/tun.env"
UNIT=/etc/systemd/system/tsubasa-tun.service
UNIT_DROPIN_DIR=/etc/systemd/system/tsubasa-tun.service.d
BIN=/usr/local/bin/tsubasa-tun
NETSH=/usr/local/bin/tsubasa-net.sh
STATE_DIR=/var/lib/tsubasa-tun
SYSCTL_FILE=/etc/sysctl.d/99-tsubasa-tun.conf
SVC=tsubasa-tun.service

NAME=""; PORT=""; HOP=""; SNI=""; LOOK=""; PASSWORD=""; WAN_IF=""; TUN_ADDR=""
ALLOW_CONFLICT=0; PURGE_FW=0; DRY_RUN=0
UPGRADE=0; REINSTALL=0
ACTION=""
HAS_CLI_ARGS=0

# 颜色与样式（非 TTY 自动降级）
if [ -t 1 ] && [ "${TERM:-}" != "dumb" ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_CYAN=""
fi

TMP_DIRS=()
cleanup_tmp() {
  local d
  for d in "${TMP_DIRS[@]:-}"; do
    [ -n "$d" ] && [ -d "$d" ] && rm -rf "$d" || true
  done
}
trap cleanup_tmp EXIT

die()  { echo "${C_RED}错误:${C_RESET} $*" >&2; exit 1; }
warn() { echo "${C_YELLOW}警告:${C_RESET} $*" >&2; }
info() { echo "${C_CYAN}==>${C_RESET} ${C_BOLD}$*${C_RESET}"; }
ok()   { echo "${C_GREEN}✔${C_RESET} $*"; }
as_root() { [ "$(id -u)" -eq 0 ] || die "需要 root 运行（sudo bash $0）"; }
env_get() { sed -n "s/^$1=//p" "$ENV_FILE" 2>/dev/null | head -1; }
is_installed() { [ -f "$UNIT" ] && [ -f "$ENV_FILE" ] && [ -f "$BIN" ]; }

run_cmd() {
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "${C_DIM}[dry-run] $*${C_RESET}"
  else
    "$@"
  fi
}

atomic_write() {
  local target="$1" mode="$2" tmpfile
  tmpfile="$(mktemp "${target}.XXXXXX")"
  cat > "$tmpfile"
  chmod "$mode" "$tmpfile"
  run_cmd mv -f "$tmpfile" "$target"
}

# -------- IPv6 优先探测与下载辅助 --------
detect_public_ip() {
  local v6="" v4=""
  v6=$(curl -6 -fsS --max-time 5 https://api64.ipify.org 2>/dev/null || true)
  case "$v6" in
    *:*)
      case "$v6" in
        fe80:*|fc*|fd*|::1) v6="" ;;
      esac
      ;;
    *) v6="" ;;
  esac
  if [ -z "$v6" ]; then
    v6=$(ip -6 -o addr show scope global 2>/dev/null \
      | awk '{split($4,a,"/"); ip=a[1]; if(ip !~ /^(fe80|fc|fd)/){print ip; exit}}' || true)
  fi
  if [ -n "$v6" ]; then
    printf '[%s]' "$v6"
    return 0
  fi

  v4=$(curl -4 -fsS --max-time 6 https://api.ipify.org 2>/dev/null || true)
  if [ -z "$v4" ]; then
    v4=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)
  fi
  printf '%s' "${v4:-<公网IP>}"
}

curl_v6_first() {
  local out="$1" url="$2"
  if curl -6 -fsSL --retry 2 --connect-timeout 10 -o "$out" "$url" 2>/dev/null; then
    return 0
  fi
  curl -4 -fsSL --retry 3 --connect-timeout 15 -o "$out" "$url"
}

# -------- 参数与环境校验 --------
validate_port() {
  local p="$1"
  case "$p" in (''|*[!0-9]*) return 1 ;; esac
  [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
}

validate_hop() {
  local h="$1" a b
  [ "$h" = "off" ] && return 0
  case "$h" in (*-*) ;; (*) return 1 ;; esac
  a="${h%-*}"; b="${h#*-}"
  validate_port "$a" && validate_port "$b" || return 1
  [ "$a" -le "$b" ]
}

check_tun_device() {
  [ -e /dev/net/tun ] || modprobe tun 2>/dev/null || true
  [ -c /dev/net/tun ] || die "缺少 /dev/net/tun 设备（LXC/容器需在宿主机开启 TUN）"
}

check_apt_lock() {
  if command -v fuser >/dev/null 2>&1; then
    fuser /var/lib/dpkg/lock-frontend /var/cache/apt/archives/lock >/dev/null 2>&1 \
      && die "检测到 apt/dpkg 正在被其他进程占用，请稍后再试"
  fi
}

check_conflicts() {
  local port="$1" tun_addr="$2" tun4 prefix proc_info
  tun4="${tun_addr%%,*}"
  prefix="${tun4%.*}"

  if ip -4 route show 2>/dev/null | grep -qE "(^|[[:space:]])${prefix}\.[0-9]+/[0-9]+([[:space:]]|$)" \
     && ! ip -4 route show dev tsub0 2>/dev/null | grep -qE "${prefix}\."; then
    if [ "$ALLOW_CONFLICT" -eq 1 ]; then
      warn "网段 ${prefix}.0/24 可能与现有路由冲突，因 --allow-conflict 继续"
    else
      die "网段 ${prefix}.0/24 与现有路由冲突，请用 --tun-addr 更换（或加 --allow-conflict）"
    fi
  fi

  if command -v ss >/dev/null 2>&1; then
    proc_info=$(ss -H -lunp "sport = :${port}" 2>/dev/null || true)
    if [ -n "$proc_info" ]; then
      if echo "$proc_info" | grep -q "tsubasa-tun"; then
        warn "UDP ${port} 当前由现有 tsubasa-tun 占用，将执行原地升级/重启"
      elif [ "$ALLOW_CONFLICT" -eq 1 ]; then
        warn "UDP ${port} 已被其他进程占用，因 --allow-conflict 继续"
      else
        die "UDP ${port} 已被占用，请用 --port 更换（或加 --allow-conflict）"
      fi
    fi
  fi
}

apply_sysctl_tuning() {
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "${C_DIM}[dry-run] 写入并应用 $SYSCTL_FILE（UDP 缓冲 + BBR + 转发）${C_RESET}"
    return 0
  fi
  local cc_cfg=""
  if [ -r /proc/sys/net/ipv4/tcp_available_congestion_control ] \
     && grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    cc_cfg=$'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n'
  fi
  atomic_write "$SYSCTL_FILE" 644 <<EOF
# Managed by yamabiko-node-install.sh — UDP/QUIC 抗丢包与稳定性调优
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 2621440
net.core.wmem_default = 2621440
${cc_cfg}
EOF
  sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1 || true
}

# -------- 核心动作 --------
print_link() {
  local pw port hop sni look name ip q tun t4 tc
  pw=$(env_get TSUBASA_PASSWORD); port=$(env_get YAMABIKO_PORT); hop=$(env_get YAMABIKO_HOP)
  sni=$(env_get YAMABIKO_SNI); look=$(env_get YAMABIKO_LOOK); name=$(env_get YAMABIKO_NODE_NAME)
  [ -n "$pw" ] || die "没有 $ENV_FILE，先跑安装"
  [ -n "$port" ] || port=15300
  ip=$(detect_public_ip)
  if [ "$look" = "quic" ] && [ -n "$sni" ]; then q="look=quic&sni=$sni"; else q="obfs=quic"; fi
  if [ -n "$hop" ] && [ "$hop" != "off" ]; then q="$q&hop=$hop"; fi
  tun=$(env_get YAMABIKO_TUN_ADDR)
  if [ -n "$tun" ] && [ "$tun" != "10.9.0.1/24" ]; then
    t4="${tun%%,*}"
    tc=$(printf '%s' "$t4" | sed -E 's#^([0-9]+\.[0-9]+\.[0-9]+)\.1/([0-9]+)$#\1.2/\2#')
    if [ -n "$tc" ] && [ "$tc" != "$t4" ]; then q="$q&tun=$tc"; fi
  fi
  echo "tsubasa://$pw@$ip:$port?$q#$name"
}

do_install() {
  as_root
  command -v systemctl >/dev/null 2>&1 || die "没有 systemd（容器环境请用 docker 配方）"
  [ -d /etc/apt ] || die "这个脚本只面向 Debian/Ubuntu"

  # 防重复安装保护
  if is_installed && [ "$UPGRADE" -eq 0 ] && [ "$REINSTALL" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
    warn "检测到节点已安装（$SVC / $ENV_FILE 已存在），已阻止重复安装。"
    echo "  如需原地升级并保留密钥配置: bash $0 --upgrade"
    echo "  如需强制覆盖重装:           bash $0 --reinstall"
    echo "  如需查看当前状态与链接:     bash $0 --status"
    exit 1
  fi

  check_tun_device

  local arch
  case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "不支持的架构: $(uname -m)" ;;
  esac

  local need=()
  command -v curl >/dev/null 2>&1 || need+=(curl ca-certificates)
  command -v iptables >/dev/null 2>&1 || need+=(iptables)
  command -v ip >/dev/null 2>&1 || need+=(iproute2)
  if [ "${#need[@]}" -gt 0 ]; then
    check_apt_lock
    info "安装依赖: ${need[*]}"
    run_cmd apt-get update -qq
    run_cmd env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need[@]}"
  fi

  if [ -f "$ENV_FILE" ] && [ "$REINSTALL" -eq 0 ]; then
    [ -n "$NAME" ] || NAME=$(env_get YAMABIKO_NODE_NAME || true)
    [ -n "$PORT" ] || PORT=$(env_get YAMABIKO_PORT || true)
    [ -n "$HOP" ] || HOP=$(env_get YAMABIKO_HOP || true)
    [ -n "$SNI" ] || SNI=$(env_get YAMABIKO_SNI || true)
    [ -n "$LOOK" ] || LOOK=$(env_get YAMABIKO_LOOK || true)
    [ -n "$WAN_IF" ] || WAN_IF=$(env_get YAMABIKO_WAN_IF || true)
    [ -n "$TUN_ADDR" ] || TUN_ADDR=$(env_get YAMABIKO_TUN_ADDR || true)
  fi
  [ -n "$NAME" ] || NAME=$(hostname -s 2>/dev/null || hostname)
  [ -n "$PORT" ] || PORT=15300
  [ -n "$HOP" ] || HOP=15000-15999
  [ -n "$SNI" ] || SNI=www.cloudflare.com
  [ -n "$LOOK" ] || LOOK=quic
  [ -n "$TUN_ADDR" ] || TUN_ADDR=10.9.0.1/24
  [ -n "$WAN_IF" ] || WAN_IF=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [ -n "$WAN_IF" ] || WAN_IF=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [ -n "$WAN_IF" ] || die "找不到默认路由网卡，用 --wan-if 指定"
  ip link show "$WAN_IF" >/dev/null 2>&1 || die "网卡不存在: $WAN_IF"

  validate_port "$PORT" || die "端口无效: $PORT（需 1-65535）"
  validate_hop "$HOP" || die "hop 格式无效: $HOP（需 A-B 且 A<=B，或 off）"
  [ "$LOOK" = "quic" ] || [ "$LOOK" = "off" ] || die "--look 只能是 quic 或 off"
  case "${TUN_ADDR%%,*}" in
    ([0-9]*.[0-9]*.[0-9]*.[0-9]*/[0-9]*) ;;
    (*) die "tun-addr 格式应为 a.b.c.d/24 或 a.b.c.d/24,fd09::1/64: $TUN_ADDR" ;;
  esac

  check_conflicts "$PORT" "$TUN_ADDR"
  apply_sysctl_tuning

  local f="tsubasa-tun-$VER-linux-$arch" tmp
  tmp=$(mktemp -d)
  TMP_DIRS+=("$tmp")
  info "下载 $f（IPv6 优先）"
  curl_v6_first "$tmp/$f" "$BIN_BASE/$f" || die "下载失败: $BIN_BASE/$f"
  curl_v6_first "$tmp/sums" "$BIN_BASE/SHA256SUMS-$VER.txt" || die "下载校验文件失败"
  ( cd "$tmp" && grep -F " $f" sums | sha256sum -c - >/dev/null ) || die "sha256 校验失败"
  chmod 0755 "$tmp/$f"
  "$tmp/$f" -version | head -1

  if [ "$DRY_RUN" -eq 0 ]; then
    [ -f "$BIN" ] && cp -a "$BIN" "${BIN}.bak"
    install -m 0755 "$tmp/$f" "$BIN"
  else
    echo "${C_DIM}[dry-run] install $tmp/$f -> $BIN${C_RESET}"
  fi

  local pw="$PASSWORD"
  if [ -z "$pw" ]; then
    if [ -f "$ENV_FILE" ] && [ "$REINSTALL" -eq 0 ] && grep -q '^TSUBASA_PASSWORD=' "$ENV_FILE"; then
      pw=$(env_get TSUBASA_PASSWORD)
    else
      pw=$(od -An -tx1 -N12 /dev/urandom | tr -d ' \n')
    fi
  fi

  local lookpart flags listenpart portrange
  listenpart=":$PORT"; portrange="$PORT"
  if [ "$HOP" != "off" ]; then
    listenpart=":$PORT-$((PORT+7))"
    portrange="$PORT-$((PORT+7))"
  fi
  if [ "$LOOK" = "quic" ]; then
    lookpart="-look quic -look-site $SNI:443"
  else
    lookpart="-obfs -obfs-prefix none"
  fi
  flags="-mode server -listen $listenpart -tun-addr $TUN_ADDR -gateway -multi -streams -fec $lookpart"

  run_cmd mkdir -p "$ENV_DIR" "$STATE_DIR"
  if [ "$DRY_RUN" -eq 0 ]; then
    umask 077
    atomic_write "$ENV_FILE" 600 <<EOF
TSUBASA_PASSWORD=$pw
TSUBASA_FLAGS=$flags
YAMABIKO_PORT=$PORT
YAMABIKO_HOP=$HOP
YAMABIKO_SNI=$SNI
YAMABIKO_LOOK=$LOOK
YAMABIKO_WAN_IF=$WAN_IF
YAMABIKO_TUN_ADDR=$TUN_ADDR
YAMABIKO_NODE_NAME=$NAME
EOF
    umask 022
  fi

  local hopt="" hopn=""
  [ "$HOP" = "off" ] || hopt="${HOP/-/:}"
  [ "$HOP" = "off" ] || hopn="${HOP/-/-}"
  if [ "$DRY_RUN" -eq 0 ]; then
    atomic_write "$NETSH" 755 <<EOF
#!/bin/sh
# tsubasa-net: 端口跳跃重定向 + tsub0 FORWARD 放行（IPv4/IPv6 幂等；由 yamabiko-node-install.sh 生成）
PORT=$PORT
PORTS=$portrange
HOP="$hopt"
HOPN="$hopn"
WAN_IF="$WAN_IF"
if [ -n "\$HOP" ]; then
  if command -v nft >/dev/null 2>&1; then
    # Both families: the share link prefers IPv6, so the hop range must be
    # redirected there too (nft "table ip" alone only matches IPv4).
    for fam in ip ip6; do
      nft delete table \$fam tsubasa_hop 2>/dev/null || true
    done
    for fam in ip ip6; do
      printf 'table %s tsubasa_hop {\n\tchain prerouting {\n\t\ttype nat hook prerouting priority dstnat; policy accept;\n\t\tiifname "%s" udp dport %s counter redirect to :%s comment "tsubasa-tun"\n\t}\n}\n' "\$fam" "\$WAN_IF" "\$HOPN" "\$PORTS" | nft -f -
    done
  else
    for ipt in iptables ip6tables; do
      command -v "\$ipt" >/dev/null 2>&1 || continue
      "\$ipt" -t nat -C PREROUTING -i "\$WAN_IF" -p udp -m multiport --dports "\$HOP" -j REDIRECT --to-ports "\$PORT" 2>/dev/null \\
        || "\$ipt" -t nat -A PREROUTING -i "\$WAN_IF" -p udp -m multiport --dports "\$HOP" -j REDIRECT --to-ports "\$PORT"
    done
  fi
fi
for ipt in iptables ip6tables; do
  command -v "\$ipt" >/dev/null 2>&1 || continue
  "\$ipt" -C FORWARD -i tsub0 -j ACCEPT 2>/dev/null || "\$ipt" -I FORWARD 1 -i tsub0 -j ACCEPT
  "\$ipt" -C FORWARD -o tsub0 -j ACCEPT 2>/dev/null || "\$ipt" -I FORWARD 2 -o tsub0 -j ACCEPT
done
EOF
    atomic_write "$UNIT" 644 <<EOF
[Unit]
Description=tsubasa TUN VPN (Yamabiko node $NAME)
Documentation=https://github.com/AFK-in-RL/tsubasa
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=exec
EnvironmentFile=$ENV_FILE
ExecStartPre=$NETSH
ExecStart=$BIN \$TSUBASA_FLAGS
Restart=on-failure
RestartSec=3s
KillSignal=SIGTERM
TimeoutStopSec=20s
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW
DeviceAllow=/dev/net/tun rw
NoNewPrivileges=yes
ProtectHome=yes
ProtectControlGroups=yes
RestrictNamespaces=yes
LockPersonality=yes

[Install]
WantedBy=multi-user.target
EOF
  fi

  run_cmd systemctl daemon-reload
  run_cmd systemctl enable "$SVC" >/dev/null 2>&1 || true
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "${C_DIM}[dry-run] systemctl restart $SVC${C_RESET}"
    return 0
  fi

  systemctl restart "$SVC"
  local i ok=""
  for i in $(seq 1 30); do
    if systemctl is-active --quiet "$SVC" && ip link show tsub0 >/dev/null 2>&1; then ok=1; break; fi
    sleep 0.5
  done
  if [ -z "$ok" ]; then
    warn "服务未正常启动，尝试回滚二进制并输出日志:"
    if [ -f "${BIN}.bak" ]; then
      mv -f "${BIN}.bak" "$BIN"
      systemctl restart "$SVC" 2>/dev/null || true
    fi
    journalctl -u "$SVC" -n 20 --no-pager >&2 || true
    exit 1
  fi
  rm -f "${BIN}.bak"

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    info "ufw 已启用，放行 UDP $PORT / $HOP"
    ufw allow "$PORT"/udp >/dev/null || true
    [ "$HOP" = "off" ] || ufw allow "${HOP/-/:}"/udp >/dev/null || true
  fi

  echo
  ok "部署完成: $SVC active | UDP $listenpart | 伪装 $LOOK | 跳跃 $HOP | 网卡 $WAN_IF | tun $TUN_ADDR"
  echo "${C_BOLD}分享链接:${C_RESET}"
  print_link
}

do_status() {
  as_root
  local state ip
  state=$(systemctl is-active "$SVC" 2>/dev/null || true)
  ip=$(detect_public_ip)
  echo "${C_BOLD}服务状态:${C_RESET} ${state:-unknown}   ${C_BOLD}优选出口:${C_RESET} $ip"
  systemctl status "$SVC" --no-pager -n 5 2>/dev/null | head -12 || true
  ip -4 addr show tsub0 2>/dev/null | head -3 || echo "(没有 tsub0)"
  [ -f "$ENV_FILE" ] && { echo "${C_BOLD}分享链接:${C_RESET}"; print_link; }
}

rmdir_if_empty() {
  local d="$1"
  [ -d "$d" ] || return 0
  rmdir "$d" 2>/dev/null && ok "已清理空目录: $d" || true
}

do_uninstall() {
  as_root
  local port hop wan
  port=$(env_get YAMABIKO_PORT || true)
  hop=$(env_get YAMABIKO_HOP || true)
  wan=$(env_get YAMABIKO_WAN_IF || true)

  run_cmd systemctl stop "$SVC" 2>/dev/null || true
  run_cmd systemctl disable "$SVC" 2>/dev/null || true

  if [ -n "$port" ] && [ -n "$wan" ] && [ -n "$hop" ] && [ "$hop" != "off" ]; then
    for ipt in iptables ip6tables; do
      command -v "$ipt" >/dev/null 2>&1 || continue
      while "$ipt" -t nat -C PREROUTING -i "$wan" -p udp -m multiport --dports "${hop/-/:}" -j REDIRECT --to-ports "$port" 2>/dev/null; do
        run_cmd "$ipt" -t nat -D PREROUTING -i "$wan" -p udp -m multiport --dports "${hop/-/:}" -j REDIRECT --to-ports "$port" 2>/dev/null || break
      done
    done
  fi
  for ipt in iptables ip6tables; do
    command -v "$ipt" >/dev/null 2>&1 || continue
    for dir in -i -o; do
      while "$ipt" -C FORWARD "$dir" tsub0 -j ACCEPT 2>/dev/null; do
        run_cmd "$ipt" -D FORWARD "$dir" tsub0 -j ACCEPT 2>/dev/null || break
      done
    done
  done

  if command -v nft >/dev/null 2>&1; then
    for fam in ip ip6; do
      if nft list table "$fam" tsubasa_hop >/dev/null 2>&1; then
        run_cmd nft delete table "$fam" tsubasa_hop 2>/dev/null || true
      fi
    done
  fi

  if [ "$PURGE_FW" -eq 1 ] && command -v ufw >/dev/null 2>&1; then
    [ -n "$port" ] && run_cmd ufw delete allow "$port"/udp 2>/dev/null || true
    [ -n "$hop" ] && [ "$hop" != "off" ] && run_cmd ufw delete allow "${hop/-/:}"/udp 2>/dev/null || true
  fi

  if ip link show tsub0 >/dev/null 2>&1; then
    run_cmd ip link delete tsub0 2>/dev/null || true
  fi

  run_cmd rm -f "$UNIT" "$NETSH" "$BIN" "${BIN}.bak" "${BIN}.new" "$SYSCTL_FILE"
  run_cmd rm -rf "$UNIT_DROPIN_DIR" "$ENV_DIR" "$STATE_DIR"

  if [ "$DRY_RUN" -eq 0 ]; then
    rmdir_if_empty "$UNIT_DROPIN_DIR"
    rmdir_if_empty "$ENV_DIR"
    rmdir_if_empty "$STATE_DIR"
    sysctl --system >/dev/null 2>&1 || true
  fi

  run_cmd systemctl daemon-reload
  run_cmd systemctl reset-failed "$SVC" 2>/dev/null || true
  ok "已彻底卸载 tsubasa-tun"
}

# -------- 交互式菜单导航 --------
show_menu() {
  while true; do
    local st ip name port
    st=$(systemctl is-active "$SVC" 2>/dev/null || echo "inactive")
    ip=$(detect_public_ip)
    name=$(env_get YAMABIKO_NODE_NAME || true)
    port=$(env_get YAMABIKO_PORT || true)

    clear 2>/dev/null || true
    echo "${C_BLUE}${C_BOLD}====================================================${C_RESET}"
    echo "${C_BOLD}   Yamabiko / tsubasa 节点管理面板 (IPv6 优先)${C_RESET}"
    echo "${C_BLUE}${C_BOLD}====================================================${C_RESET}"
    echo "  服务: ${C_GREEN}${st}${C_RESET}  |  节点: ${name:-未安装}  |  端口: ${port:--}"
    echo "  出口: ${C_CYAN}${ip}${C_RESET}"
    echo "----------------------------------------------------"
    echo "  1) 安装 / 原地升级（保留密钥配置）"
    echo "  2) 自定义参数重装（端口 / HOP / SNI / TUN）"
    echo "  3) 查看运行状态"
    echo "  4) 导出分享链接（IPv6 优先）"
    echo "  5) 预检演练（--dry-run）"
    echo "  6) 彻底卸载（含 sysctl / 防火墙 / 空目录清理）"
    echo "  0) 退出"
    echo "----------------------------------------------------"
    read -r -p "请选择 [0-6]: " choice

    case "$choice" in
      1)
        if is_installed; then
          warn "节点已安装，为防止误操作已拦截重复安装"
          read -r -p "确认执行原地升级（保留现有密钥和配置）？[y/N]: " up_ans
          case "$up_ans" in
            [yY]*) UPGRADE=1; do_install; UPGRADE=0 ;;
            *) echo "已取消" ;;
          esac
        else
          do_install
        fi
        read -r -p "按回车继续..." _
        ;;
      2)
        read -r -p "节点名 [留空沿用]: " NAME
        read -r -p "UDP 端口 [默认 15300]: " PORT
        read -r -p "HOP 范围 [默认 15000-15999 / off]: " HOP
        read -r -p "伪装域名 SNI [默认 www.cloudflare.com]: " SNI
        read -r -p "TUN 地址 [默认 10.9.0.1/24]: " TUN_ADDR
        REINSTALL=1; do_install; REINSTALL=0
        NAME=""; PORT=""; HOP=""; SNI=""; TUN_ADDR=""
        read -r -p "按回车继续..." _
        ;;
      3) do_status; read -r -p "按回车继续..." _ ;;
      4) as_root; print_link; read -r -p "按回车继续..." _ ;;
      5) DRY_RUN=1; UPGRADE=1; do_install; DRY_RUN=0; UPGRADE=0; read -r -p "按回车继续..." _ ;;
      6)
        read -r -p "是否同时清理 UFW 放行规则？[y/N]: " fw_ans
        case "$fw_ans" in [yY]*) PURGE_FW=1 ;; *) PURGE_FW=0 ;; esac
        read -r -p "确认彻底卸载 tsubasa-tun？[y/N]: " ans
        case "$ans" in [yY]*) do_uninstall ;; *) echo "已取消" ;; esac
        read -r -p "按回车继续..." _
        ;;
      0) exit 0 ;;
      *) warn "无效选项"; sleep 1 ;;
    esac
  done
}

while [ $# -gt 0 ]; do
  HAS_CLI_ARGS=1
  case "$1" in
    --name) NAME="${2:?}"; shift 2 ;;
    --port) PORT="${2:?}"; shift 2 ;;
    --hop) HOP="${2:?}"; shift 2 ;;
    --sni) SNI="${2:?}"; shift 2 ;;
    --look) LOOK="${2:?}"; shift 2 ;;
    --password) PASSWORD="${2:?}"; shift 2 ;;
    --wan-if) WAN_IF="${2:?}"; shift 2 ;;
    --tun-addr) TUN_ADDR="${2:?}"; shift 2 ;;
    --upgrade) UPGRADE=1; shift ;;
    --reinstall) REINSTALL=1; shift ;;
    --allow-conflict) ALLOW_CONFLICT=1; shift ;;
    --purge-fw) PURGE_FW=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --status) ACTION=status; shift ;;
    --link) ACTION=link; shift ;;
    --uninstall) ACTION=uninstall; shift ;;
    -h|--help) sed -n '2,25p' "$0" 2>/dev/null || true; exit 0 ;;
    *) die "未知参数: $1（--help 看用法）" ;;
  esac
done

if [ -n "$ACTION" ]; then
  case "$ACTION" in
    status) do_status ;;
    link) as_root; print_link ;;
    uninstall) do_uninstall ;;
  esac
elif [ "$HAS_CLI_ARGS" -eq 1 ]; then
  do_install
elif [ -t 0 ] && [ -t 1 ]; then
  show_menu
else
  do_install
fi
