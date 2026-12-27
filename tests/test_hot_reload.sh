#!/bin/bash
# 在电脑上模拟 NoMount 下保护触发后，点模块“操作（执行）”触发的运行时热重载。
# 用法：bash tests/test_hot_reload.sh
HERE=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
ZIP=$(ls -t "$HERE"/dist/*.zip | head -1)
echo "测试 ${ZIP##*/}"
pass=0
fail=0

mkdir -p "$W/bin"
cat > "$W/bin/getprop" <<'E'
#!/bin/bash
sed -n "s|^$1=||p" "$ROOT/props" | tail -n 1
E
cat > "$W/bin/chcon" <<'E'
#!/bin/bash
[ -e "$ROOT/fail_chcon" ] && exit 1
grep -v "|$2$" "$ROOT/labels" > "$ROOT/labels.tmp" 2>/dev/null
echo "$2|$1" >> "$ROOT/labels.tmp"
mv "$ROOT/labels.tmp" "$ROOT/labels"
E
cat > "$W/bin/stat" <<'E'
#!/bin/bash
if [ "$1 $2" = "-c %C" ]; then
  awk -F'|' -v p="$3" '$1==p{l=$2} END{print l}' "$ROOT/labels" 2>/dev/null
  exit
fi
exec /usr/bin/stat "$@"
E
for c in chown chmod sync sleep; do printf '#!/bin/bash\nexit 0\n' > "$W/bin/$c"; done
cat > "$W/bin/setprop" <<'E'
#!/bin/bash
echo "$*" >> "$ROOT/setprops"
case "$1" in
  ctl.start)
    [ "$(cat "$ROOT/fail_ctl" 2>/dev/null)" != "$2" ] || exit 1
    sed -i "/^init\.svc\.$2=/d; /^init\.svc_debug_pid\.$2=/d" "$ROOT/props"
    echo "init.svc.$2=running" >> "$ROOT/props"
    echo "init.svc_debug_pid.$2=100" >> "$ROOT/props"
    ;;
  ctl.stop)
    sed -i "/^init\.svc\.$2=/d; /^init\.svc_debug_pid\.$2=/d" "$ROOT/props"
    echo "init.svc.$2=stopped" >> "$ROOT/props"
    ;;
  *)
    sed -i "/^$1=/d" "$ROOT/props"
    echo "$1=$2" >> "$ROOT/props"
    ;;
esac
E
cat > "$W/bin/getevent" <<'E'
#!/bin/bash
exit 0
E
cat > "$W/bin/logcat" <<'E'
#!/bin/bash
exit 0
E
cat > "$W/bin/pm" <<'E'
#!/bin/bash
exit 1
E
cat > "$W/bin/reboot" <<'E'
#!/bin/bash
echo reboot >> "$ROOT/reboots"
E
cat > "$W/bin/readlink" <<'E'
#!/bin/bash
case "$2" in */data/adb/metamodule) cat "$ROOT/data/adb/metamodule" ;; *) echo "$2" ;; esac
E
cat > "$W/busybox" <<'E'
#!/bin/bash
case "$1" in
  timeout) shift; while [ "${1#-}" != "$1" ]; do shift 2; done; shift; exec "$@" ;;
  *) exec "$@" ;;
