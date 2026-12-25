#!/usr/bin/env bash
# ==============================================================================
# Project   : E-Doh Manager (v4.0.4 Release - Smart Config Upgrade & Live Log Center)
# Repo      : https://github.com/xtonly/E-Doh
# Features  : Dual-Column TUI | Active DNS View | Custom DoH/DoT/DoQ | Rollback
# Usage     : doh | doh --auto [global|tw|tw_pure|apac|eu|na|cn] [--restart-docker]
#             doh --reload | doh --changeip | doh --route-isp | doh --test | doh --audit | doh --purge
# ==============================================================================

VERSION="4.0.4"
GH_REPO="xtonly/E-Doh"
GH_BRANCH="main"
SCRIPT_PATH="/usr/local/bin/doh"
FALLBACK_DNSPROXY_VER="v0.87.1"

RAW_URLS=(
    "https://raw.githubusercontent.com/${GH_REPO}/refs/heads/${GH_BRANCH}/doh.sh"
    "https://testingcf.jsdelivr.net/gh/${GH_REPO}@${GH_BRANCH}/doh.sh"
    "https://fastly.jsdelivr.net/gh/${GH_REPO}@${GH_BRANCH}/doh.sh"
    "https://cdn.jsdelivr.net/gh/${GH_REPO}@${GH_BRANCH}/doh.sh"
)

RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
CYAN='\033[1;36m'
GRAY='\033[0;37m'
PLAIN='\033[0m'

WORK_DIR="/etc/easy-doh"
BACKUP_DIR="${WORK_DIR}/backups"
ROLLBACK_DIR="${WORK_DIR}/.tx_rollback"
BIN_PATH="/usr/local/bin/dnsproxy"
CONF_FILE="${WORK_DIR}/config.yaml"
STATE_FILE="${WORK_DIR}/profile.state"
ROUTE_HELPER="${WORK_DIR}/isp-route.sh"
SYSCTL_FILE="/etc/sysctl.d/99-easy-doh.conf"
SERVICE_FILE="/etc/systemd/system/easy-doh.service"
ROUTE_SERVICE="/etc/systemd/system/edoh-isp-route.service"
DOCKER_DAEMON="/etc/docker/daemon.json"

ISP_API_IPS=("100.100.101.101" "100.100.101.102")
ISP_API_PORT="8002"
Q_WIRE="AAABAAABAAAAAAAAB2V4YW1wbGUDY29tAAABAAE"

# 严格统一 76 列宽边界，适配所有 80 列标准 SSH 终端不折行
DIV_BOLD="${CYAN}============================================================================${PLAIN}"
DIV_THIN="${GRAY}----------------------------------------------------------------------------${PLAIN}"

# 公网 IP 会话级缓存与事务回滚状态
CACHED_PUB_V4=""
CACHED_LOCAL_V4=""
CACHED_V6_STATE=""
IP_CACHE_TS=0
CACHED_CORE_LATEST=""
CORE_VER_CACHE_TS=0
TX_PREV_ENGINE="none"
TX_DISABLED_RESOLVED=0
TX_HAD_CONF=0
TX_HAD_STATE=0
TX_HAD_SERVICE=0

show_help() {
    cat << HELP_EOF
E-Doh Manager v${VERSION} - 本地加密 DNS (DoH/DoT/DoQ) 与网络路由管理工具

用法 (Usage):
  doh                                      打开交互式双栏管理面板
  doh --auto [region] [--restart-docker]   静默部署 DoH (region: global|tw|tw_pure|apac|eu|na|cn)
                                           注: 默认不强杀重启 Docker，需加 --restart-docker 显式授权
  doh --native-dot                         启用系统原生 systemd-resolved DoT (853 急救模式)
  doh --reload                             按当前策略重生成新版配置并重启核心 (刷新当前日志视图)
  doh --route-isp                          挂载并开机固化 TW 内网换 IP 静态路由
  doh --changeip                           触发 TW 家宽 API 换 IP 并同步刷新状态
  doh --test                               查看当前生效 DNS 明细并实测双栈解析
  doh --audit                              扫描 Docker / 配置文件 / 外部 53 端口泄漏
  doh --purge                              100% 零残留彻底卸载 (含删除 doh；若已接管 Docker DNS 将自动重启 Docker)
  doh -v, --version                        显示当前版本
  doh -h, --help                           显示本帮助信息
HELP_EOF
}

case "${1:-}" in
    -h|--help)
        show_help
        exit 0
        ;;
    -v|--version)
        echo "E-Doh Manager v${VERSION}"
        exit 0
        ;;
esac

if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}[Error] 请使用 root 权限运行 (Please run as root: sudo doh)${PLAIN}"
    exit 1
fi

check_deps() {
    local missing=() cmd
    for cmd in curl awk grep sed ip ss systemctl tar; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        echo -e "${RED}[Error] 缺少必要系统命令: ${missing[*]}${PLAIN}"
        echo -e "${YELLOW}  -> 请先安装后再运行 (例如 Debian/Ubuntu: apt-get update && apt-get install -y curl iproute2 systemd tar)${PLAIN}"
        exit 1
    fi
}

check_deps

safe_read() {
    local _sr_prompt="$1" _sr_var="$2"
    if [ -r /dev/tty ]; then
        read -rp "$_sr_prompt" "$_sr_var" </dev/tty
    else
        read -rp "$_sr_prompt" "$_sr_var"
    fi
}

now_ms() {
    local ms
    ms=$(date +%s%3N 2>/dev/null)
    if [[ "$ms" =~ ^[0-9]+$ ]]; then
        echo "$ms"
    else
        echo "$(($(date +%s) * 1000))"
    fi
}

version_gt() {
    local v1="${1#v}" v2="${2#v}" top
    if [ -z "$v1" ] || [ -z "$v2" ] || [ "$v1" = "$v2" ]; then
        return 1
    fi
    top=$(printf '%s\n%s\n' "$v1" "$v2" | sort -V 2>/dev/null | tail -n1)
    [ -n "$top" ] && [ "$top" = "$v1" ]
}

get_dnsproxy_version() {
    [ -x "$BIN_PATH" ] || return 1
    "$BIN_PATH" --version 2>&1 | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -n1
}

has_dns_a() {
    local domain="$1" tout="${2:-2}"
    if command -v timeout >/dev/null 2>&1; then
        timeout "$tout" getent ahostsv4 "$domain" >/dev/null 2>&1
    else
        getent ahostsv4 "$domain" >/dev/null 2>&1
    fi
}

fetch_latest_dnsproxy_ver() {
    local fast="${1:-1}" ctime="6" mtime="10" ver=""
    local gh_res=() api_res=() gh_ip="" api_ip=""
    [ "$fast" -eq 1 ] && ctime="2" && mtime="3.5"

    if ! has_dns_a "github.com" 1.5; then
        gh_ip=$(doh_lookup_ip "github.com" || true)
        [ -z "$gh_ip" ] && gh_ip="140.82.114.4"
        gh_res=(--resolve "github.com:443:${gh_ip}")
    fi

    ver=$(curl -4 --noproxy "*" -sI --connect-timeout "$ctime" --max-time "$mtime" "${gh_res[@]}" \
        "https://github.com/AdguardTeam/dnsproxy/releases/latest" 2>/dev/null \
        | grep -i '^location:' | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -n1)

    if [ -z "$ver" ] && [ "$fast" -eq 0 ]; then
        if ! has_dns_a "api.github.com" 1.5; then
            api_ip=$(doh_lookup_ip "api.github.com" || true)
            [ -z "$api_ip" ] && api_ip="140.82.114.6"
            api_res=(--resolve "api.github.com:443:${api_ip}")
        fi
        ver=$(curl -4 --noproxy "*" -fsSL --connect-timeout "$ctime" --max-time "$mtime" "${api_res[@]}" \
            "https://api.github.com/repos/AdguardTeam/dnsproxy/releases/latest" 2>/dev/null \
            | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v[0-9.]+"' | head -n1 | grep -oE 'v[0-9.]+')
    fi

    if [ -n "$ver" ]; then
        echo "$ver"
        return 0
    fi
    return 1
}

refresh_core_ver_cache() {
    local force="${1:-0}" now
    now=$(date +%s)
    if [ "$force" -eq 1 ] || [ "$CORE_VER_CACHE_TS" -eq 0 ] || [ $((now - CORE_VER_CACHE_TS)) -ge 600 ]; then
        CACHED_CORE_LATEST=$(fetch_latest_dnsproxy_ver 1 || true)
        CORE_VER_CACHE_TS="$now"
    fi
}

invalidate_core_ver_cache() {
    CORE_VER_CACHE_TS=0
    CACHED_CORE_LATEST=""
}

detect_engine_mode() {
    if systemctl is-active --quiet easy-doh; then
        echo "doh"
    elif [ -f /etc/systemd/resolved.conf.d/99-native-dot.conf ] && systemctl is-active --quiet systemd-resolved; then
        echo "dot"
    else
        echo "none"
    fi
}

get_config_version() {
    [ -f "$CONF_FILE" ] || return 1
    head -n1 "$CONF_FILE" 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1 | sed 's/^v//'
}

upgrade_active_config() {
    local silent="${1:-0}" state_line="" mode="" c1="" c2=""
    if [ ! -f "$CONF_FILE" ] && [ ! -f "$STATE_FILE" ]; then
        echo -e "${RED}[Error] 未检测到已部署的 E-Doh 配置，请先执行 doh --auto [region] 进行部署！${PLAIN}"
        return 1
    fi

    [ -f "$STATE_FILE" ] && state_line=$(head -n1 "$STATE_FILE" 2>/dev/null || true)
    case "$state_line" in
        TW\ Local*) mode="tw_opt" ;;
        TW\ Pure*) mode="tw_pure" ;;
        Asia-Pacific*) mode="apac_opt" ;;
        Europe*) mode="eu_opt" ;;
        America*) mode="na_opt" ;;
        Mainland*) mode="cn_opt" ;;
        Global*) mode="global" ;;
        Custom*)
            mode="custom"
            local custom_ups=() u
            while IFS= read -r u; do
                [ -n "$u" ] && custom_ups+=("$u")
            done < <(get_yaml_list "upstream" "$CONF_FILE")
            c1="${custom_ups[0]:-}"
            c2="${custom_ups[1]:-}"
            if [ -z "$c1" ]; then
                echo -e "${RED}[Error] 当前策略为 Custom，但未能从 ${CONF_FILE} 读取到有效上游地址！${PLAIN}"
                return 1
            fi
            ;;
        *)
            if [ -f "$CONF_FILE" ]; then
                mode="global"
                echo -e "${YELLOW}[Warn] 未识别现有策略标签 (${state_line:-空})，将按默认全球优选 (global) 重生成配置...${PLAIN}"
            else
                echo -e "${RED}[Error] 无法识别当前策略且缺少 ${CONF_FILE}！${PLAIN}"
                return 1
            fi
            ;;
    esac

    echo -e "${CYAN}[Reload] 正在按当前策略 (${state_line:-$mode}) 重生成 v${VERSION} 配置并重启核心...${PLAIN}"
    run_deploy_core "$mode" "$c1" "$c2" "$silent" 0
}

prompt_config_upgrade_if_needed() {
    if ! systemctl is-active --quiet easy-doh || [ ! -f "$CONF_FILE" ]; then
        return 0
    fi
    local conf_ver=""
    conf_ver=$(get_config_version || true)
    if [ -z "$conf_ver" ] || version_gt "$VERSION" "$conf_ver"; then
        local pid="" cur_state="未知" upg_yn="y"
        pid=$(systemctl show easy-doh -p MainPID --value 2>/dev/null || true)
        [ -f "$STATE_FILE" ] && cur_state=$(head -n1 "$STATE_FILE" 2>/dev/null || echo "未知")
        [ "${#cur_state}" -gt 52 ] && cur_state="${cur_state:0:49}..."

        echo -e "\n${DIV_BOLD}"
        echo -e " ${YELLOW}[升级提示] 检测到管理脚本已更新至 v${VERSION}，运行中配置仍为旧版！${PLAIN}"
        echo -e "${DIV_THIN}"
        echo -e "  运行配置版本 : ${YELLOW}v${conf_ver:-旧版}${PLAIN}  ->  当前脚本版本 : ${GREEN}v${VERSION}${PLAIN}"
        echo -e "  当前运行进程 : ${CYAN}PID ${pid:-未知}${PLAIN}  |  当前策略 : ${CYAN}${cur_state}${PLAIN}"
        echo -e "  重载后将按当前策略重新生成配置并重启 easy-doh，同时切换全新日志视图。"
        echo -e "${DIV_BOLD}"
        safe_read "  -> 是否立即按当前策略重载配置并重启核心？[Y/n]: " upg_yn || upg_yn="n"
        if [[ ! "$upg_yn" =~ ^[Nn]$ ]]; then
            echo ""
            upgrade_active_config 0
            pause_return
        fi
    fi
}

get_yaml_list() {
    local key="$1" file="$2"
    [ -f "$file" ] || return 0
    awk -v k="$key" '
        /^[[:space:]]*#/ { next }
        $0 ~ ("^" k ":") { f=1; next }
        /^[^[:space:]-]/ { f=0 }
        f && /^[[:space:]]*-/ {
            sub(/^[[:space:]]*-[[:space:]]*/, "")
            sub(/[[:space:]]+#.*$/, "")
            gsub(/^["\047]|["\047][[:space:]]*$/, "")
            if ($0 != "") print
        }
    ' "$file" 2>/dev/null
}

extract_dns_host() {
    local raw="$1" s
    s="${raw#https://}"; s="${s#http://}"; s="${s#tls://}"; s="${s#quic://}"; s="${s#h3://}"; s="${s#sdns://}"
    s="${s%%/*}"
    s="${s%%\?*}"
    if [[ "$s" == \[*\]* ]]; then
        s="${s#\[}"
        s="${s%%\]*}"
    else
        s="${s%%:*}"
    fi
    echo "$s"
}

short_dns_host() {
    local raw="$1" s
    s="${raw#https://}"; s="${s#http://}"; s="${s#tls://}"; s="${s#quic://}"; s="${s#h3://}"
    s="${s%%/*}"
    [ "${#s}" -gt 26 ] && s="${s:0:23}..."
    echo "$s"
}

is_ipv4() {
    local ip="$1"
    echo "$ip" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
    awk -F. '{exit !($1<=255 && $2<=255 && $3<=255 && $4<=255)}' <<< "$ip"
}

is_ipv6() {
    local ip="$1"
    [[ "$ip" == *:* ]] && [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]]
}

# 严格校验是否为真实公网 IPv4 (剔除内网、回环、CGNAT、链路本地、组播保留段)
is_public_ipv4() {
    local ip="$1"
    is_ipv4 "$ip" || return 1
    awk -F. '{
        if ($1==10 || $1==127 || $1==0 || $1>=224) exit 1
        if ($1==192 && $2==168) exit 1
        if ($1==172 && $2>=16 && $2<=31) exit 1
        if ($1==100 && $2>=64 && $2<=127) exit 1
        if ($1==169 && $2==254) exit 1
        exit 0
    }' <<< "$ip"
}

local_dns_ok() {
    has_dns_a "example.com" 1.2
}

