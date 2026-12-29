#!/bin/bash

# =========================
# sing-box 纯 IPv6 安装脚本
# 仅保留: hysteria2 | vless-reality
# 基于 eooce/Sing-box 修改
# =========================

export LANG=en_US.UTF-8
re="\033[0m"
red="\033[1;91m"
green="\e[1;32m"
yellow="\e[1;33m"
purple="\e[1;35m"
skyblue="\e[1;36m"
red() { echo -e "\e[1;91m$1\033[0m"; }
green() { echo -e "\e[1;32m$1\033[0m"; }
yellow() { echo -e "\e[1;33m$1\033[0m"; }
purple() { echo -e "\e[1;35m$1\033[0m"; }
skyblue() { echo -e "\e[1;36m$1\033[0m"; }
reading() { read -p "$(red "$1")" "$2"; }

server_name="sing-box"
work_dir="/etc/sing-box"
conf_dir="${work_dir}/conf"
client_dir="${work_dir}/url.txt"
export vless_port=${PORT:-$(shuf -i 10000-60000 -n 1)}
export nginx_port=$((vless_port + 1))

[[ $EUID -ne 0 ]] && red "请在root用户下运行脚本，可输入 sudo -i 回车切换到root用户" && exit 1

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

check_service() {
    local service_name=$1
    local service_file=$2

    [[ ! -f "${service_file}" ]] && { red "not installed"; return 2; }

    if command_exists rc-service; then
        rc-service "${service_name}" status | grep -q "started" && green "running" || yellow "not running"
    else
        systemctl is-active "${service_name}" 2>/dev/null | grep -q "^active$" && green "running" || yellow "not running"
    fi
    return $?
}

check_singbox() {
    check_service "sing-box" "${work_dir}/${server_name}"
}

check_nginx() {
    command_exists nginx || { red "not installed"; return 2; }
    check_service "nginx" "$(command -v nginx)"
}

manage_packages() {
    if [ $# -lt 2 ]; then
        red "Unspecified package name or action"
        return 1
    fi

    local action=$1
    shift

    if [ "$action" == "install" ] && [ ! -d "$work_dir" ]; then
        yellow "正在更新系统软件包...\n"
        if command_exists apt; then
            DEBIAN_FRONTEND=noninteractive apt update -y && DEBIAN_FRONTEND=noninteractive apt upgrade -y
        elif command_exists dnf; then
            dnf update -y
        elif command_exists yum; then
            yum update -y
        elif command_exists apk; then
            apk update && apk upgrade
        fi
        green "finished updated system\n"
    fi

    local package
    for package in "$@"; do
        if [ "$action" == "install" ]; then
            if command_exists "$package"; then
                green "${package} already installed"
                continue
            fi
            yellow "正在安装 ${package}..."
            if command_exists apt; then
                DEBIAN_FRONTEND=noninteractive apt install -y "$package"
            elif command_exists dnf; then
                dnf install -y "$package"
            elif command_exists yum; then
                yum install -y "$package"
            elif command_exists apk; then
                apk add "$package"
            fi
        elif [ "$action" == "uninstall" ]; then
            if ! command_exists "$package"; then
                continue
            fi
            yellow "正在卸载 ${package}..."
            if command_exists apt; then
                apt remove -y "$package" && apt autoremove -y
            elif command_exists dnf; then
                dnf remove -y "$package" && dnf autoremove -y
            elif command_exists yum; then
                yum remove -y "$package" && yum autoremove -y
            elif command_exists apk; then
                apk del "$package"
            fi
        fi
    done
    return 0
}

# 仅获取 IPv6 公网地址，返回带方括号的格式 [xxxx::xxxx]
get_realip() {
    local v6
    v6=$(curl -6 -sm 3 https://api64.ipify.org 2>/dev/null | tr -d ' \r\n')
    [ -z "$v6" ] && v6=$(curl -6 -sm 3 https://ip.sb 2>/dev/null | tr -d ' \r\n')
    if printf '%s' "$v6" | grep -Eq '^[0-9a-fA-F:]+$' && [[ "$v6" == *:* ]]; then
        echo "[$v6]"
        return 0
    fi
    red "未检测到可用的 IPv6 地址，本脚本仅支持 IPv6 环境" >&2
    return 1
}

get_isp() {
    local isp
    isp=$(curl -6 -sm 3 -H "User-Agent: Mozilla/5.0" "https://api.ip.sb/geoip" 2>/dev/null | tr -d '\n' | \
        awk -F\" '{c="";i="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="isp")i=$(x+2)};if(c&&i)print c"-"i}' | sed 's/ /_/g')
    [ -z "$isp" ] && isp=$(curl -6 -sm 3 "https://ipapi.co/json" 2>/dev/null | tr -d '\n' | \
        awk -F\" '{c="";o="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="org")o=$(x+2)};if(c&&o)print c"-"o}' | sed 's/ /_/g')
    [ -z "$isp" ] && isp="IPv6-Node"
    echo "$isp"
}

