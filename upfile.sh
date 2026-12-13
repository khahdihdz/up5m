#!/data/data/com.termux/files/usr/bin/bash
# upfile - Menu Termux upload file lên Gofile và Pixeldrain qua API chính thức.
# Gofile: POST https://upload.gofile.io/uploadfile (guest được, token tùy chọn)
# Pixeldrain: PUT https://pixeldrain.com/api/file/{name} (bắt buộc API key)

APP_NAME="upfile"
APP_VERSION="1.1.0"

set -u
umask 077

CONFIG_DIR="${UPFILE_CONFIG_DIR:-$HOME/.config/upfile}"
DATA_DIR="${UPFILE_DATA_DIR:-$HOME/.local/share/upfile}"
CACHE_DIR="${UPFILE_CACHE_DIR:-$HOME/.cache/upfile}"
CONFIG_FILE="$CONFIG_DIR/config"
HISTORY_FILE="$DATA_DIR/history.tsv"

# Co the ghi de khi test local; mac dinh la endpoint chinh thuc.
GOFILE_UPLOAD_URL="${UPFILE_GOFILE_URL:-https://upload.gofile.io/uploadfile}"
PIXELDRAIN_BASE_URL="${UPFILE_PIXELDRAIN_BASE:-https://pixeldrain.com}"
PIXELDRAIN_KEY_PAGE="https://pixeldra.in/user/api_keys"
# Nguon cap nhat truc tiep tu repo GitHub cua script.
UPDATE_RAW_BASE="${UPFILE_UPDATE_BASE:-https://raw.githubusercontent.com/khahdihdz/up5m/main}"

PIXELDRAIN_API_KEY="${PIXELDRAIN_API_KEY:-}"
GOFILE_TOKEN="${GOFILE_TOKEN:-}"
GOFILE_FOLDER_ID="${GOFILE_FOLDER_ID:-}"

LAST_LINK=""
LAST_GOFILE_FOLDER=""
LAST_GOFILE_LINK=""
TMP_FILES=()

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_RED=$'\033[31m'
    C_CYAN=$'\033[36m'
else
    C_RESET="" C_BOLD="" C_GREEN="" C_YELLOW="" C_RED="" C_CYAN=""
fi

cleanup_tmp() {
    local f
    for f in "${TMP_FILES[@]:-}"; do
        [ -n "$f" ] && rm -f -- "$f"
    done
}
trap cleanup_tmp EXIT

info()  { printf '%s\n' "$*"; }
ok()    { printf '%s%s%s\n' "$C_GREEN" "$*" "$C_RESET"; }
warn()  { printf '%s%s%s\n' "$C_YELLOW" "$*" "$C_RESET" >&2; }
err()   { printf '%s%s%s\n' "$C_RED" "$*" "$C_RESET" >&2; }

ensure_dirs() {
    mkdir -p -- "$CONFIG_DIR" "$DATA_DIR" "$CACHE_DIR" || return 1
    chmod 700 -- "$CONFIG_DIR" "$DATA_DIR" "$CACHE_DIR" 2>/dev/null || true
}

