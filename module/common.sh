# 各脚本共用；使用前先设置 M
ID=dolby_pkx110_fix
OLD_ID=mio_dolby_c17_generated
TEST_ID=dolby_pjz110_nm  # 之前的测试版，服务同名，不能同时装
UPSTREAM_ID=dolby_pjz110_fix
BB=/data/adb/ksu/bin/busybox
HYBRID_DIR=/data/adb/modules/hybrid_mount
HYBRID_MIN=602006999
NM_DIR=/data/adb/modules/nomount
NM_MIN=785
DOLBY_APP=org.lunaris.dolby
LOGS=/data/adb/$ID/logs
BASE_DESC='杜比音效和解码。适用于 PKX110、Android 17（已验证 17.0.2.300），支持 Hybrid Mount 6.2.6+、NoMount 2.3.1+ 及其他 KernelSU 元模块。'

boot_id() { cat /proc/sys/kernel/random/boot_id; }

preinit_dir() {
    local p
    p=$(cat "$M/preinit-path" 2>/dev/null)
    case "$p" in
        /metadata/vold/ksu/$ID|/metadata/watchdog/ksu/$ID|/metadata/ksu/$ID) echo "$p"; return 0 ;;
    esac
    return 1
}

# 与 KernelSU 自己选的位置保持一致
pick_preinit_dir() {
    if [ -d /metadata/vold/ksu ]; then echo /metadata/vold/ksu/$ID
    elif [ -d /metadata/watchdog ]; then echo /metadata/watchdog/ksu/$ID
    else echo /metadata/ksu/$ID; fi
}

is_prepared() {
    local boot
    boot=$(boot_id)
    [ -n "$P" ] && [ -n "$boot" ] && [ "$(cat "$P/bound" 2>/dev/null)" = "$boot" ]
}

is_active() {
    local boot
    boot=$(boot_id)
    [ -n "$P" ] && [ -n "$boot" ] && [ "$(cat "$P/ready" 2>/dev/null)" = "$boot" ]
}

# 当前生效的元模块目录（KernelSU 用 /data/adb/metamodule 指向它）
meta_dir() { readlink -f /data/adb/metamodule 2>/dev/null; }

# hybrid = Hybrid Mount，nomount = NoMount，other = 其他 KernelSU 元模块（通用模式）
meta_kind() {
    local d id
    d=$(meta_dir)
    case "$d" in
        "$HYBRID_DIR") echo hybrid; return 0 ;;
        "$NM_DIR") echo nomount; return 0 ;;
    esac
    [ -n "$d" ] || { echo other; return 0; }
    id=$(sed -n 's/^id=//p' "$d/module.prop" 2>/dev/null | head -n 1)
    case "$id" in
        hybrid_mount|hybrid-mount|hybridmount) echo hybrid ;;
        nomount) echo nomount ;;
        *) echo other ;;
    esac
}

meta_name() {
    case "$(meta_kind)" in
        hybrid) echo 'Hybrid Mount' ;;
        nomount) echo 'NoMount' ;;
        *)
            local d id
            d=$(meta_dir)
            id=$(sed -n 's/^id=//p' "$d/module.prop" 2>/dev/null | head -n 1)
            if [ -n "$id" ]; then echo "元模块 $id"; else echo '元模块（未检测到）'; fi ;;
    esac
}

# 没问题时不输出；有问题时输出原因
hybrid_problem() {
    local d code
    d=$(meta_dir)
    [ "$(meta_kind)" = hybrid ] && [ -n "$d" ] || { echo '当前元模块不是 Hybrid Mount'; return; }
    [ ! -e "$d/disable" ] && [ ! -e "$d/remove" ] || { echo 'Hybrid Mount 已停用'; return; }
    code=$(sed -n 's/^versionCode=//p' "$d/module.prop" 2>/dev/null | head -n 1)
    case "$code" in ''|*[!0-9]*) echo '读不到 Hybrid Mount 版本'; return ;; esac
    [ "$code" -ge "$HYBRID_MIN" ] || { echo 'Hybrid Mount 版本低于 6.2.6'; return; }
    [ -x "$d/hybrid-mount" ] || { echo 'Hybrid Mount 程序不可执行'; return; }
}

nomount_problem() {
    local d code
    d=$(meta_dir)
    [ "$(meta_kind)" = nomount ] && [ -n "$d" ] || { echo '当前元模块不是 NoMount'; return; }
    [ ! -e "$d/disable" ] && [ ! -e "$d/remove" ] || { echo 'NoMount 已停用'; return; }
    [ ! -e /data/adb/nomount/disable ] || { echo 'NoMount 的保护已触发'; return; }
    code=$(sed -n 's/^versionCode=//p' "$d/module.prop" 2>/dev/null | head -n 1)
    case "$code" in ''|*[!0-9]*) echo '读不到 NoMount 版本'; return ;; esac
    [ "$code" -ge "$NM_MIN" ] || { echo 'NoMount 版本低于 2.3.1'; return; }
    [ -x "$d/bin/nm" ] || { echo 'NoMount 程序不可执行'; return; }
    "$d/bin/nm" version >/dev/null 2>&1 || { echo 'NoMount 驱动没有响应'; return; }
}

# 其他遵循 KernelSU 元模块协议的实现（meta-overlayfs、magic_mount、meta-hybrid、Mountify 等）
# /data/adb/metamodule 已经指向它，说明 KernelSU 认可它是当前元模块；具体挂载结果由
# post-fs-data.sh 与 gate.sh 的逐文件校验兜底，失败会自动停用并重启一次。
other_problem() {
    local d
    d=$(meta_dir)
    [ -n "$d" ] && [ -d "$d" ] || { echo '没有检测到元模块（系统文件不会被挂载）'; return; }
    [ -f "$d/module.prop" ] || { echo '当前元模块缺少 module.prop'; return; }
}

meta_problem() {
    case "$(meta_kind)" in
        hybrid) hybrid_problem ;;
        nomount) nomount_problem ;;
        *) other_problem ;;
    esac
}

# 读配置，只认 0 和 1
conf() { sed -n "s/^$1=\([01]\).*/\1/p" "$M/config.conf" 2>/dev/null | tail -n 1; }
# 读 0~3 档位配置（用于 AC4_TUNE）
conf_tune() { sed -n "s/^$1=\([0-3]\).*/\1/p" "$M/config.conf" 2>/dev/null | tail -n 1; }

# 把错误记进长期日志：重启、更新模块都不会丢，最多留 400 行
note() {
    [ "$(conf SAVE_LOG)" != 0 ] || return 0
    (
        umask 077
        mkdir -p "$LOGS" && echo "$(date '+%F %T') $*" >> "$LOGS/errors.log" || exit 0
        if [ "$(wc -l < "$LOGS/errors.log")" -gt 400 ]; then
            tail -n 300 "$LOGS/errors.log" > "$LOGS/errors.tmp" && mv -f "$LOGS/errors.tmp" "$LOGS/errors.log"
        fi
    )
}

set_status() {
    sed -i "s|^description=.*|description=[$1] $BASE_DESC|" "$M/module.prop"
}
