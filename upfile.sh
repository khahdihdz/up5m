#!/data/data/com.termux/files/usr/bin/bash
# upfile - Menu Termux upload/download file Gofile và Pixeldrain qua API chính thức.
# Gofile: POST https://upload.gofile.io/uploadfile (guest được, token tùy chọn)
# Pixeldrain: PUT https://pixeldrain.com/api/file/{name} (bắt buộc API key)
# VexFile: POST https://vexfile.com/api/upload/handle (JSON token+url, chi upload tu link tu xa)

APP_NAME="upfile"
APP_VERSION="1.4.1"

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
VEXFILE_API_KEY="${VEXFILE_API_KEY:-}"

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
    [ -n "$VEXFILE_API_KEY" ]    || VEXFILE_API_KEY=$(config_get VEXFILE_API_KEY)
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

json_success_false() {
    grep -Eq '"success"[[:space:]]*:[[:space:]]*false' "$1"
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

# Quet file vao listing (mtime<TAB>duong dan), khu trung theo duong dan that.
# Tham so: listing, maxdepth, loc duoi file (vd "apk zip", rong = tat ca), cac thu muc...
# Can bien lien ket `seen` da khai bao o ham goi.
collect_files() {
    local listing="$1" depth="$2" exts="$3"; shift 3
    local d f canon ext
    local -a find_args=()
    for d in "$@"; do
        [ -d "$d" ] || continue
        find_args=(-L "$d" -maxdepth "$depth" -type f ! -name '.*')
        if [ -n "$exts" ]; then
            find_args+=('(')
            local first=1
            for ext in $exts; do
                [ "$first" -eq 1 ] || find_args+=(-o)
                first=0
                find_args+=(-iname "*.$ext")
            done
            find_args+=(')')
        fi
        while IFS= read -r f; do
            [ -f "$f" ] || continue
            canon=$(readlink -f -- "$f" 2>/dev/null || printf '%s' "$f")
            [ -n "${seen[$canon]:-}" ] && continue
            seen[$canon]=1
            printf '%s\t%s\n' "$(file_mtime "$f")" "$f" >> "$listing"
        done < <(find "${find_args[@]}" -print 2>/dev/null)
    done
}

# Hien danh sach theo trang, chon bang so (mot hoac nhieu: 1,3,5).
# Tham so: listing, tieu de, thu muc goc de hien duong dan tuong doi (co the rong).
# Dat SELECTED_FILES. Tra 1 neu huy/khong co file.
select_from_listing() {
    local listing="$1" title="$2" base="${3:-}"
    local -a paths=() stamps=()
    local ts path
    while IFS=$'\t' read -r ts path; do
        stamps+=("$ts")
        paths+=("$path")
    done < <(sort -t "$(printf '\t')" -k1,1 -rn "$listing" | head -n 200)

    local total=${#paths[@]}
    if [ "$total" -eq 0 ]; then
        warn "Không tìm thấy file nào phù hợp."
        return 1
    fi

    local page=0 page_size=20
    local pages=$(( (total + page_size - 1) / page_size ))
    local start end i rel when choice num
    while true; do
        start=$((page * page_size))
        end=$((start + page_size))
        [ "$end" -gt "$total" ] && end=$total
        info ""
        info "${C_BOLD}$title${C_RESET} (trang $((page + 1))/$pages, $total file, mới nhất trước)"
        i=$start
        while [ "$i" -lt "$end" ]; do
            path=${paths[$i]}
            when=$(date -d "@${stamps[$i]}" '+%d/%m %H:%M' 2>/dev/null || printf '')
            printf ' %3d) %s  (%s%s)\n' "$((i + 1))" "$(basename -- "$path")" \
                "$(human_size "$(file_size "$path")")" "${when:+, $when}"
            if [ -n "$base" ]; then
                rel=${path#"$base"/}
                [ "$rel" != "$(basename -- "$path")" ] && printf '      %s\n' "$rel"
            else
                printf '      %s\n' "$path"
            fi
            i=$((i + 1))
        done
        info "Chọn số để upload (một file: 3, nhiều file: 1,3,5), n trang sau, p trang trước, 0 hủy."
        printf 'Chọn: '
        read -r choice || return 1
        choice=$(normalize_path "$choice")
        case "$choice" in
            ''|0|q|Q) return 1 ;;
            n|N)
                if [ "$page" -lt $((pages - 1)) ]; then page=$((page + 1)); else warn "Đã ở trang cuối."; fi
                continue
                ;;
            p|P)
                if [ "$page" -gt 0 ]; then page=$((page - 1)); else warn "Đã ở trang đầu."; fi
                continue
                ;;
        esac
        # Phan tich danh sach so, cach nhau bang dau phay hoac khoang trang.
        local -a picked=()
        declare -A picked_seen=()
        local valid=1
        for num in ${choice//,/ }; do
            case "$num" in
                ''|*[!0-9]*) valid=0; break ;;
            esac
            if [ "$num" -lt 1 ] || [ "$num" -gt "$total" ]; then
                valid=0; break
            fi
            [ -n "${picked_seen[$num]:-}" ] && continue
            picked_seen[$num]=1
            picked+=("${paths[$((num - 1))]}")
        done
        if [ "$valid" -ne 1 ] || [ "${#picked[@]}" -eq 0 ]; then
            err "Lựa chọn không hợp lệ, anh nhập số trong danh sách (vd 1 hoặc 1,3,5)."
            continue
        fi
        SELECTED_FILES=("${picked[@]}")
        return 0
    done
}

pick_recent_files() {
    local listing
    listing=$(mktemp "$CACHE_DIR/.listing.XXXXXX") || return 1
    TMP_FILES+=("$listing")
    declare -A seen=()
    collect_files "$listing" 3 "" \
        "$HOME/storage/downloads" "$HOME/storage/shared/Download" \
        "/sdcard/Download" "$HOME/Downloads"
    collect_files "$listing" 1 "" "$HOME"
    if [ ! -s "$listing" ]; then
        warn "Không tìm thấy file nào trong Download/home."
        warn "Hãy chạy termux-setup-storage, hoặc quét thư mục/nhập đường dẫn thủ công."
        return 1
    fi
    select_from_listing "$listing" "File gần đây nhất" ""
}