esac
E
chmod +x "$W"/bin/* "$W/busybox"
export PATH="$W/bin:$PATH"

TPL="$W/tpl"
mkdir -p "$TPL"
unzip -qo "$ZIP" -d "$TPL"
rm -f "$TPL/install-app.sh"
MAN1=system_ext/etc/vintf/manifest.xml
MAN2=vendor/etc/vintf/manifest/android.hardware.drm-service.clearkey.xml
h() { sha256sum < "$1" | cut -d' ' -f1; }

no=0
new() {
  no=$((no+1))
  export ROOT="$W/r$no"
  D="$ROOT/data/adb/modules/dolby_pkx110_fix"
  P="$ROOT/metadata/vold/ksu/dolby_pkx110_fix"
  NM="$ROOT/data/adb/modules/nomount"
  mkdir -p "$D" "$P" "$NM/bin" "$ROOT/proc/1" "$ROOT/proc/sys/kernel/random" "$ROOT/data/adb/ksu/bin" \
    "$ROOT/data/vendor" "$ROOT/system_ext/etc/vintf" "$ROOT/vendor/etc/vintf/manifest"
  cp -al "$TPL/." "$D/"
  for f in "$D"/*.sh "$D"/early/*.sh; do
    sed -i -E "s#/(data|metadata|proc)/#$ROOT/\1/#g; s#=/dev/\.#=$ROOT/dev/.#; s#/system/bin/sh #bash #g; s#/odm/etc/#$ROOT/odm/etc/#g; s#-d /metadata ]#-d $ROOT/metadata ]#; s#/system_ext/lib64/libopl#$ROOT/system_ext/lib64/libopl#g; s#/system/lib64/libmediaplayer#$ROOT/system/lib64/libmediaplayer#g" "$f"
  done
  : > "$ROOT/proc/1/mountinfo"
  : > "$ROOT/labels"
  : > "$ROOT/setprops"
  echo boot1 > "$ROOT/proc/sys/kernel/random/boot_id"
  printf 'ro.bootmode=reboot\nro.product.model=PKX110\nro.build.version.sdk=37\nro.build.fingerprint=fp1\ninit.svc.mio-dolby-early=stopped\nsys.boot_completed=1\n' > "$ROOT/props"
  cp "$W/busybox" "$ROOT/data/adb/ksu/bin/busybox"
  /usr/bin/chmod +x "$ROOT/data/adb/ksu/bin/busybox"
  echo stock1 > "$ROOT/$MAN1"
  echo stock2 > "$ROOT/$MAN2"
  for f in "$D/early/vintf.tsv" "$D/files.tsv"; do
    awk -F'\t' -v OFS='\t' -v r="$ROOT" '{$2=r $2} 1' "$f" > "$f.n"
    mv "$f.n" "$f"
  done
  awk -F'\t' -v OFS='\t' -v a="$(h "$ROOT/$MAN1")" -v b="$(h "$ROOT/$MAN2")" 'NR==1{$3=a} NR==2{$3=b} 1' "$D/early/vintf.tsv" > "$D/v"
  mv "$D/v" "$D/early/vintf.tsv"
  cp -R "$D/early/." "$P/"
  cp "$D/files.tsv" "$P/"
  echo "$P" > "$D/preinit-path"
  printf 'preinit_dir() { echo "%s"; }\n' "$P" >> "$D/common.sh"
  printf 'WANT_MODEL=PKX110\nWANT_SDK=37\nWANT_FINGERPRINT=fp1\n' > "$P/build.conf"
  echo "$NM" > "$ROOT/data/adb/metamodule"
  printf 'id=nomount\nversionCode=785\n' > "$NM/module.prop"
  cat > "$NM/bin/nm" <<'E'
#!/bin/bash
M="$ROOT/data/adb/modules/dolby_pkx110_fix"
case "$1" in
  version) echo 2.4.0; exit 0 ;;
  rule)
    case "$2" in
      add)
        [ ! -e "$ROOT/fail_rule" ] || { echo 'nm: rule add: errno 1' >&2; exit 1; }
        v="$3"; r="$4"
        mkdir -p "$ROOT/nm-stock"
        key=$(echo "$v" | tr '/' '_')
        [ -e "$ROOT/nm-stock/$key" ] || cp "$v" "$ROOT/nm-stock/$key"
        cp -f "$r" "$v" || exit 1
        label=$(awk -F'\t' -v t="$v" '$2==t{print $5}' "$M/early/vintf.tsv" | head -1)
        grep -v "|$v$" "$ROOT/labels" > "$ROOT/labels.tmp" 2>/dev/null
        echo "$v|$label" >> "$ROOT/labels.tmp"
        mv "$ROOT/labels.tmp" "$ROOT/labels"
        echo "rule add $v $r" >> "$ROOT/nm.log"
        exit 0
        ;;
      del)
        v="$3"
        key=$(echo "$v" | tr '/' '_')
        [ ! -e "$ROOT/nm-stock/$key" ] || cp -f "$ROOT/nm-stock/$key" "$v"
        grep -v "|$v$" "$ROOT/labels" > "$ROOT/labels.tmp" 2>/dev/null
        mv "$ROOT/labels.tmp" "$ROOT/labels"
        echo "rule del $v" >> "$ROOT/nm.log"
        exit 0
        ;;
    esac
    ;;
  module)
    case "$2" in
      load)
        mod="$3"
        if [ -e "$ROOT/fail_load" ]; then
          echo 'nm: module load: errno 5' >&2
          echo 'nm_load_status=1' >&2
          exit 1
        fi
        while IFS=$'\t' read -r s t sz lb; do
          mkdir -p "${t%/*}"
          ln -f "$mod/$s" "$t" 2>/dev/null || cp -f "$mod/$s" "$t"
          grep -v "|$t$" "$ROOT/labels" > "$ROOT/labels.tmp" 2>/dev/null
          echo "$t|$lb" >> "$ROOT/labels.tmp"
          mv "$ROOT/labels.tmp" "$ROOT/labels"
          echo "$t" >> "$ROOT/loaded-targets"
        done < "$mod/files.tsv"
        echo 'nm_load_status=0' >&2
        exit 0
        ;;
      unload)
        mod="$3"
        if [ -f "$ROOT/loaded-targets" ]; then
          while read -r t; do rm -f "$t"; done < "$ROOT/loaded-targets"
        fi
        : > "$ROOT/loaded-targets"
        echo "unload $mod" >> "$ROOT/nm.log"
        echo 'nm_unload_status=0' >&2
        exit 0
        ;;
    esac
    ;;
esac
exit 2
E
  /usr/bin/chmod +x "$NM/bin/nm"
}

ok() {
  if eval "$2"; then
    pass=$((pass+1)); echo "通过  $1"
  else
    fail=$((fail+1)); echo "失败  $1   [$2]"
    tail -n 5 "$ROOT/out" 2>/dev/null | sed 's/^/        /'
  fi
}
run_action() { bash "$D/action.sh" > "$ROOT/out" 2>&1; }
protected() { [ -e "$P/blocked" ] && [ ! -e "$P/ready" ]; }
manifests_stock() { [ "$(cat "$ROOT/$MAN1")" = stock1 ] && [ "$(cat "$ROOT/$MAN2")" = stock2 ]; }
manifests_ours() { cmp -s "$ROOT/$MAN1" "$D/early/vintf/system_ext.xml" && cmp -s "$ROOT/$MAN2" "$D/early/vintf/clearkey.xml"; }
launches() { grep -cE '^ctl\.start mio-dolby-(hidl|dms|codec)$' "$ROOT/setprops" 2>/dev/null || true; }

# 1. 保护触发、重启后（清单原厂、文件未加载）：执行按钮热重载成功
new
printf '本次开机：未生效\n' > /dev/null
echo '不稳定，下次开机停用：测试' > "$P/blocked"
echo '不稳定，下次开机停用：测试' > "$P/skip"
touch "$D/skip_mount"
run_action
ok '保护后执行：自动 NoMount 热重载成功' 'grep -q "已用 NoMount 热重载" "$ROOT/out" && [ ! -e "$P/blocked" ] && [ ! -e "$D/skip_mount" ]'
ok '热重载：写入本次开机就绪标记' '[ "$(cat "$P/ready")" = boot1 ] && [ "$(cat "$P/bound")" = boot1 ]'
ok '热重载：两份清单变成模块版本' 'manifests_ours'
ok '热重载：53 个文件全部加载且标签正确' '[ "$(wc -l < "$ROOT/loaded-targets")" -ge 53 ] && grep -q "文件已热挂载：53 个" "$ROOT/out"'
ok '热重载：启动三个杜比服务' '[ "$(launches)" = 3 ]'
ok '热重载：写入 E-AC3 外放补偿默认 2 档' '[ "$(getprop debug.mio.dolby.ddptune)" = 2 ] && grep -qx "DDP_TUNE 2" "$ROOT/out"'
ok '热重载：说明更新为已生效' 'grep -qF "description=[已生效]" "$D/module.prop"'
ok '热重载：不触发重启' '[ ! -e "$ROOT/reboots" ]'

# 2. 保护触发但当前开机文件与清单都还在：热重载直接恢复服务
new
cp "$D/early/vintf/system_ext.xml" "$ROOT/$MAN1"
cp "$D/early/vintf/clearkey.xml" "$ROOT/$MAN2"
echo "$ROOT/$MAN1|u:object_r:system_file:s0" >> "$ROOT/labels"
echo "$ROOT/$MAN2|u:object_r:vendor_configs_file:s0" >> "$ROOT/labels"
echo '不稳定，下次开机停用：测试' > "$P/blocked"
echo '不稳定，下次开机停用：测试' > "$P/skip"
echo boot1 > "$P/ready"
echo boot1 > "$P/bound"
while IFS=$'\t' read -r s t sz lb; do
  mkdir -p "${t%/*}"
  ln -f "$D/$s" "$t" 2>/dev/null || cp -f "$D/$s" "$t"
  echo "$t|$lb" >> "$ROOT/labels"
done < "$D/files.tsv"
run_action
ok '当前开机已挂载：热重载不用重复加清单规则' 'grep -q "已用 NoMount 热重载" "$ROOT/out" && ! grep -q "rule add" "$ROOT/nm.log" 2>/dev/null && [ ! -e "$P/blocked" ]'
ok '当前开机已挂载：重新启动三个服务' '[ "$(launches)" = 3 ]'

# 3. 热重载失败：撤回清单规则与文件，保护保持停用
new
echo '上次开机没有完成' > "$P/blocked"
echo '上次开机没有完成' > "$P/skip"
touch "$D/skip_mount"
touch "$ROOT/fail_load"
run_action
ok '加载失败：提示热重载失败并保持保护' 'grep -q "热重载没有成功" "$ROOT/out" && [ -e "$P/blocked" ] && [ ! -e "$P/ready" ]'
ok '加载失败：清单已撤回为原厂' 'manifests_stock'
ok '加载失败：没有保留残留文件' '[ ! -e "$ROOT/vendor/bin/hw/vendor.dolby.dms.service" ] && [ ! -e "$ROOT/system_ext/etc/permissions" ]'
ok '加载失败：没有启动杜比服务' '[ "$(launches)" = 0 ]'
ok '加载失败：保持旧保护状态，没有自动重启' '[ ! -e "$ROOT/reboots" ]'

# 4. 启动服务失败：停止已启动服务并回滚
new
echo '不稳定，下次开机停用：测试' > "$P/blocked"
touch "$D/skip_mount"
echo mio-dolby-dms > "$ROOT/fail_ctl"
run_action
ok '服务启动失败：提示失败并保持保护' 'grep -q "热重载没有成功" "$ROOT/out" && [ -e "$P/blocked" ] && [ ! -e "$P/ready" ]'
ok '服务启动失败：停止已启动的服务' 'grep -q "^ctl\.stop mio-dolby-hidl$" "$ROOT/setprops" && grep -q "^ctl\.stop mio-dolby-dms$" "$ROOT/setprops" && grep -q "^ctl\.stop mio-dolby-codec$" "$ROOT/setprops"'
ok '服务启动失败：清单和文件全部撤回' 'manifests_stock && [ ! -e "$ROOT/vendor/bin/hw/vendor.dolby.dms.service" ]'

# 5. 清单规则添加失败：不继续加载文件
new
echo '不稳定，下次开机停用：测试' > "$P/blocked"
touch "$D/skip_mount"
touch "$ROOT/fail_rule"
run_action
ok '清单规则失败：提示失败并保持保护' 'grep -q "清单热挂载失败" "$ROOT/out" && [ -e "$P/blocked" ] && manifests_stock'
ok '清单规则失败：没有加载任何文件' '[ ! -e "$ROOT/loaded-targets" ] && [ "$(launches)" = 0 ]'

# 6. NoMount 自身保护触发：不热重载
new
echo '不稳定，下次开机停用：测试' > "$P/blocked"
mkdir -p "$ROOT/data/adb/nomount"
touch "$ROOT/data/adb/nomount/disable"
run_action
ok 'NoMount 保护中：提示不可用，不乱改' 'grep -q "NoMount 当前不可用：NoMount 的保护已触发" "$ROOT/out" && [ -e "$P/blocked" ] && manifests_stock && [ "$(launches)" = 0 ]'

# 7. 系统指纹变化：拒绝热重载
new
echo '不稳定，下次开机停用：测试' > "$P/blocked"
sed -i 's/^ro.build.fingerprint=.*/ro.build.fingerprint=fp2/' "$ROOT/props"
run_action
ok '系统已更新：拒绝热重载并保持保护' 'grep -q "系统已更新，请重新安装模块" "$ROOT/out" && [ -e "$P/blocked" ] && manifests_stock && [ "$(launches)" = 0 ] && [ ! -e "$ROOT/nm.log" ]'

echo
echo "合计：通过 $pass 项，失败 $fail 项"
[ "$fail" = 0 ]