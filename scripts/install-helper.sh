#!/bin/sh
# Installs the privileged ROG performance helper (rog-helperd).
#
# Installation requires root. `--preflight` validates the exact App/helper batch
# without root and without changing any system file. Installation copies the
# daemon into /Library/PrivilegedHelperTools, records the App's cdhash in the
# allow-list, installs the launchd plist and bootstraps the job. It never loads
# a kext, never touches the EFI partition and never submits a thermal mode.
set -eu
umask 022

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# When shipped inside ROG-Helper.app (Contents/Resources/Installation/scripts),
# the installer only installs the App bundle that contains it.
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
bundled_app=
case "$script_dir" in
    */*.app/Contents/Resources/Installation/scripts)
        bundled_app=${script_dir%/Contents/Resources/Installation/scripts} ;;
esac
helper_id=com.hikaru.rog-helper.bridge
helper_name=rog-helperd
helper_identifier=com.hikaru.rog-helper.bridge.helper
plist_name=$helper_id.plist
real_helper_dir=/Library/PrivilegedHelperTools
real_launchd_dir=/Library/LaunchDaemons
fixture_root=${ROG_HELPER_FIXTURE_ROOT:-}
fixture_launchctl=${ROG_HELPER_FIXTURE_LAUNCHCTL:-}
fixture_health_script=${ROG_HELPER_FIXTURE_HEALTH_SCRIPT:-}
fixture_chown=${ROG_HELPER_FIXTURE_CHOWN:-}
fixture_allow_chmod=${ROG_HELPER_FIXTURE_ALLOW_CHMOD:-}
backup_root_override=${ROG_HELPER_BACKUP_ROOT:-}

usage() {
    cat <<EOF
用法：
  $0 --preflight   仅验证 App、helper 签名和安装参数；不需要 root，不修改系统
  sudo $0          安装或更新 helper

可用 ROG_HELPER_APP_BUNDLE 指定绝对路径 App。
该覆盖仅用于 --preflight；真实安装只接受项目路径 ROG-Helper.app。
可用 ROG_REQUIRE_OS_CHECK=on|off 选择 OS 逐消息复检，默认 off。
EOF
}

mode=install
case "${1:-}" in
    "") ;;
    --preflight) mode=preflight ;;
    -h|--help) usage; exit 0 ;;
    *)
        echo "错误：未知参数：$1" >&2
        usage >&2
        exit 2
        ;;
esac
if [ "$mode" = install ] && [ "$(id -u)" -ne 0 ]; then
    if [ -z "$fixture_root" ]; then
        echo "请用 sudo 运行安装，或先运行 $0 --preflight：" >&2
        echo "  $0 --preflight" >&2
        echo "  sudo $0" >&2
        exit 1
    fi
fi

fixture_mode=0
if [ -n "$fixture_root" ]; then
    if [ "$(id -u)" -eq 0 ]; then
        echo "错误：fixture 安装根不能以 root 使用。" >&2
        exit 1
    fi
    case "$fixture_root" in
        /*) ;;
        *)
            echo "错误：ROG_HELPER_FIXTURE_ROOT 必须是绝对路径。" >&2
            exit 1
            ;;
    esac
    fixture_root=$(CDPATH= cd -- "$fixture_root" 2>/dev/null && pwd -P) || {
        echo "错误：fixture 安装根不存在：$ROG_HELPER_FIXTURE_ROOT" >&2
        exit 1
    }
    case "$fixture_root" in
        /tmp/*|/private/tmp/*|/var/folders/*|/private/var/folders/*) ;;
        *)
            echo "错误：fixture 安装根必须位于临时目录。" >&2
            exit 1
            ;;
    esac
    case "$fixture_launchctl" in
        /*) ;;
        *)
            echo "错误：fixture 模式需要绝对路径 ROG_HELPER_FIXTURE_LAUNCHCTL。" >&2
            exit 1
            ;;
    esac
    if [ ! -x "$fixture_launchctl" ]; then
        echo "错误：fixture launchctl 包装器不可执行：$fixture_launchctl" >&2
        exit 1
    fi
    case "$fixture_chown" in
        "") ;;
        /*)
            if [ ! -x "$fixture_chown" ]; then
                echo "错误：fixture chown 包装器不可执行：$fixture_chown" >&2
                exit 1
            fi
            ;;
        *)
            echo "错误：fixture chown 包装器必须是绝对路径。" >&2
            exit 1
            ;;
    esac
    case "$fixture_allow_chmod" in
        "") ;;
        /*)
            if [ ! -x "$fixture_allow_chmod" ]; then
                echo "错误：fixture allowlist chmod 包装器不可执行：$fixture_allow_chmod" >&2
                exit 1
            fi
            ;;
        *)
            echo "错误：fixture allowlist chmod 包装器必须是绝对路径。" >&2
            exit 1
            ;;
    esac
    if [ -n "$fixture_health_script" ]; then
        case "$fixture_health_script" in
            /*) ;;
            *)
                echo "错误：fixture 健康检查脚本必须是绝对路径。" >&2
                exit 1
                ;;
        esac
        if [ ! -x "$fixture_health_script" ]; then
            echo "错误：fixture 健康检查脚本不可执行：$fixture_health_script" >&2
            exit 1
        fi
    fi
    fixture_mode=1
    helper_dir=$fixture_root/Library/PrivilegedHelperTools
    launchd_dir=$fixture_root/Library/LaunchDaemons
    launchctl_cmd=$fixture_launchctl
else
    helper_dir=$real_helper_dir
    launchd_dir=$real_launchd_dir
    launchctl_cmd=launchctl
fi
allow_list=$helper_dir/$helper_id.allow

app_bundle=${ROG_HELPER_APP_BUNDLE:-${bundled_app:-$project_dir/ROG-Helper.app}}
case "$app_bundle" in
    /*) ;;
    *)
        echo "错误：ROG_HELPER_APP_BUNDLE 必须是绝对路径" >&2
        exit 1
        ;;
esac
if [ ! -d "$app_bundle" ]; then
    echo "错误：App 包不存在：${app_bundle}；未修改 helper 或允许清单" >&2
    exit 1
fi
helper_source=$app_bundle/Contents/Library/PrivilegedHelperTools/$helper_name
if [ ! -x "$helper_source" ]; then
    echo "错误：App 内缺少可执行 helper：${helper_source}；不会回退到 .build" >&2
    echo "请先运行 $project_dir/build-app.sh。" >&2
    exit 1
fi
if ! codesign --verify --strict "$helper_source" >/dev/null 2>&1; then
    echo "错误：helper 缺失独立签名或签名无效：${helper_source}；未修改 helper 或允许清单" >&2
    echo "请运行 $project_dir/build-app.sh 重新构建 App。" >&2
    exit 1
fi
if ! codesign --verify --deep --strict "$app_bundle" >/dev/null 2>&1; then
    echo "错误：App 包签名校验失败，或嵌套 helper 已改动：${app_bundle}；未修改 helper 或允许清单" >&2
    echo "请重新运行 $project_dir/build-app.sh，先签 helper 再签 App。" >&2
    exit 1
fi
helper_source_identifier=$(codesign -dv --verbose=4 "$helper_source" 2>&1 \
    | sed -n 's/^Identifier=//p' | head -1)
helper_source_cdhash=$(codesign -dv --verbose=4 "$helper_source" 2>&1 \
    | sed -n 's/^CDHash=//p' | head -1)
case "$helper_source_cdhash" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *)
        echo "错误：无法读取 helper 的 40 位 cdhash：${helper_source}；未修改 helper 或允许清单" >&2
        exit 1
        ;;
esac
if [ "$helper_source_identifier" != "$helper_identifier" ]; then
    echo "错误：helper identifier 为 ${helper_source_identifier:-<none>}，期望 ${helper_identifier}；未修改 helper 或允许清单" >&2
    exit 1
fi

cdhash=$(codesign -dv --verbose=4 "$app_bundle" 2>&1 | awk -F= '/^CDHash=/{print tolower($2)}')
case "$cdhash" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *)
        echo "错误：无法从 $app_bundle 读取 40 位 cdhash；未修改 helper 或允许清单" >&2
        exit 1
        ;;
esac
allow_entry=$cdhash
app_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
    "$app_bundle/Contents/Info.plist" 2>/dev/null || printf 'unknown')
app_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' \
    "$app_bundle/Contents/Info.plist" 2>/dev/null || printf 'unknown')
require_os_check=${ROG_REQUIRE_OS_CHECK:-off}
case "$require_os_check" in
    on|off) ;;
    *)
        echo "错误：ROG_REQUIRE_OS_CHECK 只接受 on 或 off；未修改 helper 或允许清单" >&2
        exit 1
        ;;
esac

helper_source_sha=$(shasum -a 256 "$helper_source" | awk '{print $1}')
app_executable_sha=$(shasum -a 256 "$app_bundle/Contents/MacOS/rog-helper" | awk '{print $1}')
if [ "$mode" = preflight ]; then
    echo "预检通过（未修改任何系统文件）"
    echo "  app       : $app_bundle ($app_version build $app_build)"
    echo "  app-cdhash: $allow_entry"
    echo "  app-sha256: $app_executable_sha"
    echo "  helper    : $helper_source"
    echo "  helper-id : $helper_source_identifier (cdhash $helper_source_cdhash)"
    echo "  helper-sha256: $helper_source_sha"
    echo "  os-check  : $require_os_check"
    exit 0
fi

allowed_fixture_app=$fixture_root/ROG-Helper.app
app_bundle_normalized=$(CDPATH= cd -- "$app_bundle" && pwd -P)
project_app_normalized=$(CDPATH= cd -- "$project_dir/ROG-Helper.app" 2>/dev/null && pwd -P || true)
allowed_fixture_app_normalized=$(CDPATH= cd -- "$allowed_fixture_app" 2>/dev/null && pwd -P || true)
if [ -n "$bundled_app" ]; then
    if [ "$app_bundle_normalized" != "$bundled_app" ]; then
        echo "错误：App 内置安装程序只安装其所在的 App：$bundled_app" >&2
        echo "未修改 helper、允许清单或 launchd。" >&2
        exit 1
    fi
elif [ "$app_bundle" != "$project_dir/ROG-Helper.app" ] && \
   [ "$app_bundle_normalized" != "$project_app_normalized" ] && \
   { [ "$fixture_mode" != 1 ] || \
     [ "$app_bundle_normalized" != "$allowed_fixture_app_normalized" ]; }; then
    echo "错误：真实安装只接受项目路径 App：$project_dir/ROG-Helper.app" >&2
    if [ "$fixture_mode" = 1 ]; then
        echo "fixture 安装只接受：$allowed_fixture_app" >&2
    fi
    echo "外部候选只可先运行 --preflight；确认后须先放入项目路径，且不得覆盖正在使用的 App。" >&2
    echo "未修改 helper、允许清单或 launchd。" >&2
    exit 1
fi

installed_helper=$helper_dir/$helper_name
installed_plist=$launchd_dir/$plist_name
installed_allow=$allow_list

if [ "$fixture_mode" = 1 ]; then
    backup_root=${backup_root_override:-$fixture_root/Backups}
    owner_args=fixture-owner
    chown_cmd=$fixture_chown
    allow_chmod_cmd=${fixture_allow_chmod:-chmod}
else
    timestamp=$(date '+%Y%m%d-%H%M%S')
    if [ -n "$bundled_app" ]; then
        # Never write backups into the signed App bundle.
        default_backup_parent="/Library/Application Support/ROG-Helper/Backups"
    else
        default_backup_parent=$project_dir/../Backups
    fi
    backup_root=${backup_root_override:-$default_backup_parent}/ROG-Helper-$timestamp-before-helper-install-$$
    owner_args=root:wheel
    chown_cmd=chown
    allow_chmod_cmd=chmod
fi
case "$backup_root" in
    /*) ;;
    *)
        echo "错误：备份目录必须是绝对路径。" >&2
        exit 1
        ;;
esac
. "$project_dir/scripts/helper-path-safety.sh"
for managed_path in "$installed_helper" "$installed_allow" "$installed_plist" "$backup_root"; do
    if ! rog_reject_symlink_components "$managed_path"; then
        echo "错误：受管路径或备份路径包含符号链接；未修改系统" >&2
        exit 1
    fi
done
if [ -e "$backup_root" ] || [ -L "$backup_root" ]; then
    echo "错误：备份目录已存在，拒绝覆盖：$backup_root" >&2
    exit 1
fi
had_helper=0
had_allow=0
had_plist=0
managed_service_was_loaded=0
for existing in "$installed_helper" "$installed_allow" "$installed_plist"; do
    if [ -e "$existing" ] && [ ! -f "$existing" ]; then
        echo "错误：待备份路径不是普通文件：${existing}；未修改系统" >&2
        exit 1
    fi
done
mkdir -p "$backup_root"
chmod 700 "$backup_root"
if [ -f "$installed_helper" ]; then
    cp -p "$installed_helper" "$backup_root/rog-helperd"
    cmp -s "$installed_helper" "$backup_root/rog-helperd"
    had_helper=1
fi
if [ -f "$installed_allow" ]; then
    cp -p "$installed_allow" "$backup_root/$helper_id.allow"
    cmp -s "$installed_allow" "$backup_root/$helper_id.allow"
    had_allow=1
fi
if [ -f "$installed_plist" ]; then
    cp -p "$installed_plist" "$backup_root/$plist_name"
    cmp -s "$installed_plist" "$backup_root/$plist_name"
    had_plist=1
fi
if "$launchctl_cmd" print "system/$helper_id" >/dev/null 2>&1; then
    managed_service_was_loaded=1
fi
{
    echo "helper=$had_helper"
    echo "allowlist=$had_allow"
    echo "plist=$had_plist"
    echo "service_loaded=$managed_service_was_loaded"
} > "$backup_root/state"
if [ "$fixture_mode" = 0 ]; then
    chown -R root:wheel "$backup_root"
fi
printf 'backup-created\n' > "$backup_root/.pending"

rollback_needed=0
files_changed=0
abort_handled=0
allow_list_tmp=
cleanup_allow_tmp() {
    if [ -n "$allow_list_tmp" ]; then
        rm -f "$allow_list_tmp" || true
    fi
}
rollback_restore() {
    if [ "$files_changed" = 0 ]; then
        if [ "$managed_service_was_loaded" = 1 ] && \
           ! "$launchctl_cmd" print "system/$helper_id" >/dev/null 2>&1; then
            "$launchctl_cmd" bootstrap system "$installed_plist" >/dev/null 2>&1 || return 1
            "$launchctl_cmd" kickstart -k "system/$helper_id" >/dev/null 2>&1 || return 1
        fi
        return 0
    fi
    "$launchctl_cmd" bootout "system/$helper_id" >/dev/null 2>&1 || true
    if "$launchctl_cmd" print "system/$helper_id" >/dev/null 2>&1; then
        return 1
    fi
    if [ "$had_helper" = 1 ]; then
        cp -p "$backup_root/rog-helperd" "$installed_helper" || return 1
        cmp -s "$backup_root/rog-helperd" "$installed_helper" || return 1
    else
        rm -f "$installed_helper" || return 1
    fi
    if [ "$had_allow" = 1 ]; then
        cp -p "$backup_root/$helper_id.allow" "$installed_allow" || return 1
        cmp -s "$backup_root/$helper_id.allow" "$installed_allow" || return 1
    else
        rm -f "$installed_allow" || return 1
    fi
    if [ "$had_plist" = 1 ]; then
        cp -p "$backup_root/$plist_name" "$installed_plist" || return 1
        cmp -s "$backup_root/$plist_name" "$installed_plist" || return 1
    else
        rm -f "$installed_plist" || return 1
    fi
    if [ "$managed_service_was_loaded" = 1 ]; then
        "$launchctl_cmd" bootstrap system "$installed_plist" >/dev/null 2>&1 || return 1
        "$launchctl_cmd" kickstart -k "system/$helper_id" >/dev/null 2>&1 || return 1
        "$launchctl_cmd" print "system/$helper_id" >/dev/null 2>&1 || return 1
    fi
    return 0
}
abort_install() {
    message=$1
    if [ "$abort_handled" = 1 ]; then
        exit 1
    fi
    abort_handled=1
    trap '' EXIT HUP INT TERM
    cleanup_allow_tmp
    echo "错误：$message" >&2
    if [ "$rollback_needed" = 1 ]; then
        rm -f "$backup_root/.completed" || true
        if rollback_restore; then
            rm -f "$backup_root/.pending" || true
            echo "已自动恢复安装前的 helper、允许清单和 launchd 配置。" >&2
            echo "回滚备份：$backup_root" >&2
        else
            echo "严重：自动回滚失败；请用备份手动恢复：$backup_root" >&2
        fi
    fi
    exit 1
}
handle_exit() {
    status=$?
    if [ "$abort_handled" -eq 0 ] && [ "$rollback_needed" -eq 1 ] && [ "$status" -ne 0 ]; then
        abort_install "安装命令异常退出（状态 $status）"
    fi
    cleanup_allow_tmp
}
handle_signal() {
    abort_install "安装被 $1 信号中断"
}

mkdir -p "$helper_dir" "$launchd_dir"
rollback_needed=1
trap handle_exit EXIT
trap 'handle_signal HUP' HUP
trap 'handle_signal INT' INT
trap 'handle_signal TERM' TERM
# Do not replace a daemon executable while launchd can still run that job.
"$launchctl_cmd" bootout "system/$helper_id" >/dev/null 2>&1 || true
if "$launchctl_cmd" print "system/$helper_id" >/dev/null 2>&1; then
    abort_install "launchd 服务未退出；拒绝替换受管文件"
fi
files_changed=1
install -m 755 "$helper_source" "$installed_helper" || abort_install "复制 helper 失败"
if [ -n "$chown_cmd" ]; then
    "$chown_cmd" "$owner_args" "$installed_helper" \
        || abort_install "设置 helper 所有者失败"
fi
if ! codesign --verify --strict "$installed_helper" >/dev/null 2>&1; then
    abort_install "安装后 helper 签名校验失败：$installed_helper"
fi
install -m 644 "$project_dir/scripts/$plist_name" "$installed_plist" || abort_install "复制 launchd plist 失败"
if [ -n "$chown_cmd" ]; then
    "$chown_cmd" "$owner_args" "$installed_plist" \
        || abort_install "设置 launchd plist 所有者失败"
fi

allow_list_tmp=$allow_list.tmp.$$
{
    echo "# ROG-Helper $app_version build $app_build; exact cdhash only."
    echo "# Installed $(date '+%Y-%m-%d %H:%M:%S %z') from $app_bundle"
    echo "# 每行一个精确的 40 位小写十六进制 cdhash；不支持 *。"
    echo "# require-os-check 是额外的 OS 逐消息复检，不会替代 cdhash 校验。"
    echo "require-os-check $require_os_check"
    echo "$allow_entry"
} > "$allow_list_tmp" || abort_install "写入临时允许清单失败"
"$allow_chmod_cmd" 644 "$allow_list_tmp" || abort_install "设置临时允许清单权限失败"
if [ -n "$chown_cmd" ]; then
    "$chown_cmd" "$owner_args" "$allow_list_tmp" \
        || abort_install "设置临时允许清单所有者失败"
fi
mv -f "$allow_list_tmp" "$allow_list" || abort_install "替换允许清单失败"
allow_list_tmp=

# bootout 会在未加载时返回非零，属于正常情况。
"$launchctl_cmd" bootout "system/$helper_id" 2>/dev/null || true
"$launchctl_cmd" bootstrap system "$installed_plist" || abort_install "launchd bootstrap 失败"
"$launchctl_cmd" kickstart -k "system/$helper_id" 2>/dev/null || true
service_running=0
for _ in 1 2 3 4 5; do
    launch_state=$("$launchctl_cmd" print "system/$helper_id" 2>/dev/null || true)
    if printf '%s\n' "$launch_state" | grep -Eq '^[[:space:]]*state = running$'; then
        service_running=1
        break
    fi
    sleep 1
done
if [ "$service_running" != 1 ]; then
    abort_install "launchd 服务未在 5 秒内进入 running"
fi

health_script="$project_dir/scripts/check-installation.sh"
if [ "$fixture_mode" = 1 ] && [ -n "$fixture_health_script" ]; then
    health_script=$fixture_health_script
fi

# The App runs this through an administrator prompt, which sets no SUDO_USER.
invoking_user=${SUDO_USER:-${ROG_HELPER_INVOKING_USER:-$(id -un)}}
case "$invoking_user" in
    ""|*[!A-Za-z0-9._-]*) abort_install "调用用户名无效：${invoking_user}" ;;
esac
invoking_home=$(/usr/bin/dscl . -read "/Users/$invoking_user" NFSHomeDirectory 2>/dev/null \
    | sed -n 's/^NFSHomeDirectory: //p' | head -1)
if [ -z "$invoking_home" ]; then
    abort_install "无法解析调用用户 ${invoking_user} 的家目录；审计检查路径未知"
fi
audit_root="$invoking_home/Library/Application Support"
echo ""
echo "运行安装健康检查..."
if ! env ROG_HELPER_APP_BUNDLE="$app_bundle" ROG_EXPECT_OS_CHECK="$require_os_check" \
    ROG_HEALTH_APPLICATION_SUPPORT_ROOT="$audit_root" ROG_HEALTH_STRICT_WARNINGS=1 \
    "$health_script"; then
    abort_install "helper 已安装，但安装健康检查失败"
fi

printf '%s\n' "$backup_root" > "$backup_root/.completed" \
    || abort_install "写入安装完成标记失败"
rm -f "$backup_root/.pending" || abort_install "清理安装进行中标记失败"
rollback_needed=0
trap - EXIT HUP INT TERM
cleanup_allow_tmp

echo ""
echo "已安装 ${helper_id}"
echo "  app       : ${app_bundle} (${app_version} build ${app_build})"
echo "  helper    : ${helper_dir}/${helper_name}"
echo "  helper-id : ${helper_identifier} (cdhash ${helper_source_cdhash})"
echo "  plist     : ${launchd_dir}/${plist_name}"
echo "  allow-list: ${allow_list} (${allow_entry})"
echo "  os-check  : ${require_os_check}"
echo "  backup    : ${backup_root}"

echo ""
echo "下一步："
echo "  sudo ${helper_dir}/${helper_name} --self-check"
echo "  open ${app_bundle}"
echo "日志：/usr/bin/log show --last 5m --predicate 'subsystem == \"${helper_id}\"'"
echo "移除：sudo ${project_dir}/scripts/uninstall-helper.sh"