doh_json_query() {
    local endpoint="$1" domain="$2" raw ip
    raw=$(curl -4 --noproxy "*" -ksL --connect-timeout 2 --max-time 3 \
        -H "accept: application/dns-json" "${endpoint}?name=${domain}&type=A" 2>/dev/null)
    ip=$(printf '%s\n' "$raw" \
        | grep -oE '"data"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"' \
        | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+')
    if [ -n "$ip" ] && is_ipv4 "$ip"; then
        echo "$ip"
        return 0
    fi
    return 1
}

doh_lookup_ip() {
    local domain="$1" ip="" api
    # 兼容 1.1.1.1 / 8.8.8.8 被黑洞的机房 (引入 185.222.222.222 境外 JSON 备胎)
    local apis=(
        "https://1.1.1.1/dns-query"
        "https://8.8.8.8/resolve"
        "https://185.222.222.222/dns-query"
        "https://1.0.0.1/dns-query"
        "https://8.8.4.4/resolve"
        "https://223.5.5.5/resolve"
    )
    for api in "${apis[@]}"; do
        if ip=$(doh_json_query "$api" "$domain") && [ -n "$ip" ]; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

# 提取物理主网卡、内网网关与本机网卡 IPv4 (排除代理 TUN/WG、容器网卡与黑洞路由)
get_wan_info() {
    local line gw="" dev="" src=""
    local virt_re='dev (tun|tap|wg|utun|docker|br-|veth|tailscale|clash|mihomo|sing|meta|warp|cfwarp|sb-|xray|v2ray|nekoray)'
    local bad_re='^(unreachable|prohibit|blackhole|throw)[[:space:]]'
    line=$(ip -4 route show table main default 2>/dev/null | grep -vE "$bad_re" | grep -ivE "$virt_re" | grep 'dev ' | head -n1)
    if [ -z "$line" ]; then
        line=$(ip -4 route show table all default 2>/dev/null | grep -vE "$bad_re" | grep -ivE "$virt_re" | grep 'dev ' | head -n1)
    fi
    if [ -n "$line" ]; then
        gw=$(echo "$line" | awk '{for(i=1;i<=NF;i++) if($i=="via") {print $(i+1); exit}}')
        dev=$(echo "$line" | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
        if [ -n "$dev" ]; then
            src=$(ip -4 -o addr show dev "$dev" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)
        fi
    fi
    echo "${gw}|${dev}|${src}"
}

get_wan_gw_dev() {
    local info
    info=$(get_wan_info)
    echo "${info%|*}"
}

# 抗 DNS 封锁、抗 NAT 误判、抗 UA 拦截的公网 IPv4 获取器 (fast=1 用于换 IP 快速轮询)
get_public_ipv4() {
    local fast="${1:-0}" pub="" rip="" u trace_ip
    local urls=("https://api-ipv4.ip.sb/ip" "https://ipv4.icanhazip.com" "http://ip.sb" "https://api.ipify.org" "http://checkip.amazonaws.com")
    [ "$fast" -eq 1 ] && urls=("https://api-ipv4.ip.sb/ip" "https://ipv4.icanhazip.com")

    if local_dns_ok; then
        for u in "${urls[@]}"; do
            pub=$(curl -4 --noproxy "*" -A "Mozilla/5.0" -fsSL --connect-timeout 1.2 --max-time 2.2 "$u" 2>/dev/null | tr -d '[:space:]')
            if is_public_ipv4 "$pub"; then
                echo "$pub"
                return 0
            fi
        done
    fi

    for trace_ip in "1.1.1.1" "1.0.0.1"; do
        pub=$(curl -4 --noproxy "*" -ksL --connect-timeout 1.2 --max-time 2.2 "https://${trace_ip}/cdn-cgi/trace" 2>/dev/null | awk -F= '/^ip=/{print $2}' | tr -d '[:space:]')
        if is_public_ipv4 "$pub"; then
            echo "$pub"
            return 0
        fi
    done

    if [ "$fast" -eq 0 ]; then
        rip=$(doh_lookup_ip "api-ipv4.ip.sb" || true)
        if [ -n "$rip" ]; then
            pub=$(curl -4 --noproxy "*" -A "Mozilla/5.0" -fsSL --connect-timeout 2 --max-time 3 \
                --resolve "api-ipv4.ip.sb:443:${rip}" "https://api-ipv4.ip.sb/ip" 2>/dev/null | tr -d '[:space:]')
            if is_public_ipv4 "$pub"; then
                echo "$pub"
                return 0
            fi
        fi
    fi

    echo "获取超时"
}

refresh_ip_cache() {
    local force="${1:-0}" now
    now=$(date +%s)
    if [ "$force" -eq 1 ] || [ -z "$CACHED_PUB_V4" ] || [ $((now - IP_CACHE_TS)) -ge 60 ]; then
        local w_info
        w_info=$(get_wan_info)
        CACHED_LOCAL_V4="${w_info##*|}"
        CACHED_PUB_V4=$(get_public_ipv4 0)
        if ip -6 route show default 2>/dev/null | grep -q 'default'; then
            CACHED_V6_STATE="${GREEN}双栈已就绪${PLAIN}"
        else
            CACHED_V6_STATE="${GRAY}仅 IPv4${PLAIN}"
        fi
        IP_CACHE_TS="$now"
    fi
}

invalidate_ip_cache() {
    IP_CACHE_TS=0
    CACHED_PUB_V4=""
}

validate_upstream_format() {
    local url="$1"
    [ -z "$url" ] && return 1
    case "$url" in
        *[[:space:]]*|*\"*|*\'*|*\\*|*\;*|*\|*|*\&*|*\$*|*\`*|*\<*|*\>*|*\(*|*\)*|*\{*|*\}*)
            return 1
            ;;
    esac
    echo "$url" | grep -qE '^(https|tls|quic|h3|sdns)://[^[:space:]]+'
}

probe_doh_alive() {
    local url="$1" b_ip="${2:-}" hostport host port rip="" res_arg=() curl_ip_flag=(-4) out code size ctype json_ep="" query_sep="?"
    hostport="${url#https://}"
    hostport="${hostport%%/*}"
    hostport="${hostport%%\?*}"
    if [[ "$hostport" == \[*\]* ]]; then
        host="${hostport#\[}"
        host="${host%%\]*}"
        if [[ "$hostport" == *\]:* ]]; then
            port="${hostport##*\]:}"
        else
            port="443"
        fi
    else
        host="${hostport%%:*}"
        port="${hostport##*:}"
        [ "$port" = "$hostport" ] && port="443"
    fi
    [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
    [[ "$url" == *"?"* ]] && query_sep="&"

    if is_ipv6 "$host"; then
        curl_ip_flag=()
    elif ! is_ipv4 "$host"; then
        case "$b_ip" in
            1.1.1.1|1.0.0.1) json_ep="https://${b_ip}/dns-query" ;;
            8.8.8.8|8.8.4.4|223.5.5.5|223.6.6.6) json_ep="https://${b_ip}/resolve" ;;
        esac
        if [ -n "$json_ep" ]; then
            rip=$(doh_json_query "$json_ep" "$host" || true)
        fi
        [ -z "$rip" ] && rip=$(doh_lookup_ip "$host" || true)
        [ -n "$rip" ] && res_arg=(--resolve "${host}:${port}:${rip}")
    fi

    out=$(curl "${curl_ip_flag[@]}" --noproxy "*" -s -o /dev/null "${res_arg[@]}" --connect-timeout 1.5 --max-time 2.5 \
        -H "accept: application/dns-message" \
        -w "%{http_code} %{size_download} %{content_type}" \
        "${url}${query_sep}dns=${Q_WIRE}" 2>/dev/null | tr -d '\000')
    read -r code size ctype <<< "$out"
    [ "$code" = "200" ] || return 1
    [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -ge 12 ] || return 1
    echo "$ctype" | grep -qi 'text/html' && return 1
    return 0
}

probe_upstream_alive() {
    local url="$1" b_ip="${2:-}"
    validate_upstream_format "$url" || return 1
    case "$url" in
        https://*)
            probe_doh_alive "$url" "$b_ip"
            ;;
        tls://*)
            local hostport host port target_ip=""
            hostport="${url#tls://}"
            hostport="${hostport%%/*}"
            hostport="${hostport%%\?*}"
            if [[ "$hostport" == \[*\]* ]]; then
                host="${hostport#\[}"
                host="${host%%\]*}"
                if [[ "$hostport" == *\]:* ]]; then
                    port="${hostport##*\]:}"
                else
                    port="853"
                fi
            else
                host="${hostport%%:*}"
                port="${hostport##*:}"
                [ "$port" = "$hostport" ] && port="853"
            fi
            [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
            if is_ipv4 "$host" || is_ipv6 "$host"; then
                target_ip="$host"
            else
                target_ip=$(doh_lookup_ip "$host" || true)
            fi
            is_ipv4 "$target_ip" || is_ipv6 "$target_ip" || return 1
            if command -v timeout >/dev/null 2>&1; then
                timeout 2 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$target_ip" "$port" 2>/dev/null
            else
                bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$target_ip" "$port" 2>/dev/null
            fi
            ;;
        quic://*|h3://*|sdns://*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

pick_best_bootstraps() {
    local prefer="$1" mode="${2:-global}"
    local candidates=()
    # 仅允许真正具备静态 Anycast IP + 官方 TLS IP SAN 证书的底座节点
    case "$mode" in
        cn|cn_opt)
            candidates=("$prefer" "223.5.5.5" "223.6.6.6" "94.140.14.140" "1.1.1.1" "8.8.8.8")
            ;;
        *)
            candidates=("$prefer" "1.1.1.1" "8.8.8.8" "9.9.9.11" "94.140.14.140" "223.5.5.5")
            ;;
    esac

    local seen="" ip out code size picked=()
    for ip in "${candidates[@]}"; do
        case "$ip" in
            1.1.1.1|8.8.8.8|9.9.9.11|94.140.14.140|223.5.5.5|223.6.6.6) ;;
            *) continue ;;
        esac
        [[ "$seen" == *"|$ip|"* ]] && continue
        seen="${seen}|${ip}|"
        out=$(curl -4 --noproxy "*" -s -o /dev/null --connect-timeout 1.2 --max-time 2 \
            -H "accept: application/dns-message" -w "%{http_code} %{size_download}" \
            "https://${ip}/dns-query?dns=${Q_WIRE}" 2>/dev/null | tr -d '\000')
        read -r code size <<< "$out"
        if [ "$code" = "200" ] && [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -ge 12 ]; then
            picked+=("$ip")
            [ ${#picked[@]} -ge 3 ] && break
        fi
    done

    if [ ${#picked[@]} -eq 0 ]; then
        printf '%s\n' "94.140.14.140" "1.1.1.1" "8.8.8.8"
    else
        printf '%s\n' "${picked[@]}"
    fi
}

fetch_remote_script() {
    local target="$1" url fetch_url host rip res_arg=()
    for url in "${RAW_URLS[@]}"; do
        host=$(echo "$url" | awk -F/ '{print $3}')
        res_arg=()
        if ! has_dns_a "$host" 2; then
            rip=$(doh_lookup_ip "$host" || true)
            [ -n "$rip" ] && res_arg=(--resolve "${host}:443:${rip}")
        fi
        fetch_url="$url"
        [[ "$host" == "raw.githubusercontent.com" ]] && fetch_url="${url}?t=$(date +%s)"

        if curl -4 --noproxy "*" -fsSL "${res_arg[@]}" -H "Cache-Control: no-cache" --connect-timeout 5 --max-time 15 "$fetch_url" -o "$target" 2>/dev/null; then
            sed -i '1s/^\xef\xbb\xbf//; s/\r$//' "$target" 2>/dev/null || true
            if ! head -n1 "$target" 2>/dev/null | grep -qE '^#!.*bash' \
                && head -n3 "$target" 2>/dev/null | grep -qE "cat[[:space:]]+<<[[:space:]]*'?EOF'?[[:space:]]*>" \
                && grep -qE '^#!.*bash' "$target" 2>/dev/null; then
                awk '
                    /^#!.*bash/ && !started { started=1 }
                    started {
                        if ($0 == "EOF") exit
                        print
                    }
                ' "$target" > "${target}.unwrapped" && mv -f "${target}.unwrapped" "$target"
                echo -e "${YELLOW}  -> [Fix] 检测到远端包含安装包装，已自动剥离提取纯脚本。${PLAIN}"
            fi
            if head -n1 "$target" 2>/dev/null | grep -qE '^#!.*bash' \
                && grep -qE "(E-Doh|Easy-DoH) Manager" "$target" 2>/dev/null \
                && bash -n "$target" 2>/dev/null; then
                echo -e "${GRAY}  -> 成功命中源并通过语法校验 (Source): ${host}${PLAIN}"
                return 0
            fi
        fi
        rm -f "$target"
    done
    return 1
}

ensure_script_installed() {
    local self_real=""
    self_real=$(readlink -f "$0" 2>/dev/null || echo "$0")
    mkdir -p "$(dirname "$SCRIPT_PATH")"
    if [ ! -f "$0" ] || [[ "$0" == *"/dev/fd/"* ]] || [ "$0" = "bash" ] || [ "$0" = "-bash" ]; then
        echo -e "${CYAN}[Init] 检测到远程管道执行，正在将管理命令固化至 ${SCRIPT_PATH} ...${PLAIN}"
        if fetch_remote_script "${SCRIPT_PATH}.tmp"; then
            mv -f "${SCRIPT_PATH}.tmp" "$SCRIPT_PATH"
            chmod +x "$SCRIPT_PATH"
            echo -e "${GREEN}[OK] 命令固化成功！以后随时输入 'doh' 即可呼出面板。${PLAIN}"
            return 0
        else
            echo -e "${YELLOW}[Warn] 远程源拉取跳过，继续当前会话...${PLAIN}"
            return 1
        fi
    elif [ "$self_real" != "$SCRIPT_PATH" ]; then
        cp -f "$0" "$SCRIPT_PATH"
        chmod +x "$SCRIPT_PATH"
        return 0
    fi
    return 0
}

bootstrap_self() {
    if [ ! -f "$0" ] || [[ "$0" == *"/dev/fd/"* ]] || [ "$0" = "bash" ] || [ "$0" = "-bash" ]; then
        if ensure_script_installed; then
            if [ -r /dev/tty ]; then
                exec bash "$SCRIPT_PATH" "$@" </dev/tty
            else
                exec bash "$SCRIPT_PATH" "$@"
            fi
        fi
    else
        ensure_script_installed >/dev/null 2>&1 || true
    fi
}

pause_return() {
    echo ""
    safe_read "按回车键返回主菜单 / Press Enter to return..." _pause_dummy || true
}

pause_submenu() {
    echo ""
    safe_read "按回车键返回上一级菜单 / Press Enter to go back..." _pause_dummy || true
}

save_orig_resolv() {
    mkdir -p "$WORK_DIR" "$BACKUP_DIR"
    if [ ! -f "${WORK_DIR}/resolv.conf.orig" ] && [ ! -f "${WORK_DIR}/resolv.symlink" ]; then
        if [ -L /etc/resolv.conf ]; then
            readlink /etc/resolv.conf > "${WORK_DIR}/resolv.symlink"
        elif [ -f /etc/resolv.conf ]; then
            cp -f /etc/resolv.conf "${WORK_DIR}/resolv.conf.orig"
        fi
    fi
}

backup_configs() {
    mkdir -p "$WORK_DIR" "$BACKUP_DIR"
    save_orig_resolv
    local ts tar_file rel_files=()
    ts=$(date +%Y%m%d_%H%M%S)
    tar_file="${BACKUP_DIR}/dns_bak_${ts}.tar.gz"

    { [ -e /etc/resolv.conf ] || [ -L /etc/resolv.conf ]; } && rel_files+=("etc/resolv.conf")
    [ -f "$DOCKER_DAEMON" ] && rel_files+=("${DOCKER_DAEMON#/}")
    [ -f "$CONF_FILE" ] && rel_files+=("${CONF_FILE#/}")
    [ -f "$STATE_FILE" ] && rel_files+=("${STATE_FILE#/}")

    if [ ${#rel_files[@]} -gt 0 ]; then
        tar -czf "$tar_file" -C / "${rel_files[@]}" 2>/dev/null
        ls -1t "${BACKUP_DIR}"/dns_bak_*.tar.gz 2>/dev/null | tail -n +4 | xargs -r rm -f
    fi
}

# ==============================================================================
# 通用本地 DNS 解析冒烟测试与防断网事务快照/回滚引擎
# ==============================================================================
wait_dns_port() {
    local target_ip="${1:-127.0.0.1}" ip_re i
    ip_re="${target_ip//./\\.}"
    for i in 1 2 3 4 5 6 7 8; do
        if ss -tuln 2>/dev/null | awk -v ire="$ip_re" '$5 ~ ("^(" ire "|0\\.0\\.0\\.0|\\*)(%[^:]+)?:53$")' | grep -q .; then
            return 0
        fi
        sleep 0.25
    done
    return 1
}

query_dns_a() {
    local target_dns="${1:-127.0.0.1}" domain="${2:-example.com}" tout="${3:-3}"
    local target_re="${target_dns//./\\.}" res=""

    if command -v dig >/dev/null 2>&1; then
        res=$(dig +short "+time=${tout}" +tries=1 @"${target_dns}" "$domain" A 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1)
        if [ -n "$res" ]; then
            echo "$res"
            return 0
        fi
        return 1
    elif command -v python3 >/dev/null 2>&1; then
        res=$(python3 - "$target_dns" "$domain" "$tout" << 'PY_DNS' 2>/dev/null
import socket, struct, sys

srv, dom, tout = sys.argv[1], sys.argv[2].strip('.'), float(sys.argv[3])
labels = b''.join(bytes([len(p)]) + p.encode('ascii') for p in dom.split('.') if p) + b'\x00'
q = b'\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00' + labels + b'\x00\x01\x00\x01'

s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(tout)
s.sendto(q, (srv, 53))
data, _ = s.recvfrom(4096)
assert len(data) >= 12 and data[0:2] == b'\x12\x34' and (data[2] & 0x80) and (data[3] & 0x0f) == 0

qdcount, ancount = struct.unpack('!HH', data[4:8])
assert ancount >= 1

def skip_name(buf, off):
    while off < len(buf):
        ln = buf[off]
        if ln == 0:
            return off + 1
        if (ln & 0xc0) == 0xc0:
            return off + 2
        off += 1 + ln
    return len(buf)

pos = 12
for _ in range(qdcount):
    pos = skip_name(data, pos) + 4

for _ in range(ancount):
    pos = skip_name(data, pos)
    if pos + 10 > len(data):
        break
    rtype, rclass, _, rdlen = struct.unpack('!HHIH', data[pos:pos + 10])
    pos += 10
    if rtype == 1 and rclass == 1 and rdlen == 4 and pos + 4 <= len(data):
        print(socket.inet_ntoa(data[pos:pos + 4]))
        sys.exit(0)
    pos += rdlen
sys.exit(1)
PY_DNS
        )
        if [ -n "$res" ]; then
            echo "$res"
            return 0
        fi
        return 1
    elif command -v nslookup >/dev/null 2>&1; then
        if command -v timeout >/dev/null 2>&1; then
            res=$(timeout "$tout" nslookup "$domain" "${target_dns}" 2>/dev/null \
                | awk '/^Name:/{in_ans=1; next} in_ans && /Address/{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $i !~ /^'"$target_re"'$/) {print $i; exit}}')
        else
            res=$(nslookup "$domain" "${target_dns}" 2>/dev/null \
                | awk '/^Name:/{in_ans=1; next} in_ans && /Address/{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $i !~ /^'"$target_re"'$/) {print $i; exit}}')
        fi
        if [ -n "$res" ]; then
            echo "$res"
            return 0
        fi
        return 1
    fi
    return 2
}

verify_dns_server() {
    local target_dns="${1:-127.0.0.1}" attempt test_domain rc=0
    local target_re="${target_dns//./\\.}"

    for attempt in 1 2; do
        test_domain="example.com"
        [ "$attempt" -eq 2 ] && test_domain="cloudflare.com"
        rc=0
        query_dns_a "$target_dns" "$test_domain" 3 >/dev/null || rc=$?
        if [ "$rc" -eq 0 ]; then
            return 0
        elif [ "$rc" -eq 2 ]; then
            ss -tuln 2>/dev/null | awk -v tre="$target_re" '$5 ~ ("^" tre "(%[^:]+)?:53$")' | grep -q . && return 0
        fi
        [ "$attempt" -eq 1 ] && sleep 1
    done
    return 1
}

ensure_safe_resolv_fallback() {
    local bad_resolv=0
    if [ ! -s /etc/resolv.conf ] || { [ -L /etc/resolv.conf ] && [ ! -e /etc/resolv.conf ]; }; then
        bad_resolv=1
    else
        local ns_list ns alive_local=0 has_ext=0
        ns_list=$(awk '/^[[:space:]]*nameserver[[:space:]]+/{print $2}' /etc/resolv.conf 2>/dev/null)
        if [ -z "$ns_list" ]; then
            bad_resolv=1
        else
            for ns in $ns_list; do
                case "$ns" in
                    127.0.0.1)
                        ss -tuln 2>/dev/null | awk '$5 ~ /^(127\.0\.0\.1|0\.0\.0\.0|\*)(%[^:]+)?:53$/' | grep -q . && alive_local=1
                        ;;
                    127.0.0.53)
                        ss -tuln 2>/dev/null | awk '$5 ~ /^(127\.0\.0\.53|0\.0\.0\.0|\*)(%[^:]+)?:53$/' | grep -q . && alive_local=1
                        ;;
                    *)
                        has_ext=1
                        ;;
                esac
            done
            [ "$alive_local" -eq 0 ] && [ "$has_ext" -eq 0 ] && bad_resolv=1
        fi
    fi

    if [ "$bad_resolv" -eq 1 ]; then
        echo -e "${YELLOW}  -> [防断网兜底] 检测到 /etc/resolv.conf 无有效可用 DNS，自动写入三重公共 DNS 兜底...${PLAIN}"
        chattr -i /etc/resolv.conf 2>/dev/null || true
        rm -f /etc/resolv.conf
        # 首行放 94.140.14.140，确保 1.1.1.1/8.8.8.8 被黑洞的机房也能立刻解析
        cat << 'FB_RES' > /etc/resolv.conf
# Fallback DNS written by E-Doh Safety Guard
nameserver 94.140.14.140
nameserver 1.1.1.1
nameserver 8.8.8.8
FB_RES
    fi
}

snapshot_prev_state() {
    TX_PREV_ENGINE=$(detect_engine_mode)
    TX_DISABLED_RESOLVED=0
    TX_HAD_CONF=0
    TX_HAD_STATE=0
    TX_HAD_SERVICE=0
    [ -f "$CONF_FILE" ] && TX_HAD_CONF=1
    [ -f "$STATE_FILE" ] && TX_HAD_STATE=1
    [ -f "$SERVICE_FILE" ] && TX_HAD_SERVICE=1

    rm -rf "$ROLLBACK_DIR"
    mkdir -p "$ROLLBACK_DIR"

    [ -f "$CONF_FILE" ] && cp -f "$CONF_FILE" "${ROLLBACK_DIR}/config.yaml"
    [ -f "$STATE_FILE" ] && cp -f "$STATE_FILE" "${ROLLBACK_DIR}/profile.state"
    [ -f /etc/systemd/resolved.conf.d/99-native-dot.conf ] && cp -f /etc/systemd/resolved.conf.d/99-native-dot.conf "${ROLLBACK_DIR}/99-native-dot.conf"
    [ -f /etc/systemd/resolved.conf.d/99-easy-doh.conf ] && cp -f /etc/systemd/resolved.conf.d/99-easy-doh.conf "${ROLLBACK_DIR}/99-easy-doh.conf"
}

commit_tx_state() {
    rm -rf "$ROLLBACK_DIR"
    TX_PREV_ENGINE="none"
    TX_DISABLED_RESOLVED=0
    TX_HAD_CONF=0
    TX_HAD_STATE=0
    TX_HAD_SERVICE=0
}

rollback_prev_state() {
    echo -e "${YELLOW}  -> [事务回滚] 正在自动还原至切换前的健康 DNS 状态，保障本机不断网...${PLAIN}"

    if [ -f "${ROLLBACK_DIR}/config.yaml" ]; then
        cp -f "${ROLLBACK_DIR}/config.yaml" "$CONF_FILE"
    elif [ "$TX_HAD_CONF" -eq 0 ]; then
        rm -f "$CONF_FILE"
    fi

    if [ -f "${ROLLBACK_DIR}/profile.state" ]; then
        cp -f "${ROLLBACK_DIR}/profile.state" "$STATE_FILE"
    elif [ "$TX_HAD_STATE" -eq 0 ]; then
        rm -f "$STATE_FILE"
    fi

    case "$TX_PREV_ENGINE" in
        doh)
            if [ -f "${ROLLBACK_DIR}/99-easy-doh.conf" ]; then
                mkdir -p /etc/systemd/resolved.conf.d
                cp -f "${ROLLBACK_DIR}/99-easy-doh.conf" /etc/systemd/resolved.conf.d/99-easy-doh.conf
            fi
            systemctl restart easy-doh 2>/dev/null || true
            wait_dns_port "127.0.0.1" || sleep 1
            if systemctl is-active --quiet easy-doh && verify_dns_server "127.0.0.1"; then
                echo -e "${GREEN}  -> [回滚成功] 已恢复至原先运行的 E-Doh 策略，本机解析正常！${PLAIN}"
            else
                echo -e "${RED}  -> [警告] 原 E-Doh 实例恢复异常，启动紧急防断网兜底...${PLAIN}"
                systemctl stop easy-doh 2>/dev/null || true
                ensure_safe_resolv_fallback
            fi
            ;;
        dot)
            systemctl stop easy-doh 2>/dev/null || true
            systemctl disable easy-doh 2>/dev/null || true
            if [ "$TX_HAD_SERVICE" -eq 0 ]; then
                rm -f "$SERVICE_FILE"
                systemctl daemon-reload
            fi
            rm -f /etc/systemd/resolved.conf.d/99-easy-doh.conf
            if [ -f "${ROLLBACK_DIR}/99-native-dot.conf" ]; then
                mkdir -p /etc/systemd/resolved.conf.d
                cp -f "${ROLLBACK_DIR}/99-native-dot.conf" /etc/systemd/resolved.conf.d/99-native-dot.conf
            fi
            systemctl restart systemd-resolved 2>/dev/null || true
            wait_dns_port "127.0.0.53" || sleep 1
            echo -e "${GREEN}  -> [回滚成功] 已恢复至原先运行的 Native DoT 模式！${PLAIN}"
            ensure_safe_resolv_fallback
            ;;
        *)
            systemctl stop easy-doh 2>/dev/null || true
            systemctl disable easy-doh 2>/dev/null || true
            if [ "$TX_HAD_SERVICE" -eq 0 ]; then
                rm -f "$SERVICE_FILE"
                systemctl daemon-reload
            fi
            if [ "${TX_DISABLED_RESOLVED:-0}" -eq 1 ]; then
                rm -f /etc/systemd/resolved.conf.d/99-easy-doh.conf
                systemctl restart systemd-resolved 2>/dev/null || true
                wait_dns_port "127.0.0.53" || sleep 1
            fi
            ensure_safe_resolv_fallback
            ;;
    esac

    commit_tx_state
}