# Quet mot thu muc (chon bang so hoac nhap duong dan), loc duoi file, chon bang so.
scan_folder_picker() {
    local -a labels=() folders=()
    local d canon
    declare -A folder_seen=()
    for d in "$HOME/storage/downloads" "/sdcard/Download" \
             "$HOME/storage/shared" "$HOME" "$PWD"; do
        [ -d "$d" ] || continue
        canon=$(readlink -f -- "$d" 2>/dev/null || printf '%s' "$d")
        [ -n "${folder_seen[$canon]:-}" ] && continue
        folder_seen[$canon]=1
        folders+=("$d")
        case "$d" in
            "$HOME/storage/downloads") labels+=("Download (~/storage/downloads)") ;;
            "/sdcard/Download")        labels+=("Download (/sdcard/Download)") ;;
            "$HOME/storage/shared")    labels+=("Bộ nhớ trong (~/storage/shared)") ;;
            "$HOME")                   labels+=("Thư mục home (~)") ;;
            "$PWD")                    labels+=("Thư mục hiện tại ($PWD)") ;;
            *)                         labels+=("$d") ;;
        esac
    done

    info ""
    info "${C_BOLD}Quét thư mục nào?${C_RESET}"
    local i=0
    while [ "$i" -lt "${#folders[@]}" ]; do
        printf ' %d) %s\n' "$((i + 1))" "${labels[$i]}"
        i=$((i + 1))
    done
    printf ' %d) Nhập đường dẫn thư mục khác\n' "$((i + 1))"
    info " 0) Hủy"
    local choice folder
    printf 'Chọn số: '
    read -r choice || return 1
    case "$choice" in
        ''|0) return 1 ;;
        *[!0-9]*) err "Lựa chọn không hợp lệ."; return 1 ;;
    esac
    if [ "$choice" -ge 1 ] && [ "$choice" -le "${#folders[@]}" ]; then
        folder=${folders[$((choice - 1))]}
    elif [ "$choice" -eq $((i + 1)) ]; then
        read -r -e -p "Đường dẫn thư mục: " folder || return 1
        folder=$(normalize_path "$folder")
    else
        err "Số ngoài danh sách."
        return 1
    fi
    if [ ! -d "$folder" ]; then
        err "Không phải thư mục hoặc không đọc được: $folder"
        info "Nếu thư mục ở bộ nhớ điện thoại, chạy termux-setup-storage rồi thử lại."
        return 1
    fi

    info ""
    info "Phạm vi quét:"
    info " 1) Chỉ thư mục này"
    info " 2) Cả thư mục con (sâu tối đa 8 cấp)"
    printf 'Chọn số [2]: '
    read -r choice || return 1
    local depth=8
    case "$choice" in
        ''|2) depth=8 ;;
        1) depth=1 ;;
        0) return 1 ;;
        *) err "Lựa chọn không hợp lệ."; return 1 ;;
    esac

    local ext_input exts="" ext
    info "Lọc đuôi file: Enter để lấy tất cả, hoặc nhập vd: apk zip mp4"
    read -r -p "Đuôi file: " ext_input || return 1
    for ext in ${ext_input//,/ }; do
        ext=${ext#.}
        case "$ext" in
            ''|*[!A-Za-z0-9]*) err "Đuôi file không hợp lệ: $ext"; return 1 ;;
        esac
        exts="$exts $ext"
    done
    exts=${exts# }

    local listing
    listing=$(mktemp "$CACHE_DIR/.listing.XXXXXX") || return 1
    TMP_FILES+=("$listing")
    declare -A seen=()
    info "Đang quét $folder ..."
    collect_files "$listing" "$depth" "$exts" "$folder"
    if [ ! -s "$listing" ]; then
        warn "Không tìm thấy file nào trong $folder${exts:+ với đuôi: $exts}."
        return 1
    fi
    select_from_listing "$listing" "Kết quả quét: $folder" "$folder"
}

# Dat CHOSEN_FILES (mot hoac nhieu file). Tra 1 neu nguoi dung huy.
choose_files() {
    local input
    info ""
    info "${C_BOLD}Chọn file cần upload:${C_RESET}"
    info " 1) Quét thư mục rồi chọn bằng số"
    info " 2) File gần đây trong Download"
    info " 3) Nhập đường dẫn file thủ công"
    info " 0) Hủy"
    printf 'Chọn số: '
    read -r input || return 1
    input=$(normalize_path "$input")
    SELECTED_FILES=()
    case "$input" in
        ''|0) return 1 ;;
        1|s|S)
            scan_folder_picker || return 1
            ;;
        2|c|C)
            pick_recent_files || return 1
            ;;
        3)
            local path
            info "Ví dụ: ~/storage/downloads/app.apk"
            read -r -e -p "Đường dẫn file: " path || return 1
            path=$(normalize_path "$path")
            [ -n "$path" ] && [ "$path" != "0" ] || return 1
            SELECTED_FILES=("$path")
            ;;
        */*|~*)
            # Tuong thich cach cu: go thang duong dan file.
            SELECTED_FILES=("$input")
            ;;
        *)
            err "Lựa chọn không hợp lệ."
            return 1
            ;;
    esac
    CHOSEN_FILES=("${SELECTED_FILES[@]}")
    local f
    for f in "${CHOSEN_FILES[@]}"; do
        validate_file "$f" || return 1
    done
    return 0
}

confirm_upload_files() {
    local service_label="$1" extra="$2" ans f total=0 size
    info ""
    info "${C_BOLD}Sắp upload ${#CHOSEN_FILES[@]} file:${C_RESET}"
    for f in "${CHOSEN_FILES[@]}"; do
        size=$(file_size "$f")
        total=$((total + size))
        info "  - $(basename -- "$f") ($(human_size "$size"))"
    done
    info "  Tổng dung lượng: $(human_size "$total") ($total byte)"
    info "  Đích: $service_label"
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
    # Pixeldrain tra metadata file (co id) khi thanh cong, khong co truong success.
    # Chi coi la loi khi HTTP khong phai 200/201, success=false ro rang, hoac thieu id.
    if { [ "$http_code" != "200" ] && [ "$http_code" != "201" ]; } || json_success_false "$resp" || [ -z "$id" ]; then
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


json_number() {
    sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" "$1" | head -n 1
}

# ---------- Upload VexFile ----------
# API chinh thuc (trang /api-documentation sau dang nhap): chi co upload tu URL
# tu xa: POST /api/upload/handle, JSON {token, url, name?}. Khong co endpoint
# upload file local multipart trong tai lieu. File local: upload len Pixeldrain
# truoc de lay link tai truc tiep, roi VexFile tu tai ve tu link do.
VEXFILE_BASE_URL="${UPFILE_VEXFILE_BASE:-https://vexfile.com}"
VEXFILE_KEY_PAGE="https://vexfile.com/api-documentation"

json_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
        -e 's/	/\\t/g' -e 's/\r/\\r/g' | tr -d '\000-\010\013\014\016-\037\177'
}

ensure_vexfile_key() {
    if [ -n "$VEXFILE_API_KEY" ]; then
        return 0
    fi
    err "VexFile bắt buộc API key."
    info "Lấy key trong tài khoản VexFile: Account Settings, tab API ($VEXFILE_KEY_PAGE)."
    if [ -t 0 ]; then
        local ans
        printf 'Nhập API key VexFile ngay bây giờ? [y/N]: '
        read -r ans || ans=""
        case "$ans" in
            y|Y|yes|YES) set_vexfile_key || return 1 ;;
            *) return 1 ;;
        esac
    else
        err "Chạy menu Cài đặt (mục 5) để nhập key trước."
        return 1
    fi
    [ -n "$VEXFILE_API_KEY" ]
}

# Upload mot URL tu xa len VexFile. Tham so: url [name] [size]
upload_vexfile_url() {
    local url="$1" name="${2:-}" size="${3:-0}"
    ensure_vexfile_key || return 1
    if [ -z "$name" ]; then
        name=${url%%[?#]*}; name=${name##*/}
        name=$(printf '%b' "${name//%/\\x}")
        [ -n "$name" ] || name="file"
    fi
    local resp http_code curl_rc link file_id message body
    resp=$(mktemp "$CACHE_DIR/.vexfile_resp.XXXXXX") || return 1
    TMP_FILES+=("$resp")
    body=$(printf '{"token":"%s","url":"%s","name":"%s"}' \
        "$(json_escape "$VEXFILE_API_KEY")" \
        "$(json_escape "$url")" \
        "$(json_escape "$name")")
    info ""
    info "Đang gửi link cho VexFile tải về: $name"
    info "VexFile tự tải file từ link nguồn, file lớn có thể chờ một lúc..."
    # Body chua API key: gui qua stdin, khong nam tren dong lenh.
    http_code=$(printf '%s' "$body" | curl -sS --connect-timeout 30 \
        -H 'Content-Type: application/json' \
        --data-binary @- \
        -o "$resp" -w '%{http_code}' \
        "$VEXFILE_BASE_URL/api/upload/handle")
    curl_rc=$?
    if [ "$curl_rc" -ne 0 ]; then
        err "Upload VexFile thất bại ở tầng mạng (curl exit $curl_rc)."
        err "Không tự thử lại để tránh trùng file; anh kiểm tra mạng rồi chạy lại."
        return 1
    fi
    link=$(json_string "$resp" url)
    if { [ "$http_code" != "200" ] && [ "$http_code" != "201" ]; } || [ -z "$link" ]; then
        message=$(json_string "$resp" message)
        [ -n "$message" ] || message=$(json_string "$resp" error)
        err "VexFile trả lỗi: HTTP $http_code"
        [ -n "$message" ] && err "$message"
        case "$http_code" in
            401|403) err "API key VexFile thiếu/sai/hết hạn. Lấy key trong Account Settings, tab API." ;;
            404)     err "Không thấy endpoint/file nguồn (link nguồn sai hoặc đã bị xóa)." ;;
            413)     err "File vượt giới hạn dung lượng của tài khoản VexFile." ;;
        esac
        save_error_response vexfile "$resp"
        return 1
    fi
    file_id=$(json_number "$resp" id)
    LAST_LINK=$link
    save_history "vexfile" "$name" "$size" "$link" "$file_id"
    ok "VexFile xong: $name"
    printf 'Link: %s\n' "$link"
    return 0
}

