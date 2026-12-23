#!/usr/bin/env bash
set -euo pipefail
umask 077

# 自包含安装包，单独更新 sb 不需要下载其他脚本。
panel_source() {
cat <<'SB_SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
umask 077

BASE=/etc/sing-box
CONFIG_PATH=$BASE/config.json
META=$BASE/.sb-meta.json
SERVICE_NAME=sing-box
PANEL=/usr/local/bin/sb
URL=https://raw.githubusercontent.com/brian952700/singbox-deploy/main/install-singbox-yyds.sh
OS=unknown
PAGE_SIZE=12

status_line() {
    local color="$1" label="$2"
    shift 2
    if [[ -t 1 && -z "${NO_COLOR+x}" && "${TERM:-dumb}" != dumb ]]; then
        printf '\033[1;%sm%s\033[0m %s\n' "$color" "$label" "$*"
    else
        printf '%s %s\n' "$label" "$*"
    fi
}

info() { status_line 34 '[信息]' "$@"; }
ok()   { status_line 32 '[成功]' "$@"; }
warn() { status_line 33 '[警告]' "$@"; }
err()  { status_line 31 '[失败]' "$@" >&2; }
panel_heading() {
    printf '\n  ────────────────────────────────────\n'
    status_line 34 "  $1"
    printf '  ────────────────────────────────────\n\n'
}

panel_section() {
    status_line 34 "  $1"
}

panel_pause() {
    local reply
    printf '\n按回车返回…'
    IFS= read -r reply || return 0
}

confirm() {
    local reply
    printf '\n%s [y/N] ' "$1"
    IFS= read -r reply && [[ "$reply" =~ ^([Yy]|[Yy][Ee][Ss])$ ]]
}

detect_os() {
    local ID="" ID_LIKE=""
    if [[ -r /etc/os-release ]]; then . /etc/os-release; fi
    case "$ID $ID_LIKE" in
        *alpine*) OS=alpine ;;
        *debian*|*ubuntu*) OS=debian ;;
        *centos*|*rhel*|*fedora*|*rocky*|*almalinux*) OS=redhat ;;
    esac
}

check_root() {
    (( EUID == 0 )) || { err "请以 root 运行"; exit 1; }
    detect_os
}

lock_panel() {
    command -v flock >/dev/null || { err "缺少 flock，请安装 util-linux 或 Alpine 的 flock"; return 1; }
    exec 9>/run/sing-box-sb.lock || return 1
    flock -n 9 || { err "另一个安装或管理会话正在运行"; return 1; }
}

service_cmd() {
    if [[ "$OS" == alpine ]]; then
        rc-service "$SERVICE_NAME" "$1" 9>&-
    elif [[ "$1" == status ]]; then
        systemctl status "$SERVICE_NAME" --no-pager
    else
        systemctl "$1" "$SERVICE_NAME" 9>&-
    fi
}

running() {
    if [[ "$OS" == alpine ]]; then
        rc-service "$SERVICE_NAME" status >/dev/null 2>&1
    else
        systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null
    fi
}

restart_checked() {
    service_cmd restart || return 1
    sleep 2
    running
}

rand_uuid() { cat /proc/sys/kernel/random/uuid; }
rand_pass() { openssl rand -base64 16; }

valid_port() {
    [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
}

networks() {
    case "$1" in
        hysteria2|tuic) echo udp ;;
        shadowsocks) echo 'tcp udp' ;;
        *) echo tcp ;;
    esac
}

port_free() {
    local protocol hex file
    printf -v hex '%04X' "$2"
    for protocol in $(networks "$1"); do
        for file in "/proc/net/$protocol" "/proc/net/${protocol}6"; do
            [[ -r "$file" ]] || continue
            if awk -v p=":$hex" -v proto="$protocol" '
                $2 ~ (p "$") && (proto=="udp" || $4=="0A") {found=1;exit}
                END {exit !found}' "$file"; then return 1; fi
        done
    done
}

get_public_ip() {
    local url ip
    for url in https://api.ipify.org https://ipinfo.io/ip https://ifconfig.me; do
        ip=$(curl -fsS --connect-timeout 2 --max-time 4 "$url" 2>/dev/null) || continue
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$ip" =~ ^[[:xdigit:]:]+:[:]?[[:xdigit:]:]+$ ]]; then
            printf '%s' "$ip"
            return 0
        fi
    done
    return 1
}

