#!/bin/sh
# 把暂存好的 frida 17.32.1 Python 绑定装进系统 dist-packages，旧绑定重命名保留为备份。
set -eu
SRC="${TMPDIR:?}/apelin-frida-17321-b"
DEST=/usr/local/lib/python3.9/dist-packages
NEWMETA=frida-17.32.1.dist-info
OLDMETA=frida-17.30.0.dist-info

[ -d "$SRC/frida" ] || { echo "缺少暂存模块 $SRC/frida"; exit 1; }
[ -d "$SRC/$NEWMETA" ] || { echo "缺少暂存元数据 $SRC/$NEWMETA"; exit 1; }
[ -d "$DEST" ] || { echo "目标目录不存在 $DEST"; exit 1; }
if find "$SRC/frida" "$SRC/$NEWMETA" -type l | grep -q .; then
  echo "暂存中有符号链接，停止"; exit 1
fi

STAMP=$(date +%s)
TXN="$DEST/.apelin-frida-install-$STAMP"
BK="$DEST/.apelin-frida-backup-17.30.0-$STAMP"
mkdir "$TXN"; chmod 700 "$TXN"
cp -a "$SRC/frida" "$SRC/$NEWMETA" "$TXN/"
chown -R root:wheel "$TXN"
chmod -R go-w "$TXN"
find "$TXN" -type d -exec chmod 755 {} +
find "$TXN" -type f -exec chmod 644 {} +
chmod 755 "$TXN/frida/_frida.abi3.so"
mkdir "$BK"; chmod 755 "$BK"

restore() {
  echo "安装失败，回滚"
  [ -e "${DEST:?}/frida" ] && rm -rf "${DEST:?}/frida" || true
  [ -e "${DEST:?}/${NEWMETA:?}" ] && rm -rf "${DEST:?}/${NEWMETA:?}" || true
  [ -d "$BK/frida" ] && mv "$BK/frida" "$DEST/frida" || true
  [ -d "$BK/$OLDMETA" ] && mv "$BK/$OLDMETA" "$DEST/$OLDMETA" || true
  find "$TXN" -mindepth 1 -maxdepth 1 -exec mv {} "$DEST/" \; 2>/dev/null || true
  exit 1
}

mv "$DEST/frida" "$BK/frida"
mv "$DEST/$OLDMETA" "$BK/$OLDMETA"
mv "$TXN/frida" "$DEST/frida" || restore
mv "$TXN/$NEWMETA" "$DEST/$NEWMETA" || restore
rmdir "$TXN"
echo "已安装：$DEST/frida  $(cat "$DEST/$NEWMETA/METADATA" | grep -m1 '^Version:')"
echo "备份：$BK"