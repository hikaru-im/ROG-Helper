#!/bin/sh
# Read-only health check for the installed App, privileged helper and bridge.
# The default command performs one fixed capability query through the real
# signed-App XPC path. ROG_HEALTH_SYSTEM_ROOT and ROG_HEALTH_SKIP_CAPABILITY=1
# support isolated fixture tests only. It also inspects the App's persistent
# fan-write audit journal. It never submits a thermal mode, reads a fan,
# installs files or touches EFI.
set -u
umask 022

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
helper_id=com.hikaru.rog-helper.bridge
helper_name=rog-helperd
helper_identifier=com.hikaru.rog-helper.bridge.helper
system_root=${ROG_HEALTH_SYSTEM_ROOT:-}
project_root=${ROG_HEALTH_PROJECT_ROOT:-}
launch_domain=${ROG_HEALTH_LAUNCH_DOMAIN:-system}
helper_dir=${system_root}/Library/PrivilegedHelperTools
launchd_dir=${system_root}/Library/LaunchDaemons
allow_list=$helper_dir/$helper_id.allow
launch_plist=$launchd_dir/$helper_id.plist
expected_os_check=${ROG_EXPECT_OS_CHECK:-on}
app_bundle=${ROG_HELPER_APP_BUNDLE:-$project_dir/ROG-Helper.app}
skip_capability=${ROG_HEALTH_SKIP_CAPABILITY:-0}
strict_warnings=${ROG_HEALTH_STRICT_WARNINGS:-0}
application_support_root=${ROG_HEALTH_APPLICATION_SUPPORT_ROOT:-}
if [ -z "$application_support_root" ]; then
    application_support_root="$HOME/Library/Application Support"
fi

if [ -n "$system_root" ] && [ "$skip_capability" != 1 ]; then
    printf '错误：ROG_HEALTH_SYSTEM_ROOT 只能与 ROG_HEALTH_SKIP_CAPABILITY=1 一起用于隔离测试。\n' >&2
    exit 2
fi
if [ -n "$project_root" ] && [ -z "$system_root" ]; then
    printf '错误：ROG_HEALTH_PROJECT_ROOT 只能与隔离 system root 一起用于 fixture。\n' >&2
    exit 2