get_docker_ip() {
    if command -v docker >/dev/null 2>&1 && ip addr show docker0 >/dev/null 2>&1; then
        ip -4 addr show docker0 | grep -oE 'inet [0-9.]+' | awk '{print $2}' | head -n1
    fi
}

get_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo "linux-amd64" ;;
        aarch64|arm64) echo "linux-arm64" ;;
        armv7l) echo "linux-armv7" ;;
        *) echo "unsupported" ;;
    esac
}

install_binary() {
    local check_update="${1:-0}" cur_ver=""
    if [ -x "$BIN_PATH" ] && "$BIN_PATH" --version >/dev/null 2>&1; then
        cur_ver=$(get_dnsproxy_version || true)
        [ "$check_update" -eq 0 ] && return 0
    fi

    local arch ver="" pkg url tmp_dir tmp_tar bin_found=""
    local dl_res=()
    local gh_ip="" obj_ip="" rel_ip=""
    arch=$(get_arch)
    [ "$arch" = "unsupported" ] && echo -e "${RED}[Error] 不支持的架构 / Unsupported arch: $(uname -m)${PLAIN}" && return 1

    echo -e "${CYAN}  -> 正在查询 GitHub 最新 dnsproxy 版本...${PLAIN}"
    if ! has_dns_a "github.com" 2; then
        gh_ip=$(doh_lookup_ip "github.com" || true); [ -z "$gh_ip" ] && gh_ip="140.82.114.4"
        dl_res+=(--resolve "github.com:443:${gh_ip}")
    fi

    ver=$(fetch_latest_dnsproxy_ver 0 || true)

    if [ "$check_update" -eq 1 ] && [ -n "$cur_ver" ]; then
        if [ -z "$ver" ]; then
            echo -e "${RED}[Error] 获取 GitHub 最新版本失败，已跳过更新以防反向降级！${PLAIN}"
            return 1
        fi
        if ! version_gt "$ver" "$cur_ver"; then
            echo -e "${GREEN}  -> 当前 dnsproxy 内核 (${cur_ver}) 已不低于远端版本 (${ver})，无需更新！${PLAIN}"
            return 0
        fi
    fi
    [ -z "$ver" ] && ver="$FALLBACK_DNSPROXY_VER"

    if ! has_dns_a "objects.githubusercontent.com" 2; then
        obj_ip=$(doh_lookup_ip "objects.githubusercontent.com" || true)
        [ -n "$obj_ip" ] && dl_res+=(--resolve "objects.githubusercontent.com:443:${obj_ip}")
    fi
    if ! has_dns_a "release-assets.githubusercontent.com" 2; then
        rel_ip=$(doh_lookup_ip "release-assets.githubusercontent.com" || true)
        [ -n "$rel_ip" ] && dl_res+=(--resolve "release-assets.githubusercontent.com:443:${rel_ip}")
    fi

    tmp_dir=$(mktemp -d /tmp/edoh_dl.XXXXXX)
    pkg="dnsproxy-${arch}-${ver}.tar.gz"
    url="https://github.com/AdguardTeam/dnsproxy/releases/download/${ver}/${pkg}"
    tmp_tar="${tmp_dir}/${pkg}"

    echo -e "${CYAN}  -> 正在下载 dnsproxy (${cur_ver:+${cur_ver} -> }${ver} / ${arch})...${PLAIN}"
    if ! curl -4 --noproxy "*" -fL -# --connect-timeout 15 --max-time 120 --retry 2 \
        "${dl_res[@]}" -o "$tmp_tar" "$url"; then
        echo -e "${RED}[Error] 下载失败 (请检查网络、系统时间 date 或 ca-certificates)！若系统含 systemd-resolved 可执行 doh --native-dot 急救。${PLAIN}"
        rm -rf "$tmp_dir"
        return 1
    fi

    if ! tar -xzf "$tmp_tar" -C "$tmp_dir" 2>/dev/null; then
        echo -e "${RED}[Error] 压缩包解压失败，下载文件可能已损坏！${PLAIN}"
        rm -rf "$tmp_dir"
        return 1
    fi

    bin_found=$(find "$tmp_dir" -maxdepth 3 -type f -name "dnsproxy" 2>/dev/null | head -n1)
    if [ -z "$bin_found" ] || ! install -m 755 "$bin_found" "${BIN_PATH}.new"; then
        echo -e "${RED}[Error] 压缩包内未找到可执行 dnsproxy 二进制！${PLAIN}"
        rm -rf "$tmp_dir" "${BIN_PATH}.new"
        return 1
    fi
    rm -rf "$tmp_dir"

    if "${BIN_PATH}.new" --version >/dev/null 2>&1; then
        [ -x "$BIN_PATH" ] && cp -f "$BIN_PATH" "${BIN_PATH}.prev"
        mv -f "${BIN_PATH}.new" "$BIN_PATH"
        echo -e "${GREEN}  -> dnsproxy 校验通过: $(get_dnsproxy_version)${PLAIN}"
        return 0
    fi
    rm -f "${BIN_PATH}.new"
    echo -e "${RED}[Error] 二进制校验未通过，已保留旧文件 (Lossless rollback).${PLAIN}"
    return 1
}

check_and_free_port_53() {
    local listeners other_procs dip="" dip_re="" addr_re
    listeners=$(ss -tulnp 2>/dev/null | awk 'NR>1 && $5 ~ /:53$/' | grep -v '"dnsproxy"' || true)
    [ -z "$listeners" ] && return 0

    if echo "$listeners" | grep -q 'systemd-resolve' && systemctl is-active --quiet systemd-resolved; then
        echo -e "${YELLOW}  -> 释放 systemd-resolved 占用的 53 端口...${PLAIN}"
        mkdir -p /etc/systemd/resolved.conf.d
        cat << 'RES_EOF' > /etc/systemd/resolved.conf.d/99-easy-doh.conf
[Resolve]
DNSStubListener=no
RES_EOF
        TX_DISABLED_RESOLVED=1
        systemctl restart systemd-resolved
        sleep 1
        listeners=$(ss -tulnp 2>/dev/null | awk 'NR>1 && $5 ~ /:53$/' | grep -v '"dnsproxy"' || true)
    fi

    dip=$(get_docker_ip)
    addr_re='127\.0\.0\.1|0\.0\.0\.0|\*|\[::\]|\[::1\]'
    if [ -n "$dip" ]; then
        dip_re="${dip//./\.}"
        addr_re="${addr_re}|${dip_re}"
    fi
    other_procs=$(echo "$listeners" | ADDR_RE="$addr_re" awk '$5 ~ ("^(" ENVIRON["ADDR_RE"] ")(%[^:]+)?:53$")' || true)
    if [ -n "$other_procs" ]; then
        echo -e "${RED}[Error] 53 端口正被以下非本服务进程占用，无法启动 E-Doh：${PLAIN}"
        echo "$other_procs" | sed 's/^/  /'
        echo -e "${YELLOW}  -> 请先停止冲突服务 (如 dnsmasq / named / sing-box / mihomo / adguardhome) 后重试！${PLAIN}"
        return 1
    fi
    return 0
}