# 防火墙：仅配置 IPv6 入站放行
allow_port() {
    local has_ufw=0 has_ip6tables=0 has_firewalld=0
    command_exists ufw && has_ufw=1
    command_exists ip6tables && has_ip6tables=1
    command_exists firewall-cmd && systemctl is-active firewalld >/dev/null 2>&1 && has_firewalld=1

    [ "$has_ufw" -eq 1 ] && ufw --force default allow outgoing >/dev/null 2>&1
    [ "$has_firewalld" -eq 1 ] && firewall-cmd --permanent --zone=public --set-target=ACCEPT >/dev/null 2>&1
    [ "$has_ip6tables" -eq 1 ] && {
        ip6tables -C INPUT -i lo -j ACCEPT 2>/dev/null || ip6tables -I INPUT 1 -i lo -j ACCEPT
        ip6tables -C INPUT -p ipv6-icmp -j ACCEPT 2>/dev/null || ip6tables -I INPUT 2 -p ipv6-icmp -j ACCEPT
        ip6tables -P FORWARD DROP 2>/dev/null || true
        ip6tables -P OUTPUT ACCEPT 2>/dev/null || true
    }

    local rule port proto
    for rule in "$@"; do
        port=${rule%/*}
        proto=${rule#*/}
        [ "$has_ufw" -eq 1 ] && ufw allow in ${port}/${proto} >/dev/null 2>&1
        [ "$has_firewalld" -eq 1 ] && firewall-cmd --permanent --add-port=${port}/${proto} >/dev/null 2>&1
        [ "$has_ip6tables" -eq 1 ] && (ip6tables -C INPUT -p ${proto} --dport ${port} -j ACCEPT 2>/dev/null || ip6tables -I INPUT 3 -p ${proto} --dport ${port} -j ACCEPT)
    done

    [ "$has_firewalld" -eq 1 ] && firewall-cmd --reload >/dev/null 2>&1

    if command_exists rc-service 2>/dev/null; then
        [ "$has_ip6tables" -eq 1 ] && { mkdir -p /etc/iptables; ip6tables-save > /etc/iptables/rules.v6 2>/dev/null; }
    elif command_exists netfilter-persistent; then
        netfilter-persistent save >/dev/null 2>&1
    elif command_exists service; then
        service ip6tables save 2>/dev/null
    fi
}

install_singbox() {
    clear
    purple "正在安装 sing-box（纯 IPv6 · Hysteria2 + VLESS-Reality）..."
    local ARCH_RAW ARCH
    ARCH_RAW=$(uname -m)
    case "${ARCH_RAW}" in
        'x86_64' | 'amd64')  ARCH='amd64' ;;
        'x86' | 'i686' | 'i386') ARCH='386' ;;
        'aarch64' | 'arm64') ARCH='arm64' ;;
        'armv7l')  ARCH='armv7' ;;
        's390x')   ARCH='s390x' ;;
        *) red "不支持的架构: ${ARCH_RAW}"; exit 1 ;;
    esac

    mkdir -p "${conf_dir}"
    chmod 777 "${work_dir}"
    curl -6 -fsSL -o "${work_dir}/qrencode" "https://$ARCH.eooce.com/qrencode"
    curl -6 -fsSL -o "${work_dir}/sing-box" "https://$ARCH.eooce.com/sb"
    if [ ! -s "${work_dir}/sing-box" ]; then
        red "通过 IPv6 下载 sing-box 失败，请检查网络或 IPv6 DNS"
        exit 1
    fi
    chown root:root "${work_dir}" && chmod +x "${work_dir}/${server_name}" "${work_dir}/qrencode"

    local nginx_port=$((vless_port + 1))
    local hy2_port=$((vless_port + 2))
    local hop_min=$((hy2_port + 1000))
    local hop_max=$((hop_min + 500))
    local uuid=$(cat /proc/sys/kernel/random/uuid)
    local reality_out private_key public_key fingerprint
    reality_out=$("${work_dir}/sing-box" generate reality-keypair)
    private_key=$(echo "${reality_out}" | awk '/PrivateKey:/ {print $2}')
    public_key=$(echo "${reality_out}" | awk '/PublicKey:/ {print $2}')
    echo "$public_key" > "${work_dir}/reality_pub.key"

    allow_port ${vless_port}/tcp ${nginx_port}/tcp ${hy2_port}/udp ${hop_min}/udp ${hop_max}/udp > /dev/null 2>&1

    openssl ecparam -genkey -name prime256v1 -out "${work_dir}/private.key" >/dev/null 2>&1
    openssl req -new -x509 -days 3650 -key "${work_dir}/private.key" -out "${work_dir}/cert.pem" -subj "/CN=www.bing.com" >/dev/null 2>&1
    fingerprint=$(openssl x509 -noout -fingerprint -sha256 -in "${work_dir}/cert.pem" | cut -d'=' -f2 | sed 's/:/%3A/g')

    cat > "${conf_dir}/log.json" << EOF
{
  "log": {
    "disabled": false,
    "level": "error",
    "output": "${work_dir}/sb.log",
    "timestamp": true
  }
}
EOF

    cat > "${conf_dir}/dns.json" << EOF
{
  "dns": {
    "servers": [
      {
        "tag": "local",
        "type": "local"
      }
    ],
    "strategy": "ipv6_only"
  }
}
EOF

    cat > "${conf_dir}/inbounds.json" << EOF
{
  "inbounds": [
    {
      "type": "hysteria2",
      "tag": "hysteria2",
      "listen": "::",
      "listen_port": ${hy2_port},
      "users": [
        {
          "password": "${uuid}"
        }
      ],
      "ignore_client_bandwidth": false,
      "masquerade": "https://www.bing.com",
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "min_version": "1.3",
        "max_version": "1.3",
        "certificate_path": "${work_dir}/cert.pem",
        "key_path": "${work_dir}/private.key"
      }
    },
    {
      "type": "vless",
      "tag": "vless-reality",
      "listen": "::",
      "listen_port": ${vless_port},
      "users": [
        {
          "uuid": "${uuid}",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "www.iij.ad.jp",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "www.iij.ad.jp",
            "server_port": 443
          },
          "private_key": "${private_key}",
          "short_id": [""]
        }
      }
    }
  ]
}
EOF

    cat > "${conf_dir}/outbounds.json" << EOF
{
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF
    rm -f "${conf_dir}/endpoints.json" "${conf_dir}/route.json"
    echo "${hop_min}:${hop_max}" > "${work_dir}/hy2_hop.conf"
}

