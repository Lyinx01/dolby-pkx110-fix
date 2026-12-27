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
BASE_DESC='杜比音效和解码。适用于 PKX110、Android 17（已验证 17.0.2.300），支持 Hybrid Mount 6.2.6+、NoMount 2.3.1+ 及其他 KernelSU 元模块；NoMount 保护后可在“执行”里热重载。'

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

hot_log() {
    echo "$*"
    echo "$*" >> "$M/.runtime/hot-reload.log" 2>/dev/null
}

hot_file_sha() { set -- $(sha256sum "$1" 2>/dev/null); echo "$1"; }

# 删除本次热重载新加的清单规则；$1 是空格分隔的清单路径列表，$2 是 nm 程序
hot_undo_vintf() {
    local path
    for path in $1; do
        "$BB" timeout 3 "$2" rule del "$path" >/dev/null 2>&1
    done
}

# NoMount 运行时热重载：保护触发后，不重启把文件与两份 VINTF 清单重新挂上并启动杜比服务。
# 调用前设置 M 和 P；成功返回 0 并清除保护标记，失败返回 1，原因放在 hot_err。
hot_reload() {
    hot_err=
    local nm d boot tab source target stock ours label real now s t sz lb
    local n total before ok wait pid1 pid2 out rc bad svc tval vadded prob D f
    d=$(meta_dir)
    nm=
    if [ -n "$d" ] && [ -x "$d/bin/nm" ]; then nm="$d/bin/nm"
    elif [ -x /data/adb/modules/nomount/bin/nm ]; then nm=/data/adb/modules/nomount/bin/nm
    fi
    [ "$(meta_kind)" = nomount ] || { hot_err='当前元模块不是 NoMount'; return 1; }
    prob=$(nomount_problem)
    [ -z "$prob" ] || { hot_err="$prob"; return 1; }
    [ -n "$nm" ] && [ -x "$nm" ] || { hot_err='找不到 NoMount 的 nm 程序'; return 1; }
    [ -n "$P" ] && [ -d "$P" ] || { hot_err='找不到早期目录'; return 1; }
    [ -r "$M/files.tsv" ] && [ -r "$P/vintf.tsv" ] && [ -r "$P/build.conf" ] &&
        [ -r "$M/config.conf" ] || { hot_err='模块记录不完整，请重新安装模块'; return 1; }
    boot=$(boot_id)
    [ -n "$boot" ] || { hot_err='读不到本次开机标识'; return 1; }
    mkdir -p "$M/.runtime" "$LOGS" 2>/dev/null
    : > "$M/.runtime/hot-reload.log" 2>/dev/null
    . "$P/build.conf"
    [ -n "$WANT_MODEL" ] && [ -n "$WANT_SDK" ] && [ -n "$WANT_FINGERPRINT" ] || { hot_err='系统版本记录不完整，请重新安装模块'; return 1; }
    [ "$(getprop ro.product.model)" = "$WANT_MODEL" ] || { hot_err='机型不符'; return 1; }
    [ "$(getprop ro.build.version.sdk)" = "$WANT_SDK" ] || { hot_err='安卓版本不符'; return 1; }
    [ "$(getprop ro.build.fingerprint)" = "$WANT_FINGERPRINT" ] || { hot_err='系统已更新，请重新安装模块'; return 1; }
    [ -n "$(getprop init.svc.mio-dolby-early)" ] || { hot_err='本次开机没有加载模块的 initrc 服务（模块可能被停用），需要重启后再试'; return 1; }
    tab=$(printf '\t')

    # 1. 两份 VINTF 清单：已经是本模块内容就保持；原厂内容就加 NoMount 规则
    vadded=
    n=0
    while IFS="$tab" read -r source target stock ours label; do
        n=$((n+1))
        real="$M/early/$source"
        if [ ! -f "$real" ] || [ -L "$real" ]; then hot_err="模块清单缺失：$source"; break; fi
        if [ "$(hot_file_sha "$real")" != "$ours" ]; then hot_err="模块清单损坏：$source"; break; fi
        chown 0:0 "$real" && chmod 0644 "$real" && chcon "$label" "$real" || { hot_err="无法准备模块清单：$source"; break; }
        if [ -L "$target" ] || [ ! -f "$target" ]; then hot_err="系统清单不存在：$target"; break; fi
        now=$(hot_file_sha "$target")
        if [ "$now" = "$ours" ]; then
            [ "$(stat -c %C "$target" 2>/dev/null)" = "$label" ] || { hot_err="系统清单标签不对：$target"; break; }
            hot_log "清单已生效：$target"
            continue
        fi
        [ "$now" = "$stock" ] || { hot_err="系统清单版本不同，请重新安装模块：$target"; break; }
        if "$BB" timeout 3 "$nm" rule add "$target" "$real" >/dev/null 2>&1 &&
            [ ! -L "$target" ] && [ "$(hot_file_sha "$target")" = "$ours" ] &&
            [ "$(stat -c %C "$target" 2>/dev/null)" = "$label" ]; then
            vadded="$vadded $target"
            hot_log "清单已热挂载：$target"
        else
            "$BB" timeout 3 "$nm" rule del "$target" >/dev/null 2>&1
            hot_err="清单热挂载失败：$target"
            break
        fi
    done < "$P/vintf.tsv"
    [ -n "$hot_err" ] || [ "$n" = 2 ] || hot_err='清单记录不完整'
    if [ -n "$hot_err" ]; then
        hot_undo_vintf "$vadded" "$nm"
        hot_log "HOT_FAIL $hot_err"
        return 1
    fi

    # 2. 模块文件：重新设置 SELinux 标签，按 files.tsv 记录核对
    total=0
    before=0
    n=0
    while IFS="$tab" read -r s t sz lb; do
        total=$((total+1))
        if [ -f "$t" ] && [ ! -L "$t" ] && [ "$(stat -c %s "$t" 2>/dev/null)" = "$sz" ] &&
            [ "$(stat -c %C "$t" 2>/dev/null)" = "$lb" ] && cmp -s "$M/$s" "$t"; then
            before=$((before+1))
        fi
        if [ ! -f "$M/$s" ] || [ -L "$M/$s" ]; then
            [ -n "$hot_err" ] || hot_err="模块文件缺失：$s"
            continue
        fi
        chcon "$lb" "$M/$s" 2>/dev/null || { [ -n "$hot_err" ] || hot_err="无法准备模块文件：$s"; }
        n=$((n+1))
    done < "$M/files.tsv"
    [ "$total" -gt 0 ] || [ -n "$hot_err" ] || hot_err='文件清单为空'
    if [ -n "$hot_err" ]; then
        hot_undo_vintf "$vadded" "$nm"
        hot_log "HOT_FAIL $hot_err"
        return 1
    fi
    hot_log "开始加载模块文件（当前已就位 $before/$total）"
    out=$("$BB" timeout 20 "$nm" module load "$M" 2>&1)
    rc=$?
    [ -z "$out" ] || hot_log "$out"
    if [ "$rc" -ne 0 ]; then
        hot_err="NoMount 加载模块失败（退出码 $rc）"
        hot_undo_vintf "$vadded" "$nm"
        [ "$before" -gt 0 ] || "$BB" timeout 20 "$nm" module unload "$M" >/dev/null 2>&1
        hot_log "HOT_FAIL $hot_err"
        return 1
    fi
    bad=
    n=0
    while IFS="$tab" read -r s t sz lb; do
        if [ ! -f "$t" ] || [ -L "$t" ] || [ "$(stat -c %s "$t" 2>/dev/null)" != "$sz" ] ||
            [ "$(stat -c %C "$t" 2>/dev/null)" != "$lb" ] || ! cmp -s "$M/$s" "$t"; then
            bad="$t"
            break
        fi
        n=$((n+1))
    done < "$M/files.tsv"
    if [ -n "$bad" ]; then
        hot_err="文件热挂载后校验失败：$bad"
        hot_undo_vintf "$vadded" "$nm"
        [ "$before" -gt 0 ] || "$BB" timeout 20 "$nm" module unload "$M" >/dev/null 2>&1
        hot_log "HOT_FAIL $hot_err"
        return 1
    fi
    hot_log "文件已热挂载：$n 个"

    # 3. 杜比数据目录权限，和 gate.sh 的 prepare_data 保持一致
    D=/data/vendor/dolby
    if [ -L "$D" ]; then
        hot_log '数据目录是链接，跳过'
    elif mkdir -p "$D" && [ "$(readlink -f "$D" 2>/dev/null)" = "$D" ]; then
        chown 1013:1013 "$D" && chmod 0770 "$D" && chcon u:object_r:vendor_data_file:s0 "$D" ||
            hot_log '数据目录权限整理失败'
        for f in dax_sqlite3.db dax_sqlite3.db-wal dax_sqlite3.db-shm dax_sqlite3.db-journal; do
            target="$D/$f"
            [ -f "$target" ] && [ ! -L "$target" ] && [ "$(stat -c %h "$target" 2>/dev/null)" = 1 ] || continue
            chown 1013:1013 "$target" && chmod 0600 "$target" && chcon u:object_r:vendor_data_file:s0 "$target" ||
                hot_log "数据文件权限整理失败：$target"
        done
    else
        hot_log '数据目录异常，跳过'
    fi

    # 4. AC4 多声道属性（和 service.sh 一致）
    if [ "$(conf AC4_MC)" != 0 ] && [ "$(conf FIX_SPAT)" != 0 ]; then
        setprop debug.mio.dolby.ac4mc 12 && hot_log 'AC4_MC 12'
        if [ "$(conf AC4_IMS)" = 1 ]; then setprop debug.mio.dolby.ac4ims 1 && hot_log 'AC4_IMS 1'; else setprop debug.mio.dolby.ac4ims 0; fi
        tval=$(conf_tune AC4_TUNE)
        [ -n "$tval" ] || tval=2
        setprop debug.mio.dolby.ac4tune "$tval" && hot_log "AC4_TUNE $tval"
    fi
    if [ "$(conf FIX_SPAT)" != 0 ]; then
        tval=$(conf_tune DDP_TUNE)
        [ -n "$tval" ] || tval=2
        setprop debug.mio.dolby.ddptune "$tval" && hot_log "DDP_TUNE $tval"
    fi

    # 5. 先停掉可能在崩溃循环的旧服务，再启动三个杜比服务并确认能保持运行
    for svc in mio-dolby-codec mio-dolby-dms mio-dolby-hidl; do
        setprop ctl.stop "$svc" >/dev/null 2>&1
    done
    sleep 1
    ok=1
    for svc in mio-dolby-hidl mio-dolby-dms mio-dolby-codec; do
        if ! setprop ctl.start "$svc"; then
            hot_err="无法启动杜比服务：$svc"
            ok=
            break
        fi
    done
    if [ -n "$ok" ]; then
        wait=0
        while [ "$wait" -lt 10 ]; do
            if [ "$(getprop init.svc.mio-dolby-hidl)" = running ] &&
                [ "$(getprop init.svc.mio-dolby-dms)" = running ] &&
                [ "$(getprop init.svc.mio-dolby-codec)" = running ]; then break; fi
            wait=$((wait+1))
            sleep 1
        done
        if [ "$(getprop init.svc.mio-dolby-hidl)" != running ] ||
            [ "$(getprop init.svc.mio-dolby-dms)" != running ] ||
            [ "$(getprop init.svc.mio-dolby-codec)" != running ]; then
            hot_err='杜比服务没有启动'
            ok=
        fi
    fi
    if [ -n "$ok" ]; then
        pid1=$(getprop init.svc_debug_pid.mio-dolby-codec)
        sleep 3
        pid2=$(getprop init.svc_debug_pid.mio-dolby-codec)
        if [ "$(getprop init.svc.mio-dolby-hidl)" != running ] ||
            [ "$(getprop init.svc.mio-dolby-dms)" != running ] ||
            [ "$(getprop init.svc.mio-dolby-codec)" != running ]; then
            hot_err='杜比服务启动后又退出'
            ok=
        elif [ -n "$pid1" ] && [ -n "$pid2" ] && [ "$pid1" != "$pid2" ]; then
            hot_err='杜比解码服务启动后又重启'
            ok=
        fi
    fi
    if [ -z "$ok" ]; then
        for svc in mio-dolby-codec mio-dolby-dms mio-dolby-hidl; do
            setprop ctl.stop "$svc" >/dev/null 2>&1
        done
        hot_undo_vintf "$vadded" "$nm"
        [ "$before" -gt 0 ] || "$BB" timeout 20 "$nm" module unload "$M" >/dev/null 2>&1
        hot_log "HOT_FAIL $hot_err"
        return 1
    fi

    # 6. 清除保护标记，让本次开机状态和正常开机一致；下次开机仍按原有保护流程
    rm -f "$P/blocked" "$P/boot_try" "$P/rebooted" "$P/skip"
    echo "$boot" > "$P/ready.tmp" && mv -f "$P/ready.tmp" "$P/ready"
    echo "$boot" > "$P/bound.tmp" && mv -f "$P/bound.tmp" "$P/bound"
    rm -f "$M/skip_mount"
    echo "$boot" > "$M/.runtime/mount.boot" 2>/dev/null
    sync
    set_status '已生效'
    hot_log 'HOT_OK'
    if [ "$(conf FREEZE_OPLUS)" = 1 ]; then
        /system/bin/sh "$M/oplus-center.sh" disable >/dev/null 2>&1
    else
        /system/bin/sh "$M/oplus-center.sh" restore >/dev/null 2>&1
    fi
    [ "$(conf AUDIO_INFO)" = 0 ] || setprop ctl.start mio-dolby-info >/dev/null 2>&1
    setprop ctl.start mio-dolby-crash >/dev/null 2>&1
    setprop ctl.start mio-dolby-log >/dev/null 2>&1
    setprop ctl.start mio-dolby-spat >/dev/null 2>&1
    if [ -f "$M/install-app.sh" ]; then
        ( /system/bin/sh "$M/install-app.sh" >/dev/null 2>&1 & ) >/dev/null 2>&1
    fi
    return 0
}