write_doh_config() {
    mkdir -p "$WORK_DIR"
    rm -f "${WORK_DIR}/split_dns.conf" 2>/dev/null || true
    local mode="${1:-global}" custom_u1="$2" custom_u2="$3" dip
    dip=$(get_docker_ip)

    local group_label="" pref_boot="8.8.8.8" candidates=()
    case "$mode" in
        tw|tw_opt)
            group_label="TW Local"
            pref_boot="8.8.8.8"
            candidates=(
                "HiNet|https://dns.hinet.net/dns-query"
                "CF|https://1.1.1.1/dns-query"
                "Google|https://8.8.8.8/dns-query"
                "TWNIC|https://dns.twnic.tw/dns-query"
                "AdGuard|https://94.140.14.140/dns-query"
                "DNS.SB|https://doh.dns.sb/dns-query"
            )
            ;;
        tw_pure)
            group_label="TW Pure"
            pref_boot="94.140.14.140"
            candidates=(
                "HiNet|https://dns.hinet.net/dns-query"
                "TWNIC|https://dns.twnic.tw/dns-query"
            )
            ;;
        apac|apac_opt)
            group_label="Asia-Pacific"
            pref_boot="94.140.14.140"
            candidates=(
                "DNS.SB|https://doh.dns.sb/dns-query"
                "AdGuard|https://94.140.14.140/dns-query"
                "IIJ-JP|https://public.dns.iij.jp/dns-query"
                "CF|https://1.1.1.1/dns-query"
                "Google|https://8.8.8.8/dns-query"
            )
            ;;
        eu|eu_opt)
            group_label="Europe"
            pref_boot="9.9.9.11"
            candidates=(
                "Quad9-ECS|https://9.9.9.11/dns-query"
                "CF|https://1.1.1.1/dns-query"
                "Wikimedia|https://wikimedia-dns.org/dns-query"
                "DNS.SB|https://doh.dns.sb/dns-query"
                "AdGuard|https://94.140.14.140/dns-query"
            )
            ;;
        na|na_opt)
            group_label="America"
            pref_boot="9.9.9.11"
            candidates=(
                "Quad9-ECS|https://9.9.9.11/dns-query"
                "CF|https://1.1.1.1/dns-query"
                "OpenDNS|https://doh.opendns.com/dns-query"
                "ControlD|https://freedns.controld.com/p0"
                "Google|https://8.8.8.8/dns-query"
            )
            ;;
        cn|cn_opt)
            group_label="Mainland"
            pref_boot="223.5.5.5"
            candidates=(
                "AliDNS-1|https://223.5.5.5/dns-query"
                "AliDNS-2|https://223.6.6.6/dns-query"
                "DNSPod|https://doh.pub/dns-query"
                "360DoH|https://doh.360.cn/dns-query"
            )
            ;;
        custom)
            group_label="Custom"
            pref_boot="94.140.14.140"
            if ! validate_upstream_format "$custom_u1"; then
                echo -e "${RED}[Error] 上游 1 格式非法: '${custom_u1}' (需以 https:// / tls:// / quic:// / h3:// / sdns:// 开头)${PLAIN}"
                return 1
            fi
            if [ -n "$custom_u2" ] && ! validate_upstream_format "$custom_u2"; then
                echo -e "${RED}[Error] 上游 2 格式非法: '${custom_u2}'${PLAIN}"
                return 1
            fi
            candidates=("Upstream-1|${custom_u1}")
            [ -n "$custom_u2" ] && candidates+=("Upstream-2|${custom_u2}")
            ;;
        *)
            group_label="Global"
            pref_boot="9.9.9.11"
            candidates=(
                "Quad9-ECS|https://9.9.9.11/dns-query"
                "CF|https://1.1.1.1/dns-query"
                "Google|https://8.8.8.8/dns-query"
                "DNS.SB|https://doh.dns.sb/dns-query"
                "AdGuard|https://94.140.14.140/dns-query"
            )
            ;;
    esac

    echo -e "${CYAN}  -> 正在探测当前机器可用多节点 Bootstrap 与存活上游 (自动剔除黑洞节点)...${PLAIN}"
    local boot_ips=() bip boot_ip boot_str
    while IFS= read -r bip; do
        [ -n "$bip" ] && boot_ips+=("$bip")
    done < <(pick_best_bootstraps "$pref_boot" "$mode")
    [ ${#boot_ips[@]} -eq 0 ] && boot_ips=("94.140.14.140" "1.1.1.1" "8.8.8.8")
    boot_ip="${boot_ips[0]}"
    boot_str=$(printf "%s, " "${boot_ips[@]}")
    boot_str="${boot_str%, }"

    local alive_urls=() alive_names=() dead_names=() item n_tag n_url
    for item in "${candidates[@]}"; do
        n_tag="${item%%|*}"
        n_url="${item##*|}"
        [ -z "$n_url" ] && continue
        if probe_upstream_alive "$n_url" "$boot_ip"; then
            alive_urls+=("$n_url")
            alive_names+=("$n_tag")
            # 预设模式凑齐 3 个高质量存活节点即止，避免 parallel 模式过多重复扇出
            if [[ "$mode" != "custom" && "$mode" != "tw_pure" ]] && [ ${#alive_urls[@]} -ge 3 ]; then
                break
            fi
        else
            dead_names+=("$n_tag")
        fi
    done

    if [ ${#dead_names[@]} -gt 0 ]; then
        local dead_str
        dead_str=$(printf "%s, " "${dead_names[@]}")
        echo -e "${YELLOW}  -> [避坑] 已剔除本机超时/不可达节点: ${dead_str%, }${PLAIN}"
    fi

    if [[ "$mode" = "custom" || "$mode" = "tw_pure" ]] && [ ${#alive_urls[@]} -eq 0 ]; then
        echo -e "${RED}[Error] 指定上游全部探活失败，已中止切换以防本机断网！${PLAIN}"
        return 1
    fi

    if [ ${#alive_urls[@]} -eq 0 ]; then
        alive_urls=("https://${boot_ip}/dns-query")
        alive_names=("Fallback-${boot_ip}")
    fi

    local joined_names="" u
    if [ "$mode" = "custom" ]; then
        local custom_hosts=()
        for u in "${alive_urls[@]}"; do
            custom_hosts+=("$(short_dns_host "$u")")
        done
        joined_names=$(printf "%s / " "${custom_hosts[@]}")
        joined_names="${joined_names% / }"
    else
        joined_names=$(printf "%s / " "${alive_names[@]}")
        joined_names="${joined_names% / }"
    fi
    echo "${group_label} (${joined_names})" > "$STATE_FILE"
    echo -e "${GREEN}  -> 已启用存活节点: ${joined_names} (Bootstrap: ${boot_str})${PLAIN}"

    cat << YAML_EOF > "$CONF_FILE"
# E-Doh Config v${VERSION} (Parallel DoH & Multi-Bootstrap Hardened)
listen-addrs:
  - "127.0.0.1"
YAML_EOF
    [ -n "$dip" ] && echo "  - \"${dip}\"" >> "$CONF_FILE"

    cat << YAML_BODY >> "$CONF_FILE"
listen-ports:
  - 53
upstream-mode: parallel
cache: true
cache-size: 4194304
cache-optimistic: true
timeout: 2s
bootstrap:
YAML_BODY

    for bip in "${boot_ips[@]}"; do
        echo "  - \"https://${bip}/dns-query\"" >> "$CONF_FILE"
    done

    echo "upstream:" >> "$CONF_FILE"
    for u in "${alive_urls[@]}"; do
        echo "  - \"${u}\"" >> "$CONF_FILE"
    done

    # 倒序写入异构厂商 DoT 853，脱离故障 HTTP/2 连接池形成真正兜底
    echo "fallback:" >> "$CONF_FILE"
    local i
    for ((i=${#boot_ips[@]} - 1; i>=0; i--)); do
        echo "  - \"tls://${boot_ips[$i]}:853\"" >> "$CONF_FILE"
    done
    if [ ${#boot_ips[@]} -eq 1 ]; then
        echo "  - \"https://${boot_ips[0]}/dns-query\"" >> "$CONF_FILE"
    fi
}

# ==============================================================================
# TW HiNet / Seednet 内网换 IP 静态路由守护与一键重拨模块 (100.100.101.101/102:8002)
# ==============================================================================
probe_tcp_8002() {
    local target_ip="$1" ec=0
    curl -4 --noproxy "*" -s -o /dev/null --connect-timeout 2 --max-time 3 "http://${target_ip}:${ISP_API_PORT}/" 2>/dev/null || ec=$?
    [ "$ec" -eq 0 ] || [ "$ec" -eq 52 ]
}

enable_isp_route() {
    local gw_dev gw dev
    gw_dev=$(get_wan_gw_dev)
    gw="${gw_dev%%|*}"
    dev="${gw_dev##*|}"

    if [ -z "$dev" ]; then
        echo -e "${RED}  [Error] 无法自动识别物理主网卡，请检查 ip route 输出 (或先确认代理未完全隐藏物理路由)！${PLAIN}"
        return 1
    fi

    mkdir -p "$WORK_DIR"
    cat << RT_SH > "$ROUTE_HELPER"
#!/usr/bin/env bash
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
FALLBACK_GW="${gw}"
FALLBACK_DEV="${dev}"
VIRT_RE='dev (tun|tap|wg|utun|docker|br-|veth|tailscale|clash|mihomo|sing|meta|warp|cfwarp|sb-|xray|v2ray|nekoray)'
BAD_RE='^(unreachable|prohibit|blackhole|throw)[[:space:]]'

case "\${1:-start}" in
    start)
        line=\$(ip -4 route show table main default 2>/dev/null | grep -vE "\$BAD_RE" | grep -ivE "\$VIRT_RE" | grep 'dev ' | head -n1)
        [ -z "\$line" ] && line=\$(ip -4 route show table all default 2>/dev/null | grep -vE "\$BAD_RE" | grep -ivE "\$VIRT_RE" | grep 'dev ' | head -n1)
        gw=\$(echo "\$line" | awk '{for(i=1;i<=NF;i++) if(\$i=="via") {print \$(i+1); exit}}')
        dev=\$(echo "\$line" | awk '{for(i=1;i<=NF;i++) if(\$i=="dev") {print \$(i+1); exit}}')
        gw="\${gw:-\$FALLBACK_GW}"
        dev="\${dev:-\$FALLBACK_DEV}"
        [ -z "\$dev" ] && exit 1
        for aip in 100.100.101.101 100.100.101.102; do
            if [ -n "\$gw" ]; then
                ip route replace "\${aip}/32" via "\$gw" dev "\$dev"
            else
                ip route replace "\${aip}/32" dev "\$dev"
            fi
        done
        ;;
    stop)
        for aip in 100.100.101.101 100.100.101.102; do
            ip route del "\${aip}/32" 2>/dev/null || true
        done
        ;;
esac
RT_SH
    chmod 755 "$ROUTE_HELPER"

    if ! "$ROUTE_HELPER" start; then
        echo -e "${RED}  [Error] 静态路由挂载失败！${PLAIN}"
        return 1
    fi

    cat << RT_EOF > "$ROUTE_SERVICE"
[Unit]
Description=E-Doh TW ISP ChangeIP Static Route Guard (100.100.101.101/102)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${ROUTE_HELPER} start
ExecStop=${ROUTE_HELPER} stop

[Install]
WantedBy=multi-user.target
RT_EOF

    systemctl daemon-reload
    systemctl enable edoh-isp-route >/dev/null 2>&1 || true
    systemctl start edoh-isp-route >/dev/null 2>&1 || true
    if [ -n "$gw" ]; then
        echo -e "${GREEN}  -> 静态路由已挂载并开启自启: 100.100.101.101/102 via ${gw} dev ${dev}${PLAIN}"
    else
        echo -e "${GREEN}  -> 静态路由已挂载并开启自启: 100.100.101.101/102 dev ${dev} (直连/PPPoE)${PLAIN}"
    fi
    return 0
}

test_isp_api_port() {
    echo -e "${CYAN}  -> 正在静默检测内网换 IP 控制器 (${ISP_API_PORT} 端口) 连通性...${PLAIN}"
    local ok_cnt=0 aip
    for aip in "${ISP_API_IPS[@]}"; do
        if probe_tcp_8002 "$aip"; then
            echo -e "    ${GREEN}[OK]${PLAIN}   http://${aip}:${ISP_API_PORT} -> TCP 握手成功 (通道畅通)"
            ok_cnt=$((ok_cnt + 1))
        else
            echo -e "    ${GRAY}[SKIP]${PLAIN} http://${aip}:${ISP_API_PORT} -> 备用节点未启用或不可达"
        fi
    done
    [ "$ok_cnt" -gt 0 ]
}

trigger_isp_changeip() {
    echo -e "\n${DIV_BOLD}"
    echo -e " ${CYAN}执行 TW 动态家宽 API 换 IP / Trigger ISP Dynamic IP Rotation${PLAIN}"
    echo -e "${DIV_THIN}"

    enable_isp_route || return 1
    local old_ip old_ip_valid=0 new_ip="" resp="" hit_api="" ec=0 aip round=0
    old_ip=$(get_public_ipv4 0)
    is_public_ipv4 "$old_ip" && old_ip_valid=1
    echo -e "  更换前公网 IPv4 : ${YELLOW}${old_ip}${PLAIN}"

    for aip in "${ISP_API_IPS[@]}"; do
        echo -e "  -> 请求换 IP 接口: http://${aip}:${ISP_API_PORT}/changeip ..."
        ec=0
        resp=$(curl -4 --noproxy "*" -fsSL --connect-timeout 3 --max-time 15 "http://${aip}:${ISP_API_PORT}/changeip" 2>/dev/null) || ec=$?
        if [ "$ec" -eq 0 ] || [ "$ec" -eq 52 ] || [ "$ec" -eq 56 ]; then
            hit_api="$aip"
            [ -z "$resp" ] && resp="Triggered (接口已受理，PPPoE 重拨切换中)"
            break
        fi
    done

    if [ -z "$hit_api" ]; then
        echo -e "${RED}  [FAIL] 100.100.101.101 与 .102 接口均未响应，请确认是否为动态机型！${PLAIN}"
        echo -e "${DIV_BOLD}"
        return 1
    fi

    echo -e "  控制器返回响应  : ${GRAY}$(echo "$resp" | tr '\n' ' ' | cut -c1-52)${PLAIN}"
    echo -ne "${CYAN}  -> 等待重拨分配新公网 IP "

    local ip_changed=0
    for round in 1 2 3 4 5 6 7 8; do
        echo -n "."
        sleep 2
        new_ip=$(get_public_ipv4 1)
        if [ "$old_ip_valid" -eq 1 ]; then
            if is_public_ipv4 "$new_ip" && [ "$new_ip" != "$old_ip" ]; then
                ip_changed=1
                break
            fi
        elif [ "$round" -ge 3 ] && is_public_ipv4 "$new_ip"; then
            break
        fi
    done
    echo -e "${PLAIN}"

    [ -x "$ROUTE_HELPER" ] && "$ROUTE_HELPER" start 2>/dev/null || true

    if systemctl is-active --quiet easy-doh; then
        systemctl restart easy-doh 2>/dev/null || true
        wait_dns_port "127.0.0.1" || sleep 1
    fi

    invalidate_ip_cache
    refresh_ip_cache 1
    [ "$CACHED_PUB_V4" != "获取超时" ] && new_ip="$CACHED_PUB_V4"

    if [ "$old_ip_valid" -eq 1 ] && { [ "$ip_changed" -eq 1 ] || { is_public_ipv4 "$new_ip" && [ "$new_ip" != "$old_ip" ]; }; }; then
        echo -e "  ${GREEN}[OK] 换 IP 成功 : ${YELLOW}${old_ip}${PLAIN} -> ${GREEN}${new_ip}${PLAIN}"
    elif [ "$old_ip_valid" -eq 0 ] && is_public_ipv4 "$new_ip"; then
        echo -e "  ${GREEN}[OK] 重拨后公网 IP : ${GREEN}${new_ip}${PLAIN} (更换前 IP 获取超时，已为您刷新最新 IP)"
    else
        echo -e "  当前公网 IPv4   : ${CYAN}${new_ip}${PLAIN} (若处于商家冷却期内 IP 可能不变)"
    fi
    echo -e "${DIV_BOLD}"
}

remove_isp_route() {
    systemctl stop edoh-isp-route 2>/dev/null || true
    systemctl disable edoh-isp-route 2>/dev/null || true
    rm -f "$ROUTE_SERVICE" "$ROUTE_HELPER"
    systemctl daemon-reload
    local aip
    for aip in "${ISP_API_IPS[@]}"; do
        ip route del "${aip}/32" 2>/dev/null || true
    done
    echo -e "${GREEN}  [OK] 已移除 100.100.101.101/102 静态路由与开机自启服务！${PLAIN}"
}

manage_isp_changeip() {
    while true; do
        refresh_ip_cache 0
        local gw_dev gw dev cur_rt rt_display
        gw_dev=$(get_wan_gw_dev)
        gw="${gw_dev%%|*}"
        dev="${gw_dev##*|}"
        cur_rt=$(ip -4 route show 100.100.101.101/32 2>/dev/null | head -n1)

        if echo "$cur_rt" | grep -qiE 'dev (tun|tap|wg|utun|clash|mihomo|sing|sb-|xray|v2ray|nekoray)'; then
            rt_display="${RED}${cur_rt} [误入代理隧道 -> 请按 1 修复]${PLAIN}"
        elif echo "$cur_rt" | grep -qE '(via |dev )'; then
            rt_display="${GREEN}${cur_rt} [已保护]${PLAIN}"
        else
            rt_display="${GRAY}未挂载专有静态路由 (默认走公网出口)${PLAIN}"
        fi

        clear
        echo -e "${DIV_BOLD}"
        echo -e " ${CYAN}TW 动态家宽换 IP 助手与路由守护 (HiNet / Seednet 100.100.101.x)${PLAIN}"
        echo -e "${DIV_BOLD}"
        echo -e "  当前公网 IPv4 : ${GREEN}${CACHED_PUB_V4}${PLAIN}  (网卡: ${CYAN}${dev:-未知}${PLAIN} | 网关: ${CYAN}${gw:-直连}${PLAIN})"
        echo -e "  内网路由状态  : ${rt_display}"
        echo -e "${DIV_THIN}"
        echo -e "  ${GREEN}[1]${PLAIN} 挂载并开机固化 100.100.101.101/102 内网网关路由 (必选)"
        echo -e "  ${GREEN}[2]${PLAIN} 立即调用 API 换新 IP (:8002/changeip 自动重拨并同步新 IP)"
        echo -e "  ${GREEN}[3]${PLAIN} 静默测试 100.100.101.101/102:8002 端口握手连通性"
        echo -e "  ${GREEN}[4]${PLAIN} 移除内网静态路由与开机自启守护"
        echo -e "  ${GREEN}[0]${PLAIN} 返回主菜单 (Back)"
        echo -e "${DIV_BOLD}"
        local r_opt
        safe_read "请选择操作编号 / Select option [0-4]: " r_opt || return 0
        r_opt=$(echo "$r_opt" | tr -d '[:space:]')
        [ -z "$r_opt" ] && continue

        case "$r_opt" in
            0) return 0 ;;
            1) echo ""; enable_isp_route && test_isp_api_port; pause_submenu ;;
            2) trigger_isp_changeip; pause_submenu ;;
            3) echo ""; test_isp_api_port; pause_submenu ;;
            4) echo ""; remove_isp_route; pause_submenu ;;
            *)
                echo -e "\n${RED}[Warn] 无效选项 '${r_opt}'，请输入 0-4 之间的数字！${PLAIN}"
                sleep 1
                ;;
        esac
    done
}

ensure_nonlocal_bind() {
    mkdir -p /etc/sysctl.d
    cat << 'SYSCTL_EOF' > "$SYSCTL_FILE"
# Managed by E-Doh: allow binding Docker bridge IP before docker0 exists on boot
net.ipv4.ip_nonlocal_bind = 1
SYSCTL_EOF
    if command -v sysctl >/dev/null 2>&1; then
        sysctl -w net.ipv4.ip_nonlocal_bind=1 >/dev/null 2>&1 || true
    fi
    [ "$(cat /proc/sys/net/ipv4/ip_nonlocal_bind 2>/dev/null)" = "1" ]
}

activate_doh_service() {
    ensure_nonlocal_bind || true
    local sysctl_bin pre_line=""
    sysctl_bin=$(command -v sysctl 2>/dev/null || true)
    [ -n "$sysctl_bin" ] && pre_line="ExecStartPre=-${sysctl_bin} -w net.ipv4.ip_nonlocal_bind=1"

    cat << SVC_EOF > "$SERVICE_FILE"
[Unit]
Description=E-Doh Local Encrypted DNS Proxy (TCP/UDP)
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=simple
${pre_line}
ExecStart=${BIN_PATH} --config-path=${CONF_FILE}
Restart=always
RestartSec=2
TimeoutStopSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
SVC_EOF

    systemctl daemon-reload
    systemctl enable easy-doh >/dev/null 2>&1
    systemctl restart easy-doh
    wait_dns_port "127.0.0.1" || sleep 1

    if ! systemctl is-active --quiet easy-doh; then
        echo -e "${RED}[Error] 新配置启动失败！请按 [8] 查看详细报错日志。${PLAIN}"
        return 1
    fi

    if ! verify_dns_server "127.0.0.1"; then
        echo -e "${RED}[Error] 本地 127.0.0.1:53 解析冒烟未通过，已拒绝接管 /etc/resolv.conf！${PLAIN}"
        echo -e "${YELLOW}  -> 请按 [8] 查看运行日志排查上游连通性。${PLAIN}"
        return 1
    fi

    rm -f /etc/systemd/resolved.conf.d/99-native-dot.conf
    chattr -i /etc/resolv.conf 2>/dev/null || true
    save_orig_resolv
    rm -f /etc/resolv.conf
    cat << 'R_EOF' > /etc/resolv.conf
# Managed by E-Doh (TCP+UDP 53 -> DoH/DoT)
nameserver 127.0.0.1
options edns0 trust-ad timeout:2 attempts:2
R_EOF
    chattr +i /etc/resolv.conf 2>/dev/null || true
    echo -e "${GREEN}  -> 本地 127.0.0.1:53 冒烟通过，/etc/resolv.conf 已接管并开启防篡改锁 (+i)。${PLAIN}"
    return 0
}

fix_docker_dns() {
    local silent_mode="${1:-0}" auto_restart_dk="${2:-0}"
    if ! command -v docker >/dev/null 2>&1; then
        echo -e "${GRAY}  -> 当前机器未安装 Docker，自动跳过容器避坑配置 (Skipped).${PLAIN}"
        return 0
    fi

    if ! systemctl is-active --quiet easy-doh; then
        echo -e "${YELLOW}  -> [跳过] 当前未运行 E-Doh 本地代理 (例如处于原生 DoT 或停止状态)，不可将 Docker 指向网桥 IP。${PLAIN}"
        return 0
    fi

    local dip live_dip reload_dk="y" need_restart=0
    live_dip=$(get_docker_ip)
    dip="${live_dip:-172.17.0.1}"

    if [ -z "$live_dip" ] && ! ensure_nonlocal_bind; then
        echo -e "${YELLOW}  -> [安全跳过] 当前 docker0 尚未创建且容器无权开启 ip_nonlocal_bind，请先执行 systemctl start docker 后再运行 [4]。${PLAIN}"
        return 0
    fi

    mkdir -p /etc/docker "$WORK_DIR"
    echo "$dip" > "${WORK_DIR}/docker_ip.state"

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow in on docker0 to "$dip" port 53 >/dev/null 2>&1 || true
        ufw allow from 172.16.0.0/12 to "$dip" port 53 >/dev/null 2>&1 || true
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        firewall-cmd --permanent --add-rich-rule="rule family=\"ipv4\" source address=\"172.16.0.0/12\" destination address=\"${dip}\" port port=\"53\" protocol=\"udp\" accept" >/dev/null 2>&1 || true
        firewall-cmd --permanent --add-rich-rule="rule family=\"ipv4\" source address=\"172.16.0.0/12\" destination address=\"${dip}\" port port=\"53\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
    elif command -v iptables >/dev/null 2>&1; then
        iptables -C INPUT -i docker0 -p udp --dport 53 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -i docker0 -p udp --dport 53 -j ACCEPT 2>/dev/null
        iptables -C INPUT -i docker0 -p tcp --dport 53 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -i docker0 -p tcp --dport 53 -j ACCEPT 2>/dev/null
        iptables -C INPUT -i br-+ -p udp --dport 53 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -i br-+ -p udp --dport 53 -j ACCEPT 2>/dev/null
        iptables -C INPUT -i br-+ -p tcp --dport 53 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -i br-+ -p tcp --dport 53 -j ACCEPT 2>/dev/null
    fi

    if [ -f "$CONF_FILE" ] && ! grep -Fq "\"${dip}\"" "$CONF_FILE"; then
        cp -f "$CONF_FILE" "${CONF_FILE}.dk_bak"
        if awk -v dip="$dip" '
            { print }
            /^listen-addrs:/ && !done { print "  - \"" dip "\""; done=1 }
        ' "${CONF_FILE}.dk_bak" > "${CONF_FILE}.dk_tmp" && [ -s "${CONF_FILE}.dk_tmp" ]; then
            mv -f "${CONF_FILE}.dk_tmp" "$CONF_FILE"
        else
            rm -f "${CONF_FILE}.dk_tmp" "${CONF_FILE}.dk_bak"
            echo -e "${RED}[Error] 写入 Docker 网桥监听 IP (${dip}) 到 config.yaml 失败！${PLAIN}"
            return 1
        fi
        systemctl restart easy-doh
        wait_dns_port "127.0.0.1" || sleep 1
        if ! systemctl is-active --quiet easy-doh; then
            echo -e "${RED}[Error] 追加 Docker 网桥监听 IP (${dip}) 后 easy-doh 启动失败，已自动回滚 config.yaml！${PLAIN}"
            mv -f "${CONF_FILE}.dk_bak" "$CONF_FILE"
            systemctl restart easy-doh 2>/dev/null || true
            return 1
        fi
        rm -f "${CONF_FILE}.dk_bak"
    fi

    if [ -s "$DOCKER_DAEMON" ] && grep -Fq "\"${dip}\"" "$DOCKER_DAEMON" 2>/dev/null \
        && ! grep -qE '"(8\.8\.8\.8|8\.8\.4\.4|1\.1\.1\.1)"' "$DOCKER_DAEMON" 2>/dev/null; then
        echo -e "${GREEN}  -> Docker 容器网桥 DNS (${dip}:53) 已处于受保护状态！${PLAIN}"
        return 0
    fi

    echo -e "${CYAN}  -> 检测到 Docker，正在注入网桥 DNS (${dip}) 防回退 8.8.8.8...${PLAIN}"
    backup_configs

    if [ ! -s "$DOCKER_DAEMON" ] || [ "$(tr -d '[:space:]' < "$DOCKER_DAEMON")" = "{}" ]; then
        printf '{\n  "dns": ["%s"]\n}\n' "$dip" > "$DOCKER_DAEMON"
        need_restart=1
    elif command -v jq >/dev/null 2>&1; then
        local tmp_jq="${DOCKER_DAEMON}.tmp"
        if jq --arg dip "$dip" '.dns = ([$dip] + ((.dns // []) | map(select(. != $dip and . != "8.8.8.8" and . != "8.8.4.4" and . != "1.1.1.1"))))' "$DOCKER_DAEMON" > "$tmp_jq" 2>/dev/null && [ -s "$tmp_jq" ]; then
            mv -f "$tmp_jq" "$DOCKER_DAEMON"
            need_restart=1
        else
            rm -f "$tmp_jq"
            echo -e "${RED}[Error] 解析 ${DOCKER_DAEMON} 失败 (可能 JSON 语法有误)，已跳过自动写入！${PLAIN}"
            return 1
        fi
    elif command -v python3 >/dev/null 2>&1; then
        if python3 - "$DOCKER_DAEMON" "$dip" << 'PY_EOF'
import json, sys, os
path, dip = sys.argv[1], sys.argv[2]
with open(path, 'r', encoding='utf-8') as f:
    data = json.load(f)
dns_list = data.get("dns", [])
if not isinstance(dns_list, list):
    dns_list = []
dns_list = [x for x in dns_list if x not in (dip, "8.8.8.8", "8.8.4.4", "1.1.1.1")]
dns_list.insert(0, dip)
data["dns"] = dns_list
tmp = path + ".tmp"
with open(tmp, 'w', encoding='utf-8') as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
PY_EOF
        then
            need_restart=1
        else
            echo -e "${RED}[Error] 解析 ${DOCKER_DAEMON} 失败，已跳过自动写入！${PLAIN}"
            return 1
        fi
    else
        echo -e "${YELLOW}[Warn] 系统缺少 jq/python3，为防损坏现有 ${DOCKER_DAEMON}，请手动添加 \"dns\": [\"${dip}\"] 后重启 Docker！${PLAIN}"
        return 0
    fi

    if [ "$need_restart" -eq 1 ]; then
        if [ "$silent_mode" -eq 1 ]; then
            if [ "$auto_restart_dk" -eq 1 ]; then
                if systemctl restart docker && systemctl restart easy-doh; then
                    echo -e "${GREEN}  -> Docker 容器 DNS 通道已打通 (${dip}:53 -> DoH)！${PLAIN}"
                else
                    echo -e "${RED}[Error] 重启 Docker 或 easy-doh 失败，请执行 systemctl status docker 排查！${PLAIN}"
                    return 1
                fi
            else
                echo -e "${YELLOW}  -> [安全提示] 已写入 ${DOCKER_DAEMON}，静默模式默认不强杀重启容器。${PLAIN}"
                echo -e "${YELLOW}     请择机执行: systemctl restart docker && systemctl restart easy-doh${PLAIN}"
            fi
        else
            safe_read "  -> 是否立即重启 Docker 使容器生效？(会重启运行中容器) [Y/n]: " reload_dk || reload_dk="n"
            if [[ ! "$reload_dk" =~ ^[Nn]$ ]]; then
                if systemctl restart docker && systemctl restart easy-doh; then
                    echo -e "${GREEN}  -> Docker 容器 DNS 通道已打通 (${dip}:53 -> DoH)！${PLAIN}"
                else
                    echo -e "${RED}[Error] 重启 Docker 或 easy-doh 失败，请执行 systemctl status docker 排查！${PLAIN}"
                    return 1
                fi
            else
                echo -e "${YELLOW}  -> 已跳过立即重启，稍后请手动执行 systemctl restart docker。${PLAIN}"
            fi
        fi
    fi
}

revert_docker_dns() {
    local prompt_restart="${1:-0}" dip="" modified=0
    [ -f "${WORK_DIR}/docker_ip.state" ] && dip=$(head -n1 "${WORK_DIR}/docker_ip.state")
    [ -z "$dip" ] && dip=$(get_docker_ip)
    [ -z "$dip" ] && dip="172.17.0.1"

    if command -v ufw >/dev/null 2>&1; then
        ufw delete allow in on docker0 to "$dip" port 53 >/dev/null 2>&1 || true
        ufw delete allow from 172.16.0.0/12 to "$dip" port 53 >/dev/null 2>&1 || true
        ufw delete allow in on docker0 to any port 53 >/dev/null 2>&1 || true
        ufw delete allow from 172.16.0.0/12 to any port 53 >/dev/null 2>&1 || true
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        firewall-cmd --permanent --remove-rich-rule="rule family=\"ipv4\" source address=\"172.16.0.0/12\" destination address=\"${dip}\" port port=\"53\" protocol=\"udp\" accept" >/dev/null 2>&1 || true
        firewall-cmd --permanent --remove-rich-rule="rule family=\"ipv4\" source address=\"172.16.0.0/12\" destination address=\"${dip}\" port port=\"53\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        firewall-cmd --permanent --remove-rich-rule='rule family="ipv4" source address="172.16.0.0/12" port port="53" protocol="udp" accept' >/dev/null 2>&1 || true
        firewall-cmd --permanent --remove-rich-rule='rule family="ipv4" source address="172.16.0.0/12" port port="53" protocol="tcp" accept' >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi
    if command -v iptables >/dev/null 2>&1; then
        while iptables -D INPUT -i docker0 -p udp --dport 53 -j ACCEPT 2>/dev/null; do :; done
        while iptables -D INPUT -i docker0 -p tcp --dport 53 -j ACCEPT 2>/dev/null; do :; done
        while iptables -D INPUT -i br-+ -p udp --dport 53 -j ACCEPT 2>/dev/null; do :; done
        while iptables -D INPUT -i br-+ -p tcp --dport 53 -j ACCEPT 2>/dev/null; do :; done
    fi

    if [ -f "$DOCKER_DAEMON" ] && grep -Fq "\"${dip}\"" "$DOCKER_DAEMON" 2>/dev/null; then
        if command -v jq >/dev/null 2>&1; then
            local tmp_jq="${DOCKER_DAEMON}.tmp"
            if jq --arg dip "$dip" 'if .dns then .dns |= map(select(. != $dip)) | if (.dns | length) == 0 then del(.dns) else . end else . end' "$DOCKER_DAEMON" > "$tmp_jq" 2>/dev/null && [ -s "$tmp_jq" ]; then
                if [ "$(tr -d '[:space:]' < "$tmp_jq")" = "{}" ]; then
                    rm -f "$DOCKER_DAEMON" "$tmp_jq"
                else
                    mv -f "$tmp_jq" "$DOCKER_DAEMON"
                fi
                modified=1
            else
                rm -f "$tmp_jq"
            fi
        elif command -v python3 >/dev/null 2>&1; then
            if python3 - "$DOCKER_DAEMON" "$dip" << 'PY_CLEAN'
import json, sys, os
path, dip = sys.argv[1], sys.argv[2]
with open(path, 'r', encoding='utf-8') as f:
    data = json.load(f)
if isinstance(data.get("dns"), list) and dip in data["dns"]:
    data["dns"] = [x for x in data["dns"] if x != dip]
    if not data["dns"]:
        del data["dns"]
if not data:
    os.remove(path)
else:
    tmp = path + ".tmp"
    with open(tmp, 'w', encoding='utf-8') as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)
PY_CLEAN
            then
                modified=1
            fi
        else
            echo -e "${YELLOW}[Warn] 系统缺少 jq/python3，未敢使用 sed 清理 ${DOCKER_DAEMON}，请手动移除 \"${dip}\" 后重启 Docker！${PLAIN}"
        fi

        if [ "$modified" -eq 1 ] && command -v docker >/dev/null 2>&1 && systemctl is-active --quiet docker; then
            if [ "$prompt_restart" -eq 1 ]; then
                local r_dk="y"
                safe_read "  -> 已从 Docker 移除 ${dip}，是否立即重启 Docker 恢复容器解析？[Y/n]: " r_dk || r_dk="n"
                [[ ! "$r_dk" =~ ^[Nn]$ ]] && systemctl restart docker 2>/dev/null || true
            else
                systemctl restart docker 2>/dev/null || true
            fi
        fi
    fi
}

enable_native_dot() {
    local prompt_dk="${1:-0}"
    echo -e "\n${DIV_BOLD}"
    echo -e " ${CYAN}启用系统原生 DoT 模式 / Native systemd-resolved DoT (Port 853)${PLAIN}"
    echo -e "${DIV_THIN}"
    if ! systemctl list-unit-files 2>/dev/null | grep -q "systemd-resolved"; then
        echo -e "${RED}[Error] 系统未安装 systemd-resolved (Debian 12+ 默认不预装)。${PLAIN}"
        echo -e "${YELLOW}  -> 请直接使用主菜单 [1] 或 [2] 部署 dnsproxy (原生支持 DoH/DoT/DoQ)！${PLAIN}"
        return 1
    fi

    backup_configs
    local had_easy_conf=0 was_res_active=0 was_res_enabled=0 prev_dot_bak=""
    local dot_conf="/etc/systemd/resolved.conf.d/99-native-dot.conf"
    [ -f /etc/systemd/resolved.conf.d/99-easy-doh.conf ] && had_easy_conf=1
    systemctl is-active --quiet systemd-resolved && was_res_active=1
    systemctl is-enabled --quiet systemd-resolved 2>/dev/null && was_res_enabled=1
    if [ -f "$dot_conf" ]; then
        prev_dot_bak=$(mktemp /tmp/edoh_dot_bak.XXXXXX)
        cp -f "$dot_conf" "$prev_dot_bak"
    fi

    echo -e "${CYAN}  -> 正在启动 systemd-resolved DoT (853) 并进行真实解析冒烟测试...${PLAIN}"
    rm -f /etc/systemd/resolved.conf.d/99-easy-doh.conf
    mkdir -p /etc/systemd/resolved.conf.d
    cat << 'DOT_EOF' > "$dot_conf"
[Resolve]
DNS=94.140.14.140#unfiltered.adguard-dns.com 185.222.222.222#dot.sb 1.1.1.1#cloudflare-dns.com
FallbackDNS=8.8.8.8#dns.google 101.101.101.101#dns.twnic.tw
DNSOverTLS=yes
DNSStubListener=yes
Cache=yes
DOT_EOF
    systemctl enable --now systemd-resolved >/dev/null 2>&1 || true
    systemctl restart systemd-resolved 2>/dev/null || true
    wait_dns_port "127.0.0.53" || sleep 1

    if ! systemctl is-active --quiet systemd-resolved || ! verify_dns_server "127.0.0.53"; then
        echo -e "${RED}[Error] 原生 DoT (127.0.0.53 -> 853 端口) 启动或解析冒烟失败 (可能机房封锁了 853 端口)！${PLAIN}"
        echo -e "${YELLOW}  -> [无损回滚] 正在撤销 DoT 配置，原 DNS 服务全程未中断...${PLAIN}"
        if [ -n "$prev_dot_bak" ] && [ -f "$prev_dot_bak" ]; then
            mv -f "$prev_dot_bak" "$dot_conf"
        else
            rm -f "$dot_conf"
        fi
        if [ "$had_easy_conf" -eq 1 ]; then
            cat << 'RES_EOF' > /etc/systemd/resolved.conf.d/99-easy-doh.conf
[Resolve]
DNSStubListener=no
RES_EOF
        fi
        if [ "$was_res_enabled" -eq 0 ]; then
            systemctl disable systemd-resolved >/dev/null 2>&1 || true
        fi
        if [ "$was_res_active" -eq 0 ]; then
            systemctl stop systemd-resolved >/dev/null 2>&1 || true
        else
            systemctl restart systemd-resolved 2>/dev/null || true
        fi
        return 1
    fi

    [ -n "$prev_dot_bak" ] && rm -f "$prev_dot_bak"

    systemctl stop easy-doh 2>/dev/null || true
    systemctl disable easy-doh 2>/dev/null || true
    rm -f "$SYSCTL_FILE"
    revert_docker_dns "$prompt_dk"

    mkdir -p "$WORK_DIR"
    echo "Native DoT (853 TLS)" > "$STATE_FILE"
    chattr -i /etc/resolv.conf 2>/dev/null || true
    save_orig_resolv
    rm -f /etc/resolv.conf
    ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf

    invalidate_ip_cache
    echo -e "${GREEN}[OK] 系统原生 DoT (853 端口) 冒烟通过并已成功接管！${PLAIN}"
    test_all_dns
}

run_deploy_core() {
    local mode="$1" c1="$2" c2="$3" silent="${4:-0}" auto_restart_dk="${5:-0}"
    backup_configs
    snapshot_prev_state

    echo -e "${CYAN}[1/4] 检查并准备 dnsproxy 核心组件...${PLAIN}"
    if ! install_binary 0; then
        commit_tx_state
        return 1
    fi

    echo -e "${CYAN}[2/4] 探测健康节点并检测 53 端口冲突...${PLAIN}"
    if ! write_doh_config "$mode" "$c1" "$c2"; then
        rollback_prev_state
        return 1
    fi
    if ! check_and_free_port_53; then
        rollback_prev_state
        return 1
    fi

    echo -e "${CYAN}[3/4] 启动守护进程、冒烟验证并锁定 /etc/resolv.conf...${PLAIN}"
    if ! activate_doh_service; then
        rollback_prev_state
        return 1
    fi

    commit_tx_state

    echo -e "${CYAN}[4/4] 检查 Docker 与台湾内网换 IP 路由环境...${PLAIN}"
    fix_docker_dns "$silent" "$auto_restart_dk"

    if [[ "$mode" == tw* ]]; then
        local gw_dev gw dev aip hit_isp=0
        gw_dev=$(get_wan_gw_dev)
        gw="${gw_dev%%|*}"
        dev="${gw_dev##*|}"
        if [ -n "$dev" ]; then
            for aip in "${ISP_API_IPS[@]}"; do
                if [ -n "$gw" ]; then
                    ip route replace "${aip}/32" via "$gw" dev "$dev" 2>/dev/null || true
                else
                    ip route replace "${aip}/32" dev "$dev" 2>/dev/null || true
                fi
                if probe_tcp_8002 "$aip"; then
                    hit_isp=1
                    break
                fi
            done
            if [ "$hit_isp" -eq 1 ]; then
                enable_isp_route
            elif [ ! -f "$ROUTE_SERVICE" ]; then
                for aip in "${ISP_API_IPS[@]}"; do
                    ip route del "${aip}/32" 2>/dev/null || true
                done
            fi
        fi
    fi

    invalidate_ip_cache
    test_all_dns
}

# 二级子菜单 [1]：6 大地区智能预设，自动探测并剔除本机黑洞节点
deploy_doh_wizard() {
    while true; do
        local cur_up="None (未配置)"
        [ -f "$STATE_FILE" ] && cur_up=$(head -n1 "$STATE_FILE")
        [ "${#cur_up}" -gt 54 ] && cur_up="${cur_up:0:51}..."

        clear
        echo -e "${DIV_BOLD}"
        echo -e " ${CYAN}安装 / 切换分地区 DoH 策略 (自动预检剔除本机黑洞节点)${PLAIN}"
        echo -e "${DIV_BOLD}"
        echo -e "  当前策略 : ${CYAN}${cur_up}${PLAIN}"
        echo -e "${DIV_THIN}"
        echo -e "  ${GREEN}[1]${PLAIN} 全球自动优选 (Global)   : Quad9-ECS / CF / Google / DNS.SB / AdGuard"
        echo -e "  ${GREEN}[2]${PLAIN} 台湾本土优化 (Taiwan)   : HiNet / CF / Google / TWNIC + 换IP路由"
        echo -e "  ${GREEN}[3]${PLAIN} 亚太新港日组 (APAC)     : DNS.SB / AdGuard / 日本IIJ / CF / Google"
        echo -e "  ${GREEN}[4]${PLAIN} 欧洲隐私专线 (Europe)   : Quad9-ECS / CF / Wikimedia / DNS.SB"
        echo -e "  ${GREEN}[5]${PLAIN} 北美极速专线 (America)  : Quad9-ECS / CF / OpenDNS / ControlD"
        echo -e "  ${GREEN}[6]${PLAIN} 中国大陆优化 (Mainland) : 阿里DoH / 腾讯DNSPod / 360DoH 负载均衡"
        echo -e "  ${GREEN}[0]${PLAIN} 返回主菜单   (Back)"
        echo -e "${DIV_BOLD}"
        local up_opt mode=""
        safe_read "请选择策略编号 / Select strategy [0-6]: " up_opt || return 0
        up_opt=$(echo "$up_opt" | tr -d '[:space:]')
        [ -z "$up_opt" ] && continue

        case "$up_opt" in
            0) return 0 ;;
            1) mode="global" ;;
            2) mode="tw_opt" ;;
            3) mode="apac_opt" ;;
            4) mode="eu_opt" ;;
            5) mode="na_opt" ;;
            6) mode="cn_opt" ;;
            *)
                echo -e "\n${RED}[Warn] 无效选项 '${up_opt}'，请输入 0-6 之间的数字！${PLAIN}"
                sleep 1
                continue
                ;;
        esac
        echo ""
        run_deploy_core "$mode" "" "" 0 0
        pause_submenu
    done
}

