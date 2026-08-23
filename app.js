'use strict';

/* =========================================================
 * STORAGE.TO API CONFIGURATION
 * -----------------------------------------------------------
 * All Storage.to specific values live here so the integration
 * can be updated in one place if the API changes.
 *
 * Reference: https://storage.to/docs/api (fetched 2026-08-23)
 *
 * Auth: anonymous uploads work with no API key. An optional
 * bearer token (personal API token from storage.to) removes
 * the anonymous daily-file cap / bandwidth quota. The token is
 * entered by the user in Settings and stored in localStorage —
 * never hard-coded here.
 * ========================================================= */
const CONFIG = {
  // Relative path so all control-plane calls (init/parts/confirm/...)
  // go through the same-origin proxy in functions/api/[[path]].js.
  // That proxy forwards to https://storage.to/api server-side, which
  // sidesteps CORS entirely — see functions/api/[[path]].js for why.
  //
  // If you've confirmed storage.to's API sends
  // Access-Control-Allow-Origin for your domain and want to skip the
  // proxy, you can point this straight at 'https://storage.to/api'
  // instead — but keep the relative default unless you've verified that.
  API_BASE_URL: '/api',
  // Endpoints, relative to API_BASE_URL
  ENDPOINTS: {
    UPLOAD_INIT: '/upload/init',
    UPLOAD_PARTS: '/upload/parts',
    UPLOAD_COMPLETE_MULTIPART: '/upload/complete-multipart',
    UPLOAD_ABORT: '/upload/abort',
    UPLOAD_CONFIRM: '/upload/confirm',
    COLLECTION: '/collection',
    FILE_EXPIRY: (id) => `/file/${id}/expiry`,
    COLLECTION_EXPIRY: (id) => `/collection/${id}/expiry`,
  },
  // Anonymous limits, per current docs — used only for client-side
  // pre-checks / friendlier messaging. The server is the source of truth.
  MAX_FILE_SIZE_BYTES: 25 * 1024 * 1024 * 1024, // 25 GB
  MULTIPART_THRESHOLD_BYTES: 50 * 1024 * 1024,  // >50MB responses come back as multipart
  MAX_PART_URL_BATCH: 100, // how many missing part URLs we request per /upload/parts call
};

/* ============ small storage / formatting helpers ============ */

const LS_KEYS = {
  VISITOR_TOKEN: 'storageto_visitor_token',
  API_TOKEN: 'storageto_api_token',
  EXPIRY_DAYS: 'storageto_expiry_days',
  CONCURRENCY: 'storageto_concurrency',
  DEBUG_MODE: 'storageto_debug_mode',
};

function getOrCreateVisitorToken() {
  let token = localStorage.getItem(LS_KEYS.VISITOR_TOKEN);
  if (!token) {
    token = (crypto.randomUUID ? crypto.randomUUID() : `${Date.now()}-${Math.random().toString(36).slice(2)}`);
    localStorage.setItem(LS_KEYS.VISITOR_TOKEN, token);
  }
  return token;
}