# Upload file local len VexFile: qua Pixeldrain lay link truc tiep truoc.
upload_vexfile_file() {
    local file="$1" name size
    name=$(basename -- "$file")
    size=$(file_size "$file")
    ensure_vexfile_key || return 1
    info ""
    info "API VexFile chỉ nhận link từ xa, chưa có upload file local trực tiếp."
    info "Script sẽ upload file lên Pixeldrain trước để lấy link trực tiếp,"
    info "rồi VexFile tự tải về từ link đó. File sẽ có mặt ở cả hai nơi."
    if ! upload_pixeldrain "$file"; then
        err "Upload trung gian lên Pixeldrain thất bại, chưa gửi gì lên VexFile."
        return 1
    fi
    local direct="https://pixeldrain.com/api/file/${LAST_LINK##*/}?download"
    upload_vexfile_url "$direct" "$name" "$size"
}

# Nhan ca link http(s) lan file local.
upload_vexfile() {
    local input
    input=$(normalize_path "$1")
    case "$input" in
        http://*|https://*) upload_vexfile_url "$input" ;;
        *)
            if ! validate_file "$input"; then
                return 1
            fi
            upload_vexfile_file "$input"
            ;;
    esac
}

menu_upload_vexfile() {
    check_curl || return 1
    ensure_vexfile_key || return 1
    info ""
    info "${C_BOLD}Upload lên VexFile${C_RESET}"
    info "API VexFile chỉ nhận link từ xa (VexFile tự tải file về)."
    info " 1) Dán link file trực tiếp để VexFile tải về"
    info " 2) Chọn file trên máy (upload Pixeldrain trước, rồi VexFile tải về)"
    info " 0) Hủy"
    local choice rc=0 links=() f
    printf 'Chọn số: '
    read -r choice || return 1
    case "$choice" in
        1)
            local link
            read -r -e -p "Link file trực tiếp (0 để hủy): " link || return 1
            link=$(normalize_path "$link")
            [ -n "$link" ] && [ "$link" != "0" ] || { info "Đã hủy."; return 1; }
            case "$link" in
                http://*|https://*) ;;
                *) err "Link phải bắt đầu bằng http:// hoặc https://"; return 1 ;;
            esac
            upload_vexfile_url "$link" || rc=1
            [ "$rc" -eq 0 ] && links+=("$LAST_LINK")
            ;;
        2)
            CHOSEN_FILES=()
            choose_files || { info "Đã hủy."; return 1; }
            confirm_upload_files "VexFile (qua Pixeldrain)" \
                "File sẽ có mặt ở cả Pixeldrain và VexFile." || { info "Đã hủy."; return 1; }
            for f in "${CHOSEN_FILES[@]}"; do
                if upload_vexfile_file "$f"; then
                    links+=("$LAST_LINK")
                else
                    rc=1
                fi
            done
            ;;
        ''|0) info "Đã hủy."; return 1 ;;
        *) err "Lựa chọn không hợp lệ."; return 1 ;;
    esac
    if [ "${#links[@]}" -gt 0 ]; then
        info ""
        info "${C_BOLD}Link để copy:${C_RESET}"
        printf '%s\n' "${links[@]}" | awk '!seen[$0]++'
        copy_link "${links[$((${#links[@]} - 1))]}" || true
    fi
    return $rc
}

# ---------- Cai dat key/token ----------
# ---------- Download file ----------
GOFILE_API_BASE="${UPFILE_GOFILE_API_BASE:-https://api.gofile.io}"
GOFILE_WEB_BASE="${UPFILE_GOFILE_WEB_BASE:-https://gofile.io}"
DOWNLOAD_UA="Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36"
DOWNLOAD_LANG="en-GB"

sanitize_filename() {
    local name="$1"
    name=${name##*/}
    name=$(printf '%s' "$name" | tr -d '\000-\037\177' | sed 's/^[. ]*//; s/[. ]*$//')
    [ -n "$name" ] || name="download.bin"
    printf '%s' "$name"
}

# Duong dan dich chua ton tai: ten goc, roi "ten (1).ext", "ten (2).ext"...
unique_dest_path() {
    local dir="$1" name="$2" base ext candidate n=1
    candidate="$dir/$name"
    [ ! -e "$candidate" ] && { printf '%s' "$candidate"; return 0; }
    case "$name" in
        *.*) base=${name%.*}; ext=.${name##*.} ;;
        *)   base=$name; ext="" ;;
    esac
    while [ -e "$dir/$base ($n)$ext" ]; do n=$((n + 1)); done
    printf '%s' "$dir/$base ($n)$ext"
}