# 二级子菜单 [2]：自定义 DoH / DoT / DoQ 上游向导 (含纯台湾本土一键组合)
custom_doh_wizard() {
    while true; do
        local cur_up="None (未配置)" eng_mode
        [ -f "$STATE_FILE" ] && cur_up=$(head -n1 "$STATE_FILE")
        [ "${#cur_up}" -gt 54 ] && cur_up="${cur_up:0:51}..."
        eng_mode=$(detect_engine_mode)

        clear
        echo -e "${DIV_BOLD}"
        echo -e " ${CYAN}自定义加密 DNS 上游源 (支持 DoH / DoT / DoQ / H3 + 自动回滚保护)${PLAIN}"
        echo -e "${DIV_BOLD}"
        echo -e "  上游策略 Upstream  : ${CYAN}${cur_up}${PLAIN}"
        print_active_dns_panel "$eng_mode"
        echo -e "${DIV_THIN}"
        echo -e "  ${GREEN}[1]${PLAIN} 手动输入上游 1 / 上游 2 (并发竞速: https:// | tls:// | quic:// | h3://)"
        echo -e "  ${GREEN}[2]${PLAIN} 纯台湾本土组合 (TW Pure) : 仅 HiNet + TWNIC，零海外分流"
        echo -e "  ${GREEN}[0]${PLAIN} 返回主菜单 (Back)"
        echo -e "${DIV_THIN}"
        echo -e "  ${GRAY}示例 DoH : https://dns.hinet.net/dns-query | https://94.140.14.140/dns-query${PLAIN}"
        echo -e "  ${GRAY}示例 DoT : tls://94.140.14.140:853         | tls://dns.hinet.net:853${PLAIN}"
        echo -e "  ${GRAY}示例 DoQ : quic://unfiltered.adguard-dns.com:853${PLAIN}"
        echo -e "${DIV_BOLD}"
        local c_opt c1="" c2=""
        safe_read "请选择操作编号 / Select option [0-2]: " c_opt || return 0
        c_opt=$(echo "$c_opt" | tr -d '[:space:]')
        [ -z "$c_opt" ] && continue

        case "$c_opt" in
            0) return 0 ;;
            1)
                echo ""
                safe_read "  请输入上游 1 加密 DNS (留空取消): " c1 || return 0
                c1=$(echo "$c1" | tr -d '[:space:]')
                if [ -z "$c1" ]; then
                    echo -e "  ${YELLOW}[Info] 输入为空，已取消自定义配置。${PLAIN}"
                    sleep 1
                    continue
                fi
                if ! validate_upstream_format "$c1"; then
                    echo -e "  ${RED}[Warn] 格式非法！需以 https:// / tls:// / quic:// / h3:// / sdns:// 开头且不含特殊字符。${PLAIN}"
                    sleep 2
                    continue
                fi
                safe_read "  请输入上游 2 加密 DNS (并发竞速，留空则仅用单个上游): " c2 || return 0
                c2=$(echo "$c2" | tr -d '[:space:]')
                if [ -n "$c2" ] && ! validate_upstream_format "$c2"; then
                    echo -e "  ${RED}[Warn] 上游 2 地址格式非法！${PLAIN}"
                    sleep 2
                    continue
                fi
                echo ""
                run_deploy_core "custom" "$c1" "$c2" 0 0
                pause_submenu
                ;;
            2)
                echo ""
                run_deploy_core "tw_pure" "" "" 0 0
                pause_submenu
                ;;
            *)
                echo -e "\n${RED}[Warn] 无效选项 '${c_opt}'，请输入 0-2 之间的数字！${PLAIN}"
                sleep 1
                ;;
        esac
    done
}