# 旧版缓存按数据读取，不执行里面的 shell 文本。
read_meta() {
    local line
    CUSTOM_IP="" NODE_SUFFIX=""
    if [[ -s "$META" ]]; then
        local -a values
        local data
        data=$(jq -er 'select(type=="object") | (.address // ""), (.suffix // ""), "-"' "$META") || {
            err "连接地址文件无效，请检查 $META"; return 1;
        }
        mapfile -t values <<< "$data"
        CUSTOM_IP=${values[0]:-}
        NODE_SUFFIX=${values[1]:-}
    else
        if [[ -f "$BASE/.config_cache" ]]; then
            while IFS= read -r line; do
                if [[ "$line" == CUSTOM_IP=* ]]; then CUSTOM_IP=${line#CUSTOM_IP=}; fi
            done < "$BASE/.config_cache"
        fi
        if [[ -f /root/node_names.txt ]]; then IFS= read -r NODE_SUFFIX </root/node_names.txt || true; fi
    fi
}

write_meta() {
    jq -n --arg address "$CUSTOM_IP" --arg suffix "$NODE_SUFFIX" \
        '{address:$address,suffix:$suffix}' > "$1"
}

# 入口、账号详情及安装输出统一在这里生成。只在明确选择导出时写文件。
show_link() {
    local i="$1" j="$2" host pub=""
    read_meta || return 1
    host=$CUSTOM_IP
    if [[ -z "$host" ]]; then
        if [[ -z "${DETECTED_IP:-}" ]]; then
            DETECTED_IP=$(get_public_ip) || { err "无法自动检测地址，请在配置菜单设置连接地址"; return 1; }
        fi
        host=$DETECTED_IP
    fi
    if [[ "$host" == *:* && "$host" != \[*\] ]]; then host="[$host]"; fi
    if [[ -s "$BASE/.reality_pub" ]]; then pub=$(<"$BASE/.reality_pub"); fi
    jq -er --argjson i "$i" --argjson j "$j" --arg host "$host" --arg pub "$pub" --arg suffix "$NODE_SUFFIX" '
        .inbounds[$i] as $in
        | ($in.users[$j] // {}) as $u
        | ($in.type) as $t
        | ($u.name // (if $t=="shadowsocks" then "SS" else "未命名账号" end)) as $name
        | ($host + ":" + ($in.listen_port|tostring)) as $addr
        | (($in.tls.server_name // $in.tls.reality.handshake.server // "www.bing.com")|@uri) as $sni
        | (($u.password // "")|@uri) as $pass
        | (($t+"-"+$name+$suffix)|@uri) as $label
        | (if $t=="shadowsocks" then
              ($in.method+":"+$in.password) as $ss
              | ["ss://\($ss|@uri)@\($addr)#\($label)", "ss://\($ss|@base64)@\($addr)#\($label)"]
           elif $in.users[$j] == null then error("找不到该用户")
           elif $t=="hysteria2" then ["hy2://\($pass)@\($addr)/?sni=\($sni)&alpn=h3&insecure=1#\($label)"]
           elif $t=="tuic" then ["tuic://\($u.uuid):\($pass)@\($addr)/?congestion_control=\($in.congestion_control // "bbr")&alpn=h3&sni=\($sni)&insecure=1#\($label)"]
           elif $in.tls.reality.enabled != true or $pub=="" then error("缺少 REALITY 配置或公钥")
           else
             ("security=reality&sni=\($sni)&fp=chrome&pbk=\($pub)&sid=\($in.tls.reality.short_id[0] // "")") as $params
             | if $t=="vless" then ["vless://\($u.uuid)@\($addr)?encryption=none&flow=\(($u.flow // "")|@uri)&\($params)#\($label)"]
               else ["anytls://\($pass)@\($addr)/?\($params)#\($label)"] end
           end) as $links
        | "\n  \($t) · \($in.listen_port) · \($name)", $links[]
    ' "$CONFIG_PATH"
}

# 每次写配置都先生成私有副本。临时目录与正式文件位于同一文件系统。
begin_change() {
    TX=$(mktemp -d "$BASE/.sb-change.XXXXXX") || return 1
    trap 'rm -rf -- "$TX"' EXIT
    trap 'exit 130' INT TERM HUP
    cp "$CONFIG_PATH" "$TX/original.json" || return 1
    cp "$TX/original.json" "$TX/config.json" || return 1
    chmod 600 "$TX/"*.json
}

apply_change() {
    local active=false
    if cmp -s "$TX/original.json" "$TX/config.json"; then info "配置未改变"; return 0; fi
    if ! jq -e 'type=="object" and (.inbounds|type=="array")' "$TX/config.json" >/dev/null ||
       ! sing-box check -c "$TX/config.json"; then
        err "配置未通过校验，原文件和服务保持不变"
        return 1
    fi
    running && active=true
    cmp -s "$TX/original.json" "$CONFIG_PATH" || { err "配置已被其他进程更改，请刷新后重试"; return 1; }
    chmod 600 "$TX/config.json" || return 1
    cp "$TX/original.json" "$TX/previous" && mv -f "$TX/previous" "$BASE/config.json.bak" || return 1
    trap '' INT HUP TERM
    mv -f "$TX/config.json" "$CONFIG_PATH" || return 1
    if $active && ! restart_checked; then
        err "服务重启失败，正在恢复原配置"
        if mv -f "$TX/original.json" "$CONFIG_PATH"; then
            if restart_checked; then warn "已恢复原配置和服务"; else err "已恢复配置，服务仍异常，请查看日志"; fi
        else
            err "恢复失败，请使用 $BASE/config.json.bak"
        fi
        return 1
    fi
    if $active; then ok "配置已生效，服务运行中"; else ok "已保存配置，服务保持停止"; fi
}

user_protocol_name() {
    case "$1" in
        shadowsocks) printf 'Shadowsocks' ;;
        hysteria2) printf '%s' 'Hysteria2' ;;
        tuic) printf '%s' 'TUIC' ;;
        vless) printf '%s' 'VLESS + REALITY' ;;
        anytls) printf '%s' 'AnyTLS + REALITY' ;;
    esac
}

# 解析分享链接；通过标准输入传递凭据，避免写入命令行参数。
decode_share_component() {
    local input="$1" output="" hex
    while [[ "$input" == *%* ]]; do
        output+="${input%%%*}"
        input="${input#*%}"
        hex="${input:0:2}"
        [[ "$hex" =~ ^[[:xdigit:]]{2}$ && "$hex" != 00 ]] || return 1
        printf -v hex '%b' "\\x$hex"
        output+="$hex"
        input="${input:2}"
    done
    printf '%s' "$output$input"
}

decode_share_base64() {
    local value="$1"
    [[ "$value" =~ ^[A-Za-z0-9_+/-]+=*$ ]] || return 1
    value="${value//-/+}"
    value="${value//_//}"
    while (( ${#value} % 4 )); do value+='='; done
    printf '%s' "$value" | base64 -d 2>/dev/null
}

parse_user_outbound() {
    local uri="$1" scheme body address auth server port query="" pair key value
    local method password transport security flow legacy=false tls='null' transport_json='null'
    local -A params=()
    scheme="${uri%%://*}"
    [[ "$scheme" == vless || "$scheme" == ss ]] || return 1
    body="${uri#*://}"
    body="${body%%#*}"
    if [[ "$body" == *\?* ]]; then
        query="${body#*[?]}"
        body="${body%%[?]*}"
    fi
    if [[ "$scheme" == ss && "$body" != *@* ]]; then
        body=$(decode_share_base64 "$body") || return 1
        legacy=true
    fi
    [[ "$body" == *@* ]] || return 1
    auth="${body%@*}"
    address="${body##*@}"
    address="${address%/}"
    local address_pattern='^(\[([0-9A-Fa-f:.]+)\]|([A-Za-z0-9._-]+)):([0-9]{1,5})$'
    [[ "$address" =~ $address_pattern ]] || return 1
    server="${BASH_REMATCH[2]:-${BASH_REMATCH[3]}}"
    port=$((10#${BASH_REMATCH[4]}))
    (( port > 0 && port <= 65535 )) || { err "端口必须在 1–65535 之间"; return 1; }

    if [[ "$scheme" == ss ]]; then
        [[ -z "$query" ]] || { err "SS 暂不支持插件或额外查询参数"; return 1; }
        if ! $legacy; then auth=$(decode_share_component "$auth") || return 1; fi
        if [[ "$auth" != *:* ]]; then auth=$(decode_share_base64 "$auth") || return 1; fi
        [[ "$auth" == *:* ]] || return 1
        method="${auth%%:*}"
        password="${auth#*:}"
        [[ -n "$method" && -n "$password" ]] || return 1
        printf '%s' "$password" | jq -Rs --arg server "$server" --argjson port "$port" --arg method "$method" \
            '{type:"shadowsocks",server:$server,server_port:$port,method:$method,password:.}'
        return $?
    fi

    [[ "$auth" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || return 1
    local -a pairs=()
    IFS='&' read -r -a pairs <<< "$query"
    for pair in "${pairs[@]}"; do
        [[ "$pair" == *=* ]] || return 1
        key="${pair%%=*}"
        case "$key" in
            type|security|flow|encryption|sni|fp|pbk|sid|alpn|host|path|serviceName|mode|headerType) ;;
            *) err "链接含不支持的参数，请检查传输方式与客户端附加选项"; return 1 ;;
        esac
        [[ ! -v 'params[$key]' ]] || return 1
        value=$(decode_share_component "${pair#*=}") || return 1
        params[$key]="$value"
    done
    [[ "${params[encryption]:-none}" == none && "${params[headerType]:-none}" == none ]] || return 1
    transport="${params[type]:-tcp}"
    security="${params[security]:-none}"
    flow="${params[flow]:-}"
    [[ -z "$flow" || "$flow" == xtls-rprx-vision && ( "$transport" == tcp || "$transport" == raw ) && "$security" != none ]] || return 1
    case "$transport" in
        tcp|raw)
            [[ -z "${params[host]:-}${params[path]:-}${params[serviceName]:-}${params[mode]:-}" ]] || return 1
            ;;
        ws)
            [[ -z "${params[serviceName]:-}${params[mode]:-}" ]] || return 1
            transport_json=$(jq -cn --arg path "${params[path]:-/}" --arg host "${params[host]:-}" '
                {type:"ws", path:$path} + (if $host == "" then {} else {headers:{Host:$host}} end)
            ') || return 1
            ;;
        grpc)
            [[ "${params[mode]:-gun}" == gun && -z "${params[host]:-}${params[path]:-}" ]] || return 1
            transport_json=$(jq -cn --arg service "${params[serviceName]:-}" '{type:"grpc",service_name:$service}') || return 1
            ;;
        *) err "暂不支持该传输方式，请使用 TCP、WebSocket 或普通 gRPC"; return 1 ;;
    esac
    case "$security" in
        none)
            [[ -z "${params[sni]:-}${params[fp]:-}${params[pbk]:-}${params[sid]:-}${params[alpn]:-}" ]] || return 1
            ;;
        tls|reality)
            if [[ "$security" == reality ]]; then
                [[ -n "${params[pbk]:-}" && -n "${params[sni]:-}" ]] || { err "REALITY 链接缺少 pbk 或 sni"; return 1; }
            else
                [[ -z "${params[pbk]:-}${params[sid]:-}" ]] || return 1
            fi
            tls=$(jq -cn --arg security "$security" --arg sni "${params[sni]:-$server}" \
                --arg fp "${params[fp]:-}" --arg alpn "${params[alpn]:-}" \
                --arg pbk "${params[pbk]:-}" --arg sid "${params[sid]:-}" '
                {enabled:true,server_name:$sni}
                + (if $alpn == "" then {} else {alpn:($alpn|split(","))} end)
                + (if $security == "reality" or $fp != "" then
                    {utls:{enabled:true,fingerprint:(if $fp == "" then "chrome" else $fp end)}}
                   else {} end)
                + (if $security == "reality" then {reality:{enabled:true,public_key:$pbk,short_id:$sid}}
                   else {} end)
            ') || return 1
            ;;
        *) err "不支持该安全模式"; return 1 ;;
    esac
    printf '%s' "$auth" | jq -cRs --arg server "$server" --argjson port "$port" --arg flow "$flow" \
        --argjson tls "$tls" --argjson transport "$transport_json" '
        {type:"vless", server:$server, server_port:$port, uuid:., flow:$flow, tls:$tls, transport:$transport}
        | with_entries(select(.value != null and .value != ""))
    '
}

pick_inbound() {
    local mode="$1" rows id type port count tag n choice
    local -a positions=() types=() ports=() tags=()
    rows=$(jq -r --arg mode "$mode" '
        .inbounds | to_entries[]
        | select((.value.type=="shadowsocks" and $mode!="users") or
            (((.value.users|type)=="array") and
                (.value.type=="hysteria2" or .value.type=="tuic" or
                 ((.value.type=="vless" or .value.type=="anytls") and .value.tls.reality.enabled==true))))
        | [.key,.value.type,.value.listen_port,(if .value.type=="shadowsocks" then 1 else (.value.users|length) end),.value.tag // "-"] | @tsv
    ' "$CONFIG_PATH") || return 1
    [[ -n "$rows" ]] || { warn "暂无符合条件的入站"; return 1; }
    AUTO_IN=false
    if [[ "$mode" == users && "$rows" != *$'\n'* ]]; then
        IFS=$'\t' read -r IN_IDX IN_TYPE IN_PORT count IN_TAG <<< "$rows"
        AUTO_IN=true
        return 0
    fi
    if [[ "$mode" == users ]]; then panel_heading "用户管理 / 选择入站"; fi
    while IFS=$'\t' read -r id type port count tag; do
        positions+=("$id"); types+=("$type"); ports+=("$port"); tags+=("$tag")
        printf '  %s) %s · %s · 端口 %s · %s 个账号\n' "${#positions[@]}" "$(user_protocol_name "$type")" "$tag" "$port" "$count"
    done <<< "$rows"
    printf '\n  0) 返回主菜单\n\n请选择入站：'
    IFS= read -r choice || return 1
    [[ "$choice" != 0 ]] || return 1
    if [[ ! "$choice" =~ ^[1-9][0-9]{0,5}$ ]] || (( choice > ${#positions[@]} )); then warn "入站编号无效"; return 1; fi
    n=$((choice-1))
    IN_IDX=${positions[n]}; IN_TYPE=${types[n]}; IN_PORT=${ports[n]}; IN_TAG=${tags[n]}
}

list_inbound_users() {
    jq -r --argjson i "$1" --arg q "$2" '
        .inbounds[$i] as $in
        | ("sb-inbound-exit:" + ($in.tag | @base64)) as $common
        | (reduce .route.rules[]? as $r ({};
            if $r == {inbound:[$in.tag],action:"route",outbound:$common}
            then .shared = true
            elif ($r.auth_user | type) == "array" and ($r.auth_user | length) == 1 then
             $r.auth_user[0] as $n
             | if ($n | type) == "string" and $r == {inbound:[$in.tag],auth_user:[$n],action:"route",outbound:("sb-user-exit:" + ([$in.tag, $n] | @base64))}
               then .personal[$n] = true else . end
            else . end
          )) as $lookup
        | $in.users | to_entries[]
        | (.value.name // "") as $name
        | select($name | ascii_downcase | contains($q|ascii_downcase))
        | (if $in.type == "tuic" then ""
           elif $lookup.personal[$name] then " · 独立出口"
           elif $lookup.shared then " · 入站共享出口"
           else " · 默认路由" end) as $status
        | [.key, (if $name == "" then "未命名账号" else $name end) + $status] | @tsv
    ' "$CONFIG_PATH"
}

account_list() {
    local mode="$1" inbound="$IN_IDX" type="$IN_TYPE" port="$IN_PORT"
    local title rows page=0 query="" choice item n total start end result
    local -a matches=()
    local back="返回入站列表" action
    if $AUTO_IN; then back="返回主菜单"; fi
    if $AUTO_IN && [[ "${SHORTCUT:-}" == u || "${SHORTCUT:-}" == users ]]; then back="退出"; fi
    title="$(user_protocol_name "$type") · $IN_TAG"
    if [[ "$type" == shadowsocks ]]; then show_link "$inbound" 0 || true; panel_pause; return 0; fi
    while true; do
        rows=$(list_inbound_users "$inbound" "$query") || return 1
        matches=()
        if [[ -n "$rows" ]]; then mapfile -t matches <<< "$rows"; fi
        total=${#matches[@]}
        if (( page * PAGE_SIZE >= total )); then page=0; fi
        start=$((page * PAGE_SIZE))
        end=$((start + PAGE_SIZE))
        if (( end > total )); then end=$total; fi
        panel_heading "$title"
        printf '  端口 %s · %s 个账号' "$port" "$total"
        if [[ -n "$query" ]]; then printf ' · 筛选 %s' "$query"; fi
        printf '\n\n'
        if [[ "$mode" == links && "$total" == 1 && -z "$query" ]]; then
            show_link "$inbound" 0 || true
            panel_pause
            return 0
        fi
        panel_section '编号   账号与出口'
        for ((n=start;n<end;n++)); do
            item=${matches[n]}
            printf '  %3d) %s\n' "$((n+1))" "${item#*$'\t'}"
        done
        if (( !total )); then printf '  暂无匹配项\n'; fi
        printf '\n'
        if (( total > PAGE_SIZE )); then
            printf '  P) 上一页    J) 下一页    %s/%s\n' "$((page+1))" "$(((total+PAGE_SIZE-1)/PAGE_SIZE))"
        fi
        if [[ "$mode" == users ]]; then
            printf '  N  新增    例 N alice bob\n'
            status_line 31 '  D  删除' '   例 D 2'
            printf '  输入编号查看详情    F 筛选\n\n'
            if [[ "$type" != tuic ]]; then printf '  A) 当前入站共享出口（直接回车）\n'; fi
        else
            printf '  F) 筛选用户（留空清除）\n'
        fi
        printf '\n  0) %s\n\n请选择账号或操作：' "$back"
        read -r choice || return 0
        action=view
        if [[ "$mode" == users && "$choice" =~ ^[dD][[:space:]]*([0-9]*)$ ]]; then
            action=delete
            choice=${BASH_REMATCH[1]}
            if [[ -z "$choice" ]]; then
                printf '删除本页哪个编号（回车取消）：'
                read -r choice || return 0
                [[ -n "$choice" ]] || continue
            fi
            [[ "$choice" =~ ^[1-9][0-9]{0,6}$ ]] || { warn "请输入本页编号"; continue; }
        fi
        case "$choice" in
            0) return 0 ;;
            f|F) printf '输入用户名关键词：'; IFS= read -r query || return 0; page=0 ;;
            p|P) if (( page > 0 )); then page=$((page-1)); fi ;;
            j|J) if (( end < total )); then page=$((page+1)); fi ;;
            n|N|[nN]' '*)
                [[ "$mode" == users ]] || { warn "请选择账号编号"; continue; }
                user_action "$inbound" "$type" "$port" 0 add "${choice:1}" || true ;;
            a|A|"")
                [[ "$mode" == users && "$type" != tuic ]] || { warn "请选择账号编号"; continue; }
                shared_exit_menu "$inbound" "$type" "$port" "$title" || return 1 ;;
            *)
                if [[ ! "$choice" =~ ^[1-9][0-9]{0,6}$ ]] || (( choice <= start || choice > end )); then
                    warn "请选择本页显示的编号"; continue
                fi
                item=${matches[choice-1]}
                result=${item%%$'\t'*}
                if [[ "$action" == delete ]]; then
                    user_action "$inbound" "$type" "$port" "$result" delete || true
                elif [[ "$mode" == links ]]; then
                    show_link "$inbound" "$result" || true
                    panel_pause
                else
                    user_detail_menu "$inbound" "$type" "$port" "$result" "$title" || return 1
                fi ;;
        esac
    done
}

accounts() {
    local mode="$1" title="用户管理"
    [[ "$mode" != links ]] || title="查看节点链接"
    while true; do
        if [[ "$mode" == links ]]; then panel_heading "$title / 选择入站"; fi
        pick_inbound "$mode" || return 0
        account_list "$mode" || warn "请核对入站配置"
        if $AUTO_IN; then return 0; fi
    done
}

managed_exit_summary() {
    local inbound="$1" index="$2"
    jq -c --argjson i "$inbound" --argjson j "$index" '
        def describe($rule):
            if any(.route.rules[]?; . == $rule)
            then [.outbounds[] | select(.tag == $rule.outbound)
                  | "\(.type) · \(.server):\(.server_port)"][0] // ""
            else "" end;
        .inbounds[$i] as $in
        | ($in.users[$j].name // "") as $name
        | {inbound:[$in.tag],action:"route",outbound:("sb-inbound-exit:" + ($in.tag | @base64))} as $shared
        | ($shared + {auth_user:[$name],outbound:("sb-user-exit:" + ([$in.tag, $name] | @base64))}) as $personal
        | {shared:describe($shared), personal:(if $j < 0 then "" else describe($personal) end)}
    ' "$CONFIG_PATH"
}

user_detail_menu() {
    local inbound="$1" type="$2" port="$3" index="$4" title="$5"
    local name summary personal shared choice action result
    while true; do
        name=$(jq -er --argjson i "$inbound" --argjson j "$index" '
            .inbounds[$i].users[$j] | select(. != null) | .name // "未命名账号"
        ' "$CONFIG_PATH") || return 1
        panel_heading "$title / $name"
        printf '  端口          %s\n' "$port"
        if [[ "$type" != tuic ]]; then
            summary=$(managed_exit_summary "$inbound" "$index") || return 1
            personal=$(jq -r '.personal' <<< "$summary") || return 1
            shared=$(jq -r '.shared' <<< "$summary") || return 1
            if [[ -n "$personal" ]]; then
                printf '  当前出口      %s（独立）\n' "$personal"
            elif [[ -n "$shared" ]]; then
                printf '  当前出口      %s（入站共享）\n' "$shared"
            else
                printf '  当前出口      默认路由\n'
            fi
        fi

        printf '\n    1) 查看个人链接\n'
        if [[ "$type" != tuic ]]; then
            printf '    2) 配置独立出口\n'
            if [[ -n "$personal" ]]; then printf '    3) 移除个人出口绑定\n'; fi
        fi
        status_line 31 '    D)' '删除用户'
        printf '\n    0) 返回用户列表\n\n请选择操作：'
        IFS= read -r choice || return 0

        case "$choice" in
            0) return 0 ;;
            1) action=view ;;
            2) if [[ "$type" == tuic ]]; then warn "无效选项"; continue; fi; action=bind ;;
            3) if [[ "$type" == tuic || -z "$personal" ]]; then warn "无效选项"; continue; fi; action=unbind ;;
            d|D) action=delete ;;
            *) warn "无效选项"; continue ;;
        esac
        result=0
        user_action "$inbound" "$type" "$port" "$index" "$action" || result=$?
        if (( result == 10 )); then panel_pause; return 0; fi

        panel_pause
    done
}