# ---------- Config: KEY=value, doc truc tiep, khong source file ----------
config_get() {
    local want="$1" line key value
    [ -f "$CONFIG_FILE" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            *=*)
                key=${line%%=*}
                value=${line#*=}
                if [ "$key" = "$want" ]; then
                    printf '%s' "$value"
                    return 0
                fi
                ;;
        esac
    done < "$CONFIG_FILE"
    return 0
}

config_set() {
    local want="$1" new_value="$2" tmp line key saved
    ensure_dirs || return 1
    tmp=$(mktemp "$CONFIG_DIR/.config.XXXXXX") || return 1
    TMP_FILES+=("$tmp")
    if [ -f "$CONFIG_FILE" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            key=${line%%=*}
            [ "$key" = "$want" ] || printf '%s\n' "$line" >> "$tmp"
        done < "$CONFIG_FILE"
    fi
    if [ -n "$new_value" ]; then
        printf '%s=%s\n' "$want" "$new_value" >> "$tmp"
    fi
    chmod 600 -- "$tmp" 2>/dev/null || true
    mv -f -- "$tmp" "$CONFIG_FILE" || return 1
    chmod 600 -- "$CONFIG_FILE" 2>/dev/null || true
    # Doc lai de xac nhan da ghi dung, ke ca gia tri co ky tu dac biet.
    saved=$(config_get "$want")
    [ "$saved" = "$new_value" ]
}

load_config() {
    ensure_dirs || return 1
    [ -n "$PIXELDRAIN_API_KEY" ] || PIXELDRAIN_API_KEY=$(config_get PIXELDRAIN_API_KEY)
    [ -n "$GOFILE_TOKEN" ]       || GOFILE_TOKEN=$(config_get GOFILE_TOKEN)
    [ -n "$GOFILE_FOLDER_ID" ]   || GOFILE_FOLDER_ID=$(config_get GOFILE_FOLDER_ID)
}

# ---------- Tien ich ----------
human_size() {
    awk -v b="$1" 'BEGIN {
        split("B KB MB GB TB PB", u, " "); i = 1;
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        if (i == 1) printf "%d %s", b, u[i]; else printf "%.2f %s", b, u[i]
    }'
}

file_size() {
    local s
    s=$(stat -c %s -- "$1" 2>/dev/null) && { printf '%s' "$s"; return 0; }
    wc -c < "$1" | tr -d ' '
}

file_mtime() {
    stat -c %Y -- "$1" 2>/dev/null || printf '0'
}

# Ma hoa phan tram theo tung byte UTF-8, dung cho ten file tren URL Pixeldrain.
url_encode() {
    local hex pair byte i
    hex=$(printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n')
    i=0
    while [ "$i" -lt "${#hex}" ]; do
        pair=${hex:i:2}
        byte=$((16#$pair))
        if { [ "$byte" -ge 48 ] && [ "$byte" -le 57 ]; } ||
           { [ "$byte" -ge 65 ] && [ "$byte" -le 90 ]; } ||
           { [ "$byte" -ge 97 ] && [ "$byte" -le 122 ]; } ||
           [ "$byte" -eq 45 ] || [ "$byte" -eq 95 ] ||
           [ "$byte" -eq 46 ] || [ "$byte" -eq 126 ]; then
            printf "\\x$pair"
        else
            printf '%%%s' "$(printf '%s' "$pair" | tr 'a-f' 'A-F')"
        fi
        i=$((i + 2))
    done
}

# Lay mot truong chuoi trong JSON phang. Chi dung cho id/link/status (ASCII),
# khong dung de hien thi ten file tu server.
json_string() {
    local file="$1" key="$2" value
    value=$(sed -n "s/.*\"$key\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$file" | head -n 1)
    value=${value//\\\//\/}
    printf '%s' "$value"
}

json_success_true() {
    grep -Eq '"success"[[:space:]]*:[[:space:]]*true' "$1"
}

sanitize_field() {
    printf '%s' "$1" | tr '\t\r\n' '   '
}

save_history() {
    local service="$1" name="$2" size="$3" link="$4" id="$5"
    ensure_dirs || return 1
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$service" \
        "$(sanitize_field "$name")" "$size" "$link" "$id" >> "$HISTORY_FILE"
    chmod 600 -- "$HISTORY_FILE" 2>/dev/null || true
}

copy_link() {
    local link="$1"
    if command -v termux-clipboard-set >/dev/null 2>&1; then
        if printf '%s' "$link" | termux-clipboard-set 2>/dev/null; then
            ok "Đã copy link vào clipboard."
            return 0
        fi
    fi
    return 1
}

check_curl() {
    if command -v curl >/dev/null 2>&1; then
        return 0
    fi
    err "Chưa có curl. Trên Termux chạy: pkg install curl -y"
    if command -v pkg >/dev/null 2>&1 && [ -t 0 ]; then
        local ans
        printf 'Cài curl ngay bây giờ? [y/N]: '
        read -r ans || ans=""
        case "$ans" in
            y|Y|yes|YES)
                pkg install curl -y && command -v curl >/dev/null 2>&1 && return 0
                ;;
        esac
    fi
    return 1
}

# Chay curl, gui Bearer token qua stdin config de token khong nam tren dong lenh.
# Tham so: token (co the rong), cac tham so curl con lai.
run_curl() {
    local token="$1"; shift
    if [ -n "$token" ]; then
        local escaped=${token//\\/\\\\}
        escaped=${escaped//\"/\\\"}
        ( set -o pipefail
          printf 'header = "Authorization: Bearer %s"\n' "$escaped" | curl -K - "$@" )
    else
        curl "$@"
    fi
}

save_error_response() {
    local service="$1" resp="$2" dest="$CACHE_DIR/last_error_${service}.json"
    ensure_dirs >/dev/null 2>&1 || return 0
    cp -f -- "$resp" "$dest" 2>/dev/null && chmod 600 -- "$dest" 2>/dev/null
    warn "Phản hồi lỗi đã lưu tại: $dest"
}

# ---------- Chon file ----------
normalize_path() {
    local p="$1"
    # Bo khoang trang dau/cuoi va dau nhay bao quanh neu co.
    p=${p#"${p%%[![:space:]]*}"}
    p=${p%"${p##*[![:space:]]}"}
    case "$p" in
        \"*\") p=${p#\"}; p=${p%\"} ;;
        \'*\') p=${p#\'}; p=${p%\'} ;;
    esac
    case "$p" in
        "~") p=$HOME ;;
        "~/"*) p=$HOME/${p#\~/} ;;
        '$HOME') p=$HOME ;;
        '$HOME/'*) p=$HOME/${p#\$HOME/} ;;
    esac
    printf '%s' "$p"
}

validate_file() {
    local path="$1"
    if [ ! -e "$path" ]; then
        err "Không tìm thấy file: $path"
        return 1
    fi
    if [ ! -f "$path" ]; then
        err "Đây không phải file thường (có thể là thư mục): $path"
        return 1
    fi
    if [ ! -r "$path" ]; then
        err "Không đọc được file: $path"
        info "Nếu file ở bộ nhớ điện thoại, chạy termux-setup-storage rồi thử lại."
        return 1
    fi
    local size
    size=$(file_size "$path")
    if [ "$size" -eq 0 ]; then
        err "File rỗng (0 byte), server sẽ từ chối: $path"
        return 1
    fi
    return 0
}

pick_recent_file() {
    local dirs=() d
    for d in "$HOME/storage/downloads" "$HOME/storage/shared/Download" \
             "/sdcard/Download" "$HOME/Downloads"; do
        [ -d "$d" ] && dirs+=("$d")
    done

    local listing
    listing=$(mktemp "$CACHE_DIR/.listing.XXXXXX") || return 1
    TMP_FILES+=("$listing")

    local f canon
    declare -A seen=()
    for d in "${dirs[@]:-}"; do
        [ -n "$d" ] || continue
        while IFS= read -r f; do
            [ -f "$f" ] || continue
            canon=$(readlink -f -- "$f" 2>/dev/null || printf '%s' "$f")
            [ -n "${seen[$canon]:-}" ] && continue
            seen[$canon]=1
            printf '%s\t%s\n' "$(file_mtime "$f")" "$f" >> "$listing"
        done <<EOF
$(find -L "$d" -maxdepth 3 -type f ! -name '.*' -print 2>/dev/null)
EOF
    done
    # Them file o ngay thu muc home.
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        canon=$(readlink -f -- "$f" 2>/dev/null || printf '%s' "$f")
        [ -n "${seen[$canon]:-}" ] && continue
        seen[$canon]=1
        printf '%s\t%s\n' "$(file_mtime "$f")" "$f" >> "$listing"
    done <<EOF
$(find -L "$HOME" -maxdepth 1 -type f ! -name '.*' -print 2>/dev/null)
EOF

    if [ ! -s "$listing" ]; then
        warn "Không tìm thấy file nào trong Download/home."
        warn "Hãy chạy termux-setup-storage, hoặc nhập đường dẫn thủ công."
        return 1
    fi

    local -a paths=()
    local ts path n=0
    info ""
    info "${C_BOLD}File gần đây nhất:${C_RESET}"
    while IFS=$'\t' read -r ts path; do
        n=$((n + 1))
        paths+=("$path")
        printf ' %2d) %s  (%s)\n' "$n" "$(basename -- "$path")" "$(human_size "$(file_size "$path")")"
        printf '     %s\n' "$path"
    done <<EOF
$(sort -t "$(printf '\t')" -k1,1 -rn "$listing" | head -n 20)
EOF

    local choice
    printf 'Chọn số (0 để hủy): '
    read -r choice || return 1
    case "$choice" in
        ''|0) return 1 ;;
        *[!0-9]*) err "Lựa chọn không hợp lệ."; return 1 ;;
    esac
    if [ "$choice" -lt 1 ] || [ "$choice" -gt "${#paths[@]}" ]; then
        err "Số ngoài danh sách."
        return 1
    fi
    PICKED_FILE=${paths[$((choice - 1))]}
    return 0
}

# Dat CHOSEN_FILE. Tra 1 neu nguoi dung huy.
choose_file() {
    local input
    info ""
    info "Nhập đường dẫn file (Tab để gợi ý tên file),"
    info "hoặc gõ c để chọn file gần đây trong Download, 0 để hủy."
    info "Ví dụ: ~/storage/downloads/app.apk"
    read -r -e -p "Đường dẫn: " input || return 1
    input=$(normalize_path "$input")
    case "$input" in
        ''|0) return 1 ;;
        c|C)
            PICKED_FILE=""
            pick_recent_file || return 1
            CHOSEN_FILE=$PICKED_FILE
            ;;
        *)
            CHOSEN_FILE=$input
            ;;
    esac
    validate_file "$CHOSEN_FILE" || return 1
    return 0
}

