#!/bin/bash
# ============================================================
# OctoCrack 构建 + 打包脚本（GitHub Actions macOS runner 执行）
#
# 流程：
#   1. 编译 OctoCrack.m -> OctoCrack.dylib (arm64)   [已由 workflow 完成]
#   2. 解包脱壳版 zip
#   3. 用 Python 直接向主二进制追加 LC_LOAD_DYLIB load command（无外部依赖）
#   4. 复制 dylib 到 Frameworks/
#   5. ldid 假签（越狱侧载）
#   6. 打包成 OctoBrowser_unlocked.ipa
# ============================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/build"
OUT_DYLIB="$ROOT/OctoCrack.dylib"   # workflow 编译产物在仓库根目录
ZIP="$(ls "$ROOT"/*.zip 2>/dev/null | head -1)"

echo "==> [1/6] 准备"
[ -f "$OUT_DYLIB" ] || { echo "!! 找不到 OctoCrack.dylib"; exit 1; }
[ -f "$ZIP" ] || { echo "!! 找不到脱壳版 zip"; exit 1; }
rm -rf "$WORK"; mkdir -p "$WORK"

echo "==> [2/6] 解包脱壳版 zip"
UNPACK="$WORK/unpack"
mkdir -p "$UNPACK"
python3 - "$ZIP" "$UNPACK" <<'PYEOF'
import sys, zipfile, os
zip_path, out_dir = sys.argv[1], sys.argv[2]
z = zipfile.ZipFile(zip_path)
for info in z.infolist():
    name = info.filename
    target = os.path.join(out_dir, name)
    if name.endswith('/'):
        os.makedirs(target, exist_ok=True)
    else:
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with z.open(info) as src, open(target, 'wb') as dst:
            dst.write(src.read())
print("    解包完成, 条目数:", len(z.infolist()))
PYEOF
APP_DIR="$(find "$UNPACK" -maxdepth 4 -name "*.app" -type d | head -1)"
[ -n "$APP_DIR" ] || { echo "!! 找不到 .app"; find "$UNPACK" -maxdepth 3 | head -40; exit 1; }
echo "    .app: $APP_DIR"
MAIN_BIN="$APP_DIR/MobileBrowser"
[ -f "$MAIN_BIN" ] || MAIN_BIN="$(find "$APP_DIR" -maxdepth 1 -type f -name "MobileBrowser" | head -1)"
[ -f "$MAIN_BIN" ] || { echo "!! 找不到主二进制"; ls -la "$APP_DIR"; exit 1; }
echo "    主二进制: $MAIN_BIN"

echo "==> [3/6] 复制 dylib 到 Frameworks/"
FW_DIR="$APP_DIR/Frameworks"
mkdir -p "$FW_DIR"
cp "$OUT_DYLIB" "$FW_DIR/OctoCrack.dylib"

echo "==> [3.5/6] 用 Python 向主二进制追加 LC_LOAD_DYLIB"
python3 - "$MAIN_BIN" "@executable_path/Frameworks/OctoCrack.dylib" <<'PYEOF'
import sys, struct

binpath, dylib_name = sys.argv[1], sys.argv[2]

d = bytearray(open(binpath, 'rb').read())
magic = struct.unpack('<I', d[:4])[0]
assert magic == 0xfeedfacf, f"not MH64: {hex(magic)}"

ncmds = struct.unpack('<I', d[16:20])[0]
sizeofcmds = struct.unpack('<I', d[20:24])[0]

# 检查是否已注入
if dylib_name.encode() in d:
    print("    已注入过，跳过")
    sys.exit(0)

# 构造 LC_LOAD_DYLIB load command
# struct dylib_command (mach-o/loader.h):
#   cmd(4) + cmdsize(4) + name_offset(4) + timestamp(4)
#   + current_version(4) + compatibility_version(4) + name\0
# 头部固定 24 字节; name_offset 固定 = sizeof(dylib_command) = 24
name_bytes = dylib_name.encode() + b'\x00'
cmdsize = 24 + len(name_bytes)
cmdsize = (cmdsize + 7) & ~7  # 8 字节对齐
name_padded = name_bytes + b'\x00' * (cmdsize - 24 - len(name_bytes))

lc_load_dylib = 0xC
cmd = struct.pack('<II', lc_load_dylib, cmdsize)          # cmd + cmdsize
cmd += struct.pack('<I', 24)                              # name_offset = 24 (固定)
cmd += struct.pack('<III', 2, 0x10000, 0x10000)           # timestamp=2, current=1.0.0, compat=1.0.0
cmd += name_padded                                        # 名称字符串

# 追加位置：load commands 末尾（header + sizeofcmds 处），不移动任何文件数据。
# 关键：绝不能"插入"字节——插入会让 load commands 之后的全部文件数据后移，
# 而 LC_DYLD_EXPORTS_TRIE / LC_DYLD_CHAINED_FIXUPS / LC_SYMTAB / LC_CODE_SIGNATURE
# 等命令里的 dataoff 仍是旧值，dyld 解析导出表时报
# "unknown exports flag bits in value payload"。
# load commands 区结束于 32+sizeofcmds，第一个 section 数据在页边界（通常 0x4000），
# 中间是空闲对齐区，足够放下 72 字节命令。LiveContainer 自己注入 TweakLoader 也是这么做的。
append_at = 32 + sizeofcmds
free = 0x4000 - append_at  # 保守估计：直到第一个页边界
assert len(cmd) <= free, f"load commands 空闲区不足: 需要{len(cmd)} 剩{free}"
d[append_at:append_at+len(cmd)] = cmd   # 覆盖空闲 padding，文件长度不变

# 更新 ncmds 和 sizeofcmds
ncmds += 1
sizeofcmds += cmdsize
struct.pack_into('<I', d, 16, ncmds)
struct.pack_into('<I', d, 20, sizeofcmds)

open(binpath, 'wb').write(d)
print(f"    已注入 LC_LOAD_DYLIB ({dylib_name}), 新 ncmds={ncmds}")
PYEOF

echo "==> [4/6] 重签名"
rm -rf "$APP_DIR/_CodeSignature"
ENT="$WORK/ent.plist"
cat > "$ENT" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>get-task-allow</key><true/>
</dict></plist>
EOF
# 先签 dylib 和 framework，再签主二进制
for fw in "$FW_DIR"/*.framework "$FW_DIR"/*.dylib; do
  [ -e "$fw" ] || continue
  ldid -S "$fw" 2>/dev/null || true
done
ldid -S"$ENT" "$MAIN_BIN" 2>/dev/null || ldid -S "$MAIN_BIN" 2>/dev/null || true
echo "    签名完成"

echo "==> [5/6] 打包 ipa"
PAYLOAD="$WORK/Payload"
mkdir -p "$PAYLOAD"
cp -R "$APP_DIR" "$PAYLOAD/"
(cd "$WORK" && zip -qry OctoBrowser_unlocked.ipa Payload && rm -rf Payload)

echo "==> [6/6] 完成"
ls -la "$WORK/OctoBrowser_unlocked.ipa"
file "$WORK/OctoBrowser_unlocked.ipa"