function formatBytes(bytes) {
  if (!Number.isFinite(bytes)) return '—';
  if (bytes === 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  const i = Math.min(units.length - 1, Math.floor(Math.log(bytes) / Math.log(1024)));
  const val = bytes / Math.pow(1024, i);
  return `${val >= 100 || i === 0 ? Math.round(val) : val.toFixed(1)} ${units[i]}`;
}

function formatSpeed(bytesPerSec) {
  if (!Number.isFinite(bytesPerSec) || bytesPerSec <= 0) return '—';
  return `${formatBytes(bytesPerSec)}/s`;
}

function formatEta(seconds) {
  if (!Number.isFinite(seconds) || seconds < 0) return '—';
  if (seconds < 1) return 'vài giây';
  if (seconds < 60) return `~${Math.ceil(seconds)} giây`;
  const m = Math.floor(seconds / 60);
  const s = Math.round(seconds % 60);
  return `~${m} phút ${s > 0 ? s + ' giây' : ''}`.trim();
}

function extFromName(name) {
  const parts = name.split('.');
  return parts.length > 1 ? parts.pop().toUpperCase() : 'FILE';
}

/* ============ safe response parsing ============
 * We never assume `response.url` exists directly — the confirm
 * response nests the shareable URL under `file.url`. This helper
 * defends against any shape drift in the API response. */
function parseUploadResponse(data) {
  if (!data || typeof data !== 'object') return { url: null, raw: data };
  if (data.file && typeof data.file === 'object' && typeof data.file.url === 'string') {
    return {
      url: data.file.url,
      id: data.file.id || null,
      filename: data.file.filename || null,
      size: typeof data.file.size === 'number' ? data.file.size : null,
      expiresAt: data.file.expires_at || null,
      raw: data,
    };
  }
  // Collection responses nest under `collection`
  if (data.collection && typeof data.collection === 'object' && typeof data.collection.url === 'string') {
    return { url: data.collection.url, id: data.collection.id || null, raw: data };
  }
  // Last-resort fallback in case of a future flat shape
  if (typeof data.url === 'string') {
    return { url: data.url, raw: data };
  }
  return { url: null, raw: data };
}

/* ============ user-facing error classification ============ */
function friendlyErrorMessage(status, body) {
  const serverMsg = body && typeof body === 'object' && typeof body.error === 'string' ? body.error : null;
  switch (status) {
    case 0:
      return 'Không thể kết nối tới Storage.to. Vui lòng kiểm tra kết nối mạng và thử lại.';
    case 400:
      return serverMsg || 'Yêu cầu không hợp lệ. Vui lòng thử lại với file khác.';
    case 401:
      return 'API token không hợp lệ hoặc file yêu cầu mật khẩu. Vui lòng kiểm tra lại trong Settings.';
    case 403:
      return 'Bạn không có quyền thực hiện thao tác này với file/collection.';
    case 404:
      return 'Không tìm thấy tài nguyên — có thể đã hết hạn.';
    case 422:
      return serverMsg || 'File không hợp lệ hoặc đã vượt giới hạn của gói hiện tại.';
    case 429:
      return 'Bạn đã đạt giới hạn upload (số file hoặc băng thông trong 24h). Vui lòng thử lại sau, hoặc thêm API token trong Settings để bỏ giới hạn.';
    case 500:
      return 'Storage.to đang gặp sự cố. Vui lòng thử lại sau ít phút.';
    default:
      return serverMsg || 'Upload thất bại. Vui lòng thử lại.';
  }
}

/* =========================================================
 * XHR helpers — used instead of fetch() so we get real
 * upload-progress events (fetch's streaming upload progress
 * support is inconsistent across mobile browsers).
 * ========================================================= */
function xhrJson({ method, url, headers = {}, body = null, onAbortRef = null }) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    xhr.open(method, url, true);
    Object.entries(headers).forEach(([k, v]) => { if (v) xhr.setRequestHeader(k, v); });
    if (onAbortRef) onAbortRef.abort = () => xhr.abort();
    xhr.onload = () => {
      let parsed = null;
      try { parsed = xhr.responseText ? JSON.parse(xhr.responseText) : null; } catch (e) { parsed = null; }
      if (xhr.status >= 200 && xhr.status < 300) {
        resolve({ status: xhr.status, data: parsed, xhr });
      } else {
        reject({ status: xhr.status, data: parsed, xhr });
      }
    };
    xhr.onerror = () => reject({ status: 0, data: null, xhr });
    xhr.onabort = () => reject({ status: -1, aborted: true, data: null, xhr });
    xhr.send(body ? JSON.stringify(body) : null);
  });
}

// Raw PUT of file/blob bytes to a presigned R2 URL, with progress.
function xhrPutBytes({ url, blob, onProgress, onAbortRef = null }) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    xhr.open('PUT', url, true);
    if (onAbortRef) onAbortRef.abort = () => xhr.abort();
    xhr.upload.onprogress = (e) => {
      if (e.lengthComputable && onProgress) onProgress(e.loaded, e.total);
    };
    xhr.onload = () => {
      if (xhr.status >= 200 && xhr.status < 300) {
        // R2 returns the part's ETag in the response header — needed
        // to finalize multipart uploads. Header casing can vary.
        const etag = xhr.getResponseHeader('ETag') || xhr.getResponseHeader('etag');
        resolve({ status: xhr.status, etag });
      } else {
        reject({ status: xhr.status });
      }
    };
    xhr.onerror = () => reject({ status: 0 });
    xhr.onabort = () => reject({ status: -1, aborted: true });
    xhr.send(blob);
  });
}

/* =========================================================
 * StorageToClient — thin wrapper around the REST endpoints
 * ========================================================= */
class StorageToClient {
  constructor(getSettings) {
    this.getSettings = getSettings; // () => { apiToken, visitorToken }
  }