confirm_upload() {
    local service_label="$1" file="$2" extra="$3" ans
    info ""
    info "${C_BOLD}Sắp upload:${C_RESET}"
    info "  File: $(basename -- "$file")"
    info "  Dung lượng: $(human_size "$(file_size "$file")") ($(file_size "$file") byte)"
    info "  Đích : $service_label"
    [ -n "$extra" ] && info "  $extra"
    info "  Link trả về ai có cũng mở được, đừng chia sẻ file riêng tư."
    printf 'Enter để upload, 0 để hủy: '
    read -r ans || return 1
    [ "$ans" != "0" ]
}

# ---------- Upload Gofile ----------
# Tham so: file [folderId]. Dat LAST_LINK, LAST_GOFILE_FOLDER, LAST_GOFILE_LINK.
upload_gofile() {
    local file="$1" folder_id="${2:-$GOFILE_FOLDER_ID}"
    local name size resp http_code curl_rc status link code guest_token parent
    name=$(basename -- "$file")
    size=$(file_size "$file")
    resp=$(mktemp "$CACHE_DIR/.gofile_resp.XXXXXX") || return 1
    TMP_FILES+=("$resp")

    # Quote duong dan/ten file trong form de ten co dau cach, ; , van dung.
    local esc_path=${file//\\/\\\\} esc_name=${name//\\/\\\\}
    esc_path=${esc_path//\"/\\\"}
    esc_name=${esc_name//\"/\\\"}

    local -a args=(
        --progress-bar --connect-timeout 30
        -o "$resp" -w '%{http_code}'
        -X POST "$GOFILE_UPLOAD_URL"
        -F "file=@\"$esc_path\";filename=\"$esc_name\""
    )
    [ -n "$folder_id" ] && args+=(-F "folderId=$folder_id")

    info ""
    info "Đang upload lên Gofile: $name ($(human_size "$size"))"
    if [ -n "$GOFILE_TOKEN" ]; then
        info "(dùng token đã lưu)"
    else
        info "(guest, không cần tài khoản)"
    fi
    http_code=$(run_curl "$GOFILE_TOKEN" "${args[@]}")
    curl_rc=$?
    if [ "$curl_rc" -ne 0 ]; then
        err "Upload Gofile thất bại ở tầng mạng (curl exit $curl_rc)."
        err "Không tự thử lại để tránh trùng file; anh kiểm tra mạng rồi chạy lại."
        return 1
    fi

    status=$(json_string "$resp" status)
    if [ "$http_code" != "200" ] || [ "$status" != "ok" ]; then
        err "Gofile trả lỗi: HTTP $http_code, status=${status:-không rõ}"
        case "$status" in
            error-token)     err "Token Gofile không hợp lệ. Vào Cài đặt để đổi/xóa token." ;;
            error-limits)    err "Tài khoản đã chạm giới hạn lưu trữ/số file của Gofile." ;;
            error-rateLimit) err "Bị giới hạn tần suất, đợi một lúc rồi thử lại." ;;
        esac
        save_error_response gofile "$resp"
        return 1
    fi

    link=$(json_string "$resp" downloadPage)
    code=$(json_string "$resp" parentFolderCode)
    parent=$(json_string "$resp" parentFolder)
    guest_token=$(json_string "$resp" guestToken)
    [ -n "$link" ] || { [ -n "$code" ] && link="https://gofile.io/d/$code"; }
    if [ -z "$link" ]; then
        err "Gofile báo ok nhưng không có link trong phản hồi."
        save_error_response gofile "$resp"
        return 1
    fi

    # Guest lan dau: luu guestToken de cac lan sau vao cung tai khoan guest.
    if [ -n "$guest_token" ] && [ -z "$GOFILE_TOKEN" ]; then
        if config_set GOFILE_TOKEN "$guest_token"; then
            GOFILE_TOKEN=$guest_token
            info "Đã lưu guest token Gofile vào config (chmod 600) để dùng lại lần sau."
        else
            warn "Không lưu được guest token; link vẫn dùng bình thường."
        fi
    fi

    LAST_LINK=$link
    LAST_GOFILE_LINK=$link
    [ -n "$parent" ] && LAST_GOFILE_FOLDER=$parent
    save_history "gofile" "$name" "$size" "$link" "${code:-$parent}"
    ok "Gofile xong: $name"
    printf 'Link: %s\n' "$link"
    return 0
}