shared_exit_menu() {
    local inbound="$1" type="$2" port="$3" title="$4" summary current choice action
    while true; do
        summary=$(managed_exit_summary "$inbound" -1) || return 1
        current=$(jq -r '.shared' <<< "$summary") || return 1
        panel_heading "$title / 共享出口"
        printf '  当前共享出口  %s\n' "${current:-未设置}"
        printf '\n    1) 导入或更换共享出口\n'
        if [[ -n "$current" ]]; then printf '    2) 移除共享出口\n'; fi
        printf '\n    0) 返回用户列表\n\n请选择操作：'
        IFS= read -r choice || return 0
        case "$choice" in
            0) return 0 ;;
            1) action=bind_all ;;
            2) if [[ -z "$current" ]]; then warn "无效选项"; continue; fi; action=unbind_all ;;
            *) warn "无效选项"; continue ;;
        esac
        user_action "$inbound" "$type" "$port" -1 "$action" || true
        panel_pause
    done
}

new_accounts() {
    local inbound="$1" type="$2" count="$3" line name flow="" uuid pass
    local -a names
    line=${4:-}
    if [[ -z "$line" ]]; then
        printf '输入用户名（可用空格分隔多个，回车取消）：'
        IFS= read -r line || return 0
    fi
    read -r -a names <<< "$line"
    (( ${#names[@]} )) || return 0
    if [[ "$type" == vless ]]; then
        flow=$(jq -r --argjson i "$inbound" '.inbounds[$i].users[0].flow // ""' "$TX/original.json") || return 1
    fi
    : > "$TX/accounts"
    for name in "${names[@]}"; do
        [[ "$name" =~ ^[a-zA-Z0-9._-]{1,32}$ ]] || { warn "用户名格式不正确，请重新输入"; return 1; }
        uuid=""; pass=""
        if [[ "$type" == vless || "$type" == tuic ]]; then uuid=$(rand_uuid) || return 1; fi
        if [[ "$type" != vless ]]; then pass=$(openssl rand -hex 16) || return 1; fi
        printf '%s\t%s\t%s\n' "$name" "$uuid" "$pass" >> "$TX/accounts" || return 1
    done
    jq -Rc --arg f "$flow" 'split("\t") | {name:.[0],uuid:.[1],password:.[2],flow:$f}
        | with_entries(select(.value != "" and .value != null))' "$TX/accounts" > "$TX/data" || return 1
    if ! jq -e --slurpfile data "$TX/data" --argjson i "$inbound" '
        ($data|map(.name)) as $names
        | ($names|length)==($names|unique|length) and
          ((.inbounds[$i].users|map(.name)) as $used | ($names - $used | length)==($names|length))
    ' "$TX/original.json" >/dev/null; then warn "用户名重复，整批均未添加"; return 1; fi
    printf '  %s · %s · 端口 %s\n' "$(user_protocol_name "$type")" "$IN_TAG" "$IN_PORT"
    printf '\n  将添加 %s 个账号 · %s\n' "${#names[@]}" "${names[*]}"
    confirm "确认一次应用全部账号？运行中的服务会重启" || return 0
    jq -e --slurpfile data "$TX/data" --argjson i "$inbound" '.inbounds[$i].users += $data' \
        "$TX/original.json" > "$TX/config.json" || return 1
    apply_change || return 1
    ok "已添加 ${#names[@]} 个账号，可在用户详情查看链接"
    if (( ${#names[@]} == 1 )); then show_link "$inbound" "$count" || warn "可稍后查看新账号链接"; fi
}

user_action() (
    local inbound="$1" type="$2" port="$3" index="$4" action="$5"
    local name count link entry=null generated_name="" affected
    if [[ "$action" == view ]]; then show_link "$inbound" "$index"; return; fi
    begin_change || return 1
    count=$(jq -er --argjson i "$inbound" --arg t "$type" --arg p "$port" '
        .inbounds[$i] | select(.type==$t and (.listen_port|tostring)==$p) | .users|length
    ' "$TX/original.json") || { err "入站已变化，请重新选择"; return 1; }
    case "$action" in
        add) new_accounts "$inbound" "$type" "$count" "${6:-}"; return ;;
        delete)
            if [[ -n "${6:-}" ]]; then
                index=$(jq -er --argjson i "$inbound" --arg n "$6" '
                    [.inbounds[$i].users | to_entries[] | select(.value.name==$n) | .key]
                    | select(length==1) | .[0]' "$TX/original.json") ||
                    { err "该入站没有唯一匹配的用户名，未删除"; return 1; }
            fi
            if (( count <= 1 )); then warn "每个入站至少保留一个用户"; return 0; fi
            name=$(jq -er --argjson i "$inbound" --argjson j "$index" '
                .inbounds[$i].users[$j] | select(. != null) | .name // "未命名账号"
            ' "$TX/original.json") || return 1
            printf '  %s · %s · 端口 %s\n' "$(user_protocol_name "$type")" "$IN_TAG" "$port"
            status_line 31 '删除用户' "「$name」的链接将失效，运行中的服务会重启。"
            confirm "确认删除？" || return 0 ;;
        bind|bind_all)
            while true; do
                printf '\n粘贴 vless:// 或 ss:// 链接（留空取消）：'
                IFS= read -r link || return 0
                [[ -n "$link" ]] || return 0
                if entry=$(parse_user_outbound "$link" 2>"$TX/reason"); then break; fi
                if [[ -s "$TX/reason" ]]; then cat "$TX/reason" >&2
                else warn "请检查协议、账号、地址和端口，或留空取消"; fi
            done
            unset link
            printf '\n'
            jq -r '"  新出口        \(.type) · \(.server):\(.server_port)"' <<< "$entry"
            if [[ "$action" == bind ]]; then
                name=$(jq -er --argjson i "$inbound" --argjson j "$index" '
                    .inbounds[$i].users[$j] | select(. != null) | .name // ""
                ' "$TX/original.json") || return 1
                if [[ -z "$name" ]]; then
                    generated_name=$(rand_uuid) || return 1
                    generated_name="sb-user-$generated_name"
                fi
                printf '  影响账号      %s\n' "${name:-$generated_name}"
            else
                affected=$(jq -r --argjson i "$inbound" '
                    .inbounds[$i].tag as $t
                    | [.route.rules[]? | select((.auth_user|type)=="array") | .auth_user[0] as $n
                       | select(. == {inbound:[$t],auth_user:[$n],action:"route",outbound:("sb-user-exit:"+([$t,$n]|@base64))})]
                    | length' "$TX/original.json") || return 1
                printf '  影响范围      当前入站 · %s · 端口 %s · 全部 %s 个账号\n' "$type" "$port" "$count"
                warn "将清除该入站的 $affected 个个人绑定，其他入站不受影响"
            fi
            confirm "确认应用出口？运行中的服务会重启" || return 0 ;;
        unbind|unbind_all)
            confirm "确认移除此绑定？运行中的服务会重启" || return 0 ;;
        *) return 1 ;;
    esac
    printf '%s\n' "$entry" > "$TX/data" || return 1
    jq -e --argjson i "$inbound" --argjson j "$index" --slurpfile data "$TX/data" \
        --arg generated_name "$generated_name" --arg op "$action" '
            def route_for($in; $name; $tag):
                {inbound:[$in],auth_user:[$name],action:"route",outbound:$tag};
            def remove_binding($rule):
                if any(.route.rules[]?; . == $rule) then
                    .route.rules |= map(select(. != $rule))
                    | .outbounds |= map(select(.tag != $rule.outbound))
                else . end;
            def add_domain_resolver($out):
                if ($out.server | contains(":") or test("^[0-9.]+$")) then .
                elif .route.default_domain_resolver != null then .
                elif (.dns.servers // [] | length) == 1 then .
                else
                    if any(.dns.servers[]?; .tag == "sb-user-exit-dns" and .type != "local")
                    then error("用户出口 DNS 标签已被占用") else . end
                    | if any(.dns.servers[]?; .tag == "sb-user-exit-dns") then .
                      else .dns.servers = ((.dns.servers // []) + [{type:"local",tag:"sb-user-exit-dns"}])
                      end
                    | .outbounds[-1].domain_resolver = "sb-user-exit-dns"
                end;
            if $op == "bind_all" or $op == "unbind_all" then
                .inbounds[$i].tag as $in
                | if ($in // "") == "" or ([.inbounds[] | select(.tag == $in)] | length) != 1
                  then error("入站标签无效或重复") else . end
                | ("sb-inbound-exit:" + ($in | @base64)) as $tag
                | {inbound:[$in],action:"route",outbound:$tag} as $shared
                | remove_binding($shared)
                | if $op == "unbind_all" then .
                  else
                      [.route.rules[]? | select((.auth_user | type) == "array" and (.auth_user | length) == 1)
                          | .auth_user[0] as $name
                          | select(. == route_for($in; $name; ("sb-user-exit:" + ([$in, $name] | @base64))))] as $personal
                      | (reduce $personal[] as $rule ({}; .[$rule.outbound] = $rule)) as $managed
                      | if ($managed | length) == 0 then . else
                          .route.rules |= map(select((.outbound | type) != "string" or $managed[.outbound] != .))
                          | .outbounds |= map(select((.tag | type) != "string" or $managed[.tag] == null))
                        end
                      | if any(.outbounds[]?; .tag == $tag) then error("出口标签已被占用") else . end
                      | .outbounds += [$data[0] + {tag:$tag}]
                      | .route.rules = ([$shared] + (.route.rules // []))
                      | add_domain_resolver($data[0])
                  end
            else
                .inbounds[$i] as $in
                | ($in.users[$j].name // "") as $original_name
                | (if $original_name == "" then $generated_name else $original_name end) as $name
                | ("sb-user-exit:" + ([$in.tag, $name] | @base64)) as $tag
                | route_for($in.tag; $name; $tag) as $rule
                | remove_binding($rule)
                | if $op == "delete" then del(.inbounds[$i].users[$j])
                  elif $op == "bind" then
                      if $name == "" or ($in.tag // "") == "" or
                          ([.inbounds[] | select(.tag == $in.tag)] | length) != 1 or
                          ([$in.users[] | select(.name == $name)] | length) > (if $original_name == "" then 0 else 1 end) or
                          any(.outbounds[]?; .tag == $tag)
                      then error("入站、用户名或出口标签冲突") else . end
                      | .inbounds[$i].users[$j].name = $name
                      | .outbounds += [$data[0] + {tag:$tag}]
                      | .route.rules = ([$rule] + (.route.rules // []))
                      | add_domain_resolver($data[0])
                  else . end
            end
    ' "$TX/original.json" > "$TX/config.json" || return 1
    apply_change || return 1
    if [[ "$action" == delete ]]; then ok "已删除用户 $name"; return 10; fi
    ok "出口设置已更新"
)

change_port() (
    local port
    panel_heading "修改入站端口"
    pick_inbound ports || return 0
    begin_change || return 1
    printf '\n  %s · %s · 当前端口 %s\n\n' "$IN_TAG" "$(networks "$IN_TYPE")" "$IN_PORT"
    while true; do
        printf '新端口（1–65535，回车保持不变）：'
        IFS= read -r port || return 0
        if [[ -z "$port" || "$port" == "$IN_PORT" ]]; then info "端口未变化"; return 0; fi
        valid_port "$port" || { warn "请输入 1–65535 的整数"; continue; }
        if ! port_free "$IN_TYPE" "$port" || ! jq -e --argjson i "$IN_IDX" --argjson p "$port" '
            def nets: if .type=="shadowsocks" then ["tcp","udp"]
                elif .type=="hysteria2" or .type=="tuic" then ["udp"] else ["tcp"] end;
            (.inbounds[$i]|nets) as $wanted
            | all(.inbounds[]; .listen_port!=$p or ((nets-$wanted|length)==(nets|length)))
        ' "$TX/original.json" >/dev/null; then
            warn "该端口与现有监听或其他入站冲突，请重新选择"
            continue
        fi
        break
    done
    jq -e --argjson i "$IN_IDX" --arg tag "$IN_TAG" --arg t "$IN_TYPE" --arg old "$IN_PORT" --argjson p "$port" '
        select((.inbounds[$i] | (.tag // "-")==$tag and .type==$t and (.listen_port|tostring)==$old))
        | .inbounds[$i].listen_port=$p
    ' "$TX/original.json" > "$TX/config.json" || { err "入站已变化，请重新选择"; return 1; }
    confirm "仅调整 $IN_TAG · $IN_PORT → $port，需同步更新客户端，确认应用？" || return 0
    apply_change || return 1
    ok "端口已更新，请在「查看节点链接」获取新链接"
)

valid_host() {
    [[ -z "$1" || "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ || "$1" =~ ^[0-9A-Fa-f]*:[0-9A-Fa-f:]+$ || "$1" =~ ^\[[0-9A-Fa-f:]+\]$ ]]
}

change_setting() (
    local editor level host
    begin_change || return 1
    case "$1" in
        edit)
            editor=${EDITOR:-}
            if [[ -z "$editor" ]]; then editor=$(command -v nano || command -v vi) || { err "请安装 nano 或 vi"; return 1; }; fi
            "$editor" "$TX/config.json" || { warn "编辑已取消"; return 1; }
            if cmp -s "$TX/config.json" "$TX/original.json"; then info "配置未改变"; return 0; fi
            confirm "校验并应用编辑结果？运行中的服务会重启" || return 0 ;;
        logs)
            printf '\n  1) warn · 日常运行\n  2) info · 连接排查\n\n  0) 返回\n\n选择日志级别：'
            IFS= read -r level || return 0
            case "$level" in 1) level=warn ;; 2) level=info ;; 0) return 0 ;; *) warn "无效选择"; return 0 ;; esac
            jq --arg l "$level" '.log.level=$l' "$TX/original.json" > "$TX/config.json" || return 1
            confirm "应用 $level 级别？运行中的服务会重启" || return 0 ;;
        address)
            read_meta || return 1
            printf '\n当前连接地址  %s\n新地址（回车恢复自动检测）：' "${CUSTOM_IP:-自动检测}"
            IFS= read -r host || return 0
            valid_host "$host" || { err "请输入 IP 或域名，不含协议及端口"; return 1; }
            CUSTOM_IP=$host
            write_meta "$TX/meta" && mv -f "$TX/meta" "$META" || return 1
            ok "连接地址已保存，服务无需重启"
            return 0 ;;
    esac
    apply_change
)

config_menu() {
    local choice
    while true; do
        panel_heading "配置文件"
        printf '  当前配置    %s\n  最近备份    %s\n\n' "$CONFIG_PATH" "$CONFIG_PATH.bak"
        printf '  1) 校验配置\n  2) 编辑配置副本\n  3) 设置连接地址\n\n  0) 返回\n\n请选择：'
        IFS= read -r choice || return 0
        case "$choice" in
            1) if sing-box check -c "$CONFIG_PATH"; then ok "校验通过"; else err "校验失败"; fi ;;
            2) change_setting edit || true ;;
            3) change_setting address || true; DETECTED_IP="" ;;
            0) return 0 ;;
            *) warn "无效选择"; continue ;;
        esac
        panel_pause
    done
}

service_menu() {
    local choice
    while true; do
        panel_heading "服务与日志"
        printf '  1) 查看状态\n  2) 启动服务\n  3) 停止服务\n  4) 重启服务\n\n  5) 最近日志\n  6) 日志级别\n\n  0) 返回\n\n请选择：'
        IFS= read -r choice || return 0
        case "$choice" in
            1) service_cmd status || warn "服务未运行或状态异常" ;;
            2) if sing-box check -c "$CONFIG_PATH" && service_cmd start && sleep 2 && running; then ok "已启动"; else err "启动失败"; fi ;;
            3) if confirm "停止服务会中断连接，继续？"; then if service_cmd stop; then ok "已停止"; else err "停止失败"; fi; fi ;;
            4) if sing-box check -c "$CONFIG_PATH" && restart_checked; then ok "已重启"; else err "重启失败"; fi ;;
            5) if [[ "$OS" == alpine ]]; then tail -n 40 /var/log/sing-box.{log,err} || true
               else journalctl -u sing-box -n 60 --no-pager || true; fi ;;
            6) change_setting logs || true ;;
            0) return 0 ;;
            *) warn "无效选择"; continue ;;
        esac
        panel_pause
    done
}

install_core() (
    local tmp
    umask 022
    if [[ "$OS" == alpine ]]; then
        apk add --no-cache --upgrade --repository=https://dl-cdn.alpinelinux.org/alpine/edge/community sing-box
    else
        tmp=$(mktemp -d) || return 1
        trap 'rm -rf -- "$tmp"' EXIT
        curl -fsSL --retry 2 --max-time 90 https://sing-box.app/install.sh -o "$tmp/install" &&
            [[ -s "$tmp/install" ]] && bash -n "$tmp/install" && bash "$tmp/install"
    fi
)

version() {
    local output
    output=$(sing-box version) || return 1
    printf '%s\n' "${output%%$'\n'*}"
}

update_core() (
    local before after active=false save
    before=$(version) || return 1
    confirm "当前 $before，确认更新核心？运行中的服务可能会中断" || return 0
    running && active=true
    save=$(mktemp -d "$BASE/.core-backup.XXXXXX") || return 1
    cp "$(command -v sing-box)" "$save/sing-box" && cp "$CONFIG_PATH" "$save/config.json" || return 1
    info "更新前备份位于 $save"
    if install_core && after=$(version) && sing-box check -c "$CONFIG_PATH"; then
        if $active; then
            if restart_checked; then ok "$after · 服务运行中"; rm -rf -- "$save"; return 0; fi
        elif ! running || service_cmd stop; then
            ok "$after · 服务保持停止"
            rm -rf -- "$save"
            return 0
        fi
    fi
    err "更新未通过检查，请用包管理器恢复 $before。旧核心及配置保留在 $save"
    return 1
)

update_menu() {
    local choice tmp
    panel_heading "版本与更新"
    version || warn "核心版本不可用"
    printf '\n  1) 仅更新管理面板（不重启）\n  2) 更新 sing-box 核心\n\n  0) 返回\n\n请选择：'
    IFS= read -r choice || return 0
    case "$choice" in
        1)
            tmp=$(mktemp) || return 1
            if curl -fsSL --retry 2 --max-time 90 "$URL" -o "$tmp" && [[ -s "$tmp" ]] && bash -n "$tmp"; then
                exec 9>&-
                if bash "$tmp" --update-panel; then
                    rm -f "$tmp"
                    exec "$PANEL"
                fi
                lock_panel || exit 1
            fi
            rm -f "$tmp"
            err "面板升级未完成" ;;
        2) update_core || true ;;
        0) return 0 ;;
        *) warn "无效选择" ;;
    esac
    panel_pause
}