fi
if [ -n "$project_root" ]; then
    case "$project_root" in
        /*) ;;
        *) project_root=$PWD/$project_root ;;
    esac
fi
case "$skip_capability" in
    0|1) ;;
    *)
        printf '错误：ROG_HEALTH_SKIP_CAPABILITY 只接受 0 或 1。\n' >&2
        exit 2
        ;;
esac
case "$strict_warnings" in
    0|1) ;;
    *)
        printf '错误：ROG_HEALTH_STRICT_WARNINGS 只接受 0 或 1。\n' >&2
        exit 2
        ;;
esac
case "$launch_domain" in
    system|fixture) ;;
    *)
        printf '错误：ROG_HEALTH_LAUNCH_DOMAIN 只接受 system 或 fixture。\n' >&2
        exit 2
        ;;
esac
if [ "$launch_domain" = fixture ] && \
   { [ -z "$system_root" ] || [ "$skip_capability" != 1 ]; }; then
    printf '错误：fixture launchd 域只能与隔离 system root 一起测试。\n' >&2
    exit 2
fi

usage() {
    printf '%s\n' \
        "用法: scripts/check-installation.sh [--local-only]" \
        "" \
        "只读检查正式 App、helper、允许清单、风扇写入审计、launchd 和 ACPI 能力握手。" \
        "--local-only 只检查本地文件与服务，不启动 CLI 或调用 ACPI；GUI 单独执行能力握手。" \
        "可用 ROG_HELPER_APP_BUNDLE 指定其他 App 包。" \
        "可用 ROG_EXPECT_OS_CHECK=on|off 指定期望值，默认 on。" \
        "ROG_HEALTH_STRICT_WARNINGS=1 会把审计 WARN 作为非零退出。" \
        "ROG_HEALTH_SYSTEM_ROOT、ROG_HEALTH_PROJECT_ROOT、ROG_HEALTH_SKIP_CAPABILITY=1" \
        "和 ROG_HEALTH_LAUNCH_DOMAIN=fixture 仅用于隔离测试。"
}

local_only=0
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --local-only) local_only=1 ;;
    "") ;;
    *) printf '未知参数：%s\n\n' "$1" >&2; usage >&2; exit 2 ;;
esac

case "$expected_os_check" in
    on|off) ;;
    *)
        printf '错误：ROG_EXPECT_OS_CHECK 只接受 on 或 off。\n' >&2
        exit 2
        ;;
esac

case "$app_bundle" in
    /*) ;;
    *) app_bundle=$PWD/$app_bundle ;;
esac

failures=0
warnings=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; failures=$((failures + 1)); }
warn() { printf 'WARN  %s\n' "$*"; warnings=$((warnings + 1)); }
check_file() {
    label=$1
    path=$2
    if [ -f "$path" ]; then pass "$label: $path"; else fail "$label 缺失: $path"; fi
}
check_owner_mode() {
    label=$1
    path=$2
    expected_mode=$3
    if [ ! -e "$path" ]; then
        return
    fi
    owner=$(stat -f '%Su:%Sg' "$path" 2>/dev/null || true)
    mode=$(stat -f '%Sp' "$path" 2>/dev/null || true)
    if [ "$owner" = root:wheel ] && [ "$mode" = "$expected_mode" ]; then
        pass "$label 权限: $owner $mode"
    elif [ -n "$system_root" ]; then
        if [ "$mode" = "$expected_mode" ]; then
            pass "$label 隔离检查模式: owner=$owner mode=$mode"
        else
            fail "$label 隔离检查权限异常: ${owner:-unknown} ${mode:-unknown}"
        fi
    else
        fail "$label 权限异常: ${owner:-unknown} ${mode:-unknown}，期望 root:wheel $expected_mode"
    fi
}

printf 'ROG-Helper 安装健康检查（只读）\n\n'

if [ ! -d "$app_bundle" ]; then
    fail "App 包缺失: $app_bundle"
else
    pass "App 包: $app_bundle"
fi
app_executable=$app_bundle/Contents/MacOS/rog-helper
app_info=$app_bundle/Contents/Info.plist
check_file "App 可执行文件" "$app_executable"
check_file "App Info.plist" "$app_info"

app_version=unknown
app_build=unknown
app_identifier=
app_cdhash=
if [ -f "$app_info" ]; then
    app_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app_info" 2>/dev/null || printf unknown)
    app_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app_info" 2>/dev/null || printf unknown)
fi
if [ -d "$app_bundle" ]; then
    signature=$(codesign -dvvv "$app_bundle" 2>&1 || true)
    app_identifier=$(printf '%s\n' "$signature" | sed -n 's/^Identifier=//p' | head -1)
    app_cdhash=$(printf '%s\n' "$signature" | sed -n 's/^CDHash=//p' | head -1)
    if codesign --verify --deep --strict "$app_bundle" >/dev/null 2>&1; then
        pass "App 签名完整：$app_version build $app_build"
    else
        fail "App 签名校验失败"
    fi
fi
if [ "$app_identifier" = com.hikaru.rog-helper ]; then
    pass "App identifier: $app_identifier"
else
    fail "App identifier 异常: ${app_identifier:-<none>}"
fi
case "$app_cdhash" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
        pass "App cdhash: $app_cdhash" ;;
    *) fail "App cdhash 无效: ${app_cdhash:-<none>}" ;;
esac

bundled_helper=$app_bundle/Contents/Library/PrivilegedHelperTools/$helper_name
installed_helper=$helper_dir/$helper_name
check_file "App 内 helper" "$bundled_helper"
check_file "已安装 helper" "$installed_helper"
check_owner_mode "已安装 helper" "$installed_helper" -rwxr-xr-x
if [ -f "$installed_helper" ]; then
    if codesign --verify --strict "$installed_helper" >/dev/null 2>&1; then
        installed_helper_identifier=$(codesign -dv --verbose=4 "$installed_helper" 2>&1 \
            | sed -n 's/^Identifier=//p' | head -1)
        installed_helper_cdhash=$(codesign -dv --verbose=4 "$installed_helper" 2>&1 \
            | sed -n 's/^CDHash=//p' | head -1)
        if [ "$installed_helper_identifier" = "$helper_identifier" ]; then
            case "$installed_helper_cdhash" in
                [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
                    pass "已安装 helper 独立签名：$installed_helper_identifier ($installed_helper_cdhash)"
                    ;;
                *)
                    fail "已安装 helper cdhash 无效：${installed_helper_cdhash:-<none>}" ;;
            esac
        else
            fail "已安装 helper identifier 异常：${installed_helper_identifier:-<none>}，期望 $helper_identifier"
        fi
    else
        fail "已安装 helper 缺失独立签名或签名校验失败"
    fi
fi
if [ -f "$bundled_helper" ] && [ -f "$installed_helper" ]; then
    if cmp -s "$bundled_helper" "$installed_helper"; then
        helper_hash=$(shasum -a 256 "$installed_helper" | awk '{print $1}')
        pass "helper 与 App 内副本一致：$helper_hash"
    else
        fail "已安装 helper 与 App 内副本不一致；App/helper 版本错配"
    fi
fi

check_file "允许清单" "$allow_list"
check_owner_mode "允许清单" "$allow_list" -rw-r--r--
parsed_allow=$(
    awk '
        BEGIN { bad = 0; hashes = 0; directive = 0 }
        {
            sub(/\r$/, "")
            sub(/^[[:space:]]+/, "")
            sub(/[[:space:]]+$/, "")
        }
        length($0) == 0 || $0 ~ /^#/ { next }
        {
            fields = split($0, value, /[[:space:]]+/)
            if (value[1] == "require-os-check") {
                if (directive || fields != 2 || (value[2] != "on" && value[2] != "off")) {
                    bad = 1
                } else {
                    directive = 1
                    print "directive " value[2]
                }
                next
            }
            if (fields != 1 || length($0) != 40 || $0 !~ /^[0-9a-f]+$/) {
                bad = 1
                next
            }
            hashes++
            print "hash " $0
        }
        END {
            if (bad || hashes != 1 || !directive) exit 1
        }
    ' "$allow_list" 2>/dev/null
)
if [ "$?" -eq 0 ]; then
    pass "允许清单格式严格，且只有一个精确 cdhash"
else
    fail "允许清单含通配符、重复/畸形配置或不是恰好一个 cdhash"
fi
allow_os_check=$(printf '%s\n' "$parsed_allow" | awk '$1 == "directive" {print $2}')
allow_cdhash=$(printf '%s\n' "$parsed_allow" | awk '$1 == "hash" {print $2}')
if [ -n "$allow_os_check" ] && [ "$allow_os_check" = "$expected_os_check" ]; then
    pass "require-os-check: $allow_os_check"
else
    fail "require-os-check 为 ${allow_os_check:-<missing>}，期望 $expected_os_check"
fi
if [ -n "$allow_cdhash" ] && [ "$allow_cdhash" = "$app_cdhash" ]; then
    pass "允许清单绑定当前 App cdhash"
else
    fail "允许清单 cdhash ${allow_cdhash:-<missing>} 与 App ${app_cdhash:-<missing>} 不匹配"
fi
if [ -f "$allow_list" ] && [ "$app_version" != unknown ] && [ "$app_build" != unknown ] && \
   sed -n '1p' "$allow_list" | grep -Fq "# ROG-Helper $app_version build $app_build; exact cdhash only."; then
    pass "允许清单记录版本与 App 一致"
else
    fail "允许清单版本记录与 App $app_version build $app_build 不一致"
fi

audit_file=$application_support_root/ROG-Helper/fan-write-audit.json
audit_state=clear
audit_detail=
if [ -e "$audit_file" ] && [ ! -f "$audit_file" ]; then
    audit_state=invalid
    audit_detail="状态路径不是普通文件"
elif [ -f "$audit_file" ]; then
    audit_result=$(/usr/bin/plutil -convert json -o - "$audit_file" 2>/dev/null) || {
        audit_state=invalid
        audit_detail="不是合法 JSON"
    }
    if [ "$audit_state" != invalid ]; then
        audit_parsed=$(printf '%s' "$audit_result" | /usr/bin/python3 -c '
import json, sys
try:
    value = json.load(sys.stdin)
    if not isinstance(value, dict) or value.get("version") != 1:
        raise ValueError
    outstanding = value.get("outstanding")
    restore = value.get("lastRestore")
    if not isinstance(outstanding, list) or len(outstanding) > 2:
        raise ValueError
    known = {0, 1}
    channels = set()
    open_curves = False
    states = {"dispatched", "submitted", "uncertain"}
    def is_uint(value, maximum):
        return type(value) is int and 0 <= value <= maximum
    def is_optional_uint(value, maximum):
        return value is None or is_uint(value, maximum)
    def is_number(value):
        return type(value) in {int, float}
    def is_optional_text(value):
        return value is None or isinstance(value, str)
    for entry in outstanding:
        if not isinstance(entry, dict):
            raise ValueError
        channel = entry.get("channel")
        source_mode = entry.get("sourceMode")
        factory_request_id = entry.get("factoryRequestID")
        request_id = entry.get("requestID")
        state = entry.get("state")
        updated_at = entry.get("updatedAt")
        detail = entry.get("detail")
        if (not is_uint(channel, 0xffffffff) or channel not in known
                or channel in channels or state not in states
                or not is_uint(source_mode, 2)
                or not is_uint(factory_request_id, 0xffffffffffffffff)
                or not is_optional_uint(request_id, 0xffffffffffffffff)
                or not is_number(updated_at)
                or not is_optional_text(detail)):
            raise ValueError
        channels.add(channel)
        open_curves = True
    open_restore = False
    if restore is not None:
        if not isinstance(restore, dict):
            raise ValueError
        mode = restore.get("mode")
        state = restore.get("state")
        updated_at = restore.get("updatedAt")
        detail = restore.get("detail")
        if (not is_uint(mode, 2) or state not in states
                or not is_number(updated_at) or not is_optional_text(detail)):
            raise ValueError
        open_restore = state != "submitted"
    print("normal" if open_curves or open_restore else "clear")
except Exception:
    sys.exit(1)
' 2>/dev/null) || {
            audit_state=invalid
            audit_detail="结构无效"
        }
        if [ "$audit_state" != invalid ]; then
            case "$audit_parsed" in
                clear) audit_state=clear ;;
                normal) audit_state=normal ;;
                *)
                    audit_state=invalid
                    audit_detail="无法分类" ;;
            esac
        fi
    fi
fi
case "$audit_state" in
    clear)
        pass "风扇写入审计：没有未解决记录" ;;
    normal)
        pass "风扇写入审计：有自定义曲线记录；不锁定写入，切换性能模式即回到厂家曲线" ;;
    invalid)
        fail "风扇写入审计无法安全解析（${audit_detail}）：$audit_file" ;;
    *)
        fail "风扇写入审计状态未知：$audit_state" ;;
esac

check_file "launchd plist" "$launch_plist"
check_owner_mode "launchd plist" "$launch_plist" -rw-r--r--
if [ -f "$launch_plist" ]; then
    launch_program=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$launch_plist" 2>/dev/null || true)
    launch_service=$(/usr/libexec/PlistBuddy -c "Print :MachServices:$helper_id" "$launch_plist" 2>/dev/null || true)
    run_at_load=$(/usr/libexec/PlistBuddy -c 'Print :RunAtLoad' "$launch_plist" 2>/dev/null || true)
    keep_alive=$(/usr/libexec/PlistBuddy -c 'Print :KeepAlive' "$launch_plist" 2>/dev/null || true)
    if [ "$launch_program" = "$installed_helper" ] && [ "$launch_service" = true ] && \
       [ "$run_at_load" = true ] && [ "$keep_alive" = true ]; then
        pass "launchd 配置指向已安装 helper，并启用 RunAtLoad/KeepAlive"
    else
        fail "launchd 配置异常（program=${launch_program:-<none>} service=${launch_service:-<none>} load=${run_at_load:-<none>} keep=${keep_alive:-<none>}）"
    fi
    template_plist=${project_root:-$project_dir}/scripts/$helper_id.plist
    if cmp -s "$template_plist" "$launch_plist"; then
        pass "launchd plist 与项目模板一致"
    else
        fail "launchd plist 与项目模板不一致"
    fi
fi

if [ "$launch_domain" = fixture ]; then
    pass "隔离检查 launchd 状态：由 fixture 提供"
else
    launch_state=$(launchctl print "system/$helper_id" 2>&1 || true)
    launch_pid=$(printf '%s\n' "$launch_state" | sed -n 's/^[[:space:]]*pid = //p' | head -1)
    if printf '%s\n' "$launch_state" | grep -Eq '^[[:space:]]*state = running$' && \
       [ -n "$launch_pid" ] && [ "$launch_pid" -gt 1 ] 2>/dev/null; then
        pass "launchd 服务运行中：pid $launch_pid"
    else
        fail "launchd 服务未运行或没有有效 PID"
    fi
fi

capability_output=
if [ "$local_only" = 1 ]; then
    printf 'SKIP  ACPI 能力握手：仅本地检查，未调用固件\n'
elif [ "$skip_capability" = 1 ]; then
    pass "只读 ACPI 握手：隔离测试中跳过"
elif [ -x "$app_executable" ]; then
    set +e
    capability_output=$("$app_executable" performance-capability 2>&1)
    capability_status=$?
    set -e
    if [ "$capability_status" -eq 0 ] && printf '%s\n' "$capability_output" | grep -q '0x00010003'; then
        pass "正式 App 只读握手成功，固件能力 0x00010003"
    else
        fail "正式 App 只读握手失败（exit=${capability_status}）：${capability_output}"
    fi
else
    fail "跳过只读握手：App 可执行文件不可执行"
fi

printf '\n'
if [ "$local_only" = 1 ]; then
    printf '范围：仅本地安装文件与服务；不代表 ACPI 连接或硬件策略生效。\n'
fi
if [ "$failures" -eq 0 ] && { [ "$warnings" -eq 0 ] || [ "$strict_warnings" != 1 ]; }; then
    printf '结果：PASS（%s build %s，%d 项警告）\n' \
        "$app_version" "$app_build" "$warnings"
    exit 0
fi
if [ "$failures" -eq 0 ]; then
    printf '结果：需要处理（%d 项警告；严格模式把警告视为失败）\n' "$warnings"
    exit 1
fi
printf '结果：FAIL（%d 项失败，%d 项警告）\n' "$failures" "$warnings"
exit 1
