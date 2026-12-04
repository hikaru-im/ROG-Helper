#!/bin/sh
set -eu

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_bundle=${ROG_HELPER_APP_OUTPUT:-$project_dir/ROG-Helper.app}
swift_scratch=${ROG_HELPER_SWIFT_SCRATCH_PATH:-}
helper_identifier=com.hikaru.rog-helper.bridge.helper

case "$app_bundle" in
    /*) ;;
    *)
        printf '错误：ROG_HELPER_APP_OUTPUT 必须是绝对路径。\n' >&2
        exit 1
        ;;
esac
if [ "$app_bundle" != "$project_dir/ROG-Helper.app" ]; then
    if [ -e "$app_bundle" ]; then
        printf '错误：隔离输出目录已存在，拒绝混入旧文件：%s\n' "$app_bundle" >&2
        exit 1
    fi
    case "$app_bundle" in
        *.app) ;;
        *)
            printf '错误：隔离输出必须以 .app 结尾：%s\n' "$app_bundle" >&2
            exit 1
            ;;
    esac
fi
if [ -n "$swift_scratch" ]; then
    case "$swift_scratch" in
        /*) ;;
        *)
            printf '错误：ROG_HELPER_SWIFT_SCRATCH_PATH 必须是绝对路径。\n' >&2
            exit 1
            ;;
    esac
fi

cd "$project_dir"
if [ -n "$swift_scratch" ]; then
    swift build -c release --scratch-path "$swift_scratch"
    build_dir=$swift_scratch/release
else
    swift build -c release
    build_dir=$project_dir/.build/release
fi

mkdir -p "$app_bundle/Contents/MacOS" "$app_bundle/Contents/Resources" \
         "$app_bundle/Contents/Library/PrivilegedHelperTools"
cp "$build_dir/rog-helper" "$app_bundle/Contents/MacOS/rog-helper"
# Shipped inside the bundle so the installer always copies the matching build.
cp "$build_dir/rog-helperd" "$app_bundle/Contents/Library/PrivilegedHelperTools/rog-helperd"
cp App/Info.plist "$app_bundle/Contents/Info.plist"
# The GUI runs only the local-only mode of the health check. Its capability
# probe stays in the App's existing serialized ACPI session, never a child CLI.
# install-helper.sh is run by the App through an administrator prompt and only
# installs the App bundle that contains it.
mkdir -p "$app_bundle/Contents/Resources/Installation/scripts"
cp scripts/check-installation.sh scripts/com.hikaru.rog-helper.bridge.plist \
    scripts/install-helper.sh scripts/helper-path-safety.sh \
    "$app_bundle/Contents/Resources/Installation/scripts/"

# A nested privileged tool must have its own signature. `--deep` seals the App's
# resources but does not add a code signature to the embedded daemon.
helper=$app_bundle/Contents/Library/PrivilegedHelperTools/rog-helperd
codesign --force --sign - --identifier "$helper_identifier" "$helper" >/dev/null
if ! codesign --verify --strict "$helper" >/dev/null 2>&1; then
    printf '错误：内嵌 helper 签名校验失败：%s\n' "$helper" >&2
    exit 1
fi
helper_signed_identifier=$(codesign -dv --verbose=4 "$helper" 2>&1 \
    | sed -n 's/^Identifier=//p' | head -1)
if [ "$helper_signed_identifier" != "$helper_identifier" ]; then
    printf '错误：内嵌 helper identifier 为 %s，期望 %s\n' \
        "${helper_signed_identifier:-<none>}" "$helper_identifier" >&2
    exit 1
fi

# Sign the App last so its seal records the helper's final signed bytes.
# Ad-hoc signing is enough for local launch and needs no Developer Team.
codesign --force --sign - "$app_bundle" >/dev/null
codesign --verify --deep --strict "$app_bundle" >/dev/null
printf 'Built %s\n' "$app_bundle"
printf 'Note: an ad-hoc cdhash changes on every build; re-run scripts/install-helper.sh if the helper is installed.\n'
