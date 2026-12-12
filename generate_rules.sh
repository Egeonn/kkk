#!/usr/bin/env bash

set -uo pipefail

source_list="./ruleset_sources"
output_dir="./ruleset_txt"
work_dir=$(mktemp -d)
cache_dir="$work_dir/cache"
temp_file="$work_dir/group.tmp"
drop_file="$work_dir/dropped.tmp"

declare -A active_groups=()
group_name=""
group_raw_count=0
group_failed=false
has_changes=false
has_errors=false

mkdir -p "$output_dir" "$cache_dir"

cleanup() {
    rm -rf "$work_dir"
}
trap cleanup EXIT

trim() {
    local s="$1"
    s="${s//$'\r'/}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

process_rules() {
    local infile="$1"
    local drop_log="$2"

    LC_ALL=C sed -E \
        -e '1s/^\xef\xbb\xbf//' \
        -e 's/\r$//' \
        -e 's/\xef\xbc\x8c/,/g' \
        -e 's/^[[:space:]]*\xe2\x80\xa2[[:space:]]+//' \
        "$infile" | \
    LC_ALL=C awk -v sq="'" -v drop_log="$drop_log" '
    BEGIN {
        alias["HOST"]         = "DOMAIN"
        alias["HOST-SUFFIX"]  = "DOMAIN-SUFFIX"
        alias["HOST-KEYWORD"] = "DOMAIN-KEYWORD"
        alias["DEST-PORT"]    = "DST-PORT"
        alias["IP6-CIDR"]     = "IP-CIDR6"

        no_resolve_type["IP-CIDR"]  = 1
        no_resolve_type["IP-CIDR6"] = 1
        no_resolve_type["IP-ASN"]   = 1
        no_resolve_type["GEOIP"]    = 1
    }

    function trim(s) {
        sub(/^[[:space:]]+/, "", s)
        sub(/[[:space:]]+$/, "", s)
        return s
    }

    function drop(raw, reason) {
        if (drop_log != "") {
            print "[" reason "] " raw >> drop_log
        }
    }

    function is_excluded_domain(d) {
        return (d == "skk.moe" || d ~ /\.skk\.moe$/)
    }

    function valid_domain(s, allow_single,    n, labels, i, lb, tld) {
        s = tolower(s)
        if (s == "" || length(s) > 253) return ""
        if (s ~ /^\./ || s ~ /\.$/ || index(s, "..") > 0) return ""
        n = split(s, labels, ".")
        if (!allow_single && n < 2) return ""
        for (i = 1; i <= n; i++) {
            lb = labels[i]
            if (lb == "" || length(lb) > 63) return ""
            if (lb !~ /^[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?$/) return ""
        }
        tld = labels[n]
        if (tld ~ /^[0-9]+$/) return ""
        return s
    }

    function valid_wildcard(s) {
        s = tolower(s)
        if (s == "" || length(s) > 253) return ""
        if (s ~ /^\./ || s ~ /\.$/ || index(s, "..") > 0) return ""
        if (s !~ /^[a-z0-9._*?-]+$/) return ""
        if (index(s, ".") == 0 && index(s, "*") == 0 && index(s, "?") == 0) return ""
        return s
    }

    function valid_ipv4(s,    n, p, ip, mask, oct, i, v) {
        n = split(s, p, "/")
        if (n > 2) return ""
        ip = p[1]
        mask = (n == 2) ? p[2] : "32"
        if (mask !~ /^[0-9]+$/ || mask + 0 < 0 || mask + 0 > 32) return ""
        if (split(ip, oct, ".") != 4) return ""
        for (i = 1; i <= 4; i++) {
            if (oct[i] !~ /^[0-9]+$/ || length(oct[i]) > 3) return ""
            if (length(oct[i]) > 1 && substr(oct[i], 1, 1) == "0") return ""
            v = oct[i] + 0
            if (v < 0 || v > 255) return ""
        }
        return ip "/" (mask + 0)
    }

    function valid_ipv6(s,    n, p, ip, mask, halves, left, right, nl, nr, i, g, ng) {
        n = split(s, p, "/")
        if (n > 2) return ""
        ip = tolower(p[1])
        mask = (n == 2) ? p[2] : "128"
        if (mask !~ /^[0-9]+$/ || mask + 0 < 0 || mask + 0 > 128) return ""
        if (ip !~ /^[0-9a-f:]+$/ || index(ip, ":") == 0) return ""
        if (index(ip, ":::") > 0) return ""
        if (index(ip, "::") > 0) {
            if (split(ip, halves, "::") != 2) return ""
            if (halves[1] ~ /^:/ || halves[1] ~ /:$/ || halves[2] ~ /^:/ || halves[2] ~ /:$/) return ""
            nl = (halves[1] == "") ? 0 : split(halves[1], left, ":")
            nr = (halves[2] == "") ? 0 : split(halves[2], right, ":")
            if (nl + nr > 7) return ""
            for (i = 1; i <= nl; i++) if (left[i] !~ /^[0-9a-f]+$/ || length(left[i]) > 4) return ""
            for (i = 1; i <= nr; i++) if (right[i] !~ /^[0-9a-f]+$/ || length(right[i]) > 4) return ""
        } else {
            if (ip ~ /^:/ || ip ~ /:$/) return ""
            ng = split(ip, g, ":")
            if (ng != 8) return ""
            for (i = 1; i <= ng; i++) if (g[i] !~ /^[0-9a-f]+$/ || length(g[i]) > 4) return ""
        }
        return ip "/" (mask + 0)
    }

    function valid_port(s,    n, p, a, b) {
        n = split(s, p, "-")
        if (n == 1) {
            if (p[1] !~ /^[0-9]+$/) return ""
            a = p[1] + 0
            return (a >= 1 && a <= 65535) ? (a "") : ""
        }
        if (n == 2) {
            if (p[1] !~ /^[0-9]+$/ || p[2] !~ /^[0-9]+$/) return ""
            a = p[1] + 0; b = p[2] + 0
            return (a >= 1 && b <= 65535 && a <= b) ? (a "-" b) : ""
        }
        return ""
    }

    function parse_logic_expr(rest,    i, len, ch, depth, end_pos, expr, tail) {
        if (substr(rest, 1, 1) != "(") return ""
        len = length(rest)
        depth = 0
        end_pos = 0
        for (i = 1; i <= len; i++) {
            ch = substr(rest, i, 1)
            if (ch == "(") {
                depth++
            } else if (ch == ")") {
                depth--
                if (depth < 0) return ""
                if (depth == 0) {
                    end_pos = i
                    break
                }
            }
        }
        if (end_pos == 0 || depth != 0) return ""
        tail = trim(substr(rest, end_pos + 1))
        # 允许尾部为空或紧跟 ",策略名"，拦截缺失外层括号的异常写法
        if (tail != "" && (substr(tail, 1, 1) != "," || index(tail, "(") > 0 || index(tail, ")") > 0)) {
            return ""
        }
        expr = substr(rest, 1, end_pos)
        gsub(/[[:space:]]*,[[:space:]]*/, ",", expr)
        gsub(/\([[:space:]]+/, "(", expr)
        gsub(/[[:space:]]+\)/, ")", expr)
        return expr
    }

    {
        raw = $0
        s = raw

        sub(/[[:space:]]+(#|\/\/).*$/, "", s)
        s = trim(s)

        if (s == "" || s ~ /^(#|\/\/|;)/ || s ~ /^[#=*-]+$/ || s ~ /^(EOF|payload:|rules:)$/) {
            next
        }

        sub(/^[-*][[:space:]]+/, "", s)
        if ((substr(s, 1, 1) == sq && substr(s, length(s), 1) == sq) ||
            (substr(s, 1, 1) == "\"" && substr(s, length(s), 1) == "\"")) {
            s = substr(s, 2, length(s) - 2)
        }
        s = trim(s)
        if (s == "" || s ~ /^(#|\/\/|;)/) next

        # 情况 1：纯文本裸规则
        idx = index(s, ",")
        if (idx == 0) {
            if (substr(s, 1, 2) == "+." || substr(s, 1, 1) == ".") {
                sub(/^\+?\./, "", s)
                v = valid_domain(s, 1)
                if (v == "") { drop(raw, "畸形后缀"); next }
                if (is_excluded_domain(v)) next
                print "DOMAIN-SUFFIX," v
                next
            }
            if ((v = valid_ipv4(s)) != "") { print "IP-CIDR," v; next }
            if ((v = valid_ipv6(s)) != "") { print "IP-CIDR6," v; next }
            if ((v = valid_domain(s, 0)) != "") {
                if (is_excluded_domain(v)) next
                print "DOMAIN," v
                next
            }
            if ((index(s, "*") > 0 || index(s, "?") > 0) && (v = valid_wildcard(s)) != "") {
                print "DOMAIN-WILDCARD," v
                next
            }
            drop(raw, "无法识别的裸行")
            next
        }

        # 情况 2：逻辑复合规则（AND / OR / NOT）
        rtype = toupper(trim(substr(s, 1, idx - 1)))
        if (rtype in alias) rtype = alias[rtype]
        if (rtype == "AND" || rtype == "OR" || rtype == "NOT") {
            rest = trim(substr(s, idx + 1))
            v = parse_logic_expr(rest)
            if (v == "") { drop(raw, "畸形逻辑规则"); next }
            print rtype "," v
            next
        }

        # 情况 3：普通多列规则（剥离策略名，按需保留 no-resolve）
        nf = split(s, f, ",")
        val = trim(f[2])

        if (val == "") {
            drop(raw, "规则值为空")
            next
        }

        has_nr = 0
        for (i = 3; i <= nf; i++) {
            if (tolower(trim(f[i])) == "no-resolve") {
                has_nr = 1
            }
        }
        suffix = (has_nr && (rtype in no_resolve_type)) ? ",no-resolve" : ""

        if (rtype == "DOMAIN") {
            v = valid_domain(val, 0)
            if (v == "") { drop(raw, "畸形DOMAIN"); next }
            if (is_excluded_domain(v)) next
            print "DOMAIN," v
        } else if (rtype == "DOMAIN-SUFFIX") {
            sub(/^\+?\./, "", val)
            v = valid_domain(val, 1)
            if (v == "") { drop(raw, "畸形SUFFIX"); next }
            if (is_excluded_domain(v)) next
            print "DOMAIN-SUFFIX," v
        } else if (rtype == "DOMAIN-KEYWORD") {
            v = tolower(val)
            if (v !~ /^[a-z0-9._-]+$/) { drop(raw, "畸形KEYWORD"); next }
            if (is_excluded_domain(v)) next
            print "DOMAIN-KEYWORD," v
        } else if (rtype == "DOMAIN-WILDCARD") {
            v = valid_wildcard(val)
            if (v == "") { drop(raw, "畸形WILDCARD"); next }
            print "DOMAIN-WILDCARD," v
        } else if (rtype == "IP-CIDR") {
            v = valid_ipv4(val)
            if (v == "") { drop(raw, "畸形IPv4"); next }
            print "IP-CIDR," v suffix
        } else if (rtype == "IP-CIDR6") {
            v = valid_ipv6(val)
            if (v == "") { drop(raw, "畸形IPv6"); next }
            print "IP-CIDR6," v suffix
        } else if (rtype == "SRC-IP-CIDR") {
            v = valid_ipv4(val)
            if (v == "") v = valid_ipv6(val)
            if (v == "") { drop(raw, "畸形SRC-IP"); next }
            print "SRC-IP-CIDR," v
        } else if (rtype == "IP-ASN") {
            if (val !~ /^[0-9]+$/ || val + 0 <= 0) { drop(raw, "畸形ASN"); next }
            print "IP-ASN," (val + 0) suffix
        } else if (rtype == "GEOIP") {
            v = toupper(val)
            if (v !~ /^[A-Z]+$/ || length(v) < 2 || length(v) > 16) { drop(raw, "畸形GEOIP"); next }
            print "GEOIP," v suffix
        } else if (rtype == "GEOSITE") {
            v = tolower(val)
            if (v !~ /^[a-z0-9!@_-]+$/) { drop(raw, "畸形GEOSITE"); next }
            print "GEOSITE," v
        } else if (rtype == "DST-PORT" || rtype == "SRC-PORT") {
            v = valid_port(val)
            if (v == "") { drop(raw, "畸形端口"); next }
            print rtype "," v
        } else if (rtype == "PROCESS-NAME" || rtype == "PROCESS-PATH" || rtype == "USER-AGENT") {
            if (val ~ /[[:cntrl:]]/) { drop(raw, "含控制字符"); next }
            print rtype "," val
        } else {
            drop(raw, "不支持类型:" rtype)
        }
    }
    '
}

fetch_url() {
    local url="$1"
    local key
    key=$(printf '%s' "$url" | sha256sum | awk '{print $1}')
    local cached="$cache_dir/$key"

    if [[ -f "$cached" ]]; then
        printf '%s' "$cached"
        return 0
    fi

    local dl="$cached.part"
    if ! curl -fsSL --retry 3 --retry-delay 2 \
        --connect-timeout 10 --max-time 60 \
        "$url" -o "$dl"; then
        rm -f "$dl"
        return 1
    fi

    if [[ ! -s "$dl" ]] || head -n 5 "$dl" | grep -qiE '<!doctype[[:space:]]+html|<html'; then
        rm -f "$dl"
        return 1
    fi

    mv "$dl" "$cached"
    printf '%s' "$cached"
}

save_group() {
    local name="$1"
    local input="$2"
    local raw_count="$3"

    if [[ "$group_failed" == "true" ]]; then
        echo "🚫 $name: 存在下载失败的上游源，跳过写入以保留旧文件"
        has_errors=true
        return 1
    fi

    if [[ ! -s "$input" ]]; then
        echo "🚫 $name: 清洗后无有效规则，跳过写入"
        has_errors=true
        return 1
    fi

    local output="$output_dir/${name}.txt"
    local sorted="$work_dir/sorted.tmp"
    local old_sorted="$work_dir/old_sorted.tmp"

    local valid_count dropped_count skipped_count final_count dedup_count
    valid_count=$(wc -l < "$input")
    dropped_count=$(wc -l < "$drop_file")
    skipped_count=$((raw_count - valid_count - dropped_count))
    (( skipped_count < 0 )) && skipped_count=0

    if [[ "$dropped_count" -gt 0 ]]; then
        echo "  ⚠️  拦截畸形/不支持规则 ${dropped_count} 行（示例前 5 条）："
        head -n 5 "$drop_file" | sed 's/^/     /'
    fi

    LC_ALL=C sort -u "$input" > "$sorted"
    final_count=$(wc -l < "$sorted")
    dedup_count=$((valid_count - final_count))

    local stats="原始 $raw_count 行，注释/空行 $skipped_count 行，拦截 $dropped_count 行，去重 $dedup_count 条，最终 $final_count 条"

    if [[ -f "$output" ]]; then
        LC_ALL=C awk '!/^(#|$)/' "$output" | LC_ALL=C sort -u > "$old_sorted"
        if cmp -s "$old_sorted" "$sorted"; then
            echo "⏭️  $name: 无变化 ($stats)"
            return 0
        else
            echo "📝 $name: 有更新"
            has_changes=true
        fi
    else
        echo "📝 $name: 首次生成"
        has_changes=true
    fi

    {
        echo "# Merged RuleSet for $name"
        echo "# Generated at $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
        echo "# Total Rules: $final_count"
        echo ""
        cat "$sorted"
    } > "$output"

    echo "✅ $name: $stats"
}

cleanup_removed_groups() {
    local f fname
    local removed_count=0

    shopt -s nullglob
    for f in "$output_dir"/*.txt; do
        fname=$(basename -- "$f" .txt)
        if [[ -z "${active_groups["$fname"]+x}" ]]; then
            rm -f "$f"
            echo "🗑️  删除已移除分组的旧文件：$f"
            has_changes=true
            removed_count=$((removed_count + 1))
        fi
    done
    shopt -u nullglob

    if [[ "$removed_count" -gt 0 ]]; then
        echo "🧹 共清理 ${removed_count} 个已移除分组的旧文件"
    fi
}

while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line=$(trim "$raw_line")
    [[ -z "$line" || "$line" == \#* ]] && continue

    if [[ "$line" == \[*\] ]]; then
        [[ -n "$group_name" ]] && save_group "$group_name" "$temp_file" "$group_raw_count"
        group_name=$(trim "${line:1:${#line}-2}")
        if [[ -z "$group_name" ]]; then
            echo "⚠️  忽略空分组名"
            continue
        fi

        active_groups["$group_name"]=1
        : > "$temp_file"
        : > "$drop_file"
        group_raw_count=0
        group_failed=false

        echo ""
        echo "═══════════════════════════════════"
        echo "📁 开始分组：$group_name"
        echo "═══════════════════════════════════"
        continue
    fi

    if [[ -z "$group_name" ]]; then
        echo "⚠️  忽略未归属分组的行：$line"
        continue
    fi

    echo "⬇️  下载：$line"
    if ! cached_file=$(fetch_url "$line"); then
        echo "  ❌ 下载失败或返回无效内容"
        group_failed=true
        continue
    fi

    process_rules "$cached_file" "$drop_file" >> "$temp_file"

    rule_count=$(awk 'END{print NR}' "$cached_file")
    echo "  📊 原始行数：$rule_count 行"
    group_raw_count=$((group_raw_count + rule_count))
done < "$source_list"

[[ -n "$group_name" ]] && save_group "$group_name" "$temp_file" "$group_raw_count"

echo ""
echo "═══════════════════════════════════"
if [[ "${#active_groups[@]}" -eq 0 ]]; then
    echo "🚫 未在 $source_list 中解析到任何有效分组，中止流程"
    has_errors=true
elif [[ "$has_errors" != "true" ]]; then
    cleanup_removed_groups
fi
echo "所有规则集处理完成"
echo "═══════════════════════════════════"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "has_changes=$has_changes" >> "$GITHUB_OUTPUT"
fi

if [[ "$has_errors" == "true" ]]; then
    echo "❌ 存在失败分组，终止流程（避免推送残缺规则）"
    exit 1
fi

if [[ "$has_changes" == "true" ]]; then
    echo "检测到变化，需要提交"
else
    echo "无变化，无需提交"
fi