# ---------- Upload Pixeldrain ----------
upload_pixeldrain() {
    local file="$1"
    local name size resp http_code curl_rc id link value message
    name=$(basename -- "$file")
    size=$(file_size "$file")

    if [ -z "$PIXELDRAIN_API_KEY" ]; then
        err "Pixeldrain bắt buộc API key, không hỗ trợ upload ẩn danh."
        info "Lấy key tại: $PIXELDRAIN_KEY_PAGE"
        if [ -t 0 ]; then
            local ans
            printf 'Nhập API key ngay bây giờ? [y/N]: '
            read -r ans || ans=""
            case "$ans" in
                y|Y|yes|YES) set_pixeldrain_key || return 1 ;;
                *) return 1 ;;
            esac
        else
            err "Chạy menu Cài đặt để nhập key trước."
            return 1
        fi
    fi
    [ -n "$PIXELDRAIN_API_KEY" ] || return 1

    resp=$(mktemp "$CACHE_DIR/.pixeldrain_resp.XXXXXX") || return 1
    TMP_FILES+=("$resp")

    info ""
    info "Đang upload lên Pixeldrain: $name ($(human_size "$size"))"
    http_code=$(run_curl "$PIXELDRAIN_API_KEY" \
        --progress-bar --connect-timeout 30 \
        -o "$resp" -w '%{http_code}' \
        -H 'Content-Type: application/octet-stream' \
        -T "$file" \
        "$PIXELDRAIN_BASE_URL/api/file/$(url_encode "$name")")
    curl_rc=$?
    if [ "$curl_rc" -ne 0 ]; then
        err "Upload Pixeldrain thất bại ở tầng mạng (curl exit $curl_rc)."
        err "Không tự thử lại để tránh trùng file; anh kiểm tra mạng rồi chạy lại."
        return 1
    fi

    id=$(json_string "$resp" id)
    if { [ "$http_code" != "200" ] && [ "$http_code" != "201" ]; } || ! json_success_true "$resp" || [ -z "$id" ]; then
        value=$(json_string "$resp" value)
        message=$(json_string "$resp" message)
        err "Pixeldrain trả lỗi: HTTP $http_code ${value:+($value)}"
        [ -n "$message" ] && err "$message"
        case "$value" in
            authentication_required|authentication_failed)
                err "API key thiếu/sai/hết hạn. Lấy key mới tại $PIXELDRAIN_KEY_PAGE" ;;
            file_too_large)
                err "File vượt giới hạn dung lượng của gói Pixeldrain hiện tại." ;;
            user_out_of_space|too_many_files)
                err "Tài khoản Pixeldrain hết dung lượng hoặc quá nhiều file." ;;
        esac
        save_error_response pixeldrain "$resp"
        return 1
    fi

    link="https://pixeldrain.com/u/$id"
    LAST_LINK=$link
    save_history "pixeldrain" "$name" "$size" "$link" "$id"
    ok "Pixeldrain xong: $name"
    printf 'Link: %s\n' "$link"
    printf 'Link tải trực tiếp: https://pixeldrain.com/api/file/%s\n' "$id"
    return 0
}

# Upload mot danh sach file lên mot dich. Gofile: cac file cung mot thu muc/link.
upload_batch() {
    local service="$1"; shift
    local file rc=0 done_count=0 folder_for_batch="$GOFILE_FOLDER_ID"
    LAST_GOFILE_FOLDER=""
    for file in "$@"; do
        file=$(normalize_path "$file")
        if ! validate_file "$file"; then
            rc=1
            continue
        fi
        case "$service" in
            gofile)
                if upload_gofile "$file" "$folder_for_batch"; then
                    done_count=$((done_count + 1))
                    # File sau vao cung thu muc voi file dau de chung mot link.
                    [ -n "$LAST_GOFILE_FOLDER" ] && folder_for_batch=$LAST_GOFILE_FOLDER
                else
                    rc=1
                fi
                ;;
            pixeldrain)
                if upload_pixeldrain "$file"; then
                    done_count=$((done_count + 1))
                else
                    rc=1
                fi
                ;;
        esac
    done
    info ""
    local service_label=$service
    [ "$service" = "gofile" ] && service_label="Gofile"
    [ "$service" = "pixeldrain" ] && service_label="Pixeldrain"
    info "Hoàn tất $done_count/$# file lên $service_label."
    return $rc
}

# ---------- Cai dat key/token ----------
set_secret() {
    # Tham so: config_key, nhan hien thi, bien toan cuc can cap nhat
    local config_key="$1" label="$2" var_name="$3" value
    info ""
    info "$label"
    info "Nhập ẩn (không hiện ký tự). Enter trống để hủy, gõ - để xóa giá trị đã lưu."
    read -r -s -p "Giá trị: " value || return 1
    printf '\n'
    if [ -z "$value" ]; then
        info "Đã hủy, giữ nguyên giá trị cũ."
        return 1
    fi
    if [ "$value" = "-" ]; then
        if config_set "$config_key" ""; then
            printf -v "$var_name" '%s' ""
            ok "Đã xóa $label khỏi config."
            return 0
        fi
        err "Xóa thất bại."
        return 1
    fi
    if config_set "$config_key" "$value"; then
        printf -v "$var_name" '%s' "$value"
        ok "Đã lưu $label vào $CONFIG_FILE (chmod 600, không in ra màn hình)."
        return 0
    fi
    err "Lưu thất bại, giá trị cũ vẫn còn nguyên."
    return 1
}