main_systemd_services() {
    rm -f /etc/systemd/system/argo.service
    cat > /etc/systemd/system/sing-box.service << EOF
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target

[Service]
User=root
WorkingDirectory=${work_dir}
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
ExecStart=${work_dir}/sing-box run -C ${conf_dir}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=10
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable sing-box
    systemctl restart sing-box
}

alpine_openrc_services() {
    rm -f /etc/init.d/argo
    cat > /etc/init.d/sing-box << 'EOF'
#!/sbin/openrc-run
description="sing-box service"
command="/etc/sing-box/sing-box"
command_args="run -C /etc/sing-box/conf"
command_background=true
pidfile="/var/run/sing-box.pid"
EOF
    chmod +x /etc/init.d/sing-box
    rc-update add sing-box default > /dev/null 2>&1
}

# Alpine hosts 调整（纯 IPv6 localhost）
change_hosts() {
    if [ -f /etc/hosts ]; then
        cp /etc/hosts /etc/hosts.bak.sb 2>/dev/null
        sed -i '/[[:space:]]localhost/d' /etc/hosts
        echo "::1         localhost" >> /etc/hosts
    fi
}

manage_service() {
    local service_name="$1"
    local action="$2"
    if [ -z "$service_name" ] || [ -z "$action" ]; then
        red "缺少服务名或操作参数\n"; return 1
    fi
    case "$action" in
        "start")
            if command_exists rc-service; then rc-service "$service_name" start
            else systemctl start "$service_name"; fi ;;
        "stop")
            if command_exists rc-service; then rc-service "$service_name" stop
            else systemctl stop "$service_name"; fi ;;
        "restart")
            if command_exists rc-service; then rc-service "$service_name" restart
            else systemctl restart "$service_name"; fi ;;
        *) red "无效的操作: $action"; return 1 ;;
    esac
}

start_singbox()   { manage_service "sing-box" "start"; }
stop_singbox()    { manage_service "sing-box" "stop"; }
restart_singbox() { manage_service "sing-box" "restart"; }
start_nginx()     { manage_service "nginx" "start"; }
restart_nginx()   { manage_service "nginx" "restart"; }

update_sub() {
    base64 -w0 "${client_dir}" > "${work_dir}/sub.txt" 2>/dev/null || base64 "${client_dir}" | tr -d '\n' > "${work_dir}/sub.txt"
    chmod 644 "${work_dir}/sub.txt"
}

get_sub_path() {
    if [ -f "${work_dir}/sub_path" ] && [ -n "$(cat "${work_dir}/sub_path" 2>/dev/null)" ]; then
        cat "${work_dir}/sub_path"
    else
        local sp
        sp=$(tr -dc A-Za-z0-9 < /dev/urandom | head -c 32)
        mkdir -p "${work_dir}"
        echo "${sp}" > "${work_dir}/sub_path"
        chmod 600 "${work_dir}/sub_path"
        echo "${sp}"
    fi
}

get_sub_port() {
    local port=""
    if [ -f /etc/nginx/conf.d/sing-box.conf ]; then
        port=$(sed -n 's/^[[:space:]]*listen \[::\]:\([0-9]\+\).*/\1/p' /etc/nginx/conf.d/sing-box.conf | head -1)
    fi
    if [ -z "$port" ] && [ -f "${conf_dir}/inbounds.json" ]; then
        local vl_port
        vl_port=$(jq -r '.inbounds[] | select(.type == "vless") | .listen_port' "${conf_dir}/inbounds.json" 2>/dev/null)
        [ -n "$vl_port" ] && port=$((vl_port + 1))
    fi
    echo "${port:-$nginx_port}"
}