# Thu muc luu mac dinh: UpfileTermux trong Downloads (tu tao khi tai).
default_download_dir() {
    local d
    for d in "$HOME/storage/downloads" "$HOME/storage/shared/Download" \
             "/sdcard/Download" "$HOME/Downloads"; do
        [ -d "$d" ] && { printf '%s/UpfileTermux' "$d"; return 0; }
    done
    printf '%s/UpfileTermux' "$HOME"
}

# Chon thu muc luu bang so. Dat DL_DIR. Enter = mac dinh.
choose_download_dir() {
    local -a folders=() labels=()
    local d canon
    declare -A seen_dir=()
    for d in "$(default_download_dir)" "$HOME/storage/downloads" "/sdcard/Download" \
             "$HOME/storage/shared" "$HOME" "$PWD"; do
        [ -d "$d" ] || [ "$d" = "$(default_download_dir)" ] || continue
        canon=$(readlink -f -- "$d" 2>/dev/null || printf '%s' "$d")
        [ -n "${seen_dir[$canon]:-}" ] && continue
        seen_dir[$canon]=1
        folders+=("$d")
        case "$d" in
            */UpfileTermux)            labels+=("Mặc định: Download/UpfileTermux ($d)") ;;
            "$HOME/storage/downloads") labels+=("Download (~/storage/downloads)") ;;
            "/sdcard/Download")        labels+=("Download (/sdcard/Download)") ;;
            "$HOME/storage/shared")    labels+=("Bộ nhớ trong (~/storage/shared)") ;;
            "$HOME")                   labels+=("Thư mục home (~)") ;;
            "$PWD")                    labels+=("Thư mục hiện tại ($PWD)") ;;
            *)                         labels+=("$d") ;;
        esac
    done
    info ""
    info "${C_BOLD}Lưu file vào thư mục nào?${C_RESET}"
    local i=0
    while [ "$i" -lt "${#folders[@]}" ]; do
        printf ' %d) %s\n' "$((i + 1))" "${labels[$i]}"
        i=$((i + 1))
    done
    printf ' %d) Nhập đường dẫn thư mục khác\n' "$((i + 1))"
    info "Enter = mục 1, 0 = hủy"
    local choice
    printf 'Chọn số: '
    read -r choice || return 1
    case "$choice" in
        '') DL_DIR=${folders[0]} ;;
        0) return 1 ;;
        *[!0-9]*) err "Lựa chọn không hợp lệ."; return 1 ;;
        *)
            if [ "$choice" -ge 1 ] && [ "$choice" -le "${#folders[@]}" ]; then
                DL_DIR=${folders[$((choice - 1))]}
            elif [ "$choice" -eq $((i + 1)) ]; then
                read -r -e -p "Đường dẫn thư mục: " DL_DIR || return 1
                DL_DIR=$(normalize_path "$DL_DIR")
            else
                err "Số ngoài danh sách."; return 1
            fi
            ;;
    esac
    mkdir -p -- "$DL_DIR" 2>/dev/null
    if [ ! -d "$DL_DIR" ] || [ ! -w "$DL_DIR" ]; then
        err "Không ghi được vào thư mục: $DL_DIR"
        info "Nếu là bộ nhớ điện thoại, chạy termux-setup-storage rồi thử lại."
        return 1
    fi
    return 0
}

# Chay curl voi Cookie accountToken qua stdin config (token khong nam tren dong lenh).
run_curl_gofile_cookie() {
    local token="$1"; shift
    local escaped=${token//\\/\\\\}
    escaped=${escaped//\"/\\\"}
    ( set -o pipefail
      printf 'header = "Cookie: accountToken=%s"\n' "$escaped" | curl -K - "$@" )
}

# Tai mot URL ve dest_dir/filename. Ho tro tiep tuc file .part do dang (resume).
# Tham so: url dest_dir filename expected_size(0=khong biet) auth_mode auth_value
# auth_mode: none | bearer | gofile-cookie. Dat LAST_DOWNLOADED.
download_url_to_file() {
    local url="$1" dest_dir="$2" filename="$3" expected="${4:-0}"
    local auth_mode="${5:-none}" auth_value="${6:-}"
    filename=$(sanitize_filename "$filename")
    mkdir -p -- "$dest_dir" 2>/dev/null
    if [ ! -d "$dest_dir" ] || [ ! -w "$dest_dir" ]; then
        err "Không ghi được vào thư mục: $dest_dir"
        return 1
    fi
    local dest part
    dest=$(unique_dest_path "$dest_dir" "$filename")
    part="$dest.part"
    if [ -s "$part" ]; then
        info "Thấy file tải dở $(basename -- "$part") ($(human_size "$(file_size "$part")")), tải tiếp từ đó."
    fi
    info ""
    info "Đang tải: $filename"
    [ "$expected" -gt 0 ] 2>/dev/null && info "Dung lượng: $(human_size "$expected") ($expected byte)"
    info "Lưu vào: $dest"

    local -a curl_args=(--progress-bar --connect-timeout 30 -L --fail
        -A "$DOWNLOAD_UA" -o "$part" -w '%{http_code}')
    local http_code curl_rc attempt
    for attempt in 1 2; do
        local -a args=("${curl_args[@]}")
        [ "$attempt" -eq 1 ] && args+=(-C -)
        case "$auth_mode" in
            bearer)        http_code=$(run_curl "$auth_value" "${args[@]}" "$url") ;;
            gofile-cookie) http_code=$(run_curl_gofile_cookie "$auth_value" "${args[@]}" "$url") ;;
            *)             http_code=$(curl "${args[@]}" "$url") ;;
        esac
        curl_rc=$?
        # 33 = server khong ho tro resume (range): xoa phan do, tai lai tu dau.
        if [ "$curl_rc" -eq 33 ] && [ "$attempt" -eq 1 ]; then
            warn "Server không hỗ trợ tải tiếp, tải lại từ đầu."
            rm -f -- "$part"
            continue
        fi
        break
    done
    if [ "$curl_rc" -ne 0 ]; then
        err "Tải thất bại (curl exit $curl_rc, HTTP ${http_code:-000})."
        if [ -s "$part" ]; then
            warn "Đã giữ phần tải dở tại: $part"
            warn "Chạy lại đúng lệnh/link đó để tải tiếp, đừng xóa file .part."
        fi
        case "$http_code" in
            401|403) err "Server từ chối quyền tải (link hết hạn, cần đăng nhập/captcha, hoặc token sai)." ;;
            404)     err "Không thấy file (link sai hoặc file đã bị xóa)." ;;
            416)     err "Phần tải dở dài hơn file trên server; xóa file .part rồi tải lại." ;;
        esac
        return 1
    fi
    local got
    got=$(file_size "$part")
    if [ "$expected" -gt 0 ] 2>/dev/null && [ "$got" -ne "$expected" ]; then
        err "Dung lượng tải về ($got byte) khác dung lượng server báo ($expected byte)."
        warn "Đã giữ file .part tại: $part — chạy lại để tải tiếp/kiểm tra."
        return 1
    fi
    mv -f -- "$part" "$dest" || { err "Không đổi tên được file .part thành file hoàn chỉnh."; return 1; }
    LAST_DOWNLOADED=$dest
    ok "Tải xong: $dest ($(human_size "$got"))"
    return 0
}