uninstall() {
    status_line 31 '警告' '将移除 sing-box、所有账号、出口、配置和管理面板。'
    confirm "确认卸载？" || return 0
    if running; then service_cmd stop || { err "停止失败，已取消卸载"; return 1; }; fi
    case "$OS" in
        alpine)
            rc-update del sing-box default || true
            apk del sing-box || return 1
            rm -f /etc/init.d/sing-box ;;
        debian|redhat)
            systemctl disable sing-box || true
            if [[ "$OS" == debian ]]; then apt-get purge -y sing-box || return 1
            else yum remove -y sing-box || return 1; fi
            rm -f /etc/systemd/system/sing-box.service
            systemctl daemon-reload || return 1 ;;
        *) err "未知系统，请使用系统包管理器卸载"; return 1 ;;
    esac
    rm -rf -- /etc/sing-box || return 1
    rm -f "$PANEL" /root/node_names.txt /etc/logrotate.d/sb-managed /var/log/sing-box.log /var/log/sing-box.err
    if [[ -L /usr/bin/sb && "$(readlink /usr/bin/sb)" == "$PANEL" ]]; then rm -f /usr/bin/sb; fi
    ok "卸载完成，重建前的独立备份仍保留在 /var/backups/sing-box"
    exit 0
}

show_menu() {
    local summary
    panel_heading "Sing-box 管理面板"
    if running; then status_line 32 "  ● 运行中"; else status_line 33 "  ○ 服务未运行"; fi
    if summary=$(jq -er '
        .inbounds | "\(length) 个入站    \([.[]|if .type=="shadowsocks" then 1 else (.users|length) end]|add // 0) 个账号"
    ' "$CONFIG_PATH" 2>/dev/null); then
        printf '  %s\n\n' "$summary"
    else warn "配置异常，请选择 4 检查配置"; fi
    panel_section "用户与节点"
    printf '    1) 查看节点链接\n    2) 用户管理（快捷命令 sb u）\n\n'
    panel_section "配置与服务"
    printf '    3) 修改入站端口\n    4) 查看或编辑配置\n    5) 服务与日志\n\n'
    panel_section "系统维护"
    printf '    6) 更新面板或核心\n'
    status_line 31 "    7)" "卸载 sing-box"
    printf '\n    0) 退出\n\n请选择操作 [0 退出]：'
}

panel_main() {
    local choice
    check_root
    lock_panel
    local SHORTCUT=${1:-} rc=0
    case "$SHORTCUT" in
        u|users) accounts users; return ;;
        add|del)
            shift
            if [[ "$SHORTCUT" == del && ( $# != 1 || -z "${1:-}" ) ]]; then
                err "用法：sb del 用户名"; return 1
            fi
            pick_inbound users || return 0
            if [[ "$SHORTCUT" == add ]]; then
                user_action "$IN_IDX" "$IN_TYPE" "$IN_PORT" 0 add "$*" || rc=$?
            else
                user_action "$IN_IDX" "$IN_TYPE" "$IN_PORT" 0 delete "$1" || rc=$?
            fi
            if (( rc == 10 )); then return 0; fi
            return "$rc" ;;
        "") ;;
        *) info "用法：sb | sb u | sb add 用户名… | sb del 用户名"; return 1 ;;
    esac
    while true; do
        show_menu
        IFS= read -r choice || return 0
        case "$choice" in
            1) accounts links || true ;;
            2) accounts users || true ;;
            3) change_port || warn "端口调整未完成"; panel_pause ;;
            4) config_menu || true ;;
            5) service_menu || true ;;
            6) update_menu || true ;;
            7) uninstall || err "卸载未完成，请检查包管理器" ;;
            0) return 0 ;;
            *) warn "请输入 0–7" ;;
        esac
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then panel_main "$@"; fi
SB_SCRIPT
}