print_sub_links() {
    local server_ip="$1" sub_port="$2"
    local sub_path sub_url
    sub_path=$(get_sub_path)
    sub_url="http://${server_ip}:${sub_port}/${sub_path}"
    green "\nV2rayN / Shadowrocket / Nekobox 订阅链接：\n${purple}${sub_url}${re}"
    [ -x "${work_dir}/qrencode" ] && "${work_dir}/qrencode" "${sub_url}"
    yellow "=========================================================================================="
    green "Sing-box 订阅链接：\n${purple}https://sublink.eooce.com/singbox?config=${sub_url}${re}"
    [ -x "${work_dir}/qrencode" ] && "${work_dir}/qrencode" "https://sublink.eooce.com/singbox?config=${sub_url}"
    yellow "==========================================================================================\n"
}

# 从配置文件重新生成节点链接和订阅
get_info() {
    yellow "\n正在获取 IPv6 地址和线路信息...\n"
    local server_ip isp uuid hy2_port hy2_sni vless_port vless_sni public_key fingerprint vless_url hy2_url
    server_ip=$(get_realip) || return 1
    isp=$(get_isp)

    uuid=$(jq -r '.inbounds[] | select(.type == "hysteria2") | .users[0].password' "${conf_dir}/inbounds.json")
    hy2_port=$(jq -r '.inbounds[] | select(.type == "hysteria2") | .listen_port' "${conf_dir}/inbounds.json")
    hy2_sni=$(jq -r '.inbounds[] | select(.type == "hysteria2") | .masquerade // "https://www.bing.com"' "${conf_dir}/inbounds.json" | sed -E 's#^https?://##; s#/.*$##')
    [ -z "$hy2_sni" ] && hy2_sni="www.bing.com"

    vless_port=$(jq -r '.inbounds[] | select(.type == "vless") | .listen_port' "${conf_dir}/inbounds.json")
    vless_sni=$(jq -r '.inbounds[] | select(.type == "vless") | .tls.server_name' "${conf_dir}/inbounds.json")
    public_key=$(cat "${work_dir}/reality_pub.key" 2>/dev/null)
    fingerprint=$(openssl x509 -noout -fingerprint -sha256 -in "${work_dir}/cert.pem" 2>/dev/null | cut -d'=' -f2 | sed 's/:/%3A/g')

    local mport_param=""
    if [ -s "${work_dir}/hy2_hop.conf" ]; then
        local hop_range min_port max_port
        hop_range=$(cat "${work_dir}/hy2_hop.conf")
        min_port=${hop_range%%:*}
        max_port=${hop_range##*:}
        mport_param="&mport=${hy2_port},${min_port}-${max_port}"
    fi
    hy2_url="hysteria2://${uuid}@${server_ip}:${hy2_port}?sni=${hy2_sni}&insecure=1&pinSHA256=${fingerprint}&alpn=h3&obfs=none${mport_param}#${isp}-Hy2"
    vless_url="vless://${uuid}@${server_ip}:${vless_port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${vless_sni}&fp=firefox&pbk=${public_key}&type=tcp&headerType=none#${isp}-VLESS"

    cat > "${client_dir}" << EOF
${hy2_url}

${vless_url}
EOF
    update_sub

    local sub_port
    sub_port=$(get_sub_port)
    echo ""
    while IFS= read -r line; do [ -n "$line" ] && purple "$line\n"; done < "${client_dir}"
    yellow "\n温馨提醒:"
    yellow "客户端需支持 IPv6 网络才能直连本节点；hysteria2 如不通可将“跳过证书验证”设为 true 或切换内核。\n"
    print_sub_links "$server_ip" "$sub_port"
}

add_nginx_conf() {
    if ! command_exists nginx; then
        red "nginx未安装,无法配置订阅服务"
        return 1
    fi
    manage_service "nginx" "stop" > /dev/null 2>&1
    pkill nginx > /dev/null 2>&1

    mkdir -p /etc/nginx/conf.d
    [[ -f "/etc/nginx/conf.d/sing-box.conf" ]] && cp /etc/nginx/conf.d/sing-box.conf /etc/nginx/conf.d/sing-box.conf.bak.sb

    local nginx_port sub_path
    nginx_port=$(get_sub_port)
    sub_path=$(get_sub_path)

    cat > /etc/nginx/conf.d/sing-box.conf << EOF
server {
    listen [::]:${nginx_port} ipv6only=on;
    server_name _;

    add_header X-Frame-Options DENY;
    add_header X-Content-Type-Options nosniff;

    location = /${sub_path} {
        alias ${work_dir}/sub.txt;
        default_type 'text/plain; charset=utf-8';
        add_header Cache-Control "no-cache, no-store, must-revalidate";
        add_header Pragma "no-cache";
        add_header Expires "0";
    }

    location / { return 404; }

    location ~ /\. {
        deny all;
        access_log off;
        log_not_found off;
    }
}
EOF

    if [ -f "/etc/nginx/nginx.conf" ] && ! grep -q "include.*conf.d" /etc/nginx/nginx.conf; then
        cp /etc/nginx/nginx.conf /etc/nginx/nginx.conf.bak.sb > /dev/null 2>&1
        http_end_line=$(grep -n "^}" /etc/nginx/nginx.conf | tail -1 | cut -d: -f1)
        [ -n "$http_end_line" ] && sed -i "${http_end_line}i \    include /etc/nginx/conf.d/*.conf;" /etc/nginx/nginx.conf
    fi

    if nginx -t > /dev/null 2>&1; then
        nginx -s reload > /dev/null 2>&1 || start_nginx > /dev/null 2>&1
        green "nginx订阅配置已加载（仅监听 IPv6）"
    else
        restart_nginx > /dev/null 2>&1
    fi
}

create_shortcut() {
    cat > "${work_dir}/sb.sh" << 'EOF'
#!/usr/bin/env bash
bash <(curl -6 -Ls https://raw.githubusercontent.com/kylyxu/Sing-box/main/sing-box-ipv6.sh) $1
EOF
    chmod +x "${work_dir}/sb.sh"
    ln -sf "${work_dir}/sb.sh" /usr/bin/sb
}

uninstall_core() {
    clear_hy2_hop_rules
    if command_exists systemctl; then
        systemctl disable --now hy2-port-hop.service > /dev/null 2>&1
        rm -f /etc/systemd/system/hy2-port-hop.service
    fi
    if command_exists rc-service; then
        rc-service sing-box stop > /dev/null 2>&1
        rc-service nginx stop > /dev/null 2>&1
        rc-update del sing-box default > /dev/null 2>&1
        rm -f /etc/init.d/sing-box /etc/init.d/argo
    elif command_exists systemctl; then
        systemctl stop sing-box argo > /dev/null 2>&1
        systemctl disable sing-box argo > /dev/null 2>&1
        rm -f /etc/systemd/system/sing-box.service /etc/systemd/system/argo.service
        systemctl daemon-reload > /dev/null 2>&1
    fi
    rm -rf "${work_dir}"
    rm -f /usr/bin/sb /etc/nginx/conf.d/sing-box.conf /etc/nginx/conf.d/sing-box.conf.bak.sb
}

uninstall_singbox() {
    reading "确定要卸载 sing-box 吗? (y/n): " choice
    case "${choice}" in
        y|Y)
            uninstall_core
            reading "是否同时卸载 Nginx？(y/n): " choice
            case "${choice}" in
                y|Y) manage_packages uninstall nginx ;;
                *) yellow "已保留 Nginx\n" ;;
            esac
            green "\nsing-box 卸载成功\n"
            ;;
        *) yellow "已取消卸载操作\n" ;;
    esac
}

