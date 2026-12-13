# upfile — Menu Termux upload Gofile & Pixeldrain

![upfile logo](assets/logo.svg)

Script menu tiếng Việt cho Termux, upload file qua API chính thức:

- **Gofile**: `POST https://upload.gofile.io/uploadfile` — upload guest được, không cần tài khoản; có token riêng thì nhập trong Cài đặt để file vào tài khoản của anh. Nhiều file trong một lệnh sẽ chung một thư mục, một link.
- **Pixeldrain**: `PUT https://pixeldrain.com/api/file/{tên-file}` — **bắt buộc API key**, Pixeldrain không hỗ trợ upload ẩn danh. Lấy key tại https://pixeldra.in/user/api_keys

## Cài đặt trên Termux

Cài một dòng từ GitHub:

```bash
pkg update && pkg install curl -y
termux-setup-storage
curl -fsSL https://raw.githubusercontent.com/khahdihdz/up5m/main/install.sh | bash
upfile
```

Cập nhật bản mới cũng chạy lại đúng lệnh `curl ... | bash` ở trên.

Hoặc cài từ file zip:

```bash
pkg update && pkg install curl unzip -y
termux-setup-storage
unzip upfile-termux.zip
cd upfile-termux
bash install.sh
upfile
```

Hoặc chạy trực tiếp không cần cài:

```bash
chmod +x upfile.sh
./upfile.sh
```

## Menu

1. Upload lên Gofile
2. Upload lên Pixeldrain
3. Upload lên cả hai
4. Lịch sử link
5. Cài đặt API key / token
6. Kiểm tra cấu hình và kết nối
7. Hướng dẫn
8. Kiểm tra cập nhật
0. Thoát

Khi chọn file, script hỏi cách lấy file:

1. **Quét thư mục rồi chọn bằng số** — chọn thư mục bằng số (Download, bộ nhớ
   trong, home, thư mục hiện tại hoặc tự nhập đường dẫn), chọn quét riêng thư
   mục đó hay cả thư mục con, lọc đuôi file nếu muốn (vd `apk zip`), rồi gõ số
   thứ tự của file. Chọn nhiều file cùng lúc bằng dấu phẩy (vd `1,3,5`), danh
   sách dài thì gõ `n`/`p` để chuyển trang (20 file/trang, mới nhất trước, hiện
   dung lượng và ngày sửa). Nhiều file lên Gofile sẽ chung một thư mục, một link.
2. **File gần đây trong Download** — danh sách file mới nhất, cũng chọn bằng số.
3. **Nhập đường dẫn file thủ công** — ví dụ `~/storage/downloads/app.apk`.

## Dòng lệnh

```bash
upfile gofile ~/storage/downloads/app.apk
upfile pixeldrain file1.zip file2.apk
upfile both ~/storage/downloads/app.apk
upfile history
upfile status
upfile check-update
upfile update
upfile --help
```

## Cập nhật

Vào menu mục **8) Kiểm tra cập nhật**, hoặc chạy `upfile update`. Script tự hỏi
phiên bản mới nhất trên GitHub (`VERSION`), tải bản mới, kiểm tra đúng phiên bản
và cú pháp, giữ bản cũ dự phòng trong `~/.cache/upfile/` rồi thay thế chính nó và
mở lại menu mới. Script không hạ cấp; muốn cài lại cùng phiên bản thì
`upfile update --force`.

## Dữ liệu trên máy

- Config (API key/token): `~/.config/upfile/config`, quyền `600`, key nhập ẩn và không in ra màn hình.
- Lịch sử link: `~/.local/share/upfile/history.tsv`, quyền `600`.
- Phản hồi lỗi gần nhất: `~/.cache/upfile/last_error_<dịch-vụ>.json`.

Upload guest Gofile lần đầu, nếu server trả `guestToken`, script tự lưu token đó vào config để các lần sau vào cùng tài khoản guest.

Nếu máy có Termux:API (`pkg install termux-api` + app Termux:API), link cuối sẽ tự copy vào clipboard.

## Lưu ý

- Link trả về ai có cũng mở được. Đừng upload file riêng tư.
- Giới hạn dung lượng/số file theo gói tài khoản của từng dịch vụ; server từ chối thì script in nguyên mã lỗi (`error-limits`, `file_too_large`, `user_out_of_space`...).
- Script không tự upload lại khi lỗi mạng để tránh trùng file. File lớn bị ngắt giữa chừng thì chạy lại từ đầu.
- Test bằng một file nhỏ trước khi upload file vài trăm MB.
- Gỡ cài đặt: `rm -f "$PREFIX/bin/upfile"` (config/lịch sử vẫn giữ; muốn xóa hẳn thì xóa `~/.config/upfile`, `~/.local/share/upfile`, `~/.cache/upfile`).