# ---------- Download Pixeldrain ----------
parse_pixeldrain_id() {
    local input="$1" id=""
    case "$input" in
        *pixeldrain.com/u/*|*pixeldra.in/u/*)
            id=${input##*/u/}; id=${id%%[/?#]*} ;;
        *pixeldrain.com/api/file/*|*pixeldra.in/api/file/*)
            id=${input##*/api/file/}; id=${id%%[/?#]*} ;;
        *://*) id="" ;;
        *) id=$input ;;
    esac
    case "$id" in
        ''|*[!A-Za-z0-9_-]*) return 1 ;;
    esac
    printf '%s' "$id"
}

download_pixeldrain() {
    local input="$1" dest_dir="$2" id resp http_code name size can_dl
    id=$(parse_pixeldrain_id "$input") || { err "Không đọc được ID Pixeldrain từ: $input"; return 1; }
    resp=$(mktemp "$CACHE_DIR/.pixeldrain_info.XXXXXX") || return 1
    TMP_FILES+=("$resp")
    http_code=$(run_curl "$PIXELDRAIN_API_KEY" -sS --connect-timeout 30 \
        -o "$resp" -w '%{http_code}' "$PIXELDRAIN_BASE_URL/api/file/$id/info")
    name=""; size=0
    if [ "$http_code" = "200" ] && ! json_success_false "$resp"; then
        name=$(json_string "$resp" name)
        size=$(json_number "$resp" size); size=${size:-0}
        can_dl=$(sed -n 's/.*"can_download"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p' "$resp" | head -n 1)
        if [ "$can_dl" = "false" ]; then
            err "Pixeldrain không cho tải file này trực tiếp."
            local msg
            msg=$(json_string "$resp" availability_message)
            [ -n "$msg" ] && err "$msg"
            err "Anh mở https://pixeldrain.com/u/$id trên trình duyệt để xem yêu cầu (captcha/giới hạn băng thông)."
            save_error_response pixeldrain "$resp"
            return 1
        fi
    elif json_success_false "$resp"; then
        local value message
        value=$(json_string "$resp" value); message=$(json_string "$resp" message)
        err "Pixeldrain trả lỗi: HTTP $http_code ${value:+($value)}"
        [ -n "$message" ] && err "$message"
        save_error_response pixeldrain "$resp"
        return 1
    else
        warn "Không lấy được thông tin file (HTTP $http_code), vẫn thử tải trực tiếp."
    fi
    [ -n "$name" ] || name="$id"
    info "Pixeldrain: $name${size:+ ($(human_size "$size"))}"
    if download_url_to_file "$PIXELDRAIN_BASE_URL/api/file/$id?download" \
            "$dest_dir" "$name" "$size" bearer "$PIXELDRAIN_API_KEY"; then
        save_history "pixeldrain-dl" "$(basename -- "$LAST_DOWNLOADED")" \
            "$(file_size "$LAST_DOWNLOADED")" "https://pixeldrain.com/u/$id" "$id"
        return 0
    fi
    return 1
}

# ---------- Download Gofile ----------
parse_gofile_code() {
    local input="$1" code=""
    case "$input" in
        *gofile.io/d/*) code=${input##*/d/}; code=${code%%[/?#]*} ;;
        *://*) code="" ;;
        *) code=$input ;;
    esac
    case "$code" in
        ''|*[!A-Za-z0-9_-]*) return 1 ;;
    esac
    printf '%s' "$code"
}

check_node_for_gofile() {
    if command -v node >/dev/null 2>&1; then
        return 0
    fi
    err "Tải từ link thư mục Gofile cần Node.js (để chạy bộ tạo website-token chính thức của Gofile và đọc danh sách file)."
    info "Trên Termux chạy: pkg install nodejs -y"
    info "Pixeldrain và link tải trực tiếp không cần Node.js."
    if command -v pkg >/dev/null 2>&1 && [ -t 0 ]; then
        local ans
        printf 'Cài nodejs ngay bây giờ? [y/N]: '
        read -r ans || ans=""
        case "$ans" in
            y|Y|yes|YES) pkg install nodejs -y && command -v node >/dev/null 2>&1 && return 0 ;;
        esac
    fi
    return 1
}

# Token guest tam thoi de doc thu muc cong khai (khong luu vao config).
gofile_guest_token() {
    local resp http_code token
    resp=$(mktemp "$CACHE_DIR/.gofile_account.XXXXXX") || return 1
    TMP_FILES+=("$resp")
    http_code=$(curl -sS --connect-timeout 30 -A "$DOWNLOAD_UA" \
        -H 'Content-Type: application/json' --data '{}' \
        -o "$resp" -w '%{http_code}' "$GOFILE_API_BASE/accounts")
    token=$(json_string "$resp" token)
    if [ "$http_code" != "200" ] || [ -z "$token" ]; then
        err "Không tạo được token guest Gofile (HTTP $http_code)."
        save_error_response gofile "$resp"
        return 1
    fi
    printf '%s' "$token"
}

# Website-token: tai ban wt.obf.js moi nhat tu Gofile va chay bang node,
# dung dung User-Agent/ngon ngu se gui kem request. Khong hardcode secret
# (Gofile xoay secret dinh ky, secret cu co the bi chan).
gofile_website_token() {
    local token="$1"
    if [ -n "${UPFILE_GOFILE_WT:-}" ]; then
        printf '%s' "$UPFILE_GOFILE_WT"
        return 0
    fi
    local wt_js
    wt_js=$(mktemp "$CACHE_DIR/.gofile_wt.XXXXXX.js") || return 1
    TMP_FILES+=("$wt_js")
    if ! curl -fsS --connect-timeout 30 -A "$DOWNLOAD_UA" \
            -o "$wt_js" "$GOFILE_WEB_BASE/js/wt.obf.js" >/dev/null; then
        err "Không tải được bộ tạo website-token của Gofile."
        return 1
    fi
    local wt
    wt=$(printf '%s' "$token" | UPFILE_DL_UA="$DOWNLOAD_UA" UPFILE_DL_LANG="$DOWNLOAD_LANG" \
        node -e '
const fs = require("fs");
let token = "";
process.stdin.on("data", d => token += d);
process.stdin.on("end", () => {
  globalThis.navigator = { userAgent: process.env.UPFILE_DL_UA, language: process.env.UPFILE_DL_LANG };
  globalThis.window = globalThis;
  eval(fs.readFileSync(process.argv[1], "utf8"));
  if (typeof generateWT !== "function") process.exit(2);
  process.stdout.write(String(generateWT(token)));
});
' "$wt_js") || { err "Không tạo được website-token Gofile (node lỗi)."; return 1; }
    [ -n "$wt" ] || { err "Website-token Gofile rỗng."; return 1; }
    printf '%s' "$wt"
}

# Doc mot thu muc/file Gofile, in TSV: type, name, size, link, id.
# Dong dau: META, canAccess, passwordStatus.
gofile_list_contents() {
    local code="$1" token="$2" password_hash="${3:-}"
    local wt resp http_code url
    wt=$(gofile_website_token "$token") || return 1
    resp=$(mktemp "$CACHE_DIR/.gofile_contents.XXXXXX") || return 1
    TMP_FILES+=("$resp")
    url="$GOFILE_API_BASE/contents/$code?page=1&pageSize=1000&sortField=name&sortDirection=1"
    [ -n "$password_hash" ] && url="$url&password=$password_hash"
    http_code=$(run_curl "$token" -sS --connect-timeout 30 -A "$DOWNLOAD_UA" \
        -H "X-Website-Token: $wt" -H "X-BL: $DOWNLOAD_LANG" \
        -o "$resp" -w '%{http_code}' "$url")
    if [ "$http_code" != "200" ]; then
        local status
        status=$(json_string "$resp" status)
        err "Gofile trả lỗi khi đọc thư mục: HTTP $http_code ${status:+($status)}"
        case "$status" in
            error-notPremium)
                err "Gofile chặn đọc danh sách thư mục bằng API thường; script đã dùng website-token mới nhất mà vẫn bị chặn."
                err "Anh mở link trên trình duyệt để tải, hoặc dán link tải trực tiếp của từng file vào mục Download." ;;
            error-notFound|error-contentNotFound)
                err "Không thấy thư mục/file (link sai hoặc đã bị xóa/hết hạn)." ;;
        esac
        save_error_response gofile "$resp"
        return 1
    fi
    node -e '