auto_install() {
    check_singbox &>/dev/null
    if [ $? -eq 0 ]; then
        yellow "sing-box 已经安装，跳过安装流程。"
        exit 0
    fi
    green "开始无交互式安装 sing-box（纯 IPv6）..."
    manage_packages install nginx jq tar openssl lsof coreutils curl
    install_singbox

    if command_exists systemctl; then
        main_systemd_services
    elif command_exists rc-update; then
        alpine_openrc_services
        change_hosts
        rc-service sing-box restart
    else
        red "不支持的 init 系统，安装中止。"
        exit 1
    fi

    apply_hy2_hop_rules
    save_hy2_hop_service

    sleep 3
    get_info
    add_nginx_conf
    create_shortcut
    green "\nsing-box 安装完成（已开启 Hysteria2 端口跳跃）\n"
}

auto_uninstall() {
    green "开始无交互式卸载 sing-box..."
    uninstall_core
    manage_packages uninstall nginx
    [ -f /etc/nginx/nginx.conf.bak.sb ] && mv /etc/nginx/nginx.conf.bak.sb /etc/nginx/nginx.conf > /dev/null 2>&1
    green "\nsing-box 已完全卸载!\n"
}

# 应用 Hysteria2 端口跳跃规则（专用 NAT 链 + INPUT 放行）
apply_hy2_hop_rules() {
    [ -s "${work_dir}/hy2_hop.conf" ] || return 1
    local hop_range min_port max_port listen_port
    hop_range=$(cat "${work_dir}/hy2_hop.conf")
    min_port=${hop_range%%:*}
    max_port=${hop_range##*:}
    listen_port=$(jq -r ".inbounds[] | select(.type == \"hysteria2\") | .listen_port" "${conf_dir}/inbounds.json")
    [ -z "${listen_port}" ] || [ "${listen_port}" = "null" ] && return 1

    command_exists ip6tables || { red "未找到 ip6tables"; return 1; }
    ip6tables -t nat -N HY2_HOP 2>/dev/null || true
    ip6tables -t nat -F HY2_HOP
    ip6tables -t nat -A HY2_HOP -p udp --dport ${min_port}:${max_port} -j DNAT --to-destination :${listen_port}
    ip6tables -t nat -C PREROUTING -j HY2_HOP 2>/dev/null || ip6tables -t nat -I PREROUTING -j HY2_HOP
    ip6tables -C INPUT -p udp --dport ${min_port}:${max_port} -j ACCEPT 2>/dev/null || ip6tables -I INPUT 3 -p udp --dport ${min_port}:${max_port} -j ACCEPT
    allow_port ${min_port}/udp > /dev/null 2>&1
}

# 卸载/关闭端口跳跃规则
clear_hy2_hop_rules() {
    if command_exists ip6tables; then
        while ip6tables -t nat -D PREROUTING -j HY2_HOP 2>/dev/null; do :; done
        ip6tables -t nat -F HY2_HOP 2>/dev/null || true
        ip6tables -t nat -X HY2_HOP 2>/dev/null || true
        if [ -s "${work_dir}/hy2_hop.conf" ]; then
            local hop_range min_port max_port
            hop_range=$(cat "${work_dir}/hy2_hop.conf")
            min_port=${hop_range%%:*}
            max_port=${hop_range##*:}
            while ip6tables -D INPUT -p udp --dport ${min_port}:${max_port} -j ACCEPT 2>/dev/null; do :; done
        fi
    fi
}

save_hy2_hop_service() {
    if command_exists systemctl && [ -d /run/systemd/system ]; then
        # 直接写入自包含的恢复脚本，避免依赖外部变量
        cat > "${work_dir}/apply_hy2_hop.sh" << EOF
#!/bin/bash
EOF
        declare -f apply_hy2_hop_rules clear_hy2_hop_rules >> "${work_dir}/apply_hy2_hop.sh"
        cat >> "${work_dir}/apply_hy2_hop.sh" << EOF
export work_dir="${work_dir}" conf_dir="${conf_dir}"
command_exists() { command -v "\$1" >/dev/null 2>&1; }
allow_port() { :; }
apply_hy2_hop_rules
EOF
        chmod +x "${work_dir}/apply_hy2_hop.sh"
        cat > /etc/systemd/system/hy2-port-hop.service << EOF
[Unit]
Description=Hysteria2 IPv6 Port Hopping (DNAT)
After=network-online.target sing-box.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${work_dir}/apply_hy2_hop.sh

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now hy2-port-hop.service > /dev/null 2>&1
    fi
}

add_hy2_port_hop() {
    purple "Hysteria2 端口跳跃（纯 IPv6 通过 ip6tables DNAT 实现）
"
    local min_port max_port
    reading "请输入跳跃起始端口 (回车默认 40000): " min_port
    [ -z "${min_port}" ] && min_port=40000
    reading "请输入跳跃结束端口 (回车默认起始端口+100): " max_port
    [ -z "${max_port}" ] && max_port=$((min_port + 100))

    if ! [[ "${min_port}" =~ ^[0-9]+$ ]] || ! [[ "${max_port}" =~ ^[0-9]+$ ]] ||        [ "${min_port}" -lt 1024 ] || [ "${max_port}" -gt 65535 ] || [ "${min_port}" -ge "${max_port}" ]; then
        red "端口范围不合法（需满足 1024 <= 起始端口 < 结束端口 <= 65535）"
        return 1
    fi

    local cur_hy2_port
    cur_hy2_port=$(jq -r ".inbounds[] | select(.type == \"hysteria2\") | .listen_port" "${conf_dir}/inbounds.json")
    if [ "${min_port}" -le "${cur_hy2_port}" ] && [ "${max_port}" -ge "${cur_hy2_port}" ]; then
        yellow "提示：跳跃区间包含当前监听端口 ${cur_hy2_port}，这是允许的。"
    fi

    mkdir -p "${work_dir}"
    clear_hy2_hop_rules
    echo "${min_port}:${max_port}" > "${work_dir}/hy2_hop.conf"
    apply_hy2_hop_rules || { red "写入端口跳跃规则失败"; return 1; }
    save_hy2_hop_service
    green "端口跳跃已开启：UDP ${min_port}-${max_port} -> 本机 ${cur_hy2_port}"
    get_info
}

del_hy2_port_hop() {
    clear_hy2_hop_rules
    rm -f "${work_dir}/hy2_hop.conf" "${work_dir}/apply_hy2_hop.sh"
    if command_exists systemctl; then
        systemctl disable --now hy2-port-hop.service > /dev/null 2>&1
        rm -f /etc/systemd/system/hy2-port-hop.service
        systemctl daemon-reload
    fi
    green "Hysteria2 端口跳跃已关闭"
    [ -f "${client_dir}" ] && get_info
}

change_config() {
    if [ ! -f "${conf_dir}/inbounds.json" ]; then
        yellow "sing-box 尚未安装！"; sleep 1; return
    fi
    clear; echo ""
    green "=== 修改节点配置 ===\n"
    green "1. 修改 Hysteria2 端口"
    green "2. 修改 VLESS-Reality 端口"
    green "3. 修改 UUID / 密码"
    green "4. 修改 VLESS Reality 伪装域名(SNI)"
    green "5. 修改 Hysteria2 伪装域名(masquerade)"
    purple "0. 返回主菜单"
    skyblue "---------------------------"
    reading "请输入选择: " choice

    local inbounds_file="${conf_dir}/inbounds.json" new_port new_uuid new_sni
    case "${choice}" in
        1)
            reading "\n请输入 Hysteria2 新端口 (回车随机生成): " new_port
            [ -z "$new_port" ] && new_port=$(shuf -i 10000-65000 -n 1)
            if ! [[ "$new_port" =~ ^[0-9]+$ ]] || [ "$new_port" -lt 1 ] || [ "$new_port" -gt 65535 ]; then
                red "端口无效"; return 1
            fi
            jq --arg port "$new_port" '(.inbounds[] | select(.type == "hysteria2").listen_port) = ($port | tonumber)' \
                "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"
            allow_port ${new_port}/udp > /dev/null 2>&1
            restart_singbox
            [ -s "${work_dir}/hy2_hop.conf" ] && { apply_hy2_hop_rules && save_hy2_hop_service; }
            get_info
            ;;
        2)
            reading "\n请输入 VLESS-Reality 新端口 (回车随机生成): " new_port
            [ -z "$new_port" ] && new_port=$(shuf -i 10000-65000 -n 1)
            if ! [[ "$new_port" =~ ^[0-9]+$ ]] || [ "$new_port" -lt 1 ] || [ "$new_port" -gt 65535 ]; then
                red "端口无效"; return 1
            fi
            jq --arg port "$new_port" '(.inbounds[] | select(.type == "vless").listen_port) = ($port | tonumber)' \
                "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"
            allow_port ${new_port}/tcp > /dev/null 2>&1
            restart_singbox
            get_info
            ;;
        3)
            reading "\n请输入新的 UUID (回车随机生成): " new_uuid
            [ -z "$new_uuid" ] && new_uuid=$(cat /proc/sys/kernel/random/uuid)
            jq --arg uuid "$new_uuid" '
                (.inbounds[] | select(.type == "vless").users[0].uuid) = $uuid |
                (.inbounds[] | select(.type == "hysteria2").users[0].password) = $uuid
            ' "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"
            restart_singbox
            get_info
            ;;
        4)
            echo ""
            green "1. www.iij.ad.jp\n2. www.joom.com\n3. www.stengg.com\n4. www.cerebrium.ai\n5. 自定义域名"
            reading "\n请输入选择或域名(回车默认 www.iij.ad.jp): " new_sni
            case "$new_sni" in
                ""|"1") new_sni="www.iij.ad.jp" ;;
                "2") new_sni="www.joom.com" ;;
                "3") new_sni="www.stengg.com" ;;
                "4") new_sni="www.cerebrium.ai" ;;
                "5") reading "请输入自定义域名: " new_sni ;;
            esac
            [ -z "$new_sni" ] && { red "域名不能为空"; return 1; }
            jq --arg sni "$new_sni" '
                (.inbounds[] | select(.type == "vless") | .tls.server_name) = $sni |
                (.inbounds[] | select(.type == "vless") | .tls.reality.handshake.server) = $sni
            ' "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"
            restart_singbox
            get_info
            ;;
        5)
            reading "\n请输入 Hysteria2 伪装域名(不含 https://，回车默认 www.bing.com): " new_sni
            [ -z "$new_sni" ] && new_sni="www.bing.com"
            jq --arg domain "https://${new_sni}" '(.inbounds[] | select(.type == "hysteria2").masquerade) = $domain' \
                "$inbounds_file" > "${inbounds_file}.tmp" && mv "${inbounds_file}.tmp" "$inbounds_file"
            restart_singbox
            get_info
            ;;
        6) add_hy2_port_hop ;;
        7) del_hy2_port_hop ;;
        0) return ;;
        *) red "无效的选项" ;;
    esac
}

