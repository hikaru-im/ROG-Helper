#!/bin/sh
# Removes the privileged ROG performance helper. It does not touch the kext,
# the EFI partition, or the App bundle.
#
# Before changing the service, the three managed files are copied into a
# uniquely named backup directory. A failed or interrupted removal restores
# them and re-bootstraps the service when it was running before uninstall.
set -eu
umask 022

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
helper_id=com.hikaru.rog-helper.bridge
helper_name=rog-helperd
plist_name=$helper_id.plist
real_helper_dir=/Library/PrivilegedHelperTools
real_launchd_dir=/Library/LaunchDaemons
fixture_root=${ROG_HELPER_FIXTURE_ROOT:-}
fixture_launchctl=${ROG_HELPER_FIXTURE_LAUNCHCTL:-}
fixture_remove_cmd=${ROG_HELPER_FIXTURE_REMOVE_CMD:-}
backup_root_override=${ROG_HELPER_UNINSTALL_BACKUP_ROOT:-}

usage() {
    cat <<EOF
用法：
  sudo $0    停止服务，备份并移除 helper、允许清单和 launchd 配置

不修改 kext、EFI 或 App。卸载失败或收到 HUP/INT/TERM 时会自动恢复。
EOF
}

case "${1:-}" in
    "") ;;
    -h|--help) usage; exit 0 ;;
    *)
        echo "错误：未知参数：$1" >&2
        usage >&2
        exit 2
        ;;
esac