const fs = require("fs");
let j;
try { j = JSON.parse(fs.readFileSync(process.argv[1], "utf8")); }
catch (e) { console.error("JSON Gofile khong doc duoc"); process.exit(3); }
const clean = v => String(v == null ? "" : v).replace(/[\t\r\n]/g, " ");
const d = j.data || {};
console.log(["META", d.canAccess === false ? "false" : "true",
             clean(d.passwordStatus || (d.password ? "password" : ""))].join("\t"));
const emit = item => {
  if (!item) return;
  const type = item.type === "folder" ? "folder" : "file";
  console.log([type, clean(item.name), String(item.size || 0),
               clean(item.link || ""), clean(item.id || "")].join("\t"));
};
if (d.children && typeof d.children === "object") {
  Object.values(d.children).forEach(emit);
} else if (d.type === "file" || d.link) {
  emit(d);
}
' "$resp"
}

# Thu thap file trong thu muc Gofile (de quy thu muc con, toi da 5 cap).
# Dat GF_NAMES/GF_SIZES/GF_LINKS. Tham so: code token password_hash depth interactive
gofile_collect() {
    local code="$1" token="$2" password_hash="$3" depth="$4" interactive="$5"
    local listing meta can_access pw_status
    listing=$(gofile_list_contents "$code" "$token" "$password_hash") || return 1
    meta=$(printf '%s\n' "$listing" | head -n 1)
    can_access=$(printf '%s' "$meta" | cut -f2)
    pw_status=$(printf '%s' "$meta" | cut -f3)
    if [ "$can_access" = "false" ]; then
        if [ -z "$password_hash" ] && [ "$interactive" = "1" ] && [ -t 0 ]; then
            local pw
            info "Thư mục Gofile này có mật khẩu."
            printf 'Nhập mật khẩu thư mục (Enter để hủy): '
            read -r -s pw || pw=""
            printf '\n'
            [ -n "$pw" ] || { err "Đã hủy (không nhập mật khẩu)."; return 1; }
            password_hash=$(printf '%s' "$pw" | sha256sum | cut -d' ' -f1)
            gofile_collect "$code" "$token" "$password_hash" "$depth" "$interactive"
            return $?
        fi
        err "Không truy cập được thư mục Gofile (có mật khẩu, đã hết hạn, hoặc không công khai)."
        [ -n "$pw_status" ] && err "Trạng thái mật khẩu: $pw_status"
        info "Từ dòng lệnh, đặt mật khẩu qua biến môi trường UPFILE_GOFILE_PASSWORD rồi chạy lại."
        return 1
    fi
    local type name size link id
    while IFS="$(printf '\t')" read -r type name size link id; do
        [ "$type" = "META" ] && continue
        if [ "$type" = "folder" ]; then
            if [ "$depth" -lt 5 ] && [ -n "$id" ]; then
                info "Thư mục con: $name"
                gofile_collect "$id" "$token" "$password_hash" $((depth + 1)) "$interactive" || return 1
            else
                warn "Bỏ qua thư mục con quá sâu: $name"
            fi
        elif [ -n "$link" ]; then
            GF_NAMES+=("$name"); GF_SIZES+=("${size:-0}"); GF_LINKS+=("$link")
        else
            warn "File không có link tải trực tiếp, bỏ qua: $name"
        fi
    done <<EOF
$listing
EOF
    return 0
}

download_gofile() {
    local input="$1" dest_dir="$2" interactive="${3:-0}" code token password_hash=""
    code=$(parse_gofile_code "$input") || { err "Không đọc được mã Gofile từ: $input"; return 1; }
    check_node_for_gofile || return 1
    token="$GOFILE_TOKEN"
    if [ -z "$token" ]; then
        info "Đang lấy token guest Gofile để đọc thư mục công khai..."
        token=$(gofile_guest_token) || return 1
    fi
    if [ -n "${UPFILE_GOFILE_PASSWORD:-}" ]; then
        password_hash=$(printf '%s' "$UPFILE_GOFILE_PASSWORD" | sha256sum | cut -d' ' -f1)
    fi
    GF_NAMES=(); GF_SIZES=(); GF_LINKS=()
    gofile_collect "$code" "$token" "$password_hash" 0 "$interactive" || return 1
    local total=${#GF_NAMES[@]}
    if [ "$total" -eq 0 ]; then
        err "Thư mục Gofile không có file nào tải được."
        return 1
    fi
    local -a pick=()
    local i
    if [ "$interactive" = "1" ] && [ "$total" -gt 1 ]; then
        info ""
        info "${C_BOLD}Thư mục Gofile có $total file:${C_RESET}"
        i=0
        while [ "$i" -lt "$total" ]; do
            printf ' %d) %s (%s)\n' "$((i + 1))" "${GF_NAMES[$i]}" "$(human_size "${GF_SIZES[$i]}")"
            i=$((i + 1))
        done
        info "Enter = tải tất cả, hoặc gõ số (vd 1,3,5), 0 = hủy"
        local choice num
        printf 'Chọn số: '
        read -r choice || return 1
        case "$choice" in
            '') for ((i = 0; i < total; i++)); do pick+=("$i"); done ;;
            0) info "Đã hủy."; return 1 ;;
            *)
                for num in ${choice//,/ }; do
                    case "$num" in
                        ''|*[!0-9]*) err "Số không hợp lệ: $num"; return 1 ;;
                    esac
                    if [ "$num" -lt 1 ] || [ "$num" -gt "$total" ]; then
                        err "Số ngoài danh sách: $num"; return 1
                    fi
                    pick+=("$((num - 1))")
                done
                ;;
        esac
    else
        for ((i = 0; i < total; i++)); do pick+=("$i"); done
    fi
    local rc=0 done_count=0 idx
    for idx in "${pick[@]}"; do
        if download_url_to_file "${GF_LINKS[$idx]}" "$dest_dir" "${GF_NAMES[$idx]}" \
                "${GF_SIZES[$idx]}" gofile-cookie "$token"; then
            done_count=$((done_count + 1))
            save_history "gofile-dl" "$(basename -- "$LAST_DOWNLOADED")" \
                "$(file_size "$LAST_DOWNLOADED")" "https://gofile.io/d/$code" "$code"
        else
            rc=1
        fi
    done
    info ""
    info "Hoàn tất $done_count/${#pick[@]} file từ Gofile."
    return $rc
}