set_pixeldrain_key() {
    info "Lấy API key Pixeldrain tại: $PIXELDRAIN_KEY_PAGE"
    set_secret PIXELDRAIN_API_KEY "API key Pixeldrain" PIXELDRAIN_API_KEY
}

set_gofile_token() {
    info "Token Gofile là tùy chọn: không có thì upload guest."
    info "Token nằm ở trang API/profile khi đã đăng nhập gofile.io."
    set_secret GOFILE_TOKEN "Token Gofile" GOFILE_TOKEN
}

set_gofile_folder() {
    local value
    info ""
    info "FolderId Gofile (tùy chọn): đặt thì mọi file vào đúng thư mục đó."
    info "Enter trống để giữ nguyên, gõ - để xóa (mỗi lần upload tạo thư mục mới)."
    read -r -p "FolderId: " value || return 1
    value=$(normalize_path "$value")
    if [ -z "$value" ]; then
        info "Giữ nguyên: ${GOFILE_FOLDER_ID:-chưa đặt}"
        return 0
    fi
    if [ "$value" = "-" ]; then
        config_set GOFILE_FOLDER_ID "" && GOFILE_FOLDER_ID="" && ok "Đã xóa FolderId."
        return 0
    fi
    case "$value" in
        *[!A-Za-z0-9-]*)
            warn "FolderId trông không giống UUID, vẫn lưu theo đúng chữ anh nhập."
            ;;
    esac
    if config_set GOFILE_FOLDER_ID "$value"; then
        GOFILE_FOLDER_ID=$value
        ok "Đã lưu FolderId: $value"
        return 0
    fi
    err "Lưu FolderId thất bại."
    return 1
}

status_line() {
    local label="$1" value="$2" empty_label="$3"
    if [ -n "$value" ]; then
        printf '  %-24s đã lưu (ẩn, %d ký tự)\n' "$label" "${#value}"
    else
        printf '  %-24s %s\n' "$label" "$empty_label"
    fi
}

show_status() {
    info ""
    info "${C_BOLD}Trạng thái cấu hình${C_RESET}"
    printf '  %-24s %s\n' "Phiên bản" "$APP_NAME $APP_VERSION"
    if command -v curl >/dev/null 2>&1; then
        printf '  %-24s %s\n' "curl" "$(curl --version | head -n 1)"
    else
        printf '  %-24s %s\n' "curl" "CHƯA CÓ - chạy: pkg install curl -y"
    fi
    status_line "API key Pixeldrain" "$PIXELDRAIN_API_KEY" "CHƯA CÓ (bắt buộc để upload Pixeldrain)"
    status_line "Token Gofile" "$GOFILE_TOKEN" "chưa có (upload guest)"
    printf '  %-24s %s\n' "FolderId Gofile" "${GOFILE_FOLDER_ID:-chưa đặt (tao thu muc moi)}"
    printf '  %-24s %s\n' "File config" "$CONFIG_FILE"
    printf '  %-24s %s\n' "Lịch sử link" "$HISTORY_FILE"
    local d found=""
    for d in "$HOME/storage/downloads" "$HOME/storage/shared/Download" "/sdcard/Download"; do
        [ -d "$d" ] && found="$found $d"
    done
    printf '  %-24s %s\n' "Thư mục Download" "${found:-không thấy - chạy termux-setup-storage}"
    if command -v termux-clipboard-set >/dev/null 2>&1; then
        printf '  %-24s %s\n' "Copy link tự động" "có (Termux:API)"
    else
        printf '  %-24s %s\n' "Copy link tự động" "không (cài app Termux:API + pkg install termux-api)"
    fi
}

check_connection() {
    check_curl || return 1
    info ""
    info "Đang kiểm tra kết nối (không upload file nào)..."
    local name url code pair
    for pair in "Gofile|https://gofile.io" "Pixeldrain|https://pixeldra.in/api"; do
        name=${pair%%|*}
        url=${pair#*|}
        code=$(curl -sS -I -m 15 -o /dev/null -w '%{http_code}' "$url" 2>/dev/null) || code="000"
        if [ "$code" != "000" ]; then
            ok "  $name: tới được (HTTP $code)"
        else
            err "  $name: khong tới được, kiem tra mang/DNS"
        fi
    done
}

show_history() {
    info ""
    if [ ! -s "$HISTORY_FILE" ]; then
        info "Chưa có lịch sử upload nào."
        return 0
    fi
    info "${C_BOLD}Lịch sử link (30 dong cuoi):${C_RESET}"
    tail -n 30 "$HISTORY_FILE" | awk -F '\t' '{
        printf "%s  %-10s  %s\n    %s\n", $1, $2, $3, $5
    }'
    info ""
    info "File lịch sử: $HISTORY_FILE"
    local ans
    printf 'Gõ xoa để xóa toàn bộ lịch sử, Enter để quay lại: '
    read -r ans || return 0
    if [ "$ans" = "xoa" ]; then
        : > "$HISTORY_FILE"
        chmod 600 -- "$HISTORY_FILE" 2>/dev/null || true
        ok "Đã xóa lịch sử trên máy (file trên server không bị xóa)."
    fi
}