disable_open_sub() {
    if [ ! -d "${work_dir}" ]; then
        yellow "sing-box 尚未安装！"; sleep 1; return
    fi
    clear; echo ""
    green "=== 管理节点订阅 ===\n"
    green "1. 关闭节点订阅"
    green "2. 开启节点订阅"
    green "3. 更换订阅端口"
    green "4. 重启订阅服务"
    purple "0. 返回主菜单"
    reading "请输入选择: " choice
    local sub_port server_ip path
    case "${choice}" in
        1)
            if command_exists nginx; then
                if command_exists rc-service; then rc-service nginx stop > /dev/null 2>&1
                else systemctl stop nginx > /dev/null 2>&1; fi
            fi
            green "\n已关闭节点订阅（nginx 已停止）\n"
            ;;
        2)
            server_ip=$(get_realip) || return 1
            sub_port=$(get_sub_port)
            nginx -t > /dev/null 2>&1 && { nginx -s reload > /dev/null 2>&1 || start_nginx > /dev/null 2>&1; }
            local sub_path
            sub_path=$(get_sub_path)
            green "\n订阅链接: ${purple}http://${server_ip}:${sub_port}/${sub_path}${re}\n"
            ;;
        3)
            reading "请输入新的订阅端口 (1-65535，回车随机): " sub_port
            [ -z "$sub_port" ] && sub_port=$(shuf -i 10000-65000 -n 1)
            sed -i -E "s#listen \[::\]:[0-9]+#listen [::]:${sub_port}#g" /etc/nginx/conf.d/sing-box.conf
            server_ip=$(get_realip) || return 1
            allow_port ${sub_port}/tcp > /dev/null 2>&1
            if nginx -t > /dev/null 2>&1; then
                nginx -s reload > /dev/null 2>&1 || restart_nginx > /dev/null 2>&1
                path=$(sed -n 's|.*location = /\([^ ]*\).*|\1|p' /etc/nginx/conf.d/sing-box.conf | head -1)
                green "\n新的订阅链接: ${purple}http://${server_ip}:${sub_port}/${path}${re}\n"
            else
                red "nginx 配置测试失败"
            fi
            ;;
        4) restart_nginx ;;
        0) return ;;
        *) red "无效的选项" ;;
    esac
}