fixture_mode=0
if [ -n "$fixture_root" ]; then
    if [ "$(id -u)" -eq 0 ]; then
        echo "错误：fixture 卸载根不能以 root 使用。" >&2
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
        echo "错误：fixture 卸载根不存在：$ROG_HELPER_FIXTURE_ROOT" >&2
        exit 1
    }
    case "$fixture_root" in
        /tmp/*|/private/tmp/*|/var/folders/*|/private/var/folders/*) ;;
        *)
            echo "错误：fixture 卸载根必须位于临时目录。" >&2
            exit 1
            ;;
    esac
    case "$fixture_launchctl" in
        /*)
            if [ ! -x "$fixture_launchctl" ]; then
                echo "错误：fixture launchctl 包装器不可执行：$fixture_launchctl" >&2
                exit 1
            fi
            ;;
        *)
            echo "错误：fixture 模式需要绝对路径 ROG_HELPER_FIXTURE_LAUNCHCTL。" >&2
            exit 1
            ;;
    esac
    case "$fixture_remove_cmd" in
        "")
            echo "错误：fixture 模式需要绝对路径 ROG_HELPER_FIXTURE_REMOVE_CMD。" >&2
            exit 1
            ;;
        /*)
            if [ ! -x "$fixture_remove_cmd" ]; then
                echo "错误：fixture 卸载命令不可执行：$fixture_remove_cmd" >&2
                exit 1
            fi
            ;;
        *)
            echo "错误：ROG_HELPER_FIXTURE_REMOVE_CMD 必须是绝对路径。" >&2
            exit 1
            ;;
    esac
    fixture_mode=1
    helper_dir=$fixture_root/Library/PrivilegedHelperTools
    launchd_dir=$fixture_root/Library/LaunchDaemons
    launchctl_cmd=$fixture_launchctl
    remove_cmd=$fixture_remove_cmd
else
    if [ "$(id -u)" -ne 0 ]; then
        echo "请用 sudo 运行：sudo $0" >&2
        exit 1
    fi
    helper_dir=$real_helper_dir
    launchd_dir=$real_launchd_dir
    launchctl_cmd=launchctl
    remove_cmd=/bin/rm
fi

installed_helper=$helper_dir/$helper_name
installed_allow=$helper_dir/$helper_id.allow
installed_plist=$launchd_dir/$plist_name

if [ "$fixture_mode" = 1 ]; then
    backup_root=${backup_root_override:-$fixture_root/Backups/ROG-Helper-uninstall-$$}
else
    timestamp=$(date '+%Y%m%d-%H%M%S')
    backup_root=${backup_root_override:-$project_dir/../Backups}/ROG-Helper-$timestamp-before-helper-uninstall-$$
fi
case "$backup_root" in
    /*) ;;
    *)
        echo "错误：卸载备份目录必须是绝对路径。" >&2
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
    echo "错误：卸载备份目录已存在，拒绝覆盖：$backup_root" >&2
    exit 1
fi

had_helper=0
had_allow=0
had_plist=0
service_was_loaded=0
for existing in "$installed_helper" "$installed_allow" "$installed_plist"; do
    if [ -e "$existing" ] && [ ! -f "$existing" ]; then
        echo "错误：待移除路径不是普通文件：${existing}；未修改系统" >&2
        exit 1
    fi
done

mkdir -p "$backup_root"
chmod 700 "$backup_root"
if [ -f "$installed_helper" ]; then
    cp -p "$installed_helper" "$backup_root/$helper_name"
    cmp -s "$installed_helper" "$backup_root/$helper_name"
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
    service_was_loaded=1
fi
{
    echo "helper=$had_helper"
    echo "allowlist=$had_allow"
    echo "plist=$had_plist"
    echo "service_loaded=$service_was_loaded"
} > "$backup_root/state"
if [ "$fixture_mode" = 0 ]; then
    chown -R root:wheel "$backup_root"
fi
printf 'backup-created\n' > "$backup_root/.pending"

removal_started=0
files_changed=0
abort_handled=0
restore_files() {
    if [ "$files_changed" = 0 ]; then
        return 0
    fi
    if [ "$had_helper" = 1 ]; then
        cp -p "$backup_root/$helper_name" "$installed_helper" || return 1
        cmp -s "$backup_root/$helper_name" "$installed_helper" || return 1
    else
        /bin/rm -f "$installed_helper" || return 1
    fi
    if [ "$had_allow" = 1 ]; then
        cp -p "$backup_root/$helper_id.allow" "$installed_allow" || return 1
        cmp -s "$backup_root/$helper_id.allow" "$installed_allow" || return 1
    else
        /bin/rm -f "$installed_allow" || return 1
    fi
    if [ "$had_plist" = 1 ]; then
        cp -p "$backup_root/$plist_name" "$installed_plist" || return 1
        cmp -s "$backup_root/$plist_name" "$installed_plist" || return 1
    else
        /bin/rm -f "$installed_plist" || return 1
    fi
    return 0
}
restore_service() {
    if [ "$service_was_loaded" != 1 ]; then
        return 0
    fi
    if ! "$launchctl_cmd" print "system/$helper_id" >/dev/null 2>&1; then
        "$launchctl_cmd" bootstrap system "$installed_plist" >/dev/null 2>&1 || return 1
    fi
    "$launchctl_cmd" kickstart -k "system/$helper_id" >/dev/null 2>&1 || return 1
    "$launchctl_cmd" print "system/$helper_id" >/dev/null 2>&1 || return 1
    return 0
}
abort_uninstall() {
    message=$1
    if [ "$abort_handled" = 1 ]; then
        exit 1
    fi
    abort_handled=1
    trap '' EXIT HUP INT TERM
    echo "错误：$message" >&2
    if [ "$removal_started" = 1 ]; then
        rm -f "$backup_root/.completed" || true
        if restore_files && restore_service; then
            rm -f "$backup_root/.pending" || true
            echo "已自动恢复卸载前的 helper、允许清单和 launchd 配置。" >&2
            echo "卸载备份：$backup_root" >&2
        else
            echo "严重：自动恢复失败；请用备份手动恢复：$backup_root" >&2
        fi
    fi
    exit 1
}
handle_exit() {
    status=$?
    if [ "$abort_handled" -eq 0 ] && [ "$removal_started" -eq 1 ] && [ "$status" -ne 0 ]; then
        abort_uninstall "卸载命令异常退出（状态 $status）"
    fi
}
handle_signal() {
    abort_uninstall "卸载被 $1 信号中断"
}

removal_started=1
trap handle_exit EXIT
trap 'handle_signal HUP' HUP
trap 'handle_signal INT' INT
trap 'handle_signal TERM' TERM
"$launchctl_cmd" bootout "system/$helper_id" >/dev/null 2>&1 || true
if "$launchctl_cmd" print "system/$helper_id" >/dev/null 2>&1; then
    abort_uninstall "launchd 服务未退出；拒绝删除受管文件"
fi
files_changed=1
"$remove_cmd" -f "$installed_plist" || abort_uninstall "移除 launchd plist 失败"
"$remove_cmd" -f "$installed_helper" || abort_uninstall "移除 helper 失败"
"$remove_cmd" -f "$installed_allow" || abort_uninstall "移除允许清单失败"

printf '%s\n' "$backup_root" > "$backup_root/.completed" \
    || abort_uninstall "写入卸载完成标记失败"
rm -f "$backup_root/.pending" || abort_uninstall "清理卸载进行中标记失败"
removal_started=0
trap - EXIT HUP INT TERM

echo "已移除 ${helper_id}（kext、EFI 与 App 未改动）"
echo "  卸载备份：$backup_root"