# 严格 76 列宽并发测速表
benchmark_global_upstreams() {
    echo -e "\n${DIV_BOLD}"
    echo -e " ${CYAN}全球 12 节点 DoH 并发测速 (Warm = 连接复用 | Cold = 首次握手)${PLAIN}"
    echo -e "${DIV_THIN}"
    echo -e "  ${CYAN}Status    Provider        |  Warm  |  Cold  | 节点地区与特性${PLAIN}"
    echo -e "${DIV_THIN}"

    local need_resolve=0
    local_dns_ok || need_resolve=1

    local nodes=(
        "Quad9 ECS|https://9.9.9.11/dns-query|全球纯IP+ECS (9.9.9.11)"
        "Cloudflare|https://1.1.1.1/dns-query|全球泛播 (1.1.1.1)"
        "Google ECS|https://8.8.8.8/dns-query|全球泛播+ECS (8.8.8.8)"
        "DNS.SB (xTom)|https://doh.dns.sb/dns-query|欧亚骨干+ECS (doh.dns.sb)"
        "Wikimedia EU|https://wikimedia-dns.org/dns-query|维基零日志隐私 (欧亚美)"
        "OpenDNS Cisco|https://doh.opendns.com/dns-query|欧美骨干 (opendns.com)"
        "Control D (p0)|https://freedns.controld.com/p0|北美纯净 (controld.com)"
        "AdGuard Pure|https://94.140.14.140/dns-query|全球纯净+ECS (94.140)"
        "IIJ Japan|https://public.dns.iij.jp/dns-query|日本骨干网 (iij.jp)"
        "HiNet Taiwan|https://dns.hinet.net/dns-query|台湾中华电信 (hinet)"
        "TWNIC Quad101|https://dns.twnic.tw/dns-query|台湾官方 (限台IP访问)"
        "AliDNS China|https://223.5.5.5/dns-query|中国大陆阿里 (223.5)"
    )

    local tmp_dir pids=() idx=0 item
    tmp_dir=$(mktemp -d /tmp/doh_bench.XXXXXX)
    trap '[ ${#pids[@]} -gt 0 ] && kill "${pids[@]}" 2>/dev/null || true; rm -rf "$tmp_dir"; trap - INT TERM; echo ""; return 130' INT TERM

    for item in "${nodes[@]}"; do
        idx=$((idx + 1))
        (
            trap - INT TERM
            IFS='|' read -r name url desc <<< "$item"
            local host rip res_arg=()
            host=$(echo "$url" | awk -F/ '{print $3}')
            if [ "$need_resolve" -eq 1 ] && ! is_ipv4 "$host"; then
                rip=$(doh_lookup_ip "$host" || true)
                [ -n "$rip" ] && res_arg=(--resolve "${host}:443:${rip}")
            fi

            local out c_ec=0 c1 t1 c2 t2 ms_cold ms_warm err_tag
            out=$(curl -4 --noproxy "*" -s "${res_arg[@]}" \
                --connect-timeout 2 --max-time 3.5 \
                -H "accept: application/dns-message" \
                -w "%{http_code} %{time_total}\n" \
                -o /dev/null "${url}?dns=${Q_WIRE}" \
                -o /dev/null "${url}?dns=${Q_WIRE}" 2>/dev/null | tr -d '\000') || c_ec=$?

            read -r c1 t1 <<< "$(echo "$out" | sed -n '1p')"
            read -r c2 t2 <<< "$(echo "$out" | sed -n '2p')"

            if [ "$c1" = "200" ]; then
                ms_cold=$(awk -v t="${t1:-0}" 'BEGIN { m=int(t*1000+0.5); print (m<1?1:m) }')
                if [ "$c2" = "200" ]; then
                    ms_warm=$(awk -v t="${t2:-0}" 'BEGIN { m=int(t*1000+0.5); print (m<1?1:m) }')
                else
                    ms_warm="$ms_cold"
                fi
                printf "%05d|  ${GREEN}[200 OK]${PLAIN}  %-15s | ${GREEN}%4d ms${PLAIN} | %4d ms | %s\n" \
                    "$ms_warm" "$name" "$ms_warm" "$ms_cold" "$desc" > "${tmp_dir}/${idx}.res"
            else
                if [ "$c_ec" -eq 6 ]; then
                    err_tag="[DNS ERR]"
                elif [ "$c1" = "000" ] || [ -z "$c1" ]; then
                    err_tag="[TIMEOUT]"
                else
                    err_tag=$(printf "[HTTP%3s]" "$c1")
                fi
                printf "99999|  ${RED}%-9s${PLAIN} %-15s |    -   |    -   | %s\n" \
                    "$err_tag" "$name" "$desc" > "${tmp_dir}/${idx}.res"
            fi
        ) &
        pids+=("$!")
    done
    wait "${pids[@]}" 2>/dev/null || true
    trap - INT TERM

    cat "${tmp_dir}"/*.res 2>/dev/null | sort -n | cut -d'|' -f2-
    rm -rf "$tmp_dir"
    echo -e "${DIV_BOLD}"
}

# 展示当前已应用的真实 DoH / DoT / 系统 DNS 节点完整明细（含域名实时解析 IP）
show_active_dns_detail() {
    echo -e " ${CYAN}当前生效 DNS 端点明细 / Active Upstream Endpoints${PLAIN}"
    echo -e "${DIV_THIN}"
    local sys_ns
    sys_ns=$(awk '/^[[:space:]]*nameserver[[:space:]]+/{print $2}' /etc/resolv.conf 2>/dev/null | paste -sd ", " -)
    echo -e "  系统 /etc/resolv.conf : ${CYAN}${sys_ns:-无}${PLAIN}"

    if systemctl is-active --quiet easy-doh && [ -f "$CONF_FILE" ]; then
        local u host resolved_ip="" boot_list
        boot_list=$(get_yaml_list "bootstrap" "$CONF_FILE" | while IFS= read -r b; do short_dns_host "$b"; done | paste -sd ", " -)
        echo -e "  Bootstrap 底座 IP     : ${GREEN}${boot_list:-默认}${PLAIN}"
        echo -e "  生效 DoH/DoT 上游列表 :"
        while IFS= read -r u; do
            [ -z "$u" ] && continue
            host=$(extract_dns_host "$u")
            if is_ipv4 "$host" || is_ipv6 "$host"; then
                printf "    - ${GREEN}%-44s${PLAIN} ${GRAY}[纯 IP]${PLAIN}\n" "$u"
            else
                if command -v timeout >/dev/null 2>&1; then
                    resolved_ip=$(timeout 2 getent ahostsv4 "$host" 2>/dev/null | awk '{print $1}' | head -n1)
                else
                    resolved_ip=$(getent ahostsv4 "$host" 2>/dev/null | awk '{print $1}' | head -n1)
                fi
                if [ -n "$resolved_ip" ]; then
                    printf "    - ${GREEN}%-44s${PLAIN} ${GRAY}[IP: %s]${PLAIN}\n" "$u" "$resolved_ip"
                else
                    printf "    - ${GREEN}%-44s${PLAIN} ${GRAY}[域名]${PLAIN}\n" "$u"
                fi
            fi
        done < <(get_yaml_list "upstream" "$CONF_FILE")
    elif [ -f /etc/systemd/resolved.conf.d/99-native-dot.conf ] && systemctl is-active --quiet systemd-resolved; then
        local dot_dns dot_fb
        dot_dns=$(awk -F= '/^DNS=/{print $2}' /etc/systemd/resolved.conf.d/99-native-dot.conf 2>/dev/null)
        dot_fb=$(awk -F= '/^FallbackDNS=/{print $2}' /etc/systemd/resolved.conf.d/99-native-dot.conf 2>/dev/null)
        echo -e "  生效原生 DoT (853)    : ${GREEN}${dot_dns}${PLAIN}"
        [ -n "$dot_fb" ] && echo -e "  备用原生 DoT (853)    : ${GRAY}${dot_fb}${PLAIN}"
    else
        echo -e "  加密 DNS 状态         : ${YELLOW}未运行 (当前直接走 /etc/resolv.conf 明文 53)${PLAIN}"
    fi
}

# 严格 76 列宽双栈解析实测表 (含当前生效 DNS 明细)
test_all_dns() {
    echo -e "\n${DIV_BOLD}"
    show_active_dns_detail
    echo -e "${DIV_THIN}"
    echo -e " ${CYAN}本地系统 DNS 双栈解析实测 / Local DNS Resolution Test${PLAIN}"
    echo -e "${DIV_THIN}"
    local domain
    for domain in "google.com" "cloudflare.com" "github.com"; do
        local t1 t2 ms v4 v6 v6_short=""
        t1=$(now_ms)
        if command -v timeout >/dev/null 2>&1; then
            v4=$(timeout 4 getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | head -n1)
        else
            v4=$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | head -n1)
        fi
        t2=$(now_ms)
        ms=$((t2 - t1))
        [ "$ms" -lt 0 ] && ms=0
        if command -v timeout >/dev/null 2>&1; then
            v6=$(timeout 4 getent ahostsv6 "$domain" 2>/dev/null | awk '{print $1}' | grep -v '^::ffff:' | head -n1)
        else
            v6=$(getent ahostsv6 "$domain" 2>/dev/null | awk '{print $1}' | grep -v '^::ffff:' | head -n1)
        fi
        if [ -n "$v6" ]; then
            [ "${#v6}" -gt 22 ] && v6="${v6:0:20}.."
            v6_short="| ${v6}"
        fi
        if [ -n "$v4" ]; then
            printf "  ${GREEN}[OK]${PLAIN}  %-14s | %-15s | %3d ms %s\n" "$domain" "$v4" "$ms" "$v6_short"
        else
            printf "  ${RED}[ERR]${PLAIN} %-14s | Resolution Timeout (解析超时)\n" "$domain"
        fi
    done

    if command -v docker >/dev/null 2>&1 && systemctl is-active --quiet docker; then
        local dip d_res="" d_rc=0 dip_re
        dip=$(get_docker_ip)
        if [ -n "$dip" ]; then
            dip_re="${dip//./\\.}"
            d_res=$(query_dns_a "$dip" "google.com" 2) || d_rc=$?
            if [ "$d_rc" -eq 0 ] && [ -n "$d_res" ]; then
                printf "  ${GREEN}[OK]${PLAIN}  %-14s | %-15s | @%s:53\n" "Docker Bridge" "$d_res" "$dip"
            elif [ "$d_rc" -eq 2 ] && ss -tuln 2>/dev/null | awk -v dre="$dip_re" '$5 ~ ("^(" dre "|0\\.0\\.0\\.0|\\*)(%[^:]+)?:53$")' | grep -q .; then
                printf "  ${GREEN}[OK]${PLAIN}  %-14s | %-15s | @%s:53\n" "Docker Bridge" "Listening" "$dip"
            elif grep -Fq "\"${dip}\"" "$DOCKER_DAEMON" 2>/dev/null; then
                printf "  ${RED}[ERR]${PLAIN} %-14s | Bridge DNS Unreachable (@%s:53)\n" "Docker Bridge" "$dip"
            fi
        fi
    fi
    echo -e "${DIV_BOLD}"
}

audit_leaks() {
    echo -e "\n${DIV_BOLD}"
    echo -e " ${CYAN}全盘 53 端口泄漏审计 / Port 53 Leak & Hardcoded DNS Audit${PLAIN}"
    echo -e "${DIV_THIN}"

    echo -e " ${YELLOW}[1] Docker 容器 DNS 检查 (Container DNS Check):${PLAIN}"
    if ! command -v docker >/dev/null 2>&1; then
        echo -e "     ${GRAY}未安装 Docker，无需检查 (Docker not installed - Clean).${PLAIN}"
    elif [ -z "$(docker ps -q 2>/dev/null)" ]; then
        echo -e "     ${GRAY}当前无运行中的容器 (No running containers - Clean).${PLAIN}"
    else
        local c cname cdns ext
        for c in $(docker ps -q); do
            cname=$(docker inspect -f '{{.Name}} ({{.HostConfig.NetworkMode}})' "$c" | sed 's#^/##')
            if command -v timeout >/dev/null 2>&1; then
                cdns=$(timeout 2 docker exec "$c" grep '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | paste -sd "," -)
                ext=$(timeout 2 docker exec "$c" grep 'ExtServers' /etc/resolv.conf 2>/dev/null || true)
            else
                cdns=$(docker exec "$c" grep '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | paste -sd "," -)
                ext=$(docker exec "$c" grep 'ExtServers' /etc/resolv.conf 2>/dev/null || true)
            fi
            printf "     - %-28s -> %s %s\n" "$cname" "${cdns:-未知}" "$ext"
        done
    fi

    echo -e "\n ${YELLOW}[2] 代理与系统配置明文 DNS 扫描 (Config Hardcoded DNS Scan):${PLAIN}"
    local hits
    hits=$(grep -rnIE \
        --include='*.json' --include='*.yaml' --include='*.yml' \
        --include='*.toml' --include='*.conf' --include='*.ini' --include='*.service' \
        --exclude-dir=easy-doh --exclude-dir=docker --exclude-dir=containerd \
        --exclude-dir=node_modules --exclude-dir=.git --exclude-dir=cache --exclude-dir=logs --exclude-dir=log \
        --exclude-dir=.cache --exclude-dir=.local --exclude-dir=.npm --exclude-dir=venv \
        '(^|[^0-9.])(1\.1\.1\.1|8\.8\.8\.8|8\.8\.4\.4|9\.9\.9\.9|168\.95\.1\.1|139\.175\.[0-9]+\.[0-9]+|10\.30\.[0-9]+\.[0-9]+)([^0-9.]|$)' \
        /etc/ /opt/ /root/ /usr/local/etc/ 2>/dev/null \
        | grep -vE '/usr/local/bin/doh|edoh-isp-route|99-native-dot|\.bak|\.orig|/etc/hosts|/etc/resolv\.conf|https://|tls://|quic://|h3://|sdns://' \
        | head -n 20 || true)
    if [ -z "$hits" ]; then
        echo -e "     ${GREEN}[OK] 未发现写死明文公共 53 DNS 的配置文件！${PLAIN}"
    else
        printf '%s\n' "$hits" | cut -c1-70 | sed 's/^/     /'
    fi

    echo -e "\n ${YELLOW}[3] 实时外部 53 端口连接抓捕 (Live Outbound Port 53 Sockets):${PLAIN}"
    local dip dip_re live_53
    dip=$(get_docker_ip)
    dip_re="${dip:-172.17.0.1}"
    dip_re="${dip_re//./\\.}"
    live_53=$(ss -tunap 2>/dev/null | awk -v dre="$dip_re" 'NR>1 && $6 ~ /:53$/ && $6 !~ ("^(127\\.0\\.0\\.|\\[::1\\]|\\[::ffff:127\\.0\\.0\\.|" dre "):")' || true)
    if [ -z "$live_53" ]; then
        echo -e "     ${GREEN}[OK] 完美！当前没有任何进程向公网 53 端口发起连接。${PLAIN}"
    else
        printf '%b%s%b\n' "$RED" "$live_53" "$PLAIN" | sed 's/^/     /'
    fi
    echo -e "${DIV_BOLD}"
}

show_live_logs() {
    while true; do
        clear
        echo -e "${DIV_BOLD}"
        echo -e " ${CYAN}服务状态与交互式日志中心 / Live Log Center (InvocationID 隔离)${PLAIN}"
        echo -e "${DIV_BOLD}"

        local inv_id="" pid="" since="" conf_ver="" err_10m=0 cur_logs=""
        local j_scope=()

        if systemctl is-active --quiet easy-doh; then
            pid=$(systemctl show easy-doh -p MainPID --value 2>/dev/null || true)
            since=$(systemctl show easy-doh -p ActiveEnterTimestamp --value 2>/dev/null || true)
            inv_id=$(systemctl show easy-doh -p InvocationID --value 2>/dev/null || true)
            conf_ver=$(get_config_version || echo "旧版")
            if [ -n "$inv_id" ]; then
                j_scope=(_SYSTEMD_INVOCATION_ID="$inv_id")
            else
                j_scope=(-u easy-doh)
            fi

            local logs_10m="" cancel_10m=0 cancel_note=""
            logs_10m=$(journalctl "${j_scope[@]}" --since "10 minutes ago" --no-pager -o cat 2>/dev/null || true)
            err_10m=$(printf '%s\n' "$logs_10m" | grep 'ERROR' | grep -cv 'context canceled' 2>/dev/null || true)
            [[ "$err_10m" =~ ^[0-9]+$ ]] || err_10m=0
            cancel_10m=$(printf '%s\n' "$logs_10m" | grep 'ERROR' | grep -c 'context canceled' 2>/dev/null || true)
            [[ "$cancel_10m" =~ ^[0-9]+$ ]] || cancel_10m=0

            local err_str="${GREEN}0 条${PLAIN}"
            [ "$err_10m" -gt 0 ] && err_str="${RED}${err_10m} 条${PLAIN}"
            [ "$cancel_10m" -gt 0 ] && cancel_note=" ${GRAY}(竞速取消: ${cancel_10m} 条，属正常)${PLAIN}"

            echo -e "  运行状态 Status : ${GREEN}Active${PLAIN} (PID: ${CYAN}${pid:-未知}${PLAIN} | 配置: ${CYAN}v${conf_ver}${PLAIN})"
            echo -e "  启动时间 Since  : ${GRAY}${since:-未知}${PLAIN}"
            echo -e "  近10分真实报错  : ${err_str}${cancel_note}"
            echo -e "${DIV_THIN}"
            echo -e " ${CYAN}当前实例最近 1 小时日志 (已过滤竞速取消，最多 20 条):${PLAIN}"
            echo -e "${DIV_THIN}"

            cur_logs=$(journalctl "${j_scope[@]}" --since "1 hour ago" --no-pager 2>/dev/null \
                | grep -vE '^-- (No entries|Logs begin|Journal begins)|context canceled' \
                | tail -n 20 || true)
            if [ -n "$cur_logs" ]; then
                printf '%s\n' "$cur_logs"
            else
                echo -e "${GREEN}  [OK] 当前运行实例 (PID: ${pid:-未知}) 最近 1 小时内无任何真实报错！${PLAIN}"
            fi
        else
            echo -e "  运行状态 Status : ${YELLOW}Stopped / Inactive (easy-doh 当前未运行)${PLAIN}"
            echo -e "${DIV_THIN}"
            if [ -f "$SERVICE_FILE" ]; then
                systemctl status easy-doh --no-pager -l 2>/dev/null | head -n 10
                echo -e "${DIV_THIN}"
            fi
            local hist_logs
            hist_logs=$(journalctl -u easy-doh -n 15 --no-pager 2>/dev/null \
                | grep -vE '^-- (No entries|Logs begin|Journal begins)' || true)
            if [ -n "$hist_logs" ]; then
                printf '%s\n' "$hist_logs"
            else
                echo -e "  ${GRAY}(暂无 easy-doh 历史日志记录)${PLAIN}"
            fi
        fi

        echo -e "${DIV_THIN}"
        echo -e "  ${GREEN}[1]${PLAIN} 查看本次启动全部日志 (当前实例，最近 50 条)"
        echo -e "  ${GREEN}[2]${PLAIN} 查看历史全部日志 (含重启前，专供排障查 Bug，最近 60 条)"
        echo -e "  ${GREEN}[3]${PLAIN} 实时跟踪日志 (journalctl -f，按 Ctrl+C 返回)"
        echo -e "  ${GREEN}[4]${PLAIN} 立即重启 easy-doh (刷新连接池并开启全新当前日志视图)"
        echo -e "  ${GREEN}[R]${PLAIN} 刷新当前日志视图            ${GREEN}[0]${PLAIN} 返回主菜单 (Back)"
        echo -e "${DIV_BOLD}"

        local l_opt
        safe_read "请选择操作编号 / Select option [0-4, R]: " l_opt || return 0
        l_opt=$(echo "$l_opt" | tr -d '[:space:]')
        [ -z "$l_opt" ] && continue

        case "$l_opt" in
            0) return 0 ;;
            r|R) continue ;;
            1)
                echo -e "\n${DIV_BOLD}"
                echo -e " ${CYAN}本次启动全部日志 (当前实例，最多 50 条)${PLAIN}"
                echo -e "${DIV_THIN}"
                if [ ${#j_scope[@]} -gt 0 ]; then
                    local boot_logs
                    boot_logs=$(journalctl "${j_scope[@]}" -n 50 --no-pager 2>/dev/null \
                        | grep -vE '^-- (No entries|Logs begin|Journal begins)' || true)
                    if [ -n "$boot_logs" ]; then
                        printf '%s\n' "$boot_logs"
                    else
                        echo -e "${GREEN}  [OK] 本次启动以来暂无报错日志！${PLAIN}"
                    fi
                else
                    echo -e "  ${YELLOW}[Info] easy-doh 当前未运行，无本次启动实例日志。${PLAIN}"
                fi
                echo -e "${DIV_BOLD}"
                pause_submenu
                ;;
            2)
                echo -e "\n${DIV_BOLD}"
                echo -e " ${CYAN}历史全部日志 (含重启前，最多 60 条)${PLAIN}"
                echo -e "${DIV_THIN}"
                local all_hist
                all_hist=$(journalctl -u easy-doh -n 60 --no-pager 2>/dev/null \
                    | grep -vE '^-- (No entries|Logs begin|Journal begins)' || true)
                if [ -n "$all_hist" ]; then
                    printf '%s\n' "$all_hist"
                else
                    echo -e "  ${GRAY}(暂无 easy-doh 历史日志记录)${PLAIN}"
                fi
                echo -e "${DIV_BOLD}"
                pause_submenu
                ;;
            3)
                echo -e "\n${CYAN}  -> 正在实时跟踪 easy-doh 日志 (按 Ctrl+C 安全返回日志菜单)...${PLAIN}"
                echo -e "${DIV_THIN}"
                ( trap 'exit 0' INT; journalctl -u easy-doh -f -n 20 ) || true
                echo ""
                pause_submenu
                ;;
            4)
                echo -e "\n${CYAN}  -> 正在重启 easy-doh (刷新 HTTP/2 连接池并切换全新当前日志视图)...${PLAIN}"
                if [ ! -f "$SERVICE_FILE" ]; then
                    echo -e "${RED}  [Error] 未检测到 ${SERVICE_FILE}，请先部署 E-Doh！${PLAIN}"
                else
                    systemctl restart easy-doh 2>/dev/null || true
                    wait_dns_port "127.0.0.1" || sleep 1
                    if systemctl is-active --quiet easy-doh && verify_dns_server "127.0.0.1"; then
                        local new_pid=""
                        new_pid=$(systemctl show easy-doh -p MainPID --value 2>/dev/null || true)
                        echo -e "${GREEN}  [OK] 重启成功！新实例 PID: ${new_pid:-未知}，解析冒烟通过，日志视图已刷新。${PLAIN}"
                    else
                        echo -e "${RED}  [Error] 重启后 easy-doh 状态或本地 127.0.0.1:53 冒烟异常，请按 [2] 查看历史日志排查！${PLAIN}"
                    fi
                fi
                sleep 1.2
                ;;
            *)
                echo -e "\n${RED}[Warn] 无效选项 '${l_opt}'，请输入 0-4 或 R！${PLAIN}"
                sleep 1
                ;;
        esac
    done
}

toggle_resolv_lock() {
    if [ -L /etc/resolv.conf ]; then
        echo -e "\n${YELLOW}[Info] 当前 /etc/resolv.conf 为符号链接 (原生 DoT 模式)，不支持 chattr 加锁。${PLAIN}"
        return 0
    fi
    if lsattr /etc/resolv.conf 2>/dev/null | awk '{print $1}' | grep -q 'i'; then
        if chattr -i /etc/resolv.conf 2>/dev/null; then
            echo -e "\n${YELLOW}[OK] 已解锁 /etc/resolv.conf，现在可手动编辑该文件。${PLAIN}"
        else
            echo -e "\n${RED}[Warn] 解锁 /etc/resolv.conf 失败，当前文件系统或容器可能不支持 chattr。${PLAIN}"
        fi
    else
        if chattr +i /etc/resolv.conf 2>/dev/null; then
            echo -e "\n${GREEN}[OK] 已开启 /etc/resolv.conf 防篡改锁定 (+i)！${PLAIN}"
        else
            echo -e "\n${YELLOW}[Warn] 当前文件系统或容器环境不支持 chattr +i 锁定，请留意系统服务覆写风险。${PLAIN}"
        fi
    fi
}

update_self_and_core() {
    while true; do
        refresh_core_ver_cache 0
        local cur_bin="未安装" core_hint=""
        [ -x "$BIN_PATH" ] && cur_bin=$(get_dnsproxy_version || echo "未知")
        if [ -n "$CACHED_CORE_LATEST" ]; then
            if [ "$cur_bin" = "未安装" ] || [ "$cur_bin" = "未知" ]; then
                core_hint=" ${GRAY}(最新: ${CACHED_CORE_LATEST})${PLAIN}"
            elif version_gt "$CACHED_CORE_LATEST" "$cur_bin"; then
                core_hint=" ${YELLOW}(可更新 -> ${CACHED_CORE_LATEST})${PLAIN}"
            else
                core_hint=" ${GRAY}(已是最新)${PLAIN}"
            fi
        fi

        clear
        echo -e "${DIV_BOLD}"
        echo -e " ${CYAN}在线无损更新 / Lossless Update (Script + dnsproxy Core)${PLAIN}"
        echo -e "${DIV_BOLD}"
        echo -e "  当前脚本 : ${CYAN}v${VERSION}${PLAIN} (${GH_REPO})  |  当前内核 : ${CYAN}${cur_bin}${PLAIN}${core_hint}"
        echo -e "${DIV_THIN}"
        echo -e "  ${GREEN}[1]${PLAIN} 仅更新管理脚本 (${GH_REPO}) [GitHub 主源 + CDN 回退]"
        echo -e "  ${GREEN}[2]${PLAIN} 仅检查并更新 AdGuard dnsproxy 内核二进制 (失败自动回滚)"
        echo -e "  ${GREEN}[3]${PLAIN} 同时更新管理脚本 + dnsproxy 内核"
        echo -e "  ${GREEN}[0]${PLAIN} 返回主菜单 (Back)"
        echo -e "${DIV_BOLD}"
        local u_opt
        safe_read "请选择更新项 / Select option [0-3]: " u_opt || return 0
        u_opt=$(echo "$u_opt" | tr -d '[:space:]')
        [ -z "$u_opt" ] && continue

        case "$u_opt" in
            0) return 0 ;;
            1|2|3)
                echo ""
                if [[ "$u_opt" = "2" || "$u_opt" = "3" ]]; then
                    local old_bin_ver="" new_bin_ver="" was_active=0
                    [ -x "$BIN_PATH" ] && old_bin_ver=$(get_dnsproxy_version || true)
                    systemctl is-active --quiet easy-doh && was_active=1
                    if install_binary 1; then
                        new_bin_ver=$(get_dnsproxy_version || true)
                        if [ "$old_bin_ver" != "$new_bin_ver" ] && [ "$was_active" -eq 1 ]; then
                            systemctl restart easy-doh
                            wait_dns_port "127.0.0.1" || sleep 1
                            if systemctl is-active --quiet easy-doh && verify_dns_server "127.0.0.1"; then
                                rm -f "${BIN_PATH}.prev"
                                invalidate_core_ver_cache
                                refresh_core_ver_cache 1
                                echo -e "${GREEN}  -> 新内核 (${new_bin_ver}) 热重启并冒烟验证通过！${PLAIN}"
                            else
                                echo -e "${RED}  -> [异常回滚] 新内核 (${new_bin_ver}) 与当前配置不兼容，自动回退旧版本 (${old_bin_ver})...${PLAIN}"
                                if [ -x "${BIN_PATH}.prev" ]; then
                                    mv -f "${BIN_PATH}.prev" "$BIN_PATH"
                                    systemctl restart easy-doh 2>/dev/null || true
                                    wait_dns_port "127.0.0.1" || sleep 1
                                    echo -e "${GREEN}  -> 已自动回滚至 ${old_bin_ver} 并恢复服务！${PLAIN}"
                                fi
                            fi
                        else
                            rm -f "${BIN_PATH}.prev"
                        fi
                    fi
                fi

                if [[ "$u_opt" = "1" || "$u_opt" = "3" ]]; then
                    echo -e "${CYAN}  -> 正在从远程仓库 (${GH_REPO}) 拉取最新 doh.sh ...${PLAIN}"
                    if fetch_remote_script "${SCRIPT_PATH}.new"; then
                        local remote_ver force_ov="y"
                        remote_ver=$(grep -m1 '^VERSION=' "${SCRIPT_PATH}.new" | cut -d'"' -f2)
                        if [ -n "$remote_ver" ] && ! version_gt "$remote_ver" "$VERSION"; then
                            echo -e "${YELLOW}  -> 远端版本 (v${remote_ver}) 不高于当前版本 (v${VERSION})，可能是 CDN 缓存未刷新或已是最新。${PLAIN}"
                            safe_read "  -> 是否仍要覆盖安装？[y/N]: " force_ov || force_ov="n"
                            if [[ ! "$force_ov" =~ ^[Yy]$ ]]; then
                                rm -f "${SCRIPT_PATH}.new"
                                echo -e "${GRAY}  -> 已保留当前脚本版本 (v${VERSION})。${PLAIN}"
                                pause_submenu
                                continue
                            fi
                        fi
                        mv -f "${SCRIPT_PATH}.new" "$SCRIPT_PATH"
                        chmod +x "$SCRIPT_PATH"
                        echo -e "${GREEN}  -> 脚本已更新 (v${VERSION} -> v${remote_ver:-latest})！按回车重载新面板...${PLAIN}"
                        safe_read "" _reload_dummy || true
                        if [ -r /dev/tty ]; then
                            exec bash "$SCRIPT_PATH" </dev/tty
                        else
                            exec bash "$SCRIPT_PATH"
                        fi
                    else
                        rm -f "${SCRIPT_PATH}.new"
                        echo -e "${RED}[Warn] 远程拉取失败或语法校验未通过（请确认仓库 ${GH_REPO} 已设为 Public）。${PLAIN}"
                    fi
                fi
                pause_submenu
                ;;
            *)
                echo -e "\n${RED}[Warn] 无效选项 '${u_opt}'，请输入 0-3 之间的数字！${PLAIN}"
                sleep 1
                ;;
        esac
    done
}

restore_backup_wizard() {
    local baks=() f idx=0 pick chosen confirm_r
    while IFS= read -r f; do
        [ -n "$f" ] && baks+=("$f")
    done < <(ls -1t "${BACKUP_DIR}"/dns_bak_*.tar.gz 2>/dev/null)

    if [ ${#baks[@]} -eq 0 ]; then
        echo -e "\n${YELLOW}[Info] 当前没有可恢复的历史备份归档。${PLAIN}"
        return 0
    fi

    echo -e "\n${DIV_BOLD}"
    echo -e " ${CYAN}可用历史配置备份归档 (${BACKUP_DIR})${PLAIN}"
    echo -e "${DIV_THIN}"
    for f in "${baks[@]}"; do
        idx=$((idx + 1))
        echo -e "  ${GREEN}[${idx}]${PLAIN} $(basename "$f")"
    done
    echo -e "  ${GREEN}[0]${PLAIN} 取消返回"
    echo -e "${DIV_BOLD}"
    safe_read "请选择要恢复的备份编号 [0-${idx}]: " pick || return 0
    pick=$(echo "$pick" | tr -d '[:space:]')
    if ! [[ "$pick" =~ ^[0-9]+$ ]] || [ "$pick" -lt 1 ] || [ "$pick" -gt "$idx" ]; then
        echo -e "  ${GRAY}已取消恢复。${PLAIN}"
        return 0
    fi

    chosen="${baks[$((pick - 1))]}"
    safe_read "  确认从 $(basename "$chosen") 恢复配置文件吗？[y/N]: " confirm_r || return 0
    [[ ! "$confirm_r" =~ ^[Yy]$ ]] && return 0

    chattr -i /etc/resolv.conf 2>/dev/null || true
    if tar --unlink-first -xzf "$chosen" -C / 2>/dev/null || tar -xzf "$chosen" -C / 2>/dev/null; then
        if [ -f "$CONF_FILE" ] && grep -qE '^[[:space:]]*nameserver[[:space:]]+127\.0\.0\.1([[:space:]]|$)' /etc/resolv.conf 2>/dev/null; then
            rm -f /etc/systemd/resolved.conf.d/99-native-dot.conf
            if check_and_free_port_53; then
                systemctl enable easy-doh >/dev/null 2>&1 || true
                systemctl restart easy-doh 2>/dev/null || true
                wait_dns_port "127.0.0.1" || sleep 1
                if systemctl is-active --quiet easy-doh && [ ! -L /etc/resolv.conf ]; then
                    chattr +i /etc/resolv.conf 2>/dev/null || true
                fi
            fi
        else
            systemctl stop easy-doh 2>/dev/null || true
            systemctl disable easy-doh 2>/dev/null || true
            rm -f /etc/systemd/resolved.conf.d/99-easy-doh.conf
            if { [ -L /etc/resolv.conf ] && readlink /etc/resolv.conf 2>/dev/null | grep -q 'systemd/resolve'; } \
                || grep -qE '^[[:space:]]*nameserver[[:space:]]+127\.0\.0\.53([[:space:]]|$)' /etc/resolv.conf 2>/dev/null; then
                systemctl restart systemd-resolved 2>/dev/null || true
                wait_dns_port "127.0.0.53" || sleep 1
            fi
        fi
        systemctl is-active --quiet docker && systemctl restart docker 2>/dev/null || true
        ensure_safe_resolv_fallback
        invalidate_ip_cache
        echo -e "${GREEN}  [OK] 已成功从 $(basename "$chosen") 恢复配置并校验 DNS 可用性！${PLAIN}"
    else
        echo -e "${RED}  [Error] 解压备份文件失败！${PLAIN}"
    fi
}

purge_core() {
    local remove_self="${1:-0}" aip

    echo -e "\n${CYAN}[1/4] 停止并移除加密 DNS 守护进程、换 IP 路由服务与内核参数...${PLAIN}"
    systemctl stop easy-doh 2>/dev/null || true
    systemctl disable easy-doh 2>/dev/null || true
    systemctl stop edoh-isp-route 2>/dev/null || true
    systemctl disable edoh-isp-route 2>/dev/null || true
    systemctl stop doh-proxy 2>/dev/null || true
    systemctl disable doh-proxy 2>/dev/null || true
    for aip in "${ISP_API_IPS[@]}"; do
        ip route del "${aip}/32" 2>/dev/null || true
    done
    rm -f "$SERVICE_FILE" "$ROUTE_SERVICE" "$SYSCTL_FILE" /etc/systemd/system/doh-proxy.service /etc/default/doh-proxy
    rm -f /etc/systemd/resolved.conf.d/99-easy-doh.conf \
          /etc/systemd/resolved.conf.d/99-native-dot.conf \
          /etc/systemd/resolved.conf.d/nodnsstub.conf
    systemctl daemon-reload

    echo -e "${CYAN}[2/4] 恢复初始 /etc/resolv.conf 并解除防篡改锁...${PLAIN}"
    chattr -i /etc/resolv.conf 2>/dev/null || true
    if [ -f "${WORK_DIR}/resolv.symlink" ]; then
        local sym_target
        sym_target=$(head -n1 "${WORK_DIR}/resolv.symlink")
        rm -f /etc/resolv.conf
        ln -sf "$sym_target" /etc/resolv.conf
    elif [ -f "${WORK_DIR}/resolv.conf.orig" ]; then
        rm -f /etc/resolv.conf
        cp -f "${WORK_DIR}/resolv.conf.orig" /etc/resolv.conf
    elif [ -f /etc/resolv.conf.doh.bak ]; then
        mv -f /etc/resolv.conf.doh.bak /etc/resolv.conf
    elif systemctl list-unit-files 2>/dev/null | grep -q "systemd-resolved"; then
        rm -f /etc/resolv.conf
        ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
    fi
    if systemctl is-enabled --quiet systemd-resolved 2>/dev/null \
        || { [ -L /etc/resolv.conf ] && readlink /etc/resolv.conf 2>/dev/null | grep -q 'systemd/resolve'; }; then
        systemctl restart systemd-resolved 2>/dev/null || true
        wait_dns_port "127.0.0.53" || sleep 1
    fi
    ensure_safe_resolv_fallback

    echo -e "${CYAN}[3/4] 清理 Docker 网桥注入规则与防火墙策略...${PLAIN}"
    revert_docker_dns 0

    echo -e "${CYAN}[4/4] 彻底清空所有备份归档、缓存状态与二进制内核...${PLAIN}"
    rm -rf "$WORK_DIR" /tmp/doh_bench.* /tmp/doh_bench_* /tmp/edoh_dl.*
    rm -f "$BIN_PATH" "${BIN_PATH}.new" "${BIN_PATH}.prev" /etc/resolv.conf.doh.bak
    invalidate_ip_cache

    if [ "$remove_self" -eq 1 ]; then
        rm -f "$SCRIPT_PATH" "${SCRIPT_PATH}.new" "${SCRIPT_PATH}.tmp"
        echo -e "\n${GREEN}[OK] 已完成 100% 零残留彻底卸载（含备份、路由、内核与 doh 命令）！${PLAIN}\n"
        exit 0
    else
        echo -e "\n${GREEN}[OK] 服务、内核、路由与全部历史备份已清空！(仅保留 doh 命令)${PLAIN}"
    fi
}

uninstall_all() {
    while true; do
        clear
        echo -e "${DIV_BOLD}"
        echo -e " ${CYAN}备份恢复与彻底卸载 / Backup Restore & Zero-Trace Purge${PLAIN}"
        echo -e "${DIV_BOLD}"
        echo -e "  ${GREEN}[1]${PLAIN} 从历史备份归档恢复配置 (dns_bak_*.tar.gz)"
        echo -e "  ${YELLOW}[2]${PLAIN} 卸载服务 + 还原 DNS + ${RED}清空所有备份/路由/内核${PLAIN} (保留 doh 命令)"
        echo -e "  ${RED}[3]${PLAIN} 100% 零残留彻底抹除 (${RED}连同 /usr/local/bin/doh 一起自毁删除${PLAIN})"
        echo -e "  ${GREEN}[0]${PLAIN} 返回主菜单 (Back)"
        echo -e "${DIV_THIN}"
        echo -e "  ${GRAY}注: 若已启用 Docker 网桥 DNS 保护，卸载选项 [2]/[3] 会自动重启 Docker。${PLAIN}"
        echo -e "${DIV_BOLD}"
        local u_mode confirm_yn
        safe_read "请选择操作编号 / Select option [0-3]: " u_mode || return 0
        u_mode=$(echo "$u_mode" | tr -d '[:space:]')
        [ -z "$u_mode" ] && continue

        case "$u_mode" in
            0) return 0 ;;
            1) restore_backup_wizard; pause_submenu ;;
            2)
                safe_read "  确认卸载服务并清空所有备份与路由吗？[y/N]: " confirm_yn || confirm_yn="n"
                if [[ "$confirm_yn" =~ ^[Yy]$ ]]; then
                    purge_core 0
                    pause_submenu
                else
                    echo -e "  ${GRAY}已取消执行。${PLAIN}"
                    sleep 1
                fi
                ;;
            3)
                safe_read "  确认 100% 零残留彻底抹除 (含删除 doh 脚本本身) 吗？[y/N]: " confirm_yn || confirm_yn="n"
                if [[ "$confirm_yn" =~ ^[Yy]$ ]]; then
                    purge_core 1
                else
                    echo -e "  ${GRAY}已取消执行。${PLAIN}"
                    sleep 1
                fi
                ;;
            *)
                echo -e "\n${RED}[Warn] 无效选项 '${u_mode}'，请输入 0-3 之间的数字！${PLAIN}"
                sleep 1
                ;;
        esac
    done
}

# 主面板「生效节点 ActiveDNS」自适应 76 列对齐渲染 (0ms 本地读取，永不溢出)
print_active_dns_panel() {
    local eng_mode="$1"
    local prefix="  生效节点 ActiveDNS : "
    local indent="                       "
    local max_w=51

    if [ "$eng_mode" = "doh" ] && [ -f "$CONF_FILE" ]; then
        local items=() u boot_list=() b first_boot="" boot_cnt=0 line="" item candidate suffix="" boot_label="" first=1
        while IFS= read -r u; do
            [ -n "$u" ] && items+=("$(short_dns_host "$u")")
        done < <(get_yaml_list "upstream" "$CONF_FILE")
        while IFS= read -r b; do
            [ -n "$b" ] && boot_list+=("$(short_dns_host "$b")")
        done < <(get_yaml_list "bootstrap" "$CONF_FILE")
        boot_cnt=${#boot_list[@]}
        [ "$boot_cnt" -gt 0 ] && first_boot="${boot_list[0]}"

        if [ ${#items[@]} -eq 0 ]; then
            echo -e "${prefix}${GRAY}N/A${PLAIN}"
            return 0
        fi

        for item in "${items[@]}"; do
            if [ -z "$line" ]; then
                line="$item"
            else
                candidate="${line}, ${item}"
                if [ "${#candidate}" -le "$max_w" ]; then
                    line="$candidate"
                else
                    if [ "$first" -eq 1 ]; then
                        echo -e "${prefix}${GREEN}${line}${PLAIN}"
                        first=0
                    else
                        echo -e "${indent}${GREEN}${line}${PLAIN}"
                    fi
                    line="$item"
                fi
            fi
        done

        if [ "$boot_cnt" -gt 1 ]; then
            suffix=" (Boot: ${first_boot} +$((boot_cnt - 1)))"
            boot_label="Bootstrap: ${first_boot} +$((boot_cnt - 1))"
        elif [ "$boot_cnt" -eq 1 ]; then
            suffix=" (Boot: ${first_boot})"
            boot_label="Bootstrap: ${first_boot}"
        fi
        if [ $((${#line} + ${#suffix})) -le "$max_w" ]; then
            if [ "$first" -eq 1 ]; then
                echo -e "${prefix}${GREEN}${line}${PLAIN}${GRAY}${suffix}${PLAIN}"
            else
                echo -e "${indent}${GREEN}${line}${PLAIN}${GRAY}${suffix}${PLAIN}"
            fi
        else
            if [ "$first" -eq 1 ]; then
                echo -e "${prefix}${GREEN}${line}${PLAIN}"
            else
                echo -e "${indent}${GREEN}${line}${PLAIN}"
            fi
            [ -n "$boot_label" ] && echo -e "${indent}${GRAY}${boot_label}${PLAIN}"
        fi
    elif [ "$eng_mode" = "dot" ]; then
        local dot_ips
        dot_ips=$(awk -F= '/^DNS=/{print $2}' /etc/systemd/resolved.conf.d/99-native-dot.conf 2>/dev/null \
            | tr ' ' '\n' | sed 's/#.*//' | awk 'NF' | paste -sd ", " -)
        echo -e "${prefix}${GREEN}${dot_ips:-N/A}${PLAIN} ${GRAY}(TLS 853)${PLAIN}"
    else
        local sys_ns
        sys_ns=$(awk '/^[[:space:]]*nameserver[[:space:]]+/{print $2}' /etc/resolv.conf 2>/dev/null | paste -sd ", " -)
        if [ -n "$sys_ns" ]; then
            echo -e "${prefix}${YELLOW}${sys_ns}${PLAIN} ${GRAY}(系统明文53)${PLAIN}"
        else
            echo -e "${prefix}${RED}无可用 DNS${PLAIN}"
        fi
    fi
}

