#!/bin/bash
# 把 hp_raw 交给 DKMS 管理 —— 以后「内核升级 → 模块自动重建」，不再手动 build/insmod
#
#   sudo bash scripts/install-dkms.sh              # 装 / 升级（源码没改就是空操作）
#   sudo bash scripts/install-dkms.sh --force      # 同一份源码也强制重建
#   sudo bash scripts/install-dkms.sh --uninstall  # 从 DKMS 里摘掉（不影响已加载的模块）
#
# 顺带做掉的两件事（这是「内核升级不炸」的关键，不是可选）：
#   1. /etc/modules-load.d/hp_raw.conf   → 开机由 systemd-modules-load 加载
#   2. /etc/modprobe.d/hp_raw.conf       → softdep hp_raw pre: wmi hp_wmi
#      （hp_raw_init() 里有 wmi_has_guid(HPWMI_BIOS_GUID)，要 wmi 总线先就位；
#        少了这行，开机早期加载直接 -ENODEV。现在能跑只是因为 udev 恰好先加载了 HP 的驱动）
#
# 写锁（allow_write）故意不写进 modprobe.d：由 omen-cpu-hold.service 在服务里
# `echo 1 > /sys/module/hp_raw/parameters/allow_write` 打开，stop 后自动关。
#
# 版本号 = 1.0.YYYYMMDD.<源码 sha8>：源码一变就是新版本（DKMS 不会拿旧产物糊弄你），
# 同一天同一份源码重复跑则是空操作。
set -eu
export LC_ALL=C
SRC=$(cd "$(dirname "$0")/.." && pwd)
TPL=$SRC/modules/dkms
MOD=hp_raw				# 本仓库只负责这一个模块
MAIN=hp_raw.c
KVER=$(uname -r)

FORCE=0
UNINSTALL=0

usage() {
	cat >&2 <<EOF
用法: sudo bash scripts/install-dkms.sh [--force | --uninstall]

  （无参数）   安装（或升级到当前源码的版本），并配好开机自动加载
  --force      同一份源码也强制重建（改了 .c 之外的东西、或想排出环境问题时用）
  --uninstall  从 DKMS 摘掉（同时删掉 modules-load.d / modprobe.d 配置）
EOF
	exit "${1:-1}"
}

while [ $# -gt 0 ]; do
	case $1 in
	--force) FORCE=1; shift ;;
	--uninstall) UNINSTALL=1; shift ;;
	-h|--help) usage 0 ;;
	*) echo "未知参数：$1" >&2; usage ;;
	esac
done

[ "$(id -u)" = 0 ] || { echo "需要 root：sudo bash scripts/install-dkms.sh $*"; exit 1; }
command -v dkms >/dev/null 2>&1 || { echo "缺 dkms：sudo dnf install dkms"; exit 1; }
[ -d "/lib/modules/$KVER/build" ] || { echo "缺 kernel-devel：sudo dnf install kernel-devel-$KVER"; exit 1; }

mod_ver() { # 1.0.日期.源码前 8 位 —— 源码不改就不变版本
	echo "1.0.$(date +%Y%m%d).$(sha256sum "$SRC/modules/$MOD/$MAIN" | cut -c1-8)"
}

stage() { # stage <版本> → 打印暂存目录（DKMS 只会把它复制走，原目录可删）
	local v=$1 d
	d=$(mktemp -d "/tmp/dkms-$MOD.XXXXXX")
	mkdir -p "$d/$MOD"
	# 只带源码：.o/.ko/.cmd 是上一轮的构建产物，带进 DKMS 会干扰增量编译
	find "$SRC/modules/$MOD" -maxdepth 1 -type f \
		\( -name '*.c' -o -name '*.h' -o -name 'Makefile' \) \
		-exec cp -p {} "$d/$MOD/" \;
	if [ ! -f "$d/$MOD/$MAIN" ]; then
		echo "!! 找不到源码：$SRC/modules/$MOD/$MAIN" >&2
		rm -rf "$d"
		return 1
	fi
	sed "s|@VERSION@|$v|g" "$TPL/$MOD.dkms.conf.in" > "$d/$MOD/dkms.conf"
	echo "$d"
}

ver_list() { dkms status -m "$MOD" 2>/dev/null | sed -n "s|^$MOD/\([^,]*\),.*|\1|p" | sort -u; }

if [ "$UNINSTALL" = 1 ]; then
	echo "== 从 DKMS 摘掉 $MOD"
	for v in $(ver_list); do
		dkms remove -m "$MOD" -v "$v" --all >/dev/null 2>&1 || true
	done
	rm -f /etc/modules-load.d/hp_raw.conf /etc/modprobe.d/hp_raw.conf
	depmod -a "$KVER"
	echo "   剩余：$(ver_list | tr '\n' ' ')(空即已摘干净)"
	echo "已加载的模块仍在内存里，重启后生效。"
	exit 0
fi

VER=$(mod_ver)
if [ "$FORCE" = 0 ] && dkms status -m "$MOD" -v "$VER" -k "$KVER" 2>/dev/null | grep -q ': installed'; then
	echo "== $MOD/$VER 已装（跳过；要重建加 --force）"
else
	echo "== 编译 $MOD/$VER（内核 $KVER）"
	DIR=$(stage "$VER")
	dkms add "$DIR/$MOD" >/dev/null 2>&1 || true	# 已登记过就忽略
	if ! dkms build -m "$MOD" -v "$VER" -k "$KVER" --force >/dev/null; then
		echo "!! dkms build 失败，看：/var/lib/dkms/$MOD/$VER/build/make.log" >&2
		exit 1
	fi
	dkms install -m "$MOD" -v "$VER" -k "$KVER" --force >/dev/null \
		|| { echo "!! dkms install 失败" >&2; exit 1; }
	rm -rf "$DIR"
fi
for old in $(ver_list); do
	[ "$old" = "$VER" ] && continue
	echo "   清理旧版本 $MOD/$old"
	dkms remove -m "$MOD" -v "$old" --all >/dev/null 2>&1 || true
done
depmod -a "$KVER"

echo "== 配开机自动加载（modules-load.d + modprobe.d）"
printf '# DKMS 装的 hp_raw，开机由 systemd-modules-load 拉起\nhp_raw\n' \
	> /etc/modules-load.d/hp_raw.conf
cat > /etc/modprobe.d/hp_raw.conf <<'EOF'
# hp_raw_init() 里 wmi_has_guid(HPWMI_BIOS_GUID) 需要 wmi 总线先初始化，
# 否则开机早期加载直接 -ENODEV。
# 注意：allow_write 故意不放这里 —— 写锁由 omen-cpu-hold.service 运行时打开。
softdep hp_raw pre: wmi hp_wmi
EOF

echo
echo "== 状态"
dkms status 2>/dev/null | sed 's/^/  /'
echo "   模块位置：$(modinfo -n "$MOD" 2>/dev/null || echo '（modinfo 找不到，检查 depmod）')"
cat <<EOF

内核升级后：
  dnf 装新内核时 dkms 会自动为它重建（/usr/lib/kernel/install.d/40-dkms.install）
  → 重启后 systemd-modules-load 按 softdep 先 wmi 再 hp_raw
  → omen-cpu-hold 打开写锁 → 补 RAPL → 重申档位
不需要再做任何手工步骤。

下一步：
  sudo bash $SRC/scripts/install-hold.sh      # 让服务改用 modprobe（新 unit）
  sudo systemctl restart omen-cpu-hold
  sudo bash $SRC/scripts/hpraw.sh ecl | head -3
EOF