  _authHeaders(extra = {}) {
    const { apiToken, visitorToken } = this.getSettings();
    const headers = { 'Content-Type': 'application/json', 'X-Visitor-Token': visitorToken, ...extra };
    if (apiToken) headers['Authorization'] = `Bearer ${apiToken}`;
    return headers;
  }

  async initUpload({ filename, contentType, size }, onAbortRef) {
    const { status, data } = await xhrJson({
      method: 'POST',
      url: CONFIG.API_BASE_URL + CONFIG.ENDPOINTS.UPLOAD_INIT,
      headers: this._authHeaders(),
      body: { filename, content_type: contentType, size },
      onAbortRef,
    });
    return data;
  }

  async requestPartUrls({ uploadId, partNumbers }, ownerToken, onAbortRef) {
    const { data } = await xhrJson({
      method: 'POST',
      url: CONFIG.API_BASE_URL + CONFIG.ENDPOINTS.UPLOAD_PARTS,
      headers: this._authHeaders(ownerToken ? { 'X-Owner-Token': ownerToken } : {}),
      body: { upload_id: uploadId, part_numbers: partNumbers },
      onAbortRef,
    });
    return data;
  }

  async completeMultipart({ uploadId, parts }, ownerToken, onAbortRef) {
    const { data } = await xhrJson({
      method: 'POST',
      url: CONFIG.API_BASE_URL + CONFIG.ENDPOINTS.UPLOAD_COMPLETE_MULTIPART,
      headers: this._authHeaders(ownerToken ? { 'X-Owner-Token': ownerToken } : {}),
      body: { upload_id: uploadId, parts },
      onAbortRef,
    });
    return data;
  }

  async abortMultipart({ uploadId }) {
    try {
      await xhrJson({
        method: 'POST',
        url: CONFIG.API_BASE_URL + CONFIG.ENDPOINTS.UPLOAD_ABORT,
        headers: this._authHeaders(),
        body: { upload_id: uploadId },
      });
    } catch (e) { /* best-effort cleanup, ignore failures */ }
  }

  async confirmUpload({ filename, size, contentType, r2Key, collectionId, fileId }, ownerToken, onAbortRef) {
    const body = { filename, size, content_type: contentType, r2_key: r2Key };
    if (collectionId) body.collection_id = collectionId;
    if (fileId) body.file_id = fileId;
    const { data } = await xhrJson({
      method: 'POST',
      url: CONFIG.API_BASE_URL + CONFIG.ENDPOINTS.UPLOAD_CONFIRM,
      headers: this._authHeaders(ownerToken ? { 'X-Owner-Token': ownerToken } : {}),
      body,
      onAbortRef,
    });
    return data;
  }

  async createCollection({ expectedFileCount }, onAbortRef) {
    const { data } = await xhrJson({
      method: 'POST',
      url: CONFIG.API_BASE_URL + CONFIG.ENDPOINTS.COLLECTION,
      headers: this._authHeaders(),
      body: { expected_file_count: expectedFileCount },
      onAbortRef,
    });
    return data;
  }

  // Owner-only: applied after confirm/create when the user picked a
  // non-default expiry in Settings (default server expiry is 3 days).
  async setFileExpiry(fileId, days, ownerToken) {
    try {
      await xhrJson({
        method: 'POST',
        url: CONFIG.API_BASE_URL + CONFIG.ENDPOINTS.FILE_EXPIRY(fileId),
        headers: this._authHeaders(ownerToken ? { 'X-Owner-Token': ownerToken } : {}),
        body: { days },
      });
    } catch (e) { /* best-effort — don't fail the whole upload over this */ }
  }

  async setCollectionExpiry(collectionId, days, ownerToken) {
    try {
      await xhrJson({
        method: 'POST',
        url: CONFIG.API_BASE_URL + CONFIG.ENDPOINTS.COLLECTION_EXPIRY(collectionId),
        headers: this._authHeaders(ownerToken ? { 'X-Owner-Token': ownerToken } : {}),
        body: { days },
      });
    } catch (e) { /* best-effort */ }
  }
}

/* =========================================================
 * UploadItem — state + progress for a single file
 * ========================================================= */
class UploadItem {
  constructor(file, index) {
    this.file = file;
    this.id = `f${index}-${Date.now()}`;
    this.status = 'pending'; // pending | uploading | success | error | cancelled
    this.loaded = 0;
    this.total = file.size;
    this.percent = 0;
    this.speed = 0;
    this.eta = null;
    this.resultUrl = null;
    this.errorInfo = null;
    this.abortRef = { abort: null };
    this._lastTick = { t: 0, loaded: 0 };
    this.el = null; // DOM row, assigned by UI layer
  }
}