# 安装向导和 sb 共用上面的函数；只向磁盘安装面板部分。
panel_lib=$(mktemp)
trap 'rm -f -- "$panel_lib"' EXIT
panel_source > "$panel_lib"
# shellcheck source=/dev/null
source "$panel_lib"
rm -f -- "$panel_lib"
trap - EXIT

install_panel() (
    local draft legacy
    mkdir -p /usr/local/bin || return 1
    draft=$(mktemp -d /usr/local/bin/.sb.XXXXXX) || return 1
    trap 'rm -rf -- "$draft"' EXIT
    panel_source > "$draft/sb" && bash -n "$draft/sb" && chmod 755 "$draft/sb" || return 1
    if [[ ! -f "$META" ]]; then
        read_meta || return 1
        write_meta "$draft/meta" && mv -f "$draft/meta" "$META" || return 1
    fi
    # 保留旧安装留下的导出和缓存，收紧访问权限。新版不再写入它们。
    for legacy in "$BASE"/{.config_cache,uris.txt,config.json.bak}; do
        if [[ -f "$legacy" && ! -L "$legacy" ]]; then chmod 600 "$legacy" || return 1; fi
    done
    if [[ -e /usr/bin/sb && ! -L /usr/bin/sb ]]; then
        warn "保留已有的 /usr/bin/sb，可直接使用 $PANEL"
    else
        ln -sfn "$PANEL" /usr/bin/sb || return 1
    fi
    mv -f "$draft/sb" "$PANEL" || return 1
    ok "管理面板已更新 · $PANEL"
)