manage_singbox() {
    local singbox_status
    singbox_status=$(check_singbox)
    clear; echo ""
    green "=== sing-box 管理 ==="
    green "当前状态: $singbox_status\n"
    green "1. 启动 sing-box"
    green "2. 停止 sing-box"
    green "3. 重启 sing-box"
    purple "0. 返回主菜单"
    reading "请输入选择: " choice
    case "${choice}" in
        1) start_singbox ;;
        2) stop_singbox ;;
        3) restart_singbox ;;
        0) return ;;
        *) red "无效的选项" ;;
    esac
}

check_nodes() {
    if [ ! -f "${client_dir}" ]; then
        red "节点信息文件不存在，请先安装 sing-box"
        return 1
    fi
    clear; echo ""
    green "=== 当前节点信息（纯 IPv6） ===\n"
    while IFS= read -r line; do [ -n "$line" ] && purple "$line\n"; done < "${client_dir}"

    local server_ip sub_port path base64_url
    server_ip=$(get_realip) || return 1
    sub_port=$(get_sub_port)
    path=$(sed -n 's|.*location = /\([^ ]*\).*|\1|p' /etc/nginx/conf.d/sing-box.conf 2>/dev/null | head -1)
    base64_url="http://${server_ip}:${sub_port}/${path}"

    green "\n=== 订阅链接 ==="
    green "通用订阅: ${purple}${base64_url}${re}"
    [ -x "${work_dir}/qrencode" ] && "${work_dir}/qrencode" "${base64_url}"
    yellow "=========================================================================================="
    green "Sing-box 订阅: ${purple}https://sublink.eooce.com/singbox?config=${base64_url}${re}\n"
}