show_help_text() {
    cat <<EOF

${C_BOLD}Hướng dẫn nhanh${C_RESET}
1. Cấp quyền bộ nhớ cho Termux (chạy một lần):
     termux-setup-storage
   Sau đó file Download nằm ở: ~/storage/downloads/
2. Pixeldrain bắt buộc API key (không upload ẩn danh được):
     $PIXELDRAIN_KEY_PAGE
   Vào menu Cài đặt để nhập key, key chỉ lưu trên máy anh.
3. Gofile không cần tài khoản: upload guest sẽ tạo thư mục công khai.
   Có token riêng thì vào Cài đặt nhập để file vào tài khoản của anh.
4. Upload nhiều file từ dòng lệnh:
     upfile gofile file1.apk file2.zip
     upfile pixeldrain file1.apk
     upfile both file1.apk
   Nhiều file Gofile trong một lệnh sẽ chung một thư mục, một link.
5. Giới hạn dung lượng theo gói tài khoản của từng dịch vụ.
   Script không tự upload lại khi lỗi mạng để tránh trùng file.
6. Cập nhật script: menu mục 8, hoặc chạy upfile update.
   Script tự tải bản mới từ GitHub, kiểm tra phiên bản và cú pháp,
   giữ bản cũ dự phòng trong ~/.cache/upfile/ rồi mở lại menu mới.
7. Config: $CONFIG_FILE (chmod 600)
   Lịch sử: $HISTORY_FILE
EOF
}

pause_menu() {
    printf '\nNhấn Enter để về menu...'
    read -r _ || true
}

settings_menu() {
    local choice
    while true; do
        info ""
        info "${C_BOLD}=== Cài đặt API key / token ===${C_RESET}"
        status_line "API key Pixeldrain" "$PIXELDRAIN_API_KEY" "CHƯA CÓ"
        status_line "Token Gofile" "$GOFILE_TOKEN" "chưa có (guest)"
        printf '  %-24s %s\n' "FolderId Gofile" "${GOFILE_FOLDER_ID:-chưa đặt}"
        info ""
        info " 1) Nhập / đổi API key Pixeldrain"
        info " 2) Nhập / đổi token Gofile (tùy chọn)"
        info " 3) Nhập / đổi FolderId Gofile (tùy chọn)"
        info " 4) Xem trạng thái cấu hình"
        info " 0) Quay lại"
        printf 'Chọn: '
        read -r choice || return 0
        case "$choice" in
            1) set_pixeldrain_key ;;
            2) set_gofile_token ;;
            3) set_gofile_folder ;;
            4) show_status ;;
            0) return 0 ;;
            *) warn "Lựa chọn không hợp lệ." ;;
        esac
    done
}

menu_upload() {
    local service="$1" label extra=""
    check_curl || return 1
    case "$service" in
        gofile)
            label="Gofile"
            [ -n "$GOFILE_TOKEN" ] && extra="Dùng token đã lưu." || extra="Upload guest, không cần tài khoản."
            ;;
        pixeldrain)
            label="Pixeldrain"
            extra="Cần API key Pixeldrain đã lưu."
            ;;
        both)
            label="Gofile + Pixeldrain (lần lượt)"
            extra="Pixeldrain cần API key; Gofile guest được."
            ;;
    esac
    CHOSEN_FILE=""
    choose_file || { info "Đã hủy."; return 1; }
    confirm_upload "$label" "$CHOSEN_FILE" "$extra" || { info "Đã hủy."; return 1; }

    local rc=0 links=()
    if [ "$service" = "gofile" ] || [ "$service" = "both" ]; then
        if upload_gofile "$CHOSEN_FILE" "$GOFILE_FOLDER_ID"; then
            links+=("$LAST_LINK")
        else
            rc=1
        fi
    fi
    if [ "$service" = "pixeldrain" ] || [ "$service" = "both" ]; then
        if upload_pixeldrain "$CHOSEN_FILE"; then
            links+=("$LAST_LINK")
        else
            rc=1
        fi
    fi
    if [ "${#links[@]}" -gt 0 ]; then
        info ""
        info "${C_BOLD}Link để copy:${C_RESET}"
        local l
        for l in "${links[@]}"; do printf '%s\n' "$l"; done
        # Copy link cuối cùng nếu có Termux:API.
        copy_link "${links[$((${#links[@]} - 1))]}" || true
    fi
    return $rc
}

show_logo() {
    printf '%s%s' "$C_CYAN" "$C_BOLD"
    cat <<'LOGO'
   _   _ ____  _____ ___ _     _____
  | | | |  _ \|  ___|_ _| |   | ____|
  | | | | |_) | |_   | || |   |  _|
  | |_| |  __/|  _|  | || |___| |___
   \___/|_|   |_|   |___|_____|_____|
LOGO
    printf '%s' "$C_RESET"
    info "      ^  Upload Gofile • Pixeldrain  v$APP_VERSION"
    info "         github.com/khahdihdz/up5m"
}

# ---------- Kiem tra va cap nhat truc tiep ----------
# Tra 0 neu $1 > $2 theo tung thanh phan so (x.y.z).
version_gt() {
    local a1 a2 a3 b1 b2 b3
    IFS=. read -r a1 a2 a3 <<EOF
$1
EOF
    IFS=. read -r b1 b2 b3 <<EOF
$2
EOF
    a1=${a1:-0}; a2=${a2:-0}; a3=${a3:-0}
    b1=${b1:-0}; b2=${b2:-0}; b3=${b3:-0}
    a1=${a1%%[!0-9]*}; a2=${a2%%[!0-9]*}; a3=${a3%%[!0-9]*}
    b1=${b1%%[!0-9]*}; b2=${b2%%[!0-9]*}; b3=${b3%%[!0-9]*}
    [ "${a1:-0}" -ne "${b1:-0}" ] && { [ "${a1:-0}" -gt "${b1:-0}" ]; return; }
    [ "${a2:-0}" -ne "${b2:-0}" ] && { [ "${a2:-0}" -gt "${b2:-0}" ]; return; }
    [ "${a3:-0}" -gt "${b3:-0}" ]
}

valid_version() {
    case "$1" in
        [0-9]*.[0-9]*.[0-9]*) return 0 ;;
        *) return 1 ;;
    esac
}