setup_rotation() {
    [[ "$OS" == alpine ]] || return 0
    if ! command -v logrotate >/dev/null; then
        warn "未安装 logrotate，建议安装后重新更新面板以启用日志轮换"
        return 0
    fi
    mkdir -p /etc/logrotate.d
    cat >/etc/logrotate.d/sb-managed <<'ROTATE'
/var/log/sing-box.log /var/log/sing-box.err {
    daily
    maxsize 10M
    rotate 5
    missingok
    notifempty
    copytruncate
    compress
}
ROTATE
}

panel_only() {
    [[ -f "$CONFIG_PATH" ]] || { err "未找到 $CONFIG_PATH"; exit 1; }
    command -v jq >/dev/null || { err "请先安装 jq"; exit 1; }
    lock_panel
    install_panel
    setup_rotation
    info "已保留账号、端口和出口，未重启服务。输入 sb 打开面板。"
}

install_deps() (
    umask 022
    case "$OS" in
        alpine) apk add --no-cache bash curl ca-certificates openssl openrc jq flock logrotate ;;
        debian)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y && apt-get install -y --no-install-recommends curl ca-certificates openssl jq util-linux ;;
        redhat) yum install -y curl ca-certificates openssl jq util-linux ;;
        *) err "不支持当前系统"; return 1 ;;
    esac
)