/* =========================================================
 * App — DOM wiring + orchestration
 * ========================================================= */
class App {
  constructor() {
    this.client = new StorageToClient(() => ({
      apiToken: this.settings.apiToken,
      visitorToken: this.settings.visitorToken,
    }));

    this.settings = {
      visitorToken: getOrCreateVisitorToken(),
      apiToken: localStorage.getItem(LS_KEYS.API_TOKEN) || '',
      expiryDays: localStorage.getItem(LS_KEYS.EXPIRY_DAYS) || '3',
      concurrency: parseInt(localStorage.getItem(LS_KEYS.CONCURRENCY) || '3', 10),
      debugMode: localStorage.getItem(LS_KEYS.DEBUG_MODE) === '1',
    };

    this.items = [];
    this.uploading = false;

    this._cacheDom();
    this._bindEvents();
    this._applySettingsToUI();
  }

  _cacheDom() {
    const $ = (id) => document.getElementById(id);
    this.dom = {
      settingsToggle: $('settingsToggle'),
      settingsPanel: $('settingsPanel'),
      apiToken: $('apiToken'),
      expiryDays: $('expiryDays'),
      concurrency: $('concurrency'),
      debugMode: $('debugMode'),

      panelIdle: $('panelIdle'),
      panelPending: $('panelPending'),
      panelUploading: $('panelUploading'),
      panelDone: $('panelDone'),
      panelError: $('panelError'),

      dropzone: $('dropzone'),
      pickFileBtn: $('pickFileBtn'),
      fileInput: $('fileInput'),

      pendingList: $('pendingList'),
      addMoreBtn: $('addMoreBtn'),
      clearAllBtn: $('clearAllBtn'),
      startUploadBtn: $('startUploadBtn'),

      uploadingList: $('uploadingList'),
      overallPill: $('overallPill'),
      overallProgressWrap: $('overallProgressWrap'),
      overallFill: $('overallFill'),
      overallPercent: $('overallPercent'),
      overallCount: $('overallCount'),
      cancelAllBtn: $('cancelAllBtn'),

      doneTitle: $('doneTitle'),
      doneSub: $('doneSub'),
      mainLinkCard: $('mainLinkCard'),
      mainLinkInput: $('mainLinkInput'),
      copyMainBtn: $('copyMainBtn'),
      openMainBtn: $('openMainBtn'),
      uploadAnotherBtn: $('uploadAnotherBtn'),
      resultList: $('resultList'),

      errorMessage: $('errorMessage'),
      errorBackBtn: $('errorBackBtn'),
      retryBtn: $('retryBtn'),
      debugBox: $('debugBox'),
      debugContent: $('debugContent'),

      toast: $('toast'),
      itemTemplate: $('fileItemTemplate'),
    };
  }