# In phien ban moi nhat tren GitHub. Cache-bust de tranh ban cu tren raw CDN.
fetch_latest_version() {
    local v
    v=$(curl -fsSL --connect-timeout 15 -H 'Cache-Control: no-cache' \
        "$UPDATE_RAW_BASE/VERSION?ts=$(date +%s)" 2>/dev/null | tr -d ' \t\r\n')
    if valid_version "$v"; then
        printf '%s' "$v"
        return 0
    fi
    # Fallback: doc APP_VERSION ngay trong script tren GitHub.
    v=$(curl -fsSL --connect-timeout 15 -H 'Cache-Control: no-cache' \
        "$UPDATE_RAW_BASE/upfile.sh?ts=$(date +%s)" 2>/dev/null \
        | sed -n 's/^APP_VERSION="\([^"]*\)".*/\1/p' | head -n 1)
    if valid_version "$v"; then
        printf '%s' "$v"
        return 0
    fi
    return 1
}

script_self_path() {
    local p="$0"
    case "$p" in
        */*) ;;
        *) p=$(command -v -- "$p" 2>/dev/null || printf '%s' "$p") ;;
    esac
    if command -v readlink >/dev/null 2>&1; then
        readlink -f -- "$p" 2>/dev/null || printf '%s' "$p"
    else
        printf '%s' "$p"
    fi
}

# Tai ban moi va thay the chinh file script dang chay.
# Tham so: phien ban dich. Khong bao gio ha cap.
do_self_update() {
    local latest="$1" dest dest_dir tmp_src tmp_dest got attempt backup
    check_curl || return 1
    ensure_dirs || return 1
    dest=$(script_self_path)
    dest_dir=$(dirname -- "$dest")
    if [ ! -w "$dest_dir" ]; then
        err "Không ghi được vào thư mục chứa script: $dest_dir"
        info "Anh cập nhật bằng lệnh: curl -fsSL $UPDATE_RAW_BASE/install.sh | bash"
        return 1
    fi
    tmp_src=$(mktemp "$CACHE_DIR/.upfile-new.XXXXXX") || return 1
    TMP_FILES+=("$tmp_src")

    attempt=1
    while [ "$attempt" -le 3 ]; do
        info "Đang tải upfile v$latest từ GitHub (lần $attempt/3)..."
        if curl -fsSL --connect-timeout 15 -H 'Cache-Control: no-cache' \
            "$UPDATE_RAW_BASE/upfile.sh?ts=$(date +%s)-$attempt" -o "$tmp_src"; then
            got=$(sed -n 's/^APP_VERSION="\([^"]*\)".*/\1/p' "$tmp_src" | head -n 1)
            if [ "$got" = "$latest" ] && bash -n "$tmp_src" 2>/dev/null; then
                break
            fi
            warn "Bản tải về chưa khớp v$latest (thấy: ${got:-không rõ}), có thể raw CDN còn giữ bản cũ."
        else
            warn "Tải bản mới thất bại ở lần $attempt."
        fi
        attempt=$((attempt + 1))
        [ "$attempt" -le 3 ] && sleep 2
    done
    if [ "$attempt" -gt 3 ]; then
        err "Chưa cập nhật được, script hiện tại giữ nguyên v$APP_VERSION."
        info "Đợi ít phút rồi thử lại, hoặc cài lại bằng: curl -fsSL $UPDATE_RAW_BASE/install.sh | bash"
        return 1
    fi

    backup="$CACHE_DIR/upfile-$APP_VERSION.bak"
    cp -f -- "$dest" "$backup" 2>/dev/null && chmod 600 -- "$backup" 2>/dev/null
    tmp_dest=$(mktemp "$dest_dir/.upfile-update.XXXXXX") || return 1
    TMP_FILES+=("$tmp_dest")
    if ! cp -f -- "$tmp_src" "$tmp_dest" || ! chmod +x -- "$tmp_dest" || ! mv -f -- "$tmp_dest" "$dest"; then
        err "Thay thế script thất bại, bản cũ vẫn còn nguyên."
        return 1
    fi
    hash -r 2>/dev/null || true
    got=$(sed -n 's/^APP_VERSION="\([^"]*\)".*/\1/p' "$dest" | head -n 1)
    if [ "$got" != "$latest" ]; then
        err "Cập nhật xong nhưng kiểm tra lại thấy v${got:-không rõ}, không phải v$latest."
        return 1
    fi
    ok "Đã cập nhật upfile v$APP_VERSION -> v$latest."
    info "Bản cũ dự phòng tại: $backup"
    UPDATED_TO=$latest
    return 0
}

# Menu 8: kiem tra, hoi, cap nhat va mo lai menu ban moi.
update_menu() {
    check_curl || return 1
    info ""
    info "${C_BOLD}Kiểm tra cập nhật${C_RESET}"
    info "Bản hiện tại: v$APP_VERSION"
    info "Đang hỏi GitHub (khahdihdz/up5m)..."
    local latest ans
    latest=$(fetch_latest_version) || {
        err "Không lấy được thông tin phiên bản từ GitHub, kiểm tra mạng rồi thử lại."
        return 1
    }
    info "Bản mới nhất: v$latest"
    if version_gt "$latest" "$APP_VERSION"; then
        printf 'Có bản mới. Cập nhật trực tiếp ngay? [y/N]: '
        read -r ans || return 1
        case "$ans" in
            y|Y|yes|YES)
                if do_self_update "$latest"; then
                    info "Đang mở lại menu bản v$latest..."
                    exec bash "$(script_self_path)"
                fi
                return 1
                ;;
            *) info "Đã hủy cập nhật."; return 0 ;;
        esac
    elif [ "$latest" = "$APP_VERSION" ]; then
        ok "Anh đang dùng bản mới nhất."
        printf 'Cài lại bản này để sửa file hỏng (nếu có)? [y/N]: '
        read -r ans || return 0
        case "$ans" in
            y|Y|yes|YES)
                if do_self_update "$latest"; then
                    info "Đang mở lại menu..."
                    exec bash "$(script_self_path)"
                fi
                return 1
                ;;
            *) return 0 ;;
        esac
    else
        warn "Bản trên GitHub (v$latest) cũ hơn bản đang chạy (v$APP_VERSION), script không hạ cấp."
        return 0
    fi
}