choose_protocols() {
    local list number t
    local -a numbers=()
    if [[ "$MODE" == --ss-only ]]; then numbers=(1)
    else
        panel_heading "选择入站协议"
        printf '  1) Shadowsocks\n  2) Hysteria2\n  3) TUIC\n  4) VLESS + REALITY\n  5) AnyTLS + REALITY\n\n'
        printf '请输入编号，多个用空格隔开（如 2 4 5）：'
        IFS= read -r list
        read -r -a numbers <<< "$list"
    fi
    (( ${#numbers[@]} )) || { err "未选择协议"; return 1; }
    for number in "${numbers[@]}"; do
        [[ "$number" =~ ^[1-5]$ ]] || { err "请选择 1–5"; return 1; }
        t=${TYPES[number-1]}
        ENABLED[$t]=1
        case "$t" in
            vless|anytls) NEED_REALITY=true ;;
            hysteria2|tuic) NEED_CERT=true ;;
        esac
    done
}

choose_port() {
    local t="$1" default="$2" value protocol taken attempts=0
    while true; do
        if [[ -n "$default" ]]; then value=$default
        else
            printf '  %s · 端口（回车随机）：' "$(user_protocol_name "$t")"
            IFS= read -r value || return 1
        fi
        if [[ -z "$value" ]]; then
            while true; do
                attempts=$((attempts+1))
                (( attempts < 100 )) || { err "无法分配随机端口"; return 1; }
                value=$((10000 + (RANDOM * 32768 + RANDOM) % 50001))
                [[ -z "${USED["tcp:$value"]:-}${USED["udp:$value"]:-}" ]] && port_free "$t" "$value" && break
            done
        fi
        taken=false
        if valid_port "$value"; then
            for protocol in $(networks "$t"); do
                if [[ -n "${USED["$protocol:$value"]:-}" ]]; then taken=true; fi
            done
            if ! $taken && ! port_free "$t" "$value"; then
                # 重建时允许当前 sing-box 重用原入站端口，启动后仍检查状态。
                if [[ ! -s "$CONFIG_PATH" ]] || ! running || ! jq -e --arg t "$t" --argjson p "$value" \
                    'any(.inbounds[]; .type==$t and .listen_port==$p)' "$CONFIG_PATH" >/dev/null; then taken=true; fi
            fi
            if ! $taken; then
                for protocol in $(networks "$t"); do USED["$protocol:$value"]=1; done
                PORTS[$t]=$value
                return 0
            fi
        fi
        warn "端口须为 1–65535 的整数，且不能与已有监听冲突"
        [[ -z "$default" ]] || return 1
    done
}

ask_settings() {
    local t input p
    panel_heading "安装设置"
    if [[ "$MODE" != --ss-only ]]; then
        printf '节点名称（可留空）：'
        IFS= read -r input
        NODE_SUFFIX=${input:+-$input}
        printf '连接 IP 或域名（留空自动检测）：'
        IFS= read -r CUSTOM_IP
        valid_host "$CUSTOM_IP" || { err "连接地址格式不正确"; return 1; }
        if [[ -n "${ENABLED[shadowsocks]:-}" ]]; then
            printf '\n  1) 2022-blake3-aes-128-gcm（默认）\n  2) aes-128-gcm\n\n选择 SS 加密方式：'
            IFS= read -r input
            case "$input" in 1|"") ;; 2) METHOD=aes-128-gcm ;; *) err "加密方式无效"; return 1 ;; esac
        fi
        if $NEED_REALITY; then
            printf 'REALITY SNI（默认 addons.mozilla.org）：'
            IFS= read -r input
            SNI=${input:-addons.mozilla.org}
            [[ "$SNI" =~ ^[a-zA-Z0-9.-]+$ ]] || { err "SNI 应为域名"; return 1; }
        fi
    fi
    printf '\n'
    for t in "${TYPES[@]}"; do
        [[ -n "${ENABLED[$t]:-}" ]] || continue
        case "$t" in
            shadowsocks) p=${SINGBOX_PORT_SS:-}; if [[ "$MODE" == --ss-only ]]; then p=${SINGBOX_PORT:-}; fi ;;
            hysteria2) p=${SINGBOX_PORT_HY2:-} ;;
            tuic) p=${SINGBOX_PORT_TUIC:-} ;;
            vless) p=${SINGBOX_PORT_REALITY:-} ;;
            anytls) p=${SINGBOX_PORT_ANYTLS:-} ;;
        esac
        choose_port "$t" "$p"
    done
    if [[ "$MODE" == --ss-only ]]; then
        PSK=${SINGBOX_PASSWORD:-}
        if [[ -z "$PSK" ]]; then
            printf 'SS 2022 密钥（16 字节 Base64，留空自动生成）：'
            IFS= read -r PSK
        fi
    fi
    panel_heading "确认安装"
    printf '  连接地址    %s\n  节点名称    %s\n' "${CUSTOM_IP:-自动检测}" "${NODE_SUFFIX:1}"
    for t in "${TYPES[@]}"; do
        [[ -n "${ENABLED[$t]:-}" ]] || continue
        printf '  %-20s %s · %s\n' "$(user_protocol_name "$t")" "${PORTS[$t]}" "$(networks "$t")"
    done
    if $NEED_REALITY; then printf '  REALITY SNI    %s\n' "$SNI"; fi
    if [[ -n "${ENABLED[shadowsocks]:-}" ]]; then printf '  SS 加密方式    %s\n' "$METHOD"; fi
    if $REBUILD; then warn "将备份后重建全部账号、密钥和出口，原有客户端链接会失效"; fi
    if [[ "$MODE" == --ss-only && -n "${SINGBOX_PORT:-}" && -n "${SINGBOX_PASSWORD:-}" ]]; then return 0; fi
    if ! confirm "继续安装？"; then info "安装已取消"; exit 0; fi
}

make_candidates() {
    local keys="" private="" pub="" sid="" hpass="" tpass="" apass="" uuid="" tuid=""
    local certdir="$BASE/certs"
    if [[ -n "${ENABLED[shadowsocks]:-}" && -z "$PSK" ]]; then PSK=$(rand_pass); fi
    if [[ -n "${ENABLED[tuic]:-}" ]]; then tpass=$(rand_pass); tuid=$(rand_uuid); fi
    if [[ -n "${ENABLED[hysteria2]:-}" ]]; then hpass=$(rand_pass); fi
    if [[ -n "${ENABLED[anytls]:-}" ]]; then apass=$(rand_pass); fi
    if [[ -n "${ENABLED[vless]:-}" ]]; then uuid=$(rand_uuid); fi
    if $NEED_REALITY; then
        keys=$(sing-box generate reality-keypair)
        private=$(awk '/PrivateKey/{print $NF}' <<< "$keys")
        pub=$(awk '/PublicKey/{print $NF}' <<< "$keys")
        sid=$(sing-box generate rand 8 --hex)
        [[ -n "$private" && -n "$pub" && -n "$sid" ]] || { err "生成 REALITY 密钥失败"; return 1; }
        printf '%s\n' "$pub" > "$STAGE/.reality_pub"
        printf '%s\n' "$sid" > "$STAGE/.reality_sid"
    fi
    if $NEED_CERT && [[ ! -s "$certdir/fullchain.pem" || ! -s "$certdir/privkey.pem" ]]; then
        certdir="$STAGE/certs"
        mkdir -p "$certdir"
        openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=www.bing.com \
            -keyout "$certdir/privkey.pem" -out "$certdir/fullchain.pem" >> "$INSTALL_LOG" 2>&1
    fi
    write_meta "$STAGE/.sb-meta.json"
    printf '%s\n' "$PSK" "$hpass" "$tpass" "$tuid" "$uuid" "$apass" "$private" "$sid" |
    jq -Rn --arg ss "${PORTS[shadowsocks]:-}" --arg hy "${PORTS[hysteria2]:-}" \
        --arg tu "${PORTS[tuic]:-}" --arg vl "${PORTS[vless]:-}" --arg at "${PORTS[anytls]:-}" \
        --arg method "$METHOD" --arg sni "$SNI" --arg cert "$certdir" '
        [inputs] as $k
        | {enabled:true,alpn:["h3"],certificate_path:($cert+"/fullchain.pem"),key_path:($cert+"/privkey.pem")} as $tls
        | {enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},
            private_key:$k[6],short_id:[$k[7]]}} as $real
        | {log:{level:"warn",timestamp:true},inbounds:[
            (if $ss!="" then {type:"shadowsocks",tag:"ss-in",listen_port:($ss|tonumber),method:$method,password:$k[0]} else empty end),
            (if $hy!="" then {type:"hysteria2",tag:"hy2-in",listen_port:($hy|tonumber),
                users:[{name:"admin",password:$k[1]}],tls:$tls} else empty end),
            (if $tu!="" then {type:"tuic",tag:"tuic-in",listen_port:($tu|tonumber),
                users:[{name:"admin",password:$k[2],uuid:$k[3]}],congestion_control:"bbr",tls:$tls} else empty end),
            (if $vl!="" then {type:"vless",tag:"vless-in",listen_port:($vl|tonumber),
                users:[{name:"admin",uuid:$k[4],flow:"xtls-rprx-vision"}],tls:$real} else empty end),
            (if $at!="" then {type:"anytls",tag:"anytls-in",listen_port:($at|tonumber),
                users:[{name:"admin",password:$k[5]}],tls:$real} else empty end)
        ] | map(.listen="::"),outbounds:[{type:"direct",tag:"direct-out"}]}
    ' > "$STAGE/config.json"
    sing-box check -c "$STAGE/config.json"
}

