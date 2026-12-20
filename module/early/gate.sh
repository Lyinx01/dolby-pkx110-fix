#!/system/bin/sh
# 元模块加载完之后、杜比服务启动之前运行。
# Hybrid Mount / 其他元模块：清单保持只读 bind 挂载（被覆盖时从只读副本恢复）。
# NoMount：文件都到位后把两个清单的 bind 挂载换成 NoMount 规则，开机后不留挂载。
# 清单已换但杜比文件没到位时，系统会一直等杜比解码服务，所以改为停用并自动重启一次。
P=${0%/*}
ID=dolby_pkx110_fix
M=/data/adb/modules/$ID
T=/dev/.mio_dolby
exec > "$P/gate.log" 2>&1
tab=$(printf '\t')
boot=$(cat /proc/sys/kernel/random/boot_id)
sha() { set -- $(sha256sum "$1" 2>/dev/null); echo "$1"; }
why=
n=0
rm -f "$P/ready"
[ -n "$boot" ] || exit 1
kind=other
[ ! -r "$M/common.sh" ] || { . "$M/common.sh"; kind=$(meta_kind); }
kname() {
    case "$kind" in
        nomount) echo 'NoMount' ;;
        hybrid) echo 'Hybrid Mount' ;;
        *) echo '元模块' ;;
    esac
}
release_staging() {
    [ ! -d "$T" ] || { umount -l "$T" && rmdir "$T"; }
}
if [ "$(cat "$P/bound" 2>/dev/null)" != "$boot" ]; then
    # 没有完成记录，再看清单是不是换到一半被打断
    while IFS="$tab" read -r source target stock ours label; do
        [ "$(sha "$target")" != "$ours" ] || why='清单替换没有完整结束'
    done < "$P/vintf.tsv"
    if [ -z "$why" ]; then
        release_staging
        echo 'INACTIVE 本次开机没有替换清单'
        exit 0
    fi
elif [ ! -d "$M" ]; then why='模块目录不存在'
elif [ -e "$M/remove" ]; then why='模块正在卸载'
elif [ -e "$M/disable" ]; then why='模块已停用'
elif [ "$(cat "$M/.runtime/refuse.boot" 2>/dev/null)" = "$boot" ]; then
    why=$(cat "$M/.runtime/refuse")
    [ -n "$why" ] || why="$(kname) 不可用"
elif [ -e "$M/skip_mount" ] || [ "$(cat "$M/.runtime/mount.boot" 2>/dev/null)" != "$boot" ]; then
    why="本次开机没有允许 $(kname) 加载模块"
else
    while IFS="$tab" read -r source target size label; do
        n=$((n+1))
        if [ ! -f "$target" ] || [ -L "$target" ]; then why="$(kname) 没有加载：$target"; break; fi
        if [ "$(stat -c %s "$target")" != "$size" ]; then why="文件大小不对：$target"; break; fi
        if [ "$(stat -c %C "$target")" != "$label" ]; then why="文件标签不对：$target"; break; fi
        if ! cmp -s "$M/$source" "$target"; then why="文件内容不对：$target"; break; fi
    done < "$P/files.tsv"
    [ -n "$why" ] || [ "$n" -gt 0 ] || why='文件清单为空'
fi

good() {
    [ -f "$1" ] && [ ! -L "$1" ] &&
        [ "$(sha "$1")" = "$ours" ] && [ "$(stat -c %C "$1")" = "$label" ]
}
mounted() {
    while read -r a b c d point rest; do [ "$point" != "$1" ] || return 0; done < /proc/1/mountinfo
    return 1
}
# 顺序不能反：先加规则的话，原来的挂载就再也卸不掉了
swap_nomount() {
    local real
    real="$M/early/$source"
    chown 0:0 "$real" && chmod 0644 "$real" && chcon "$label" "$real" && good "$real" || {
        echo "KEPT_BIND 备用清单不对，保留挂载：$target"
        return
    }
    umount "$target" || umount -l "$target" || { echo "KEPT_BIND 卸不掉，保留挂载：$target"; return; }
    if timeout 3 "$NM" rule add "$target" "$real" && good "$target"; then
        if mounted "$target"; then echo "SWAPPED 还有残留挂载：$target"; else echo "SWAPPED $target"; fi
        return
    fi
    timeout 3 "$NM" rule del "$target"
    if mount -o bind "$real" "$target" && good "$target"; then
        echo "KEPT_BIND NoMount 规则没成功，改回挂载：$target"
    else
        why="清单换接失败：$target"
    fi
}
if [ -z "$why" ]; then
    echo "FILES_OK $n"
    n=0
    while IFS="$tab" read -r source target stock ours label; do
        n=$((n+1))
        good "$target" && continue
        # 父目录被 OverlayFS 覆盖时，从内存盘重新挂载；从未验证的内容上禁止继续。
        if [ ! -f "$target" ] || [ -L "$target" ] || [ "$(sha "$target")" != "$stock" ] || ! good "$T/$n" ||
            ! mount -o bind "$T/$n" "$target" || ! good "$target"; then
            why="系统清单校验或恢复失败：$target"
            break
        fi
        echo "REBOUND $target"
    done < "$P/vintf.tsv"
    [ -n "$why" ] || [ "$n" = 2 ] || why='清单记录不完整'
fi
if [ -z "$why" ] && [ "$kind" = nomount ]; then
    NM="$(meta_dir)/bin/nm"
    [ -x "$NM" ] || NM=/data/adb/modules/nomount/bin/nm
    while IFS="$tab" read -r source target stock ours label; do
        swap_nomount </dev/null
        [ -z "$why" ] || break
    done < "$P/vintf.tsv"
fi
release_staging || echo 'WARN 清单内存盘未能卸下'
if [ -z "$why" ]; then
    echo "$boot" > "$P/ready.tmp" && mv -f "$P/ready.tmp" "$P/ready" || why='无法记录启动授权'
fi
if [ -n "$why" ]; then
    echo "FALLBACK $why"
    echo "$why" > "$P/blocked"
    [ ! -d "$M" ] || touch "$M/skip_mount"
    sync
    # 只有确认停用标记写成功才重启，避免反复重启
    if [ -s "$P/blocked" ] && [ ! -e "$P/rebooted" ]; then
        : > "$P/rebooted"
        sync
        [ -e "$P/rebooted" ] && reboot
    fi
    exit 0
fi

# 只整理杜比数据目录的权限，不删除、不重建数据库
D=/data/vendor/dolby
prepare_data() {
    [ ! -L "$D" ] || { echo 'DATA 目录是链接，跳过'; return 1; }
    mkdir -p "$D" && [ "$(readlink -f "$D")" = "$D" ] || { echo 'DATA 目录异常，跳过'; return 1; }
    chown 1013:1013 "$D" && chmod 0770 "$D" && chcon u:object_r:vendor_data_file:s0 "$D" || return 1
    for name in dax_sqlite3.db dax_sqlite3.db-wal dax_sqlite3.db-shm dax_sqlite3.db-journal; do
        f="$D/$name"
        [ -e "$f" ] || [ -L "$f" ] || continue
        [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %h "$f")" = 1 ] || { echo "DATA 跳过异常文件 $f"; continue; }
        chown 1013:1013 "$f" && chmod 0600 "$f" && chcon u:object_r:vendor_data_file:s0 "$f" || return 1
    done
}
if prepare_data; then echo DATA_OK; else echo DATA_FAILED; fi
echo "GATE_OK $(cat /proc/uptime)"
