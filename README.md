# Storage.to Uploader

Web app tải file lên [Storage.to](https://storage.to) trực tiếp từ trình duyệt. HTML5 + CSS3 + JavaScript thuần, responsive cho Android/iOS/Desktop. Không cần tài khoản Storage.to để dùng cơ bản.

## Kiến trúc & vì sao có một Cloudflare Pages Function

Bytes của file luôn đi thẳng từ trình duyệt lên URL presigned của Cloudflare R2 — không qua server trung gian nào, đúng như cách Storage.to mô tả web uploader gốc của họ.

Tuy nhiên, các lệnh gọi **JSON điều khiển** (`/api/upload/init`, `/parts`, `/complete-multipart`, `/confirm`, `/collection`...) **không được gọi thẳng từ trình duyệt của bên thứ ba**. Bản đầu tiên của project này giả định API cho phép mọi origin gọi trực tiếp (dựa trên cách đọc tài liệu), nhưng khi deploy thử thực tế lên Cloudflare Pages đã gặp lỗi:

```json
{ "status": 0, "data": null }
```

Đây là dấu hiệu kinh điển của **CORS bị chặn** — trình duyệt chặn response trước khi có bất kỳ HTTP status nào, vì storage.to chỉ cấp header `Access-Control-Allow-Origin` cho chính domain storage.to, không phải cho domain khác như `*.pages.dev`.

**Giải pháp:** toàn bộ lệnh gọi JSON đi qua một Cloudflare Pages Function cùng-origin tại `functions/api/[[path]].js`. Function này chạy phía server (không bị CORS chi phối), forward request sang `https://storage.to/api/*`, rồi trả kết quả về cho trình duyệt từ chính domain của bạn. `CONFIG.API_BASE_URL` trong `app.js` vì vậy là đường dẫn tương đối `/api`, không phải URL tuyệt đối tới storage.to.

## 1. Cấu trúc project

```
storage-uploader/
├── index.html
├── style.css
├── app.js
├── README.md
└── functions/
    └── api/
        └── [[path]].js      # Cloudflare Pages Function — proxy cùng-origin, tránh CORS
```

## 2. Chạy local

Pages Functions cần Wrangler để chạy local (một static server thường sẽ không phục vụ được `functions/`):

```bash
npm install -g wrangler
wrangler pages dev .
```

Mở URL Wrangler in ra (mặc định `http://localhost:8788`).

## 3. Cấu hình API

Toàn bộ cấu hình phía client nằm ở đầu file `app.js`, trong object `CONFIG`. Toàn bộ logic proxy nằm ở `functions/api/[[path]].js` (biến `UPSTREAM_BASE`).

```js
const CONFIG = {
  API_BASE_URL: '/api',   // đi qua proxy cùng-origin, không gọi thẳng storage.to
  ENDPOINTS: { ... },
  MAX_FILE_SIZE_BYTES: 25 * 1024 * 1024 * 1024,
  ...
};
```

Mặc định là upload ẩn danh, không cần chỉnh gì để chạy. Nếu Storage.to đổi endpoint/giới hạn trong tương lai, chỉ cần sửa ở object `CONFIG` này và biến `UPSTREAM_BASE` trong function.

### API token cá nhân (không bắt buộc)

1. Đăng nhập tại [storage.to](https://storage.to/login).
2. Tạo token tại [storage.to/account/api-tokens](https://storage.to/account/api-tokens).
3. Mở app → biểu tượng ⚙️ Settings → dán token vào ô **API token**.
4. Token được lưu ở `localStorage` trình duyệt, gửi kèm mỗi request tới **function proxy của bạn** (không gửi thẳng ra ngoài), function forward tiếp header đó sang storage.to.

Cách khác: đặt token ở phía server thay vì trình duyệt — xem mục 4 bên dưới (biến môi trường `STORAGE_TO_API_KEY`). Cách này an toàn hơn nếu bạn muốn mọi người dùng site của bạn upload dưới tài khoản của bạn mà không cần họ tự nhập token.

⚠️ Nếu nhập token ở Settings trên trình duyệt: không dùng token có quyền quản trị/nhạy cảm, vì token nằm trên máy của người dùng.

## 4. Deploy

⚠️ **Cập nhật quan trọng:** đã xác nhận storage.to chạy sau WAF/Bot-Fight-Mode của Cloudflare, và nó **chặn request server-to-server đến từ hạ tầng Cloudflare Workers/Pages Functions** (trả về trang HTML "Sorry, you have been blocked" thay vì JSON, dù đã set User-Agent giống trình duyệt — đây là chặn ở mức fingerprint mạng, không sửa được bằng code). Vì vậy **khuyến nghị deploy proxy trên Vercel** (file `api/[...path].js`, đã có sẵn trong repo) thay vì Cloudflare Pages Functions.

### Vercel (khuyến nghị hiện tại — tránh bị storage.to WAF chặn)
1. Push code (bao gồm cả thư mục `api/`) lên GitHub repo.
2. Vercel Dashboard → Add New → Project → chọn repo → Deploy (không cần cấu hình gì, Vercel tự nhận `api/[...path].js` làm serverless function).
3. `CONFIG.API_BASE_URL` trong `app.js` vẫn để `/api` — không cần đổi gì cả.
4. (Tuỳ chọn) Settings → Environment Variables → thêm `STORAGE_TO_API_KEY`.

### Cloudflare Pages (không dùng được cho proxy này — giữ lại để tham khảo)
1. Push code (bao gồm cả thư mục `functions/`) lên GitHub repo.
2. Cloudflare Dashboard → Workers & Pages → Create → Pages → Connect repo.
3. Build command: để trống. Build output directory: `/` (thư mục gốc). Cloudflare tự nhận diện `functions/` và deploy như Pages Functions — không cần cấu hình gì thêm.
4. (Tuỳ chọn) Nếu muốn dùng chung một API token cho mọi người dùng site: Settings → Environment variables → thêm `STORAGE_TO_API_KEY` (Production và/hoặc Preview) → **Encrypt**.
5. Deploy lại (redeploy) sau khi thêm biến môi trường để nó có hiệu lực.

### Vercel / Netlify
Hai nền tảng này dùng convention serverless function khác Cloudflare Pages Functions (`api/*.js` kiểu Vercel, `netlify/functions/*.js` kiểu Netlify). File `functions/api/[[path]].js` hiện tại viết theo chuẩn Cloudflare (`onRequest(context)`). Để deploy lên Vercel/Netlify, cần viết lại proxy tương đương theo convention của nền tảng đó — logic bên trong (forward JSON request tới `https://storage.to/api/*`, trả nguyên response về) giữ nguyên, chỉ khác chữ ký hàm/đường dẫn file. Có thể yêu cầu mình viết bản Vercel hoặc Netlify nếu cần.

### GitHub Pages
GitHub Pages là static hosting thuần, **không chạy được** `functions/`. Nếu muốn deploy lên GitHub Pages, cần một proxy chạy nơi khác (ví dụ một Cloudflare Worker riêng) và trỏ `CONFIG.API_BASE_URL` sang URL của Worker đó.

## 5. Cách sử dụng web

1. Kéo thả file vào khung upload, hoặc bấm **Chọn file** (hỗ trợ nhiều file cùng lúc, hoặc paste ảnh từ clipboard).
2. Nhiều file sẽ tự động được gộp thành một **collection** (một link chia sẻ chung).
3. Bấm **Upload**. Thanh tiến trình hiển thị phần trăm, tốc độ, thời gian còn lại theo từng file và tổng thể.
4. File > 50MB tự động dùng **multipart upload** (nhiều phần song song): `init` → PUT từng phần lên Cloudflare R2 → `complete-multipart` → `confirm`.
5. Có thể **Cancel** khi đang upload.
6. Khi xong: copy link, mở link, hoặc upload file khác.
7. Bật **Debug Mode** trong Settings để xem HTTP status/response JSON khi có lỗi (không bao giờ hiển thị token).

## 6. Giới hạn & lưu ý kỹ thuật

- Giới hạn theo tài liệu API hiện tại (có thể thay đổi — kiểm tra lại tài liệu chính thức nếu cần):
  - Ẩn danh: tối đa 25GB/file, 50 file/24h, 100GB băng thông/24h.
  - Có token: không giới hạn số file/băng thông, vẫn tối đa 25GB/file.
  - File hết hạn sau 3 ngày mặc định. Chọn 1–7 ngày trong Settings — nếu khác mặc định, app gọi `POST /file/{id}/expiry` (hoặc `/collection/{id}/expiry`) bằng owner token ngay sau khi upload xong.
- Multipart: số phần tải song song có thể chỉnh trong Settings (1/3/6).
- Không log API token, Authorization header, hay bất kỳ secret nào ra console hoặc Debug Mode. Function proxy chỉ forward header `authorization`/`x-visitor-token`/`x-owner-token`, không log nội dung.

## 7. Hàm phân tích response quan trọng

`parseUploadResponse(data)` trong `app.js` không giả định response luôn có `response.url` — nó đọc đúng theo cấu trúc thực tế của Storage.to (`data.file.url` cho file đơn, `data.collection.url` cho nhiều file), có fallback và trả về `url: null` an toàn nếu cấu trúc thay đổi trong tương lai.

## 8. Nếu vẫn gặp lỗi `status: 0` sau khi deploy

1. Mở DevTools → tab **Console** trên trang đã deploy, thử upload lại, xem có dòng lỗi CORS cụ thể không (thường bắt đầu bằng "Access to fetch at ... has been blocked by CORS policy").
2. Kiểm tra tab **Network**: request tới `/api/upload/init` có status gì? Nếu **404** → function chưa được Cloudflare nhận diện (kiểm tra lại đường dẫn `functions/api/[[path]].js` đúng chính tả, đã push lên repo, đã redeploy).
3. Nếu request tới `/api/...` trả về lỗi từ chính storage.to (401/429/...) — đó là lỗi hợp lệ từ API, không phải lỗi CORS/mạng, xem thông báo tương ứng trên UI.