# CLI: upfile check-update | upfile update [--force]
cli_update() {
    local mode="$1" force="${2:-}" latest
    check_curl || return 1
    latest=$(fetch_latest_version) || {
        err "Không lấy được thông tin phiên bản từ GitHub, kiểm tra mạng rồi thử lại."
        return 1
    }
    info "Bản hiện tại: v$APP_VERSION"
    info "Bản mới nhất: v$latest"
    if [ "$mode" = "check" ]; then
        if version_gt "$latest" "$APP_VERSION"; then
            info "Có bản mới, chạy 'upfile update' hoặc vào menu mục 8 để cập nhật."
        elif [ "$latest" = "$APP_VERSION" ]; then
            ok "Anh đang dùng bản mới nhất."
        else
            warn "Bản trên GitHub cũ hơn bản đang chạy, script không hạ cấp."
        fi
        return 0
    fi
    if version_gt "$latest" "$APP_VERSION" || [ "$force" = "--force" ]; then
        do_self_update "$latest" || return 1
        info "Chạy lại lệnh upfile để dùng bản v$latest."
        return 0
    fi
    if [ "$latest" = "$APP_VERSION" ]; then
        ok "Anh đang dùng bản mới nhất. Muốn cài lại thì chạy: upfile update --force"
        return 0
    fi
    warn "Bản trên GitHub cũ hơn bản đang chạy, script không hạ cấp."
    return 0
}

main_menu() {
    local choice
    while true; do
        if [ -t 1 ]; then printf '\033[H\033[2J'; fi
        show_logo
        if [ -n "$PIXELDRAIN_API_KEY" ]; then
            info "Pixeldrain: đã có API key | Gofile: $([ -n "$GOFILE_TOKEN" ] && echo 'đã có token' || echo 'guest')"
        else
            info "Pixeldrain: ${C_YELLOW}chưa có API key${C_RESET} | Gofile: $([ -n "$GOFILE_TOKEN" ] && echo 'đã có token' || echo 'guest')"
        fi
        info ""
        info " 1) Upload lên Gofile"
        info " 2) Upload lên Pixeldrain"
        info " 3) Upload lên cả hai"
        info " 4) Lịch sử link"
        info " 5) Cài đặt API key / token"
        info " 6) Kiểm tra cấu hình và kết nối"
        info " 7) Hướng dẫn"
        info " 8) Kiểm tra cập nhật"
        info " 0) Thoát"
        printf 'Chọn: '
        read -r choice || return 0
        case "$choice" in
            1) menu_upload gofile; pause_menu ;;
            2) menu_upload pixeldrain; pause_menu ;;
            3) menu_upload both; pause_menu ;;
            4) show_history; pause_menu ;;
            5) settings_menu ;;
            6) show_status; check_connection; pause_menu ;;
            7) show_help_text; pause_menu ;;
            8) update_menu; pause_menu ;;
            0) info "Tạm biệt anh."; return 0 ;;
            *) warn "Lựa chọn không hợp lệ."; pause_menu ;;
        esac
    done
}

usage() {
    cat <<EOF
$APP_NAME $APP_VERSION - Upload file lên Gofile và Pixeldrain qua API (Termux)

Dùng:
  $APP_NAME                         Mở menu
  $APP_NAME gofile FILE...          Upload lên Gofile (nhiều file chung một link)
  $APP_NAME pixeldrain FILE...      Upload lên Pixeldrain (cần API key)
  $APP_NAME both FILE...            Upload lên cả hai
  $APP_NAME history                 Xem lịch sử link
  $APP_NAME status                  Xem trạng thái cấu hình
  $APP_NAME check-update            Kiểm tra bản mới trên GitHub
  $APP_NAME update [--force]        Cập nhật trực tiếp lên bản mới nhất
  $APP_NAME --help | --version

Config:  $CONFIG_FILE
Lịch sử: $HISTORY_FILE
Lấy API key Pixeldrain: $PIXELDRAIN_KEY_PAGE
EOF
}

main() {
    load_config || { err "Không tạo được thư mục config."; return 1; }
    local cmd="${1:-menu}"
    case "$cmd" in
        menu|"")
            main_menu
            ;;
        gofile|pixeldrain|both)
            shift
            if [ "$#" -eq 0 ]; then
                err "Thiếu file. Ví dụ: $APP_NAME $cmd ~/storage/downloads/app.apk"
                return 2
            fi
            check_curl || return 1
            local rc=0
            if [ "$cmd" = "gofile" ] || [ "$cmd" = "both" ]; then
                upload_batch gofile "$@" || rc=1
            fi
            if [ "$cmd" = "pixeldrain" ] || [ "$cmd" = "both" ]; then
                upload_batch pixeldrain "$@" || rc=1
            fi
            [ -n "$LAST_LINK" ] && copy_link "$LAST_LINK" || true
            return $rc
            ;;
        history)
            if [ -s "$HISTORY_FILE" ]; then
                tail -n 30 "$HISTORY_FILE" | awk -F '\t' '{
                    printf "%s  %-10s  %s\n    %s\n", $1, $2, $3, $5
                }'
            else
                info "Chưa có lịch sử upload nào."
            fi
            ;;
        status)
            show_status
            ;;
        check-update)
            cli_update check
            ;;
        update|--update)
            cli_update update "${2:-}"
            ;;
        --help|-h|help)
            usage
            ;;
        --version|-v|version)
            printf '%s %s\n' "$APP_NAME" "$APP_VERSION"
            ;;
        *)
            err "Lệnh không rõ: $cmd"
            usage >&2
            return 2
            ;;
    esac
}

main "$@"