# 76 列双栏对称紧凑看板
render_menu() {
    refresh_ip_cache 0
    refresh_core_ver_cache 0

    local ip_str=""
    if [ "$CACHED_PUB_V4" = "获取超时" ]; then
        ip_str="${RED}获取超时${PLAIN}${CACHED_LOCAL_V4:+ (网卡: $CACHED_LOCAL_V4)}"
    elif [ -n "$CACHED_LOCAL_V4" ] && [ "$CACHED_LOCAL_V4" != "$CACHED_PUB_V4" ]; then
        ip_str="${GREEN}${CACHED_PUB_V4}${PLAIN} ${GRAY}(NAT: ${CACHED_LOCAL_V4})${PLAIN}"
    else
        ip_str="${GREEN}${CACHED_PUB_V4}${PLAIN} ${GRAY}(Direct 直连)${PLAIN}"
    fi

    local cur_bin="" core_str=""
    cur_bin=$(get_dnsproxy_version || true)
    if [ -z "$cur_bin" ]; then
        if [ -n "$CACHED_CORE_LATEST" ]; then
            core_str="${GRAY}未安装${PLAIN} ${GRAY}(最新: ${CACHED_CORE_LATEST})${PLAIN}"
        else
            core_str="${GRAY}未安装${PLAIN}"
        fi
    else
        if [ -n "$CACHED_CORE_LATEST" ] && version_gt "$CACHED_CORE_LATEST" "$cur_bin"; then
            core_str="${GREEN}${cur_bin}${PLAIN} -> ${YELLOW}可更新 ${CACHED_CORE_LATEST} (按10更新)${PLAIN}"
        elif [ -n "$CACHED_CORE_LATEST" ]; then
            core_str="${GREEN}${cur_bin}${PLAIN} ${GRAY}(已是最新)${PLAIN}"
        else
            core_str="${GREEN}${cur_bin}${PLAIN} ${GRAY}(最新: 检测超时，按R重试)${PLAIN}"
        fi
    fi

    local eng_str="${RED}Stopped (未运行)${PLAIN}"
    local listen_str="N/A"
    local eng_mode
    eng_mode=$(detect_engine_mode)
    if [ "$eng_mode" = "doh" ]; then
        eng_str="${GREEN}Active (dnsproxy ${cur_bin})${PLAIN}"
        local conf_ver=""
        conf_ver=$(get_config_version || true)
        if [ -z "$conf_ver" ] || version_gt "$VERSION" "$conf_ver"; then
            eng_str="${eng_str} ${YELLOW}[配置旧:v${conf_ver:-?}]${PLAIN}"
        fi
        local addrs
        addrs=$(get_yaml_list "listen-addrs" "$CONF_FILE" | paste -sd "," -)
        listen_str="${addrs:-127.0.0.1}:53 (TCP+UDP)"
    elif [ "$eng_mode" = "dot" ]; then
        eng_str="${GREEN}Active (Native DoT 853)${PLAIN}"
        listen_str="127.0.0.53:53 (TCP+UDP)"
    fi

    local up_str="None (未部署)"
    [ -f "$STATE_FILE" ] && up_str=$(head -n1 "$STATE_FILE")
    [ "${#up_str}" -gt 52 ] && up_str="${up_str:0:49}..."

    local b_lock="${YELLOW}未锁${PLAIN}"
    if [ -L /etc/resolv.conf ]; then
        b_lock="${GRAY}软链${PLAIN}"
    elif lsattr /etc/resolv.conf 2>/dev/null | awk '{print $1}' | grep -q 'i'; then
        b_lock="${GREEN}已锁+i${PLAIN}"
    fi

    local b_dk="${GRAY}未装${PLAIN}"
    if command -v docker >/dev/null 2>&1; then
        local dip
        dip=$(get_docker_ip)
        dip="${dip:-172.17.0.1}"
        if grep -Fq "\"${dip}\"" "$DOCKER_DAEMON" 2>/dev/null; then
            if [ "$eng_mode" = "doh" ]; then
                b_dk="${GREEN}已保护${PLAIN}"
            else
                b_dk="${RED}冲突!${PLAIN}"
            fi
        else
            if [ "$eng_mode" = "doh" ]; then
                b_dk="${YELLOW}待修复${PLAIN}"
            else
                b_dk="${GRAY}默认${PLAIN}"
            fi
        fi
    fi

    local b_rt="${GRAY}未启用${PLAIN}"
    local rt_line
    rt_line=$(ip -4 route show 100.100.101.101/32 2>/dev/null | head -n1)
    if echo "$rt_line" | grep -qiE 'dev (tun|tap|wg|utun|clash|mihomo|sing|sb-|xray|v2ray|nekoray)'; then
        b_rt="${RED}误入隧道${PLAIN}"
    elif echo "$rt_line" | grep -qE '(via |dev )'; then
        b_rt="${GREEN}已挂载${PLAIN}"
    fi

    local bak_cnt=0
    [ -d "$BACKUP_DIR" ] && bak_cnt=$(ls -1 "${BACKUP_DIR}"/dns_bak_*.tar.gz 2>/dev/null | wc -l | tr -d '[:space:]')

    clear
    echo -e "${DIV_BOLD}"
    echo -e "  ${CYAN}E-Doh Manager v${VERSION}${PLAIN}  |  本地加密 DNS 与网络路由看板  (快捷命令: ${GREEN}doh${PLAIN})"
    echo -e "${DIV_BOLD}"
    echo -e "  公网地址 Public IP : ${ip_str} | ${CACHED_V6_STATE}"
    echo -e "  运行引擎 Engine    : ${eng_str}  [备份: ${bak_cnt}/3]"
    echo -e "  内核版本 Core Ver  : ${core_str}"
    echo -e "  监听端点 Listen    : ${listen_str}"
    echo -e "  上游策略 Upstream  : ${CYAN}${up_str}${PLAIN}"
    print_active_dns_panel "$eng_mode"
    echo -e "  系统防护 Guards    : DNS锁[${b_lock}] | Docker[${b_dk}] | 换IP路由[${b_rt}]"
    echo -e "${DIV_THIN}"
    echo -e "  ${GREEN}[1]${PLAIN} 安装/切换地区 DoH 策略          ${GREEN}[7]${PLAIN}  全盘扫描 53 端口泄漏"
    echo -e "  ${GREEN}[2]${PLAIN} 自定义 DoH/DoT/DoQ 上游         ${GREEN}[8]${PLAIN}  查看服务状态与运行日志"
    echo -e "  ${GREEN}[3]${PLAIN} TW 动态换 IP 与内网路由         ${GREEN}[9]${PLAIN}  切换 DNS 防篡改锁 (+i)"
    echo -e "  ${GREEN}[4]${PLAIN} 修复 Docker 容器 DNS 泄漏       ${GREEN}[10]${PLAIN} 在线无损更新脚本与内核"
    echo -e "  ${GREEN}[5]${PLAIN} 实测本地 DNS 双栈解析           ${GREEN}[11]${PLAIN} 备份恢复与彻底卸载"
    echo -e "  ${GREEN}[6]${PLAIN} 全球 12 节点 DoH 并发测速       ${GREEN}[R]${PLAIN}  刷新公网 IP 与内核版本"
    echo -e "${DIV_THIN}"
    echo -e "  ${GREEN}[0]${PLAIN} 退出管理面板 (Exit)"
    echo -e "${DIV_BOLD}"
}