write_service() {
    if [[ "$OS" == alpine ]]; then
        cat > "$STAGE/service" <<'OPENRC'
#!/sbin/openrc-run
name="sing-box"
description="Sing-box Proxy Server"
supervisor=supervise-daemon
command="/usr/bin/sing-box"
command_args="run -c /etc/sing-box/config.json"
respawn_delay=5
respawn_max=0
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.err"
depend() {
    need net
    after firewall
}
OPENRC
        chmod 755 "$STAGE/service"
    else
        cat > "$STAGE/service" <<'SYSTEMD'
[Unit]
Description=Sing-box Proxy Server
After=network.target nss-lookup.target
Wants=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/etc/sing-box
ExecStart=/usr/bin/sing-box run -c /etc/sing-box/config.json
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=10s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
SYSTEMD
        chmod 644 "$STAGE/service"
    fi
}

snapshot() {
    local f
    mkdir -p /var/backups/sing-box
    BACKUP=$(mktemp -d /var/backups/sing-box/before-install.XXXXXX)
    for f in "${MANAGED[@]}"; do
        if [[ -e "$BASE/$f" ]]; then
            mkdir -p "$BACKUP/$(dirname "$f")"
            cp -a "$BASE/$f" "$BACKUP/$f"
        fi
    done
    if [[ -f "$UNIT" ]]; then cp -a "$UNIT" "$BACKUP/service"; fi
    if running; then WAS_ACTIVE=true; fi
    if [[ "$OS" == alpine ]]; then
        if [[ -L /etc/runlevels/default/sing-box ]]; then WAS_ENABLED=true; fi
    elif systemctl is-enabled --quiet sing-box 2>/dev/null; then WAS_ENABLED=true; fi
    if $REBUILD; then info "旧配置备份位于 $BACKUP"; fi
}

enable_service() {
    if [[ "$OS" == alpine ]]; then
        if ! $WAS_ENABLED; then rc-update add sing-box default; fi
    else
        systemctl daemon-reload
        systemctl enable sing-box
    fi
}

restore_previous() {
    local f failed=false
    if running; then service_cmd stop || true; fi
    if ! $WAS_ENABLED; then
        if [[ "$OS" == alpine ]]; then rc-update del sing-box default || true
        else systemctl disable sing-box || true; fi
    fi
    for f in "${MANAGED[@]}"; do
        if [[ -f "$BACKUP/$f" ]]; then
            cp -p "$BACKUP/$f" "$BASE/$f" || failed=true
        else
            rm -f "$BASE/$f" || failed=true
        fi
    done
    if [[ -f "$BACKUP/service" ]]; then cp -p "$BACKUP/service" "$UNIT" || failed=true
    else rm -f "$UNIT" || failed=true; fi
    if [[ "$OS" != alpine ]]; then systemctl daemon-reload || failed=true; fi
    if $WAS_ACTIVE; then restart_checked || failed=true; fi
    if $failed; then err "部分恢复失败，备份位于 $BACKUP"; else warn "已恢复安装前的配置和服务状态"; fi
}

finish_install() {
    local rc=$?
    trap - EXIT
    trap '' INT TERM HUP
    set +e
    if $PUBLISHING; then restore_previous; fi
    if [[ -n "$STAGE" ]]; then rm -rf -- "$STAGE"; fi
    if (( rc != 0 )); then err "安装未完成。详细日志见 $INSTALL_LOG"; fi
    exit "$rc"
}

publish_config() {
    local f
    if [[ -L "$UNIT" ]]; then err "检测到自定义服务文件链接，请先检查 $UNIT"; return 1; fi
    snapshot
    PUBLISHING=true
    if [[ -d "$STAGE/certs" ]]; then
        mkdir -p "$BASE/certs"
        mv -f "$STAGE/certs/"*.pem "$BASE/certs/"
        jq --arg cert "$BASE/certs" '
            .inbounds |= map(if (.type=="hysteria2" or .type=="tuic")
                then .tls.certificate_path=($cert+"/fullchain.pem") | .tls.key_path=($cert+"/privkey.pem")
                else . end)' "$STAGE/config.json" > "$STAGE/final.json"
        mv -f "$STAGE/final.json" "$STAGE/config.json"
    fi
    sing-box check -c "$STAGE/config.json"
    for f in .reality_pub .reality_sid .sb-meta.json config.json; do
        if [[ -f "$STAGE/$f" ]]; then mv -f "$STAGE/$f" "$BASE/$f"
        else rm -f "$BASE/$f"; fi
    done
    rm -f "$BASE/.config_cache" "$BASE/.protocols" "$BASE/uris.txt"
    cp -p "$STAGE/service" "$UNIT"
    enable_service
    if ! restart_checked; then err "服务启动失败"; return 1; fi
    install_panel
    PUBLISHING=false
    if ! $REBUILD; then rm -rf -- "$BACKUP"; fi
}

installer_main() {
    local reply i count
    MODE=${1:-}
    check_root
    case "$MODE" in
        --update-panel) panel_only; return ;;
        --ss-only|"") ;;
        *) err "参数无效，可用 --update-panel 或 --ss-only"; exit 1 ;;
    esac
    REBUILD=false
    if [[ -e "$CONFIG_PATH" ]]; then
        if [[ "$MODE" == --ss-only ]]; then
            err "检测到现有配置，SS 精简入口已退出，不会覆盖任何账号"
            return 1
        fi
        panel_heading "检测到现有 sing-box"
        if command -v jq >/dev/null; then
            jq -r '"  \(.inbounds|length) 个入站 · \([.inbounds[]|if .type=="shadowsocks" then 1 else (.users|length) end]|add // 0) 个账号 · \(.outbounds|length) 个出口"' \
                "$CONFIG_PATH" || warn "旧配置无法解析"
        fi
        printf '\n  1) 仅更新面板（默认，保留配置，不重启）\n'
        status_line 31 '  2)' '备份并重建全部配置（旧链接失效）'
        printf '\n  0) 退出\n\n请选择 [1]：'
        IFS= read -r reply || return 0
        case "$reply" in
            ""|1) panel_only; return ;;
            2) REBUILD=true ;;
            0) return 0 ;;
            *) err "无效选项"; return 1 ;;
        esac
    fi
    UNIT=/etc/systemd/system/sing-box.service
    if [[ "$OS" == alpine ]]; then UNIT=/etc/init.d/sing-box; fi
    TYPES=(shadowsocks hysteria2 tuic vless anytls)
    declare -gA ENABLED=() PORTS=() USED=()
    METHOD=2022-blake3-aes-128-gcm
    CUSTOM_IP=""; NODE_SUFFIX=""; SNI=""; PSK=""
    NEED_CERT=false; NEED_REALITY=false
    choose_protocols
    ask_settings
    panel_heading "安装依赖和核心"
    INSTALL_LOG=$(mktemp /var/log/sing-box-install.XXXXXX)
    info "日志文件 · $INSTALL_LOG"
    STAGE=""; PUBLISHING=false; WAS_ACTIVE=false; WAS_ENABLED=false
    trap finish_install EXIT
    trap 'exit 130' INT TERM HUP
    install_deps >> "$INSTALL_LOG" 2>&1
    lock_panel
    if ! $REBUILD && [[ -e "$CONFIG_PATH" ]]; then err "已检测到新的配置，请重新运行"; return 1; fi
    if ! command -v sing-box >/dev/null; then install_core >> "$INSTALL_LOG" 2>&1; fi
    version
    mkdir -p "$BASE"
    STAGE=$(mktemp -d "$BASE/.install.XXXXXX")
    MANAGED=(config.json .sb-meta.json .reality_pub .reality_sid .config_cache .protocols uris.txt certs/fullchain.pem certs/privkey.pem)
    panel_heading "生成并校验配置"
    make_candidates
    write_service
    publish_config
    setup_rotation || warn "日志轮换设置失败"
    ok "部署完成 · 输入 sb 打开管理面板"
    printf '\n  配置文件    %s\n  服务文件    %s\n' "$CONFIG_PATH" "$UNIT"
    panel_heading "客户端链接"
    count=$(jq '.inbounds|length' "$CONFIG_PATH")
    for ((i=0;i<count;i++)); do show_link "$i" 0 || warn "请在管理面板中查看链接"; done
}

installer_main "$@"
