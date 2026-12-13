#!/data/data/com.termux/files/usr/bin/bash
# Cài đặt upfile thành lệnh `upfile` trên Termux.
# Dùng được cả khi chạy trong thư mục repo lẫn cài một dòng:
#   curl -fsSL https://raw.githubusercontent.com/khahdihdz/up5m/main/install.sh | bash
set -eu

RAW_URL="https://raw.githubusercontent.com/khahdihdz/up5m/main/upfile.sh"
SRC_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd || printf '.')
SRC="$SRC_DIR/upfile.sh"
TMP_SRC=""

cleanup() {
    [ -n "$TMP_SRC" ] && rm -f -- "$TMP_SRC"
}
trap cleanup EXIT

if [ ! -f "$SRC" ]; then
    # Cài qua curl | bash: không có file cạnh bên, tải bản mới nhất từ GitHub.
    if ! command -v curl >/dev/null 2>&1; then
        echo "Chưa có curl, hãy chạy: pkg install curl -y" >&2
        exit 1
    fi
    TMP_SRC=$(mktemp "${TMPDIR:-$HOME/.cache}/upfile-download.XXXXXX" 2>/dev/null || mktemp)
    echo "Đang tải upfile.sh từ GitHub..."
    # Cache-bust + no-cache để tránh bản cũ trên raw.githubusercontent.
    curl -fsSL -H 'Cache-Control: no-cache' "$RAW_URL?ts=$(date +%s)" -o "$TMP_SRC"
    if ! grep -q '^APP_VERSION=' "$TMP_SRC"; then
        echo "File tải về không đúng upfile.sh, dừng cài đặt." >&2
        exit 1
    fi
    if command -v bash >/dev/null 2>&1 && ! bash -n "$TMP_SRC"; then
        echo "File tải về lỗi cú pháp, dừng cài đặt." >&2
        exit 1
    fi
    SRC="$TMP_SRC"
fi

if [ -n "${PREFIX:-}" ] && [ -d "$PREFIX/bin" ]; then
    DEST_DIR="$PREFIX/bin"
else
    DEST_DIR="$HOME/.local/bin"
fi
DEST="$DEST_DIR/upfile"

mkdir -p -- "$DEST_DIR"
# Xóa bản cũ trước để tránh cài đè lên bản lỗi/stale.
rm -f -- "$DEST"
cp -- "$SRC" "$DEST"
chmod +x -- "$DEST"

echo "Đã cài: $DEST"
grep -m1 '^APP_VERSION=' "$DEST" || true
hash -r 2>/dev/null || true

case ":$PATH:" in
    *":$DEST_DIR:"*)
        echo "Chạy lệnh: upfile"
        ;;
    *)
        echo "Thư mục cài chưa có trong PATH. Chạy:"
        echo "  export PATH=\"$DEST_DIR:\$PATH\""
        echo "rồi chạy: upfile"
        echo "Muốn dùng lâu dài, thêm dòng export trên vào ~/.bashrc"
        ;;
esac

if ! command -v curl >/dev/null 2>&1; then
    echo "Chưa có curl, hãy chạy: pkg install curl -y"
fi