# ---------- Download link truc tiep ----------
download_direct() {
    local url="$1" dest_dir="$2" path name
    path=${url%%[?#]*}
    name=${path##*/}
    # Giai ma %XX trong ten file.
    name=$(printf '%b' "${name//%/\\x}")
    [ -n "$name" ] || name="download.bin"
    if download_url_to_file "$url" "$dest_dir" "$name" 0 none ""; then
        save_history "direct-dl" "$(basename -- "$LAST_DOWNLOADED")" \
            "$(file_size "$LAST_DOWNLOADED")" "$url" ""
        return 0
    fi
    return 1
}

# Nhan dien link: Pixeldrain / Gofile / link truc tiep.
download_dispatch() {
    local input="$1" dest_dir="$2" interactive="${3:-0}"
    input=$(normalize_path "$input")
    case "$input" in
        *pixeldrain.com/u/*|*pixeldra.in/u/*|*pixeldrain.com/api/file/*|*pixeldra.in/api/file/*)
            download_pixeldrain "$input" "$dest_dir" ;;
        *gofile.io/d/*)
            download_gofile "$input" "$dest_dir" "$interactive" ;;
        http://*|https://*)
            download_direct "$input" "$dest_dir" ;;
        '')
            err "Chưa nhập link."; return 1 ;;
        *)
            # Ma tran: coi la ID Pixeldrain (link Gofile can dan ca link /d/...).
            info "Không thấy dạng link quen thuộc, thử coi đây là ID Pixeldrain: $input"
            download_pixeldrain "$input" "$dest_dir" ;;
    esac
}

menu_download() {
    check_curl || return 1
    info ""
    info "${C_BOLD}Tải file về${C_RESET}"
    info "Dán link Pixeldrain (pixeldrain.com/u/...), link Gofile (gofile.io/d/...)"
    info "hoặc link tải trực tiếp. File tải dở (.part) sẽ được tải tiếp."
    local link
    read -r -e -p "Link cần tải (0 để hủy): " link || return 1
    link=$(normalize_path "$link")
    [ -n "$link" ] && [ "$link" != "0" ] || { info "Đã hủy."; return 1; }
    choose_download_dir || { info "Đã hủy."; return 1; }
    download_dispatch "$link" "$DL_DIR" 1
}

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

set_vexfile_key() {
    info "Lấy API key VexFile trong tài khoản: Account Settings, tab API."
    info "Trang tài liệu: $VEXFILE_KEY_PAGE (cần đăng nhập)."
    set_secret VEXFILE_API_KEY "API key VexFile" VEXFILE_API_KEY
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
    status_line "API key VexFile" "$VEXFILE_API_KEY" "CHƯA CÓ (bắt buộc để upload VexFile)"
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
    for pair in "Gofile|https://gofile.io" "Pixeldrain|https://pixeldra.in/api" "VexFile|https://vexfile.com"; do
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
4. Chọn file bằng số: khi upload, chọn mục 1 để quét một thư mục
   (Download, bộ nhớ trong, home hoặc thư mục tự nhập), lọc đuôi file
   nếu muốn, rồi gõ số thứ tự, nhiều file cách nhau bằng dấu phẩy
   (vd 1,3,5). Danh sách dài thì gõ n/p để chuyển trang.
5. Upload nhiều file từ dòng lệnh:
     upfile gofile file1.apk file2.zip
     upfile pixeldrain file1.apk
     upfile both file1.apk
   Nhiều file Gofile trong một lệnh sẽ chung một thư mục, một link.
6. VexFile: menu mục 10, hoặc upfile vexfile LINK / upfile vexfile FILE.
   API VexFile chỉ nhận link từ xa (VexFile tự tải file về), cần API key
   trong Account Settings, tab API. File trên máy sẽ được upload lên
   Pixeldrain trước để lấy link trực tiếp, rồi VexFile tải về từ link đó,
   nên file có mặt ở cả hai nơi và cần cả hai API key.
7. Giới hạn dung lượng theo gói tài khoản của từng dịch vụ.
   Script không tự upload lại khi lỗi mạng để tránh trùng file.
8. Tải file về: menu mục 9, hoặc upfile download LINK
   (dán link pixeldrain.com/u/..., gofile.io/d/... hoặc link trực tiếp;
   thêm -d THU_MUC để chọn nơi lưu, mặc định là Download/UpfileTermux).
   File tải dở để lại đuôi .part, chạy lại đúng link đó sẽ tải tiếp.
   Riêng link thư mục Gofile cần Node.js: pkg install nodejs -y
9. Cập nhật script: menu mục 8, hoặc chạy upfile update.
   Script tự tải bản mới từ GitHub, kiểm tra phiên bản và cú pháp,
   giữ bản cũ dự phòng trong ~/.cache/upfile/ rồi mở lại menu mới.
10. Config: $CONFIG_FILE (chmod 600)
   Lịch sử: $HISTORY_FILE
EOF
}

pause_menu() {
    printf '\nNhấn Enter để về menu...'
    read -r _ || true
    clear_screen
}

settings_menu() {
    local choice
    while true; do
        screen_header "Mục 5: Cài đặt API key / token"
        status_line "API key Pixeldrain" "$PIXELDRAIN_API_KEY" "CHƯA CÓ"
        status_line "Token Gofile" "$GOFILE_TOKEN" "chưa có (guest)"
        status_line "API key VexFile" "$VEXFILE_API_KEY" "CHƯA CÓ"
        printf '  %-24s %s\n' "FolderId Gofile" "${GOFILE_FOLDER_ID:-chưa đặt}"
        info ""
        info " 1) Nhập / đổi API key Pixeldrain"
        info " 2) Nhập / đổi token Gofile (tùy chọn)"
        info " 3) Nhập / đổi FolderId Gofile (tùy chọn)"
        info " 4) Nhập / đổi API key VexFile"
        info " 5) Xem trạng thái cấu hình"
        info " 0) Quay lại"
        printf 'Chọn: '
        read -r choice || return 0
        case "$choice" in
            1) set_pixeldrain_key ;;
            2) set_gofile_token ;;
            3) set_gofile_folder ;;
            4) set_vexfile_key ;;
            5) show_status ;;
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
    CHOSEN_FILES=()
    choose_files || { info "Đã hủy."; return 1; }
    confirm_upload_files "$label" "$extra" || { info "Đã hủy."; return 1; }

    local rc=0 links=() f folder_for_batch="$GOFILE_FOLDER_ID"
    if [ "$service" = "gofile" ] || [ "$service" = "both" ]; then
        for f in "${CHOSEN_FILES[@]}"; do
            if upload_gofile "$f" "$folder_for_batch"; then
                links+=("$LAST_LINK")
                [ -n "$LAST_GOFILE_FOLDER" ] && folder_for_batch=$LAST_GOFILE_FOLDER
            else
                rc=1
            fi
        done
    fi
    if [ "$service" = "pixeldrain" ] || [ "$service" = "both" ]; then
        for f in "${CHOSEN_FILES[@]}"; do
            if upload_pixeldrain "$f"; then
                links+=("$LAST_LINK")
            else
                rc=1
            fi
        done
    fi
    if [ "${#links[@]}" -gt 0 ]; then
        info ""
        info "${C_BOLD}Link để copy:${C_RESET}"
        local l
        printf '%s\n' "${links[@]}" | awk '!seen[$0]++' 
        # Copy link cuối cùng nếu có Termux:API.
        copy_link "${links[$((${#links[@]} - 1))]}" || true
    fi
    return $rc
}

# Xoa sach noi dung cu (ke ca cuon trang) khi chuyen man hinh menu.
# Tat bang UPFILE_NO_CLEAR=1; chay qua pipe/CLI thi khong phat ma xoa.
clear_screen() {
    if [ -t 1 ] && [ -z "${UPFILE_NO_CLEAR:-}" ]; then
        printf '\033[H\033[2J\033[3J'
    fi
}

show_logo() {
    local cols=${COLUMNS:-80}
    if [ "$cols" -lt 44 ] 2>/dev/null; then
        printf '%s%s=== UPFILE v%s ===%s\n' "$C_CYAN" "$C_BOLD" "$APP_VERSION" "$C_RESET"
        info "Gofile • Pixeldrain • VexFile"
        return 0
    fi
    printf '%s%s' "$C_CYAN" "$C_BOLD"
    cat <<'LOGO'
  ╔════════════════════════════════════════╗
  ║   _   _ ____  _____ ___ _     _____    ║
  ║  | | | |  _ \|  ___|_ _| |   | ____|   ║
  ║  | | | | |_) | |_   | || |   |  _|     ║
  ║  | |_| |  __/|  _|  | || |___| |___    ║
  ║   \___/|_|   |_|   |___|_____|_____|   ║
LOGO
    printf '  ║      Upload • Download • Chia sẻ       ║\n'
    printf '  ║   Gofile • Pixeldrain • VexFile v%-6s║\n' "$APP_VERSION"
    printf '  ╚════════════════════════════════════════╝%s\n' "$C_RESET"
    info "         github.com/khahdihdz/up5m"
}

# Mo mot man hinh thuc thi menu: xoa noi dung cu, logo, tieu de muc.
screen_header() {
    clear_screen
    show_logo
    info ""
    info "${C_BOLD}=== $1 ===${C_RESET}"
    info ""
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
        clear_screen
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
        info " 9) Tải file về (Gofile / Pixeldrain / link trực tiếp)"
        info "10) Upload lên VexFile (từ link, hoặc file qua Pixeldrain)"
        info " 0) Thoát"
        printf 'Chọn: '
        read -r choice || return 0
        case "$choice" in
            1) screen_header "Mục 1: Upload lên Gofile"; menu_upload gofile; pause_menu ;;
            2) screen_header "Mục 2: Upload lên Pixeldrain"; menu_upload pixeldrain; pause_menu ;;
            3) screen_header "Mục 3: Upload lên cả hai"; menu_upload both; pause_menu ;;
            4) screen_header "Mục 4: Lịch sử link"; show_history; pause_menu ;;
            5) settings_menu ;;
            6) screen_header "Mục 6: Kiểm tra cấu hình và kết nối"; show_status; check_connection; pause_menu ;;
            7) screen_header "Mục 7: Hướng dẫn"; show_help_text; pause_menu ;;
            8) screen_header "Mục 8: Kiểm tra cập nhật"; update_menu; pause_menu ;;
            9) screen_header "Mục 9: Tải file về"; menu_download; pause_menu ;;
            10) screen_header "Mục 10: Upload lên VexFile"; menu_upload_vexfile; pause_menu ;;
            0) clear_screen; info "Tạm biệt anh."; return 0 ;;
            *) screen_header "Lựa chọn không hợp lệ"; warn "Anh chọn số từ 0 đến 10 nhé."; pause_menu ;;
        esac
    done
}

usage() {
    cat <<EOF
$APP_NAME $APP_VERSION - Upload/download file Gofile, Pixeldrain và VexFile qua API (Termux)

Dùng:
  $APP_NAME                         Mở menu
  $APP_NAME gofile FILE...          Upload lên Gofile (nhiều file chung một link)
  $APP_NAME pixeldrain FILE...      Upload lên Pixeldrain (cần API key)
  $APP_NAME both FILE...            Upload lên cả hai
  $APP_NAME vexfile LINK...         VexFile tải file về từ link trực tiếp (cần API key)
  $APP_NAME vexfile FILE...         Upload file local lên VexFile (qua Pixeldrain)
  $APP_NAME download LINK...        Tải file về (link Pixeldrain/Gofile/trực tiếp)
  $APP_NAME download -d DIR LINK    Tải vào thư mục DIR (mặc định: Download/UpfileTermux)
  $APP_NAME history                 Xem lịch sử link
  $APP_NAME status                  Xem trạng thái cấu hình
  $APP_NAME check-update            Kiểm tra bản mới trên GitHub
  $APP_NAME update [--force]        Cập nhật trực tiếp lên bản mới nhất
  $APP_NAME --help | --version

Config:  $CONFIG_FILE
Lịch sử: $HISTORY_FILE
Lấy API key Pixeldrain: $PIXELDRAIN_KEY_PAGE
Lấy API key VexFile: Account Settings, tab API ($VEXFILE_KEY_PAGE)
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
        vexfile)
            shift
            if [ "$#" -eq 0 ]; then
                err "Thiếu link/file. Ví dụ: $APP_NAME vexfile https://example.com/file.zip"
                err "Hoặc file local: $APP_NAME vexfile ~/storage/downloads/app.apk"
                return 2
            fi
            check_curl || return 1
            local vex_rc=0 vex_item
            for vex_item in "$@"; do
                upload_vexfile "$vex_item" || vex_rc=1
            done
            [ -n "$LAST_LINK" ] && copy_link "$LAST_LINK" || true
            return $vex_rc
            ;;
        download|dl)
            shift
            local dl_dir="" dl_rc=0 link
            if [ "${1:-}" = "-d" ] || [ "${1:-}" = "--dir" ]; then
                dl_dir=$(normalize_path "${2:-}")
                shift 2 || true
            fi
            if [ "$#" -eq 0 ]; then
                err "Thiếu link. Ví dụ: $APP_NAME download https://pixeldrain.com/u/AbC123"
                return 2
            fi
            check_curl || return 1
            [ -n "$dl_dir" ] || dl_dir=$(default_download_dir)
            for link in "$@"; do
                download_dispatch "$link" "$dl_dir" 0 || dl_rc=1
            done
            return $dl_rc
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