case "${1:-}" in
    --auto)
        ensure_script_installed >/dev/null 2>&1 || true
        region_arg="global"
        auto_restart_dk=0
        shift
        for arg in "$@"; do
            case "$arg" in
                --restart-docker) auto_restart_dk=1 ;;
                global|tw|tw_opt|tw_pure|apac|apac_opt|eu|eu_opt|na|na_opt|cn|cn_opt) region_arg="$arg" ;;
                *)
                    echo -e "${RED}[Error] 未知参数: ${arg}${PLAIN}"
                    show_help
                    exit 1
                    ;;
            esac
        done
        run_deploy_core "$region_arg" "" "" 1 "$auto_restart_dk"
        exit $?
        ;;
    --native-dot)
        enable_native_dot 0
        exit $?
        ;;
    --reload)
        upgrade_active_config 1
        exit $?
        ;;
    --route-isp)
        enable_isp_route && test_isp_api_port
        exit $?
        ;;
    --changeip)
        trigger_isp_changeip
        exit $?
        ;;
    --purge)
        purge_core 1
        ;;
    --test)
        test_all_dns
        exit 0
        ;;
    --audit)
        audit_leaks
        exit 0
        ;;
    "")
        ;;
    *)
        echo -e "${RED}[Error] 未知参数: ${1}${PLAIN}"
        show_help
        exit 1
        ;;
esac

bootstrap_self "$@"
[ -t 0 ] && read -t 0.1 -n 10000 _discard 2>/dev/null || true
prompt_config_upgrade_if_needed

while true; do
    render_menu
    safe_read "请输入选项编号 / Select option [0-11, R]: " choice || exit 0
    choice=$(echo "$choice" | tr -d '[:space:]')
    [ -z "$choice" ] && continue

    case "$choice" in
        1) deploy_doh_wizard ;;
        2) custom_doh_wizard ;;
        3) manage_isp_changeip ;;
        4) echo ""; fix_docker_dns 0 0; pause_return ;;
        5) test_all_dns; pause_return ;;
        6) benchmark_global_upstreams; pause_return ;;
        7) audit_leaks; pause_return ;;
        8) show_live_logs ;;
        9) toggle_resolv_lock; pause_return ;;
        10) update_self_and_core ;;
        11) uninstall_all ;;
        r|R)
            echo -ne "\n${CYAN}  -> 正在重新探测公网 IPv4 与最新内核版本 ...${PLAIN}"
            refresh_ip_cache 1
            refresh_core_ver_cache 1
            echo -e " ${GREEN}${CACHED_PUB_V4}${PLAIN} | 内核最新: ${CYAN}${CACHED_CORE_LATEST:-超时}${PLAIN}"
            sleep 0.6
            ;;
        0) echo ""; exit 0 ;;
        *)
            echo -e "\n${RED}[Warn] 无效选项 '${choice}'，请输入 0-11 或 R！${PLAIN}"
            sleep 1
            ;;
    esac
done