menu() {
    local singbox_status nginx_status
    singbox_status=$(check_singbox)
    nginx_status=$(check_nginx)

    clear; echo ""
    green "Github: ${purple}https://github.com/kylyxu/Sing-box (纯 IPv6 版)${re}\n"
    purple "=== sing-box 二合一 (Hysteria2 + VLESS-Reality) ==="
    purple "Nginx 状态:    ${nginx_status}"
    purple "sing-box 状态: ${singbox_status}\n"
    green "1. 安装 sing-box"
    red   "2. 卸载 sing-box"
    echo "==============="
    green "3. sing-box 服务管理"
    green "4. 查看节点和订阅"
    green "5. 修改节点配置"
    green "6. 管理节点订阅"
    red   "0. 退出脚本"
    echo "==============="
}

trap 'red "\n强制退出"; exit' INT

case "$1" in
    -i | --install)
        auto_install
        exit 0
        ;;
    -u | --uninstall)
        auto_uninstall
        exit 0
        ;;
    -c | --check)
        check_nodes
        exit 0
        ;;
    -r | --restart)
        restart_singbox
        exit 0
        ;;
    -h | --help)
        echo ""
        green "纯 IPv6 版 sing-box 脚本 (仅 Hysteria2 + VLESS-Reality)"
        echo ""
        green "  -i, --install     无交互安装"
        green "  -u, --uninstall   无交互卸载"
        green "  -c, --check       查看节点和订阅"
        green "  -r, --restart     重启 sing-box"
        green "  -h, --help        显示帮助"
        echo ""
        exit 0
        ;;
    "")
        while true; do
            menu
            reading "请输入选择(0-6): " choice
            echo ""
            need_pause=true
            case "${choice}" in
                1)
                    check_singbox &>/dev/null
                    if [ $? -eq 0 ]; then
                        yellow "sing-box 已经安装！\n"
                    else
                        auto_install
                    fi
                    ;;
                2) uninstall_singbox ;;
                3) manage_singbox ;;
                4) check_nodes ;;
                5) change_config ;;
                6) disable_open_sub ;;
                0) exit 0 ;;
                *) red "无效的选项，请输入 0-6" ;;
            esac
            [ "$need_pause" = true ] && read -n 1 -s -r -p $'\033[1;91m按任意键返回...\033[0m\n'
        done
        ;;
    *)
        red "未知参数: $1"
        bash "$0" -h
        exit 1
        ;;
esac