  _bindEvents() {
    const d = this.dom;

    d.settingsToggle.addEventListener('click', () => {
      const open = d.settingsPanel.hasAttribute('hidden');
      d.settingsPanel.toggleAttribute('hidden', !open);
      d.settingsToggle.setAttribute('aria-expanded', String(open));
    });
    d.apiToken.value = this.settings.apiToken;
    d.apiToken.addEventListener('change', () => {
      this.settings.apiToken = d.apiToken.value.trim();
      localStorage.setItem(LS_KEYS.API_TOKEN, this.settings.apiToken);
    });
    d.expiryDays.addEventListener('change', () => {
      this.settings.expiryDays = d.expiryDays.value;
      localStorage.setItem(LS_KEYS.EXPIRY_DAYS, this.settings.expiryDays);
    });
    d.concurrency.addEventListener('change', () => {
      this.settings.concurrency = parseInt(d.concurrency.value, 10);
      localStorage.setItem(LS_KEYS.CONCURRENCY, String(this.settings.concurrency));
    });
    d.debugMode.addEventListener('change', () => {
      this.settings.debugMode = d.debugMode.checked;
      localStorage.setItem(LS_KEYS.DEBUG_MODE, this.settings.debugMode ? '1' : '0');
    });

    // Dropzone
    d.dropzone.addEventListener('click', () => d.fileInput.click());
    d.dropzone.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); d.fileInput.click(); }
    });
    d.pickFileBtn.addEventListener('click', (e) => { e.stopPropagation(); d.fileInput.click(); });
    d.fileInput.addEventListener('change', () => {
      this._handleNewFiles(d.fileInput.files);
      d.fileInput.value = '';
    });
    ['dragenter', 'dragover'].forEach(evt => d.dropzone.addEventListener(evt, (e) => {
      e.preventDefault(); e.stopPropagation(); d.dropzone.classList.add('is-dragover');
    }));
    ['dragleave', 'drop'].forEach(evt => d.dropzone.addEventListener(evt, (e) => {
      e.preventDefault(); e.stopPropagation(); d.dropzone.classList.remove('is-dragover');
    }));
    d.dropzone.addEventListener('drop', (e) => {
      if (e.dataTransfer && e.dataTransfer.files) this._handleNewFiles(e.dataTransfer.files);
    });
    // paste-to-upload (handy for screenshots on desktop)
    window.addEventListener('paste', (e) => {
      if (!d.panelIdle.hasAttribute('hidden') || !d.panelPending.hasAttribute('hidden')) {
        const files = Array.from(e.clipboardData?.files || []);
        if (files.length) this._handleNewFiles(files);
      }
    });

    d.addMoreBtn.addEventListener('click', () => d.fileInput.click());
    d.clearAllBtn.addEventListener('click', () => this._resetToIdle());
    d.startUploadBtn.addEventListener('click', () => this._startUpload());
    d.cancelAllBtn.addEventListener('click', () => this._cancelAll());

    d.copyMainBtn.addEventListener('click', () => this._copy(d.mainLinkInput.value));
    d.uploadAnotherBtn.addEventListener('click', () => this._resetToIdle());
    d.errorBackBtn.addEventListener('click', () => this._resetToIdle());
    d.retryBtn.addEventListener('click', () => this._retryFailed());
  }

  _applySettingsToUI() {
    this.dom.expiryDays.value = this.settings.expiryDays;
    this.dom.concurrency.value = String(this.settings.concurrency);
    this.dom.debugMode.checked = this.settings.debugMode;
  }

  /* ---------- file selection ---------- */
  _handleNewFiles(fileList) {
    const files = Array.from(fileList || []);
    if (!files.length) return;

    const oversize = files.filter(f => f.size > CONFIG.MAX_FILE_SIZE_BYTES);
    const valid = files.filter(f => f.size <= CONFIG.MAX_FILE_SIZE_BYTES && f.size > 0);

    if (oversize.length) {
      this._toast(`${oversize.length} file vượt quá 25GB và đã bị bỏ qua`);
    }
    valid.forEach((file) => {
      const item = new UploadItem(file, this.items.length);
      this.items.push(item);
    });
    if (valid.length) this._renderPending();
  }

  _renderPending() {
    const d = this.dom;
    d.pendingList.innerHTML = '';
    this.items.filter(it => it.status === 'pending').forEach((item) => {
      const row = this._buildFileRow(item, { showRemove: true, showProgress: false });
      d.pendingList.appendChild(row);
    });
    this._showPanel('pending');
  }

  _buildFileRow(item, { showRemove, showProgress }) {
    const node = this.dom.itemTemplate.content.firstElementChild.cloneNode(true);
    node.dataset.id = item.id;
    node.querySelector('.file-item-name').textContent = item.file.name;
    node.querySelector('.file-item-size').textContent = formatBytes(item.file.size);
    node.querySelector('.file-item-type').textContent = item.file.type || extFromName(item.file.name);

    const removeBtn = node.querySelector('.file-item-remove');
    if (showRemove) {
      removeBtn.addEventListener('click', () => {
        this.items = this.items.filter(it => it.id !== item.id);
        if (this.items.length) this._renderPending();
        else this._resetToIdle();
      });
    } else {
      removeBtn.remove();
    }

    const progressWrap = node.querySelector('.file-item-progress');
    if (showProgress) progressWrap.hidden = false;

    item.el = node;
    return node;
  }

  /* ---------- panel switching ---------- */
  _showPanel(name) {
    const d = this.dom;
    d.panelIdle.hidden = name !== 'idle';
    d.panelPending.hidden = name !== 'pending';
    d.panelUploading.hidden = name !== 'uploading';
    d.panelDone.hidden = name !== 'done';
    d.panelError.hidden = name !== 'error';
  }

  _resetToIdle() {
    if (this.uploading) return; // guard: don't reset mid-flight without cancel
    this.items = [];
    this.dom.pendingList.innerHTML = '';
    this.dom.uploadingList.innerHTML = '';
    this.dom.resultList.innerHTML = '';
    this.dom.resultList.hidden = true;
    this._showPanel('idle');
  }

  /* ---------- upload orchestration ---------- */
  async _startUpload() {
    if (this.uploading) return;
    this.uploading = true;
    this.dom.startUploadBtn.disabled = true;

    const pendingItems = this.items.filter(it => it.status === 'pending' || it.status === 'error');
    pendingItems.forEach(it => { it.status = 'uploading'; it.errorInfo = null; });

    this.dom.uploadingList.innerHTML = '';
    pendingItems.forEach((item) => {
      const row = this._buildFileRow(item, { showRemove: false, showProgress: true });
      this.dom.uploadingList.appendChild(row);
    });
    this._showPanel('uploading');
    this.dom.overallProgressWrap.hidden = pendingItems.length <= 1;
    this.dom.overallPill.textContent = 'Đang upload…';
    this.dom.overallPill.className = 'status-pill status-pill--busy';

    // Multiple files -> group under one collection, per storage.to's
    // own web-uploader behaviour (one share link for the whole group).
    let collectionId = null;
    if (pendingItems.length > 1) {
      try {
        const collectionResp = await this.client.createCollection({ expectedFileCount: pendingItems.length });
        if (collectionResp && collectionResp.success && collectionResp.collection) {
          collectionId = collectionResp.collection.id;
          this._collectionUrl = collectionResp.collection.url;
          const days = parseInt(this.settings.expiryDays, 10);
          if (days && days !== 3) {
            this.client.setCollectionExpiry(collectionId, days, collectionResp.owner_token);
          }
        }
      } catch (e) {
        // Non-fatal: fall back to uploading files individually without grouping.
        this._collectionUrl = null;
      }
    } else {
      this._collectionUrl = null;
    }

    const results = await Promise.allSettled(
      pendingItems.map((item) => this._uploadOne(item, collectionId))
    );

    this.uploading = false;
    this.dom.startUploadBtn.disabled = false;

    const anySuccess = results.some(r => r.status === 'fulfilled');
    const anyFailure = results.some(r => r.status === 'rejected');

    if (anySuccess && !anyFailure) {
      this._showDone(pendingItems);
    } else if (anySuccess && anyFailure) {
      this.dom.overallPill.textContent = 'Hoàn tất một phần';
      this._showDone(pendingItems, true);
    } else {
      const failed = pendingItems.find(it => it.status === 'error');
      this._showError(failed ? failed.errorInfo : { message: friendlyErrorMessage(0) });
    }
  }

  async _uploadOne(item, collectionId) {
    const file = item.file;
    try {
      const initData = await this.client.initUpload(
        { filename: file.name, contentType: file.type || 'application/octet-stream', size: file.size },
        item.abortRef
      );
      if (!initData || initData.success === false) {
        throw { status: 400, data: initData };
      }

      let r2Key = initData.r2_key;
      let ownerToken = initData.owner_token || null;

      if (initData.type === 'multipart') {
        await this._uploadMultipart(item, initData);
      } else {
        await this._uploadSingle(item, initData);
      }

      this._setItemStatus(item, 'uploading', { detail: 'Đang xác nhận…' });
      const confirmData = await this.client.confirmUpload(
        { filename: file.name, size: file.size, contentType: file.type || 'application/octet-stream', r2Key, collectionId },
        ownerToken,
        item.abortRef
      );
      if (!confirmData || confirmData.success === false) {
        throw { status: 400, data: confirmData };
      }
      const parsed = parseUploadResponse(confirmData);
      if (!parsed.url) {
        // Response shape didn't include a URL — surface for debug rather than silently failing.
        throw { status: 200, data: confirmData, noUrl: true };
      }
      item.resultUrl = parsed.url;
      this._setItemStatus(item, 'success', { detail: parsed.url });

      // Apply a non-default expiry if the user picked one in Settings.
      const days = parseInt(this.settings.expiryDays, 10);
      if (days && days !== 3 && parsed.id) {
        this.client.setFileExpiry(parsed.id, days, confirmData.owner_token || ownerToken);
      }

      return parsed;
    } catch (err) {
      if (err && err.aborted) {
        this._setItemStatus(item, 'cancelled', { detail: 'Đã huỷ' });
        item.errorInfo = { message: 'Upload đã bị huỷ.', status: -1, data: null };
        throw err;
      }
      const status = err && typeof err.status === 'number' ? err.status : 0;
      const message = friendlyErrorMessage(status, err && err.data);
      item.errorInfo = { message, status, data: err && err.data };
      this._setItemStatus(item, 'error', { detail: message });
      throw err;
    }
  }

  async _uploadSingle(item, initData) {
    const onProgress = (loaded, total) => this._updateItemProgress(item, loaded, total);
    const result = await xhrPutBytes({ url: initData.upload_url, blob: item.file, onProgress, onAbortRef: item.abortRef });
    this._updateItemProgress(item, item.file.size, item.file.size);
    return result;
  }

  async _uploadMultipart(item, initData) {
    const file = item.file;
    const partSize = initData.part_size;
    const totalParts = initData.total_parts;
    const uploadId = initData.upload_id;
    const ownerToken = initData.owner_token;

    // Build the full part-number -> url map, fetching any parts
    // beyond what /init already handed us.
    const urlMap = new Map();
    Object.entries(initData.initial_urls || {}).forEach(([num, url]) => urlMap.set(Number(num), url));

    const missing = [];
    for (let n = 1; n <= totalParts; n++) if (!urlMap.has(n)) missing.push(n);
    for (let i = 0; i < missing.length; i += CONFIG.MAX_PART_URL_BATCH) {
      const batch = missing.slice(i, i + CONFIG.MAX_PART_URL_BATCH);
      const resp = await this.client.requestPartUrls({ uploadId, partNumbers: batch }, ownerToken, item.abortRef);
      (resp.part_urls || []).forEach(p => urlMap.set(p.partNumber, p.url));
    }

    // Track aggregate progress across parts uploaded concurrently.
    const partLoaded = new Array(totalParts + 1).fill(0);
    const reportAggregate = () => {
      const loaded = partLoaded.reduce((a, b) => a + b, 0);
      this._updateItemProgress(item, loaded, file.size);
    };

    const partsResult = new Array(totalParts + 1);
    const concurrency = Math.max(1, Math.min(6, this.settings.concurrency || 3));
    let nextPart = 1;

    const worker = async () => {
      while (true) {
        const partNumber = nextPart++;
        if (partNumber > totalParts) return;
        const url = urlMap.get(partNumber);
        const start = (partNumber - 1) * partSize;
        const end = Math.min(start + partSize, file.size);
        const blob = file.slice(start, end);

        const { etag } = await xhrPutBytes({
          url,
          blob,
          onProgress: (loaded) => { partLoaded[partNumber] = loaded; reportAggregate(); },
          onAbortRef: item.abortRef,
        });
        partLoaded[partNumber] = blob.size;
        reportAggregate();
        partsResult[partNumber] = { partNumber, etag: etag || undefined };
      }
    };

    await Promise.all(Array.from({ length: concurrency }, () => worker()));

    const parts = partsResult.slice(1).filter(Boolean);
    await this.client.completeMultipart({ uploadId, parts }, ownerToken, item.abortRef);
  }

  /* ---------- progress UI ---------- */
  _updateItemProgress(item, loaded, total) {
    item.loaded = loaded;
    item.total = total;
    item.percent = total > 0 ? Math.min(100, Math.round((loaded / total) * 100)) : 0;

    const now = performance.now();
    if (item._lastTick.t) {
      const dt = (now - item._lastTick.t) / 1000;
      if (dt > 0.15) {
        const db = loaded - item._lastTick.loaded;
        item.speed = db / dt;
        item.eta = item.speed > 0 ? (total - loaded) / item.speed : null;
        item._lastTick = { t: now, loaded };
      }
    } else {
      item._lastTick = { t: now, loaded };
    }

    this._setItemStatus(item, 'uploading', {
      detail: `${formatBytes(loaded)} / ${formatBytes(total)} · ${formatSpeed(item.speed)} · ${item.eta != null ? 'còn ' + formatEta(item.eta) : ''}`.replace(/\s·\s$/, ''),
      percent: item.percent,
    });

    this._updateOverallProgress();
  }

  _setItemStatus(item, status, { detail = '', percent = null } = {}) {
    item.status = status;
    if (!item.el) return;
    const bar = item.el.querySelector('.file-item-fill');
    const statusEl = item.el.querySelector('.file-item-status');
    const detailEl = item.el.querySelector('.file-item-detail');

    item.el.classList.remove('is-success', 'is-error');
    const labels = {
      pending: 'Chờ upload',
      uploading: 'Đang upload',
      success: 'Upload thành công',
      error: 'Upload thất bại',
      cancelled: 'Đã huỷ',
    };
    statusEl.textContent = labels[status] || status;
    detailEl.textContent = status === 'success' ? '' : detail;
    if (percent != null) bar.style.width = `${percent}%`;
    if (status === 'success') { bar.style.width = '100%'; item.el.classList.add('is-success'); }
    if (status === 'error' || status === 'cancelled') item.el.classList.add('is-error');
  }

  _updateOverallProgress() {
    const relevant = this.items.filter(it => it.status !== 'pending');
    if (!relevant.length) return;
    const totalBytes = relevant.reduce((a, it) => a + (it.total || it.file.size), 0);
    const loadedBytes = relevant.reduce((a, it) => a + it.loaded, 0);
    const percent = totalBytes > 0 ? Math.round((loadedBytes / totalBytes) * 100) : 0;
    this.dom.overallFill.style.width = `${percent}%`;
    this.dom.overallPercent.textContent = `${percent}%`;
    const doneCount = relevant.filter(it => it.status === 'success').length;
    this.dom.overallCount.textContent = `${doneCount} / ${relevant.length} file`;
  }

  _cancelAll() {
    this.items.forEach((item) => {
      if (item.status === 'uploading' && item.abortRef.abort) item.abortRef.abort();
    });
  }

  /* ---------- done / error views ---------- */
  _showDone(items, partial = false) {
    const d = this.dom;
    const succeeded = items.filter(it => it.status === 'success');

    if (this._collectionUrl && succeeded.length > 1) {
      d.doneTitle.textContent = partial ? 'Đã upload một phần' : 'Upload thành công';
      d.doneSub.textContent = `${succeeded.length} file đã được gộp vào một collection`;
      d.mainLinkInput.value = this._collectionUrl;
      d.openMainBtn.href = this._collectionUrl;
      d.resultList.hidden = false;
      d.resultList.innerHTML = '';
      succeeded.forEach((it) => {
        const li = document.createElement('li');
        li.innerHTML = `<span class="rl-name">${this._escape(it.file.name)}</span><button type="button" class="rl-copy">Copy</button>`;
        li.querySelector('.rl-copy').addEventListener('click', () => this._copy(it.resultUrl));
        d.resultList.appendChild(li);
      });
    } else {
      const only = succeeded[0];
      d.doneTitle.textContent = partial ? 'Đã upload một phần' : 'Upload thành công';
      d.doneSub.textContent = only ? only.file.name : '';
      d.mainLinkInput.value = only ? only.resultUrl : '';
      d.openMainBtn.href = only ? only.resultUrl : '#';
      d.resultList.hidden = true;
      d.resultList.innerHTML = '';
    }
    this._showPanel('done');
  }

  _showError(errorInfo) {
    const d = this.dom;
    d.errorMessage.textContent = (errorInfo && errorInfo.message) || friendlyErrorMessage(0);
    if (this.settings.debugMode && errorInfo) {
      d.debugBox.hidden = false;
      const safe = { status: errorInfo.status, data: errorInfo.data };
      d.debugContent.textContent = JSON.stringify(safe, null, 2);
    } else {
      d.debugBox.hidden = true;
      d.debugContent.textContent = '';
    }
    this._showPanel('error');
  }

  _retryFailed() {
    const hasFailed = this.items.some(it => it.status === 'error');
    if (hasFailed) {
      this._startUpload();
    } else {
      this._resetToIdle();
    }
  }

  /* ---------- misc UI utils ---------- */
  _copy(text) {
    if (!text) return;
    navigator.clipboard?.writeText(text).then(() => this._toast('Đã sao chép link')).catch(() => {
      // Fallback for older browsers / non-secure contexts
      const ta = document.createElement('textarea');
      ta.value = text; document.body.appendChild(ta); ta.select();
      try { document.execCommand('copy'); this._toast('Đã sao chép link'); } catch (e) { /* noop */ }
      document.body.removeChild(ta);
    });
  }

  _toast(msg) {
    const t = this.dom.toast;
    t.textContent = msg;
    t.hidden = false;
    requestAnimationFrame(() => t.classList.add('is-visible'));
    clearTimeout(this._toastTimer);
    this._toastTimer = setTimeout(() => {
      t.classList.remove('is-visible');
      setTimeout(() => { t.hidden = true; }, 200);
    }, 2200);
  }

  _escape(str) {
    const d = document.createElement('div');
    d.textContent = str;
    return d.innerHTML;
  }
}

document.addEventListener('DOMContentLoaded', () => {
  window.__storageToApp = new App();
});
