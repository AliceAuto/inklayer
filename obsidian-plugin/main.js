/*
 * Vessel PDF Sync for Obsidian.
 *
 * Obsidian's built-in PDF view caches the document. Vessel PDF updates the
 * backing PDF incrementally, so the file on disk changes without the viewer
 * necessarily re-reading it. This plugin polls the Vessel PDF document metadata
 * at a low frequency and asks Obsidian to reload the active PDF when ink_rev
 * changes.
 *
 * It also adds a send button to the PDF view header: one click offers the
 * two available editing tiers, mobile (android/ios) and PC, and asks the
 * server control plane (`POST /api/v1/control/open`) to open the same
 * document at the current page on those devices.
 *
 * Install: copy this folder to <vault>/.obsidian/plugins/inklayer-pdf-sync/
 * and enable "Vessel PDF Sync" in Community plugins.
 */
const {
  Menu,
  Plugin,
  PluginSettingTab,
  Setting,
  Notice,
  Platform,
  TFile,
  requestUrl,
  setIcon,
} = require("obsidian");

const DEFAULTS = {
  serverUrl: "http://127.0.0.1:7801",
  token: "dev",
  pollSeconds: 2,
  refreshMode: "auto",
  autoSync: false,
  vaultId: "",
  bindings: {},
  inkColor: "#111827",
  inkWidth: 2.2,
  inkTool: "pen",
};

// The control plane only understands concrete kinds, so the "mobile" tier
// fans out to both. A device receives the open request once per target.
const REMOTE_TIERS = [
  {
    id: "mobile",
    label: "移动端",
    icon: "smartphone",
    targets: ["android", "ios"],
  },
  { id: "pc", label: "PC", icon: "monitor", targets: ["pc"] },
];
const REMOTE_ACTION_ICON = "send";
/// Clock-skew / request-latency tolerance for single-user time-order conflicts.
const CONFLICT_LWW_GRACE_MS = 2000;

function sleep(ms) {
  return new Promise((resolve) => window.setTimeout(resolve, ms));
}

function withTimeout(promise, ms, label) {
  return new Promise((resolve, reject) => {
    const timer = window.setTimeout(
      () => reject(new Error(`${label}超时（${ms} ms）`)),
      ms,
    );
    promise.then(
      (value) => {
        window.clearTimeout(timer);
        resolve(value);
      },
      (error) => {
        window.clearTimeout(timer);
        reject(error);
      },
    );
  });
}

function trimUrl(value) {
  return String(value || "").trim().replace(/\/+$/, "");
}

function createVaultId() {
  try {
    const nodeCrypto = require("crypto");
    if (nodeCrypto && typeof nodeCrypto.randomUUID === "function") {
      return nodeCrypto.randomUUID();
    }
  } catch (_) {}
  try {
    if (
      globalThis.crypto &&
      typeof globalThis.crypto.randomUUID === "function"
    ) {
      return globalThis.crypto.randomUUID();
    }
  } catch (_) {}
  let hex = "";
  for (let index = 0; index < 16; index += 1) {
    hex += Math.floor(Math.random() * 256)
      .toString(16)
      .padStart(2, "0");
  }
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

function describeError(error) {
  if (!error) return "未知错误";
  if (typeof error === "string") return error.trim() || "未知错误";
  const message = typeof error.message === "string" ? error.message.trim() : "";
  if (message) return message;
  try {
    const text = JSON.stringify(error);
    if (text && text !== "{}") return text;
  } catch (_) {
    // Fall through to String().
  }
  const text = String(error);
  return text && text !== "[object Object]" ? text : "未知错误";
}

class VesselPdfSyncPlugin extends Plugin {
  async onload() {
    await this.loadSettings();
    this.target = null;
    this.timer = null;
    this.busy = false;
    this.offline = false;
    // view -> header action element, so the button can be removed on unload.
    this.remoteButtons = new Map();
    this.inkButtons = new Map();
    this.inkState = {
      active: false,
      view: null,
      docId: null,
      manifest: null,
      pages: new Map(),
      overlays: new Map(),
      local: new Map(),
      server: new Map(),
      undo: [],
      redo: [],
      laser: new Map(),
      laserTimer: null,
      lasso: null,
      observer: null,
      resizeObserver: null,
      toolbar: null,
      tool: this.settings.inkTool || "pen",
      color: this.settings.inkColor || "#111827",
      width: Number(this.settings.inkWidth) || 2.2,
      erasing: false,
      refreshing: false,
    };
    this.installInkStyles();
    this.uploadTimers = new Map();
    this.writeGuards = new Map();
    this.conflictNotices = new Set();

    if (!this.settings.bindings || typeof this.settings.bindings !== "object") {
      this.settings.bindings = {};
    }
    this.vaultRegistered = false;
    this.vaultRetryAt = 0;
    void this.ensureVaultIdentity();
    this.addSettingTab(new VesselPdfSyncSettingTab(this.app, this));
    this.addCommand({
      id: "refresh-active-pdf",
      name: "刷新当前 PDF",
      callback: () => this.tick(true),
    });
    this.addCommand({
      id: "upload-managed-pdf",
      name: "上传当前 PDF 到 Vessel PDF 托管副本",
      callback: () => this.uploadCurrentPdf(),
    });
    this.addCommand({
      id: "pull-offline-state",
      name: "拉取服务端笔迹状态到 .vessel.json",
      callback: () => this.pullOfflineStateForActive(),
    });
    this.addCommand({
      id: "restore-offline-state",
      name: "从 .vessel.json 恢复笔迹状态到服务端",
      callback: () => this.restoreOfflineState(),
    });
    // Custom URI: obsidian://vesselpdf?path=...&page=4&action=send&target=pc
    // Obsidian owns obsidian://open?path=..., so Vessel-specific actions use
    // their own registered protocol action.
    this.registerObsidianProtocolHandler("vesselpdf", (params) => {
      void this.handleVesselUri(params);
    });
    this.addCommand({
      id: "download-managed-pdf",
      name: "下载服务端烘焙后的 PDF 并替换本地",
      callback: () => this.downloadCurrentPdf(),
    });
    this.addCommand({
      id: "scan-vault-pdfs",
      name: "扫描 vault 中的 PDF 并绑定到服务端",
      callback: () => this.scanVaultPdfs(),
    });
    this.addCommand({
      id: "reload-target",
      name: "重新读取当前 PDF 的 Vessel PDF 文档",
      callback: () => {
        this.target = null;
        this.tick(true);
      },
    });
    this.addCommand({
      id: "toggle-ink-editor",
      name: "切换 Obsidian 内嵌笔迹编辑",
      callback: () => {
        const pdf = this.activePdf();
        if (!pdf) {
          new Notice("Vessel PDF：请先打开一个 PDF");
          return;
        }
        this.toggleInkMode(pdf.view);
      },
    });
    this.addCommand({
      id: "undo-ink-edit",
      name: "撤销上一笔 Obsidian 笔迹编辑",
      callback: () => this.undoInkEdit(),
    });
    this.addCommand({
      id: "redo-ink-edit",
      name: "重做上一笔 Obsidian 笔迹编辑",
      callback: () => this.redoInkEdit(),
    });

    this.registerEvent(
      this.app.workspace.on("active-leaf-change", () => this.onActiveLeafChanged()),
    );
    this.registerEvent(
      this.app.workspace.on("file-open", () => this.onActiveLeafChanged()),
    );
    this.registerEvent(
      this.app.workspace.on("layout-change", () => this.decoratePdfViews()),
    );
    this.registerEvent(
      this.app.vault.on("create", (file) => this.scheduleAutoUpload(file)),
    );
    this.registerEvent(
      this.app.vault.on("modify", (file) => this.scheduleAutoUpload(file)),
    );
    this.registerEvent(
      this.app.vault.on("rename", (file, oldPath) => this.onVaultRename(file, oldPath)),
    );
    this.registerEvent(
      this.app.vault.on("delete", (file) => this.onVaultDelete(file)),
    );
    this.app.workspace.onLayoutReady(() => {
      this.restartTimer();
      this.onActiveLeafChanged();
      this.decoratePdfViews();
    });
  }

  onunload() {
    if (this.timer !== null) {
      window.clearInterval(this.timer);
      this.timer = null;
    }
    this.deactivateInkMode();
    for (const element of this.remoteButtons.values()) {
      try {
        element.remove();
      } catch (_) {
        // The view may already be gone.
      }
    }
    this.remoteButtons.clear();
    for (const element of this.inkButtons.values()) {
      try {
        element.remove();
      } catch (_) {
        // The view may already be gone.
      }
    }
    this.inkButtons.clear();
    if (this.inkStyleEl) {
      this.inkStyleEl.remove();
      this.inkStyleEl = null;
    }
  }

  vaultName() {
    try {
      if (this.app.vault && typeof this.app.vault.getName === "function") {
        return this.app.vault.getName();
      }
    } catch (_) {}
    return "Vault";
  }

  vaultRoot() {
    try {
      const adapter = this.app.vault && this.app.vault.adapter;
      if (adapter && typeof adapter.getBasePath === "function") {
        return adapter.getBasePath() || null;
      }
    } catch (_) {}
    return null;
  }

  vaultHeaders(extra = {}) {
    const headers = { Authorization: `Bearer ${this.settings.token}` };
    if (this.settings.vaultId) {
      headers["X-InkLayer-Vault"] = this.settings.vaultId;
    }
    return { ...headers, ...extra };
  }

  async ensureVaultIdentity() {
    if (!this.settings.vaultId) {
      this.settings.vaultId = createVaultId();
      await this.saveData(this.settings);
    }
    this.vaultRegistered = await this.registerVault();
    return this.vaultRegistered;
  }

  async registerVault() {
    const base = trimUrl(this.settings.serverUrl);
    try {
      const response = await withTimeout(
        requestUrl({
          url: `${base}/api/v1/vaults`,
          method: "POST",
          headers: {
            Authorization: `Bearer ${this.settings.token}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            vault_id: this.settings.vaultId,
            name: this.vaultName(),
            root: this.vaultRoot(),
          }),
          throw: false,
        }),
        6000,
        "注册 vault",
      );
      if (response.status === 404) {
        // Older server without the vault registry: keep the legacy global
        // binding, and stop retrying registration.
        console.warn("Vessel PDF server has no vault API; using legacy binding");
        return true;
      }
      if (response.status !== 200) {
        console.warn(
          "Vessel PDF vault registration failed",
          response.status,
          response.json,
        );
        this.vaultRetryAt = Date.now() + 15000;
        return false;
      }
      this.vaultRetryAt = 0;
      return true;
    } catch (error) {
      console.warn("Vessel PDF vault registration failed", error);
      this.vaultRetryAt = Date.now() + 15000;
      return false;
    }
  }

  async loadSettings() {
    this.settings = Object.assign({}, DEFAULTS, await this.loadData());
  }

  async saveSettings() {
    await this.saveData(this.settings);
    this.vaultRegistered = false;
    this.vaultRetryAt = 0;
    void this.ensureVaultIdentity();
    this.restartTimer();
    this.target = null;
    this.tick(true);
  }

  restartTimer() {
    if (this.timer !== null) {
      window.clearInterval(this.timer);
      this.timer = null;
    }
    const seconds = Math.max(1, Math.min(30, Number(this.settings.pollSeconds) || 2));
    this.timer = window.setInterval(() => this.tick(false), seconds * 1000);
    this.registerInterval(this.timer);
  }

  onActiveLeafChanged() {
    this.target = null;
    const pdf = this.activePdf();
    if (pdf) this.decorateView(pdf.view);
    // Delay until Obsidian has finished switching the leaf.
    window.setTimeout(() => this.tick(false), 150);
  }

  activePdf() {
    const leaf = this.app.workspace.activeLeaf;
    const view = leaf && leaf.view;
    const file = view && view.file;
    if (!(file instanceof TFile) || file.extension.toLowerCase() !== "pdf") {
      return null;
    }
    return { leaf, view, file };
  }

  bindingFor(file) {
    return this.settings.bindings[file.path] || null;
  }

  isPdf(file) {
    return (
      file instanceof TFile &&
      String(file.extension || "").toLowerCase() === "pdf"
    );
  }

  async hashBytes(buffer) {
    try {
      const digest = await window.crypto.subtle.digest("SHA-256", buffer);
      return Array.from(new Uint8Array(digest))
        .map((byte) => byte.toString(16).padStart(2, "0"))
        .join("");
    } catch (_) {
      // Older embedders may not expose subtle crypto; this hash is only used
      // for local echo detection, never for server identity.
      const view = new Uint8Array(buffer);
      let hash = 2166136261 >>> 0;
      const step = Math.max(1, Math.floor(view.length / 4096));
      for (let index = 0; index < view.length; index += step) {
        hash ^= view[index];
        hash = Math.imul(hash, 16777619);
      }
      return `${view.length}-${(hash >>> 0).toString(16)}`;
    }
  }

  guardWrite(path) {
    const stamp = Date.now();
    this.writeGuards.set(path, stamp);
    window.setTimeout(() => {
      if (this.writeGuards.get(path) === stamp) this.writeGuards.delete(path);
    }, 10000);
  }

  isGuarded(path) {
    const stamp = this.writeGuards.get(path);
    return Boolean(stamp && Date.now() - stamp < 10000);
  }

  scheduleAutoUpload(file) {
    if (!this.settings.autoSync || !this.isPdf(file)) return;
    if (this.isGuarded(file.path)) return;
    const existing = this.uploadTimers.get(file.path);
    if (existing) window.clearTimeout(existing);
    const timer = window.setTimeout(() => {
      this.uploadTimers.delete(file.path);
      this.autoUploadNow(file).catch((error) => {
        console.warn("Vessel PDF auto upload failed", error);
      });
    }, 900);
    this.uploadTimers.set(file.path, timer);
  }

  notifyConflict(file, message) {
    if (this.conflictNotices.has(file.path)) return;
    this.conflictNotices.add(file.path);
    new Notice(
      message ||
        `Vessel PDF：${file.name} 多端修改冲突，已按修改时间用较新版本覆盖。`,
      8000,
    );
  }

  /// Single-user conflict policy: when both the local managed copy and the
  /// server revision changed, the newer modification time wins. Returns
  /// `push` (local overwrites server), `pull` (server overwrites local), or
  /// `none` when nothing changed.
  resolveWriteLww({
    localChanged,
    serverChanged,
    localMtime,
    serverUpdatedAt,
    graceMs = CONFLICT_LWW_GRACE_MS,
  }) {
    if (!localChanged) return serverChanged ? "pull" : "none";
    if (!serverChanged) return "push";
    if (
      !Number.isFinite(localMtime) ||
      !Number.isFinite(serverUpdatedAt) ||
      serverUpdatedAt <= 0
    ) {
      // Without a comparable timestamp, protect the server-baked ink.
      return "pull";
    }
    return localMtime + graceMs >= serverUpdatedAt ? "push" : "pull";
  }

  async localFileMtime(file) {
    try {
      const stat = await this.app.vault.adapter.stat(file.path);
      if (stat && Number.isFinite(stat.mtime)) return Number(stat.mtime);
    } catch (_) {}
    try {
      if (file && file.stat && Number.isFinite(file.stat.mtime)) {
        return Number(file.stat.mtime);
      }
    } catch (_) {}
    return undefined;
  }

  async localFileChanged(file, binding) {
    if (!binding || !binding.localHash) return false;
    const mtime = await this.localFileMtime(file);
    const syncedMtime = Number(binding.localMtime);
    if (Number.isFinite(mtime) && Number.isFinite(syncedMtime) && mtime <= syncedMtime + 1000) {
      return false;
    }
    let hash;
    try {
      const size = await this.fileSize(file);
      hash =
        size > 8 * 1024 * 1024 && this.canUseNodeFs()
          ? await this.streamFileHash(file)
          : await this.hashBytes(
              await this.app.vault.adapter.readBinary(file.path),
            );
    } catch (_) {
      return false;
    }
    if (hash === binding.localHash) {
      if (Number.isFinite(mtime)) binding.localMtime = mtime;
      return false;
    }
    return true;
  }

  async readDocState(docId) {
    const base = trimUrl(this.settings.serverUrl);
    const response = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/docs/${encodeURIComponent(docId)}`,
        method: "GET",
        headers: this.vaultHeaders(),
        throw: false,
      }),
      6000,
      "读取文档状态",
    );
    if (response.status !== 200) {
      throw new Error(`读取 Vessel PDF 文档失败 (${response.status})`);
    }
    const json = response.json || {};
    return {
      docId: json.doc_id || docId,
      inkRev: Number(json.ink_rev) || 0,
      updatedAt: Number(json.last_seen_at) || 0,
    };
  }

  async pushManagedFile(file, binding, localMtime) {
    try {
      await this.uploadFileFromVault(file, {
        silent: true,
        replace: true,
        modifiedMs: localMtime,
      });
    } catch (error) {
      if (error && error.superseded) {
        await this.downloadManagedPdf(file, binding.docId, undefined, {
          notice: false,
        });
        this.notifyConflict(
          file,
          `Vessel PDF：${file.name} 的本地版本较旧，已按时间顺序用服务端版本覆盖。`,
        );
        return;
      }
      throw error;
    }
  }

  async reconcileManagedFile(file, binding) {
    if (!this.settings.autoSync || this.isGuarded(file.path)) return;
    const localMtime = await this.localFileMtime(file);
    const localChanged = await this.localFileChanged(file, binding);
    if (!localChanged) return;
    const state = await this.readDocState(binding.docId);
    const serverChanged = Number(state.inkRev) !== Number(binding.inkRev);
    const action = this.resolveWriteLww({
      localChanged: true,
      serverChanged,
      localMtime,
      serverUpdatedAt: state.updatedAt,
    });
    if (action === "push") {
      await this.pushManagedFile(file, binding, localMtime);
      return;
    }
    await this.downloadManagedPdf(file, binding.docId, state.inkRev, {
      notice: false,
    });
    this.notifyConflict(
      file,
      `Vessel PDF：${file.name} 两端都有修改，已按时间顺序保留较新的服务端版本。`,
    );
  }

  async autoUploadNow(file) {
    const binding = this.bindingFor(file);
    if (binding) {
      // Shared-path docs are written by the server directly; local modify
      // events are its bakes. Managed copies are a real two-way replication
      // and resolve concurrent edits by modification time.
      if (!binding.managed) return;
      await this.reconcileManagedFile(file, binding);
      return;
    }
    await this.uploadFileFromVault(file, { silent: true });
  }

  canUseNodeFs() {
    try {
      return Boolean(Platform && Platform.isDesktopApp) && typeof require === "function";
    } catch (_) {
      return false;
    }
  }

  async fileSize(file) {
    if (file && file.stat && Number.isFinite(file.stat.size)) return file.stat.size;
    try {
      const stat = await this.app.vault.adapter.stat(file.path);
      if (stat && Number.isFinite(stat.size)) return stat.size;
    } catch (_) {}
    return 0;
  }

  async streamFileHash(file) {
    if (!this.canUseNodeFs()) {
      const bytes = await this.app.vault.adapter.readBinary(file.path);
      return this.hashBytes(bytes);
    }
    try {
      const fs = require("fs");
      const crypto = require("crypto");
      const absolute = this.app.vault.adapter.getFullPath
        ? this.app.vault.adapter.getFullPath(file.path)
        : file.path;
      const handle = await fs.promises.open(absolute, "r");
      const hasher = crypto.createHash("sha256");
      const buffer = Buffer.alloc(4 * 1024 * 1024);
      let position = 0;
      try {
        while (true) {
          const { bytesRead } = await handle.read(buffer, 0, buffer.length, position);
          if (!bytesRead) break;
          hasher.update(buffer.subarray(0, bytesRead));
          position += bytesRead;
        }
      } finally {
        await handle.close();
      }
      return hasher.digest("hex");
    } catch (_) {
      const bytes = await this.app.vault.adapter.readBinary(file.path);
      return this.hashBytes(bytes);
    }
  }

  async uploadLargeFile(file, total, options = {}) {
    const base = trimUrl(this.settings.serverUrl);
    const headers = this.vaultHeaders();
    const initResponse = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/uploads`,
        method: "POST",
        headers: { ...headers, "Content-Type": "application/json" },
        body: JSON.stringify({
          name: file.path,
          total_bytes: total,
          replace: Boolean(options.replace),
          modified_ms: Number.isFinite(options.modifiedMs)
            ? Math.floor(options.modifiedMs)
            : undefined,
        }),
        throw: false,
      }),
      30000,
      "初始化分块上传",
    );
    if (initResponse.status !== 200) {
      const detail = initResponse.json && initResponse.json.error && initResponse.json.error.message;
      throw new Error(detail || `HTTP ${initResponse.status}`);
    }
    const uploadId = initResponse.json.upload_id;
    const chunkSize = Math.max(65536, Number(initResponse.json.chunk_size) || 4 * 1024 * 1024);
    let received = Number(initResponse.json.received) || 0;
    const fs = require("fs");
    const absolute = this.app.vault.adapter.getFullPath
      ? this.app.vault.adapter.getFullPath(file.path)
      : file.path;
    const handle = await fs.promises.open(absolute, "r");
    const refreshStatus = async () => {
      const result = await requestUrl({
        url: `${base}/api/v1/uploads/${encodeURIComponent(uploadId)}`,
        method: "GET",
        headers,
        throw: false,
      });
      if (result.status === 200) received = Number(result.json.received) || received;
    };
    try {
      while (received < total) {
        const length = Math.min(chunkSize, total - received);
        const buffer = Buffer.alloc(length);
        const { bytesRead } = await handle.read(buffer, 0, length, received);
        if (!bytesRead) throw new Error("本地文件提前结束");
        const body = buffer.buffer.slice(
          buffer.byteOffset,
          buffer.byteOffset + bytesRead,
        );
        let advanced = false;
        let lastError = null;
        for (let attempt = 0; attempt < 3; attempt++) {
          try {
            const response = await withTimeout(
              requestUrl({
                url: `${base}/api/v1/uploads/${encodeURIComponent(uploadId)}/chunk?offset=${received}`,
                method: "PUT",
                headers: { ...headers, "Content-Type": "application/octet-stream" },
                body,
                throw: false,
              }),
              180000,
              "上传分块",
            );
            if (response.status === 200) {
              received = Number(response.json.received) || received + bytesRead;
              advanced = true;
              break;
            }
            if (response.status === 409) {
              await refreshStatus();
              advanced = true;
              break;
            }
            lastError = new Error(`HTTP ${response.status}`);
          } catch (error) {
            lastError = error;
            await refreshStatus();
          }
        }
        if (!advanced) throw lastError || new Error("分块上传失败");
      }
    } finally {
      await handle.close().catch(() => {});
    }
    const complete = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/uploads/${encodeURIComponent(uploadId)}/complete`,
        method: "POST",
        headers,
        throw: false,
      }),
      300000,
      "完成上传",
    );
    if (complete.status !== 200) {
      const detail = complete.json && complete.json.error && complete.json.error.message;
      throw new Error(detail || `HTTP ${complete.status}`);
    }
    return complete.json || {};
  }

  async rememberUploaded(file, doc, hash, options = {}) {
    if (!doc.doc_id) throw new Error("服务端未返回 doc_id");
    if (doc.superseded) {
      // The server kept its newer revision. Drop the stale local hash so the
      // caller pulls the server copy instead of treating this as synced.
      const previous = this.settings.bindings[file.path] || {};
      delete previous.localHash;
      delete previous.localMtime;
      this.settings.bindings[file.path] = {
        ...previous,
        docId: doc.doc_id,
        // Force the next tick to pull the winning server revision.
        inkRev: -1,
        managed: true,
        vaultId: this.settings.vaultId,
        updatedAt: Date.now(),
      };
      await this.saveData(this.settings);
      const error = new Error("服务端版本较新，已按时间顺序保留服务端版本");
      error.superseded = true;
      throw error;
    }
    this.settings.bindings[file.path] = {
      docId: doc.doc_id,
      inkRev: Number(doc.ink_rev) || 0,
      localHash: hash,
      localMtime: Number.isFinite(options.localMtime)
        ? options.localMtime
        : await this.localFileMtime(file),
      managed: true,
      vaultId: this.settings.vaultId,
      updatedAt: Date.now(),
    };
    this.conflictNotices.delete(file.path);
    await this.saveData(this.settings);
    if (!options.silent) {
      new Notice(`Vessel PDF：已绑定托管副本 ${doc.doc_id.slice(0, 12)}…`);
    }
    return this.settings.bindings[file.path];
  }

  async uploadSingle(file, bytes, options = {}) {
    const base = trimUrl(this.settings.serverUrl);
    const query = [`name=${encodeURIComponent(file.path)}`];
    if (options.replace) query.push("replace=1");
    if (Number.isFinite(options.modifiedMs)) {
      query.push(`modified_ms=${Math.floor(options.modifiedMs)}`);
    }
    const response = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/docs/import?${query.join("&")}`,
        method: "POST",
        headers: this.vaultHeaders({ "Content-Type": "application/pdf" }),
        body: bytes,
        throw: false,
      }),
      120000,
      "上传 PDF",
    );
    if (response.status !== 200) {
      const detail = response.json && response.json.error && response.json.error.message;
      throw new Error(detail || `HTTP ${response.status}`);
    }
    return response.json || {};
  }

  async uploadChunked(file, bytes, options = {}) {
    const base = trimUrl(this.settings.serverUrl);
    const headers = this.vaultHeaders();
    const init = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/uploads`,
        method: "POST",
        headers: { ...headers, "Content-Type": "application/json" },
        body: JSON.stringify({
          name: file.path,
          total_bytes: bytes.byteLength,
          replace: Boolean(options.replace),
          modified_ms: Number.isFinite(options.modifiedMs)
            ? Math.floor(options.modifiedMs)
            : undefined,
        }),
        throw: false,
      }),
      30000,
      "初始化分块上传",
    );
    if (init.status !== 200) {
      const detail = init.json && init.json.error && init.json.error.error && init.json.error.error.message;
      const message = init.json && init.json.error && init.json.error.message;
      throw new Error(detail || message || `HTTP ${init.status}`);
    }
    const uploadId = init.json.upload_id;
    const chunkSize = Math.max(65536, Number(init.json.chunk_size) || 4 * 1024 * 1024);
    const total = bytes.byteLength;
    let received = Number(init.json.received) || 0;
    const status = async () => {
      const result = await requestUrl({
        url: `${base}/api/v1/uploads/${encodeURIComponent(uploadId)}`,
        method: "GET",
        headers,
        throw: false,
      });
      if (result.status === 200) {
        received = Number(result.json.received) || received;
      }
    };
    while (received < total) {
      const end = Math.min(total, received + chunkSize);
      const slice = bytes.slice(received, end);
      let advanced = false;
      let lastError = null;
      for (let attempt = 0; attempt < 3; attempt++) {
        try {
          const response = await withTimeout(
            requestUrl({
              url: `${base}/api/v1/uploads/${encodeURIComponent(uploadId)}/chunk?offset=${received}`,
              method: "PUT",
              headers: { ...headers, "Content-Type": "application/octet-stream" },
              body: slice,
              throw: false,
            }),
            120000,
            "上传分块",
          );
          if (response.status === 200) {
            received = Number(response.json.received) || end;
            advanced = true;
            break;
          }
          if (response.status === 409) {
            await status();
            advanced = true;
            break;
          }
          lastError = new Error(`HTTP ${response.status}`);
        } catch (error) {
          lastError = error;
          await status();
        }
      }
      if (!advanced) {
        throw lastError || new Error("分块上传失败");
      }
    }
    const complete = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/uploads/${encodeURIComponent(uploadId)}/complete`,
        method: "POST",
        headers,
        throw: false,
      }),
      300000,
      "完成上传",
    );
    if (complete.status !== 200) {
      const detail = complete.json && complete.json.error && complete.json.error.message;
      throw new Error(detail || `HTTP ${complete.status}`);
    }
    return complete.json || {};
  }

  async uploadFileFromVault(file, options = {}) {
    const size = await this.fileSize(file);
    const localMtime = Number.isFinite(options.localMtime)
      ? options.localMtime
      : await this.localFileMtime(file);
    const uploadOptions = { ...options, localMtime };
    if (size > 8 * 1024 * 1024 && this.canUseNodeFs()) {
      try {
        const doc = await this.uploadLargeFile(file, size, uploadOptions);
        const hash = await this.streamFileHash(file);
        return this.rememberUploaded(file, doc, hash, uploadOptions);
      } catch (error) {
        if (error && error.nodeFallback) {
          // fall through to the ArrayBuffer path below
        } else {
          throw error;
        }
      }
    }
    const bytes = await this.app.vault.adapter.readBinary(file.path);
    const hash = await this.hashBytes(bytes);
    return this.uploadBytes(file, bytes, hash, uploadOptions);
  }

  async uploadBytes(file, bytes, hash, options = {}) {
    const doc =
      bytes.byteLength > 8 * 1024 * 1024
        ? await this.uploadChunked(file, bytes, options)
        : await this.uploadSingle(file, bytes, options);
    return this.rememberUploaded(file, doc, hash, options);
  }

  async downloadManagedPdf(file, docId, inkRev, options = {}) {
    const base = trimUrl(this.settings.serverUrl);
    const response = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/docs/${encodeURIComponent(docId)}/download`,
        method: "GET",
        headers: this.vaultHeaders(),
        throw: false,
      }),
      120000,
      "下载 PDF",
    );
    if (response.status !== 200) {
      const detail = response.json && response.json.error && response.json.error.message;
      throw new Error(detail || `HTTP ${response.status}`);
    }
    const data = response.arrayBuffer;
    if (!data || data.byteLength === 0) throw new Error("下载内容为空");
    const localHash = await this.hashBytes(data);
    const headerRev = Number(response.headers && response.headers["x-ink-rev"]);
    const effectiveRev = Number.isFinite(inkRev)
      ? inkRev
      : Number.isFinite(headerRev)
        ? headerRev
        : 0;
    this.guardWrite(file.path);
    this.settings.bindings[file.path] = {
      docId,
      inkRev: effectiveRev,
      localHash,
      managed: true,
      vaultId: this.settings.vaultId,
      updatedAt: Date.now(),
    };
    await this.saveData(this.settings);
    const adapter = this.app.vault.adapter;
    const tempPath = `${file.path}.vessel-tmp`;
    await adapter.writeBinary(tempPath, data);
    if (typeof adapter.rename === "function") {
      try {
        await adapter.rename(tempPath, file.path);
      } catch (_) {
        // Windows refuses to rename over an existing file; fall back to a
        // guarded direct write so the managed copy still updates.
        await adapter.writeBinary(file.path, data);
        await adapter.remove(tempPath).catch(() => {});
      }
    } else {
      await adapter.writeBinary(file.path, data);
      await adapter.remove(tempPath).catch(() => {});
    }
    const syncedMtime = await this.localFileMtime(file);
    if (Number.isFinite(syncedMtime)) {
      const binding = this.settings.bindings[file.path];
      if (binding) {
        binding.localMtime = syncedMtime;
        await this.saveData(this.settings);
      }
    }
    this.conflictNotices.delete(file.path);
    await this.pullOfflineState(file, docId, { inkRev: effectiveRev }).catch((error) => {
      console.warn("Vessel PDF offline state pull failed", error);
    });
    const leaf = options.leaf || null;
    const view = options.view || null;
    if (leaf && view) {
      this.target = {
        leaf,
        view,
        file,
        docId,
        lastRev: this.settings.bindings[file.path].inkRev,
      };
      await this.refreshPdf(this.target);
    }
    if (options.notice !== false) {
      new Notice("Vessel PDF：本地 PDF 已替换为服务端烘焙版本");
    }
  }

  sidecarPath(file) {
    return `${file.path}.vessel.json`;
  }

  async handleVesselUri(params = {}) {
    const action = String(params.action || "").trim().toLowerCase();
    const target = String(params.target || "").trim().toLowerCase();
    const path = String(params.path || params.file || "").trim();
    let file = null;
    if (path) {
      const base = String(
        this.app.vault.adapter.getBasePath?.() ||
          this.app.vault.adapter.basePath ||
          "",
      )
        .split(String.fromCharCode(92)).join("/")
        .replace(/\/+$/, "");
      let relative = path.split(String.fromCharCode(92)).join("/");
      if (/^[A-Za-z]:\//.test(relative) || relative.startsWith("//")) {
        if (
          base &&
          relative.toLowerCase().startsWith(base.toLowerCase() + "/")
        ) {
          relative = relative.slice(base.length + 1);
        } else {
          new Notice("Vessel PDF：绝对路径不在当前 vault 内", 8000);
          return;
        }
      }
      const abstract = this.app.vault.getAbstractFileByPath(
        relative.replace(/^\/+/, ""),
      );
      if (abstract instanceof TFile) file = abstract;
    }
    if (!file) {
      const pdf = this.activePdf();
      if (pdf) file = pdf.file;
    }
    if (!file || !this.isPdf(file)) {
      new Notice("Vessel PDF：URI 未指定 vault 内可用的 PDF", 8000);
      return;
    }
    try {
      await this.app.workspace.getLeaf(false).openFile(file);
      await sleep(300);
      if (action === "refresh" || action === "download") {
        const binding = this.bindingFor(file);
        const docId = await this.resolveDocId(file);
        await this.downloadManagedPdf(file, docId, binding ? binding.inkRev : undefined, {
          notice: true,
        });
        return;
      }
      const page = Number(params.page);
      if (action === "send" || target) {
        const docId = await this.resolveDocId(file);
        const current = await this.resolvePage(this.activePdf()?.view);
        const resolvedPage =
          Number.isInteger(page) && page > 0 ? page : current || 1;
        const result = await this.postControlOpen(
          docId,
          resolvedPage,
          target || "pc",
        );
        const delivered = Number(result.delivered) || 0;
        new Notice(
          delivered > 0
            ? `Vessel PDF：已唤出 ${target || "pc"} 编辑 · 第 ${resolvedPage} 页`
            : `Vessel PDF：${target || "pc"} 不在线，请求已排队`,
          6000,
        );
        return;
      }
      this.target = null;
      this.tick(true);
    } catch (error) {
      new Notice(`Vessel PDF URI 处理失败：${describeError(error)}`, 8000);
    }
  }

  async pullOfflineStateForActive() {
    const pdf = this.activePdf();
    if (!pdf) {
      new Notice("Vessel PDF：请先打开一个 PDF");
      return;
    }
    try {
      const docId = await this.resolveDocId(pdf.file);
      const payload = await this.pullOfflineState(pdf.file, docId, { force: true });
      new Notice(
        `Vessel PDF：已保存离线笔迹包（ink_rev ${payload.inkRev}，${payload.strokeCount} 笔）`,
        8000,
      );
    } catch (error) {
      new Notice(`Vessel PDF 保存离线状态失败：${describeError(error)}`, 8000);
    }
  }

  async pullOfflineState(file, docId, options = {}) {
    const binding = this.settings.bindings[file.path];
    if (
      !options.force &&
      binding &&
      binding.offlineInkRev !== undefined &&
      Number(binding.offlineInkRev) === Number(options.inkRev)
    ) {
      return { inkRev: Number(options.inkRev), strokeCount: 0 };
    }
    const base = trimUrl(this.settings.serverUrl);
    const stateResponse = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/docs/${encodeURIComponent(docId)}/state`,
        method: "GET",
        headers: this.vaultHeaders(),
        throw: false,
      }),
      20000,
      "拉取笔迹状态",
    );
    if (stateResponse.status !== 200) {
      const detail =
        stateResponse.json &&
        stateResponse.json.error &&
        stateResponse.json.error.message;
      throw new Error(detail || `HTTP ${stateResponse.status}`);
    }
    const state = stateResponse.json || {};
    const strokesResponse = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/docs/${encodeURIComponent(docId)}/strokes?points=1`,
        method: "GET",
        headers: this.vaultHeaders(),
        throw: false,
      }),
      30000,
      "拉取笔迹点",
    ).catch(() => null);
    const strokes =
      strokesResponse && strokesResponse.status === 200
        ? strokesResponse.json
        : null;
    const payload = {
      version: 1,
      vaultId: this.settings.vaultId,
      docId,
      inkRev: Number(state.ink_rev) || 0,
      stateVector: state.state_vector || "",
      crdt: state.state || "",
      strokes,
      savedAt: Date.now(),
    };
    await this.app.vault.adapter.write(
      this.sidecarPath(file),
      JSON.stringify(payload),
    );
    if (binding) {
      binding.offlineInkRev = payload.inkRev;
      binding.offlinePath = this.sidecarPath(file);
      await this.saveData(this.settings);
    }
    return {
      inkRev: payload.inkRev,
      strokeCount: strokes && strokes.strokes ? strokes.strokes.length : 0,
    };
  }

  async restoreOfflineState() {
    const pdf = this.activePdf();
    if (!pdf) {
      new Notice("Vessel PDF：请先打开一个 PDF");
      return;
    }
    const file = pdf.file;
    try {
      const adapter = this.app.vault.adapter;
      const path = this.sidecarPath(file);
      if (!(await adapter.exists(path))) {
        new Notice("Vessel PDF：当前 PDF 没有 .vessel.json 离线笔迹包", 8000);
        return;
      }
      const payload = JSON.parse(await adapter.read(path));
      if (!payload || !payload.crdt) {
        throw new Error("离线包缺少 CRDT 状态");
      }
      const docId = await this.resolveDocId(file);
      if (payload.docId && payload.docId !== docId) {
        throw new Error("离线包属于另一个 doc_id，已拒绝合并");
      }
      const base = trimUrl(this.settings.serverUrl);
      const response = await withTimeout(
        requestUrl({
          url: `${base}/api/v1/docs/${encodeURIComponent(docId)}/state`,
          method: "POST",
          headers: this.vaultHeaders({ "Content-Type": "application/json" }),
          body: JSON.stringify({ update: payload.crdt }),
          throw: false,
        }),
        30000,
        "恢复笔迹状态",
      );
      if (response.status !== 200) {
        const detail =
          response.json &&
          response.json.error &&
          response.json.error.message;
        throw new Error(detail || `HTTP ${response.status}`);
      }
      await requestUrl({
        url: `${base}/api/v1/docs/${encodeURIComponent(docId)}/flush?wait=1`,
        method: "POST",
        headers: this.vaultHeaders(),
        throw: false,
      }).catch(() => null);
      new Notice("Vessel PDF：已合并离线笔迹包并排队烘焙");
      this.target = null;
      this.tick(true);
    } catch (error) {
      new Notice(`Vessel PDF 恢复离线状态失败：${describeError(error)}`, 8000);
    }
  }

  async scanVaultPdfs() {
    const files = this.app.vault.getFiles().filter((file) => this.isPdf(file));
    let uploaded = 0;
    let skipped = 0;
    for (const file of files) {
      if (this.bindingFor(file)) {
        skipped += 1;
        continue;
      }
      try {
        await this.uploadFileFromVault(file, { silent: true });
        uploaded += 1;
      } catch (error) {
        console.warn("Vessel PDF scan upload failed", file.path, error);
      }
    }
    new Notice(
      `Vessel PDF：扫描完成，上传 ${uploaded} 个，已绑定跳过 ${skipped} 个`,
      8000,
    );
  }

  onVaultRename(file, oldPath) {
    if (!this.settings.bindings[oldPath]) return;
    this.settings.bindings[file.path] = this.settings.bindings[oldPath];
    delete this.settings.bindings[oldPath];
    this.saveData(this.settings).catch(() => {});
  }

  onVaultDelete(file) {
    if (!this.settings.bindings[file.path]) return;
    delete this.settings.bindings[file.path];
    this.saveData(this.settings).catch(() => {});
  }

  async uploadCurrentPdf() {
    const pdf = this.activePdf();
    if (!pdf) {
      new Notice("Vessel PDF：请先打开一个 PDF");
      return;
    }
    const file = pdf.file;
    if (this.bindingFor(file)) {
      new Notice(
        "Vessel PDF：该 PDF 已绑定；请使用“下载烘焙后的 PDF”同步服务端版本，避免覆盖托管副本。",
        8000,
      );
      return;
    }
    try {
      new Notice("Vessel PDF：正在上传 PDF…");
      await this.uploadFileFromVault(file);
      this.target = null;
    } catch (error) {
      new Notice(`Vessel PDF 上传失败：${describeError(error)}`, 8000);
    }
  }

  async downloadCurrentPdf() {
    const pdf = this.activePdf();
    if (!pdf) {
      new Notice("Vessel PDF：请先打开一个 PDF");
      return;
    }
    const file = pdf.file;
    try {
      const docId = await this.resolveDocId(file);
      new Notice("Vessel PDF：正在下载烘焙后的 PDF…");
      await this.downloadManagedPdf(file, docId, undefined, {
        leaf: pdf.leaf,
        view: pdf.view,
        notice: true,
      });
    } catch (error) {
      new Notice(`Vessel PDF 下载失败：${describeError(error)}`, 8000);
    }
  }

  absolutePath(file) {
    const adapter = this.app.vault.adapter;
    if (adapter && typeof adapter.getFullPath === "function") {
      return adapter.getFullPath(file.path);
    }
    return file.path;
  }

  decoratePdfViews() {
    for (const [view, element] of this.remoteButtons) {
      if (!element.isConnected) this.remoteButtons.delete(view);
    }
    for (const [view, element] of this.inkButtons) {
      if (!element.isConnected) this.inkButtons.delete(view);
    }
    for (const leaf of this.app.workspace.getLeavesOfType("pdf")) {
      if (leaf && leaf.view) this.decorateView(leaf.view);
    }
  }

  decorateView(view) {
    if (!view || this.remoteButtons.has(view)) return;
    const isPdf =
      (typeof view.getViewType === "function" && view.getViewType() === "pdf") ||
      (view.file instanceof TFile &&
        String(view.file.extension).toLowerCase() === "pdf");
    if (!isPdf) return;

    const title = "唤出在线设备编辑（移动 / PC）";
    let element = null;
    if (typeof view.addAction === "function") {
      try {
        element = view.addAction(REMOTE_ACTION_ICON, title, (event) => {
          return this.openRemoteMenu(view, event);
        });
      } catch (_) {
        element = null;
      }
    }
    if (!element && view.containerEl) {
      const host =
        view.containerEl.querySelector(".view-actions") ||
        view.containerEl.querySelector(".view-header");
      if (host) {
        element = document.createElement("div");
        element.className = "clickable-icon view-action";
        element.setAttribute("aria-label", title);
        element.setAttribute("title", title);
        setIcon(element, REMOTE_ACTION_ICON);
        element.addEventListener("click", (event) => this.openRemoteMenu(view, event));
        host.appendChild(element);
      }
    }
    if (element) this.remoteButtons.set(view, element);

    const inkTitle = "Vessel PDF 内嵌笔迹编辑（兼容 PDF++）";
    let inkElement = null;
    if (typeof view.addAction === "function") {
      try {
        inkElement = view.addAction("pencil", inkTitle, () => {
          this.toggleInkMode(view);
          return false;
        });
      } catch (_) {
        inkElement = null;
      }
    }
    if (!inkElement && view.containerEl) {
      const host =
        view.containerEl.querySelector(".view-actions") ||
        view.containerEl.querySelector(".view-header");
      if (host) {
        inkElement = document.createElement("div");
        inkElement.className = "clickable-icon view-action";
        inkElement.setAttribute("aria-label", inkTitle);
        inkElement.setAttribute("title", inkTitle);
        setIcon(inkElement, "pencil");
        inkElement.addEventListener("click", () => this.toggleInkMode(view));
        host.appendChild(inkElement);
      }
    }
    if (inkElement) this.inkButtons.set(view, inkElement);
  }

  /**
   * Single header button; the menu holds exactly two tiers: mobile / PC.
   * It is built synchronously so a slow or unindexed server can never turn a
   * click into "nothing happened".
   */
  openRemoteMenu(view, event) {
    if (!(view && view.file instanceof TFile)) {
      new Notice("Vessel PDF：当前视图没有可发送的 PDF");
      return;
    }
    const menu = new Menu();
    for (const tier of REMOTE_TIERS) {
      menu.addItem((item) =>
        item
          .setTitle(`发送到${tier.label}`)
          .setIcon(tier.icon)
          .onClick(() => this.openOnTier(tier, view)),
      );
    }
    if (event && typeof menu.showAtMouseEvent === "function") {
      menu.showAtMouseEvent(event);
    } else if (typeof menu.showAtPosition === "function") {
      menu.showAtPosition({ x: 120, y: 120 });
    }
  }

  async resolveDocId(file) {
    if (
      this.target &&
      this.target.file &&
      this.target.file.path === file.path &&
      this.target.docId
    ) {
      return this.target.docId;
    }
    const binding = this.settings.bindings[file.path];
    if (binding && binding.docId) return binding.docId;
    const path = this.absolutePath(file);
    const base = trimUrl(this.settings.serverUrl);
    const response = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/docs/by-path?path=${encodeURIComponent(path)}`,
        method: "GET",
        headers: this.vaultHeaders(),
        throw: false,
      }),
      5000,
      "读取 Vessel PDF 文档",
    );
    if (response.status !== 200) {
      const detail =
        response.json && response.json.error && response.json.error.message;
      const hint =
        response.status === 400 || response.status === 404
          ? "；确认该路径在服务端宿主机存在、是 PDF 且服务端进程可读"
          : "";
      throw new Error(
        `服务端无法打开此 PDF（${response.status}）：${path}` +
          `${detail ? `（${detail}）` : ""}${hint}`,
      );
    }
    return response.json.doc_id;
  }

  /**
   * Obsidian's PDF view exposes a thenable `viewer` whose `child.pdfViewer`
   * wraps the PDF.js viewer. The actual current page lives on
   * `child.pdfViewer.pdfViewer.currentPageNumber`; older/newer builds may
   * expose it one level up, so try both before the DOM fallback.
   */
  pageFromChild(child) {
    const component = child && child.pdfViewer;
    const pdf = component && (component.pdfViewer || component);
    const candidates = [
      pdf && pdf.currentPageNumber,
      component && component.currentPageNumber,
    ];
    for (const candidate of candidates) {
      const page = Number(candidate);
      if (Number.isInteger(page) && page >= 1) return page;
    }
    return null;
  }

  currentPage(view) {
    const viewer = view && view.viewer;
    if (viewer && viewer.child) {
      const page = this.pageFromChild(viewer.child);
      if (page !== null) return page;
    }
    const page = this.pageFromChild(viewer);
    if (page !== null) return page;

    const container = view && view.containerEl;
    const input =
      container && container.querySelector
        ? container.querySelector("#pageNumber, input.pdf-page-number")
        : null;
    const domPage = input ? Number(input.value) : NaN;
    if (Number.isInteger(domPage) && domPage >= 1) return domPage;
    return null;
  }

  async resolvePage(view) {
    const page = this.currentPage(view);
    if (page !== null) return page;
    const viewer = view && view.viewer;
    if (viewer && typeof viewer.then === "function") {
      const child = await withTimeout(
        new Promise((resolve) => viewer.then((value) => resolve(value))),
        1200,
        "等待 PDF 视图",
      ).catch(() => null);
      if (child) {
        const loadedPage = this.pageFromChild(child);
        if (loadedPage !== null) return loadedPage;
      }
    }
    return 1;
  }

  async openOnTier(tier, view) {
    const file = view && view.file;
    if (!(file instanceof TFile)) {
      new Notice("Vessel PDF：PDF 视图已关闭，无法发送");
      return;
    }
    let docId;
    let page;
    try {
      docId = await this.resolveDocId(file);
      page = await this.resolvePage(view);
    } catch (error) {
      new Notice(
        `Vessel PDF 唤出${tier.label}失败：${describeError(error)}`,
        8000,
      );
      return;
    }
    let delivered = 0;
    let queued = false;
    const errors = [];
    for (const target of tier.targets) {
      try {
        const result = await this.postControlOpen(docId, page, target);
        delivered += Number(result.delivered) || 0;
        queued = queued || Boolean(result.queued);
      } catch (error) {
        errors.push(error);
      }
    }
    if (errors.length >= tier.targets.length) {
      new Notice(
        `Vessel PDF 唤出${tier.label}失败：${describeError(errors[0])}`,
        8000,
      );
      return;
    }
    if (delivered > 0) {
      const extra = delivered > 1 ? ` · ${delivered} 台` : "";
      new Notice(`Vessel PDF 已唤出${tier.label}编辑 · 第 ${page} 页${extra}`);
    } else if (queued) {
      new Notice(
        `Vessel PDF：${tier.label}不在线，已排队 5 分钟；上线后自动打开第 ${page} 页`,
        6000,
      );
    } else {
      new Notice(`Vessel PDF：请求已提交，${tier.label}尚未确认`, 6000);
    }
  }

  async postControlOpen(docId, page, target) {
    const base = trimUrl(this.settings.serverUrl);
    const response = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/control/open`,
        method: "POST",
        headers: this.vaultHeaders({ "Content-Type": "application/json" }),
        body: JSON.stringify({
          doc_id: docId,
          page,
          target,
          source: "obsidian",
        }),
        throw: false,
      }),
      6000,
      "发送打开请求",
    );
    if (response.status !== 200) {
      const detail =
        response.json && response.json.error && response.json.error.message;
      throw new Error(
        `${response.status}${detail ? `：${detail}` : ""}`,
      );
    }
    return response.json || {};
  }

  async resolveTarget(pdf) {
    const base = trimUrl(this.settings.serverUrl);
    const binding = this.bindingFor(pdf.file);
    let docId = binding && binding.docId;
    if (!docId) {
      const absolute = this.absolutePath(pdf.file);
      const lookup = await requestUrl({
        url: `${base}/api/v1/docs/by-path?path=${encodeURIComponent(absolute)}`,
        method: "GET",
        headers: this.vaultHeaders(),
        throw: false,
      });
      if (lookup.status !== 200) {
        throw new Error(`Vessel PDF 未索引该 PDF (${lookup.status})`);
      }
      docId = lookup.json.doc_id;
    }
    const response = await requestUrl({
      url: `${base}/api/v1/docs/${encodeURIComponent(docId)}`,
      method: "GET",
      headers: this.vaultHeaders(),
      throw: false,
    });
    if (response.status !== 200) {
      throw new Error(`Vessel PDF 读取文档失败 (${response.status})`);
    }
    const doc = response.json;
    return {
      leaf: pdf.leaf,
      view: pdf.view,
      file: pdf.file,
      docId: doc.doc_id,
      lastRev: null,
    };
  }

  async tick(force) {
    if (this.busy) return;
    if (!this.vaultRegistered && Date.now() >= (this.vaultRetryAt || 0)) {
      await this.ensureVaultIdentity();
    }
    const pdf = this.activePdf();
    if (!pdf) {
      this.target = null;
      return;
    }
    this.busy = true;
    try {
      const binding = this.bindingFor(pdf.file);
      if (binding && binding.managed) {
        if (!this.settings.autoSync) return;
        const state = await this.readDocState(binding.docId);
        const revision = state.inkRev;
        this.offline = false;
        if (Number(binding.inkRev) !== revision || force) {
          const localChanged = await this.localFileChanged(pdf.file, binding);
          if (localChanged) {
            const localMtime = await this.localFileMtime(pdf.file);
            const action = this.resolveWriteLww({
              localChanged: true,
              serverChanged: true,
              localMtime,
              serverUpdatedAt: state.updatedAt,
            });
            if (action === "push") {
              await this.pushManagedFile(pdf.file, binding, localMtime);
              return;
            }
            this.notifyConflict(
              pdf.file,
              `Vessel PDF：${pdf.file.name} 两端都有修改，已按时间顺序保留较新的服务端版本。`,
            );
          }
          await this.downloadManagedPdf(pdf.file, binding.docId, revision, {
            leaf: pdf.leaf,
            view: pdf.view,
            notice: false,
          });
        } else if (binding.offlineInkRev === undefined) {
          await this.pullOfflineState(pdf.file, binding.docId, {
            inkRev: revision,
          }).catch((error) => {
            console.warn("Vessel PDF offline state pull failed", error);
          });
        }
        return;
      }
      if (!this.target || this.target.file.path !== pdf.file.path) {
        this.target = await this.resolveTarget(pdf);
        this.target.lastRev = await this.readRevision(this.target.docId);
        this.offline = false;
        await this.pullOfflineState(pdf.file, this.target.docId, {
          inkRev: this.target.lastRev,
        }).catch((error) => {
          console.warn("Vessel PDF offline state pull failed", error);
        });
        return;
      }
      this.target.leaf = pdf.leaf;
      this.target.view = pdf.view;
      this.target.file = pdf.file;

      const revision = await this.readRevision(this.target.docId);
      this.offline = false;
      if (this.target.lastRev === null) {
        this.target.lastRev = revision;
        return;
      }
      if (revision !== this.target.lastRev || force) {
        this.target.lastRev = revision;
        await this.refreshPdf(this.target);
        await this.pullOfflineState(pdf.file, this.target.docId, {
          inkRev: revision,
        }).catch((error) => {
          console.warn("Vessel PDF offline state pull failed", error);
        });
      }
    } catch (error) {
      if (!this.offline) {
        this.offline = true;
        new Notice(`Vessel PDF Sync: ${describeError(error)}`);
      }
    } finally {
      this.busy = false;
    }
  }

  async readRevision(docId) {
    const base = trimUrl(this.settings.serverUrl);
    const response = await requestUrl({
      url: `${base}/api/v1/docs/${encodeURIComponent(docId)}`,
      method: "GET",
      headers: this.vaultHeaders(),
      throw: false,
    });
    if (response.status !== 200) {
      throw new Error(`读取 Vessel PDF 文档失败 (${response.status})`);
    }
    const value = Number(response.json.ink_rev);
    if (!Number.isFinite(value)) {
      throw new Error("Vessel PDF 返回了无效的 ink_rev");
    }
    return value;
  }

  pdfPlusEnabled() {
    const plugins = (this.app && this.app.plugins && this.app.plugins.plugins) || {};
    return Boolean(plugins["pdf-plus"] || plugins["obsidian-pdf-plus"]);
  }

  installInkStyles() {
    if (this.inkStyleEl) return;
    const style = document.createElement("style");
    style.id = "vessel-ink-styles";
    style.textContent = `
.vessel-ink-canvas{position:absolute;z-index:9999;pointer-events:none;touch-action:none}
.vessel-ink-active .vessel-ink-canvas{pointer-events:auto}
.vessel-ink-active .pdfViewer{cursor:crosshair}
.vessel-ink-bar{position:absolute;right:20px;bottom:56px;top:auto;z-index:60;display:flex;align-items:center;justify-content:flex-end;flex-wrap:wrap;gap:4px 6px;max-width:min(680px,calc(100% - 24px));padding:6px 8px;border:1px solid var(--background-modifier-border);border-radius:10px;background:var(--background-primary);box-shadow:var(--shadow-s)}
.vessel-ink-bar.with-pdf-plus{bottom:96px}
.vessel-ink-bar button{display:inline-flex;flex:none;width:28px;height:28px;align-items:center;justify-content:center;border:0;border-radius:6px;background:transparent;color:var(--text-muted);cursor:pointer}
.vessel-ink-bar button:hover{background:var(--background-modifier-hover);color:var(--text-normal)}
.vessel-ink-bar button.is-active{background:var(--interactive-accent);color:var(--text-on-accent)}
.vessel-ink-sep{flex:none;width:1px;height:20px;margin:0 2px;background:var(--background-modifier-border)}
.vessel-ink-bar input[type=color]{flex:none;width:26px;height:26px;padding:0;border:0;background:transparent;cursor:pointer}
.vessel-ink-bar input[type=range]{flex:1 1 70px;min-width:56px;max-width:96px}
.vessel-ink-hint{flex:1 1 120px;min-width:88px;max-width:160px;text-align:right;font-size:11px;color:var(--text-muted);line-height:1.3}
@media (max-width:900px){.vessel-ink-bar{left:12px;right:12px;bottom:52px;max-width:none;justify-content:center}.vessel-ink-bar.with-pdf-plus{bottom:92px}.vessel-ink-hint{display:none}}
@media (pointer:coarse){.vessel-ink-bar button{width:34px;height:34px}.vessel-ink-bar input[type=color]{width:32px;height:32px}}
`;
    document.head.appendChild(style);
    this.inkStyleEl = style;
  }

  inkActive() { return Boolean(this.inkState && this.inkState.active); }

  async toggleInkMode(view) {
    if (!view || !(view.file instanceof TFile)) {
      new Notice("Vessel PDF：当前视图没有 PDF");
      return;
    }
    if (this.inkActive() && this.inkState.view === view) {
      this.deactivateInkMode();
      return;
    }
    this.deactivateInkMode();
    try {
      await this.activateInkMode(view);
    } catch (error) {
      this.deactivateInkMode();
      new Notice(`Vessel PDF 内嵌编辑启动失败：${describeError(error)}`, 8000);
    }
  }

  async activateInkMode(view) {
    const state = this.inkState;
    state.view = view;
    state.local = new Map();
    state.server = new Map();
    state.undo = [];
    state.overlays = new Map();
    state.manifest = null;
    state.pages = new Map();
    state.active = true;
    view.containerEl.classList.add("vessel-ink-active");
    this.ensureInkToolbar(view);
    this.syncInkPages(view);
    this.attachInkObservers(view);
    const docId = await this.resolveDocId(view.file);
    state.docId = docId;
    await this.loadInkManifest(docId);
    this.syncInkPages(view);
    await this.fetchInkStrokes(docId);
    this.updateInkToolbar();
    this.setInkStatus("直接在页面上书写 · 自动同步");
  }

  deactivateInkMode() {
    const state = this.inkState;
    if (!state) return;
    const view = state.view;
    state.active = false;
    state.view = null;
    state.docId = null;
    state.erasing = false;
    state.undo = [];
    state.redo = [];
    state.lasso = null;
    if (state.laserTimer) {
      window.clearInterval(state.laserTimer);
      state.laserTimer = null;
    }
    state.laser = new Map();
    if (state.observer) { try { state.observer.disconnect(); } catch (_) {} state.observer = null; }
    if (state.resizeObserver) { try { state.resizeObserver.disconnect(); } catch (_) {} state.resizeObserver = null; }
    if (state.toolbar) { try { state.toolbar.remove(); } catch (_) {} state.toolbar = null; }
    if (view && view.containerEl) {
      view.containerEl.classList.remove("vessel-ink-active");
      for (const overlay of state.overlays.values()) {
        overlay.drawing = null;
        if (overlay.pageObserver) {
          try { overlay.pageObserver.disconnect(); } catch (_) {}
        }
        overlay.canvas.remove();
      }
    }
    for (const element of this.inkButtons.values()) element.classList.remove("is-active");
    state.local = new Map();
    state.server = new Map();
    state.overlays = new Map();
  }

  syncInkPages(view) {
    const state = this.inkState;
    if (!state.active || state.view !== view || !view.containerEl) return;
    // PDF++ keeps PDF.js page elements, but embedded PDFs can live outside
    // `.pdfViewer`. Match the page number attribute instead of one wrapper.
    const pages = Array.from(view.containerEl.querySelectorAll(".page[data-page-number]"));
    const alive = new Set(pages);
    for (const [pageEl, overlay] of state.overlays) {
      if (!alive.has(pageEl) || !pageEl.isConnected) {
        if (overlay.pageObserver) {
          try { overlay.pageObserver.disconnect(); } catch (_) {}
        }
        overlay.canvas.remove();
        state.overlays.delete(pageEl);
      }
    }
    for (const pageEl of pages) {
      const pageNo = Number(pageEl.dataset.pageNumber) || 0;
      if (!pageNo) continue;
      let overlay = state.overlays.get(pageEl);
      if (!overlay) overlay = this.createPageOverlay(pageEl, pageNo);
      if (overlay) this.layoutPageOverlay(overlay);
    }
  }

  createPageOverlay(pageEl, pageNo) {
    const canvas = document.createElement("canvas");
    canvas.className = "vessel-ink-canvas";
    canvas.dataset.page = String(pageNo);
    if (getComputedStyle(pageEl).position === "static") pageEl.style.position = "relative";
    pageEl.appendChild(canvas);
    const overlay = { pageEl, pageNo, canvas, ctx: canvas.getContext("2d"), drawing: null };
    canvas.addEventListener("pointerdown", (event) => this.inkPointerDown(event, overlay));
    canvas.addEventListener("pointermove", (event) => this.inkPointerMove(event, overlay));
    canvas.addEventListener("pointerup", (event) => this.inkPointerUp(event, overlay));
    canvas.addEventListener("pointercancel", (event) => this.inkPointerUp(event, overlay));
    canvas.addEventListener("lostpointercapture", (event) => this.inkPointerUp(event, overlay));
    canvas.addEventListener("contextmenu", (event) => event.preventDefault());
    if (typeof ResizeObserver === "function") {
      overlay.pageObserver = new ResizeObserver(() => this.layoutPageOverlay(overlay));
      overlay.pageObserver.observe(pageEl);
      const wrapper = pageEl.querySelector(".canvasWrapper");
      if (wrapper) overlay.pageObserver.observe(wrapper);
    }
    this.inkState.overlays.set(pageEl, overlay);
    return overlay;
  }

  layoutPageOverlay(overlay) {
    const state = this.inkState;
    const { pageEl, canvas, ctx } = overlay;
    const target = pageEl.querySelector(".canvasWrapper") || pageEl;
    const pageRect = pageEl.getBoundingClientRect();
    const rect = target.getBoundingClientRect();
    if (rect.width < 1 || rect.height < 1) return;
    const dpr = window.devicePixelRatio || 1;
    canvas.style.left = `${rect.left - pageRect.left}px`;
    canvas.style.top = `${rect.top - pageRect.top}px`;
    canvas.style.width = `${rect.width}px`;
    canvas.style.height = `${rect.height}px`;
    canvas.style.pointerEvents = state.active ? "auto" : "none";
    const width = Math.max(1, Math.round(rect.width * dpr));
    const height = Math.max(1, Math.round(rect.height * dpr));
    if (canvas.width !== width || canvas.height !== height) {
      canvas.width = width;
      canvas.height = height;
    }
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    overlay.rect = rect;
    this.redrawPageOverlay(overlay);
  }

  attachInkObservers(view) {
    const state = this.inkState;
    if (state.observer) state.observer.disconnect();
    state.observer = new MutationObserver(() => {
      if (!state.active || state.view !== view) return;
      window.clearTimeout(state.layoutTimer);
      state.layoutTimer = window.setTimeout(() => {
        this.syncInkPages(view);
        this.updateInkToolbar();
      }, 80);
    });
    state.observer.observe(view.containerEl, { childList: true, subtree: true });
    if (typeof ResizeObserver === "function") {
      state.resizeObserver = new ResizeObserver(() => {
        if (!state.active || state.view !== view) return;
        for (const overlay of state.overlays.values()) this.layoutPageOverlay(overlay);
      });
      const target = view.containerEl.querySelector(".pdfViewer") || view.contentEl;
      if (target) state.resizeObserver.observe(target);
    }
  }

  async loadInkManifest(docId) {
    const state = this.inkState;
    if (state.manifest && state.manifest.doc_id === docId) return state.manifest;
    const base = trimUrl(this.settings.serverUrl);
    const response = await requestUrl({
      url: `${base}/api/v1/docs/${encodeURIComponent(docId)}/manifest`,
      method: "GET",
      headers: this.vaultHeaders(),
      throw: false,
    });
    if (response.status !== 200) throw new Error(`读取页面几何失败 (${response.status})`);
    state.manifest = response.json;
    state.pages = new Map();
    for (const page of state.manifest.pages || []) state.pages.set(Number(page.index), page);
    return state.manifest;
  }

  inkPageMeta(pageNo) {
    const page = this.inkState.pages.get(Number(pageNo));
    if (!page) return null;
    const width = Number(page.width) || 0;
    const height = Number(page.height) || 0;
    const rotation = ((Number(page.rotation) || 0) % 360 + 360) % 360;
    const displayWidth = Number(page.display_width) || (rotation === 90 || rotation === 270 ? height : width);
    const displayHeight = Number(page.display_height) || (rotation === 90 || rotation === 270 ? width : height);
    if (width <= 0 || height <= 0 || displayWidth <= 0 || displayHeight <= 0) return null;
    return { width, height, rotation, displayWidth, displayHeight };
  }

  inkDisplayToCanonical(meta, dx, dy) {
    const { width: w, height: h, rotation } = meta;
    if (rotation === 90) return [w - dy, dx];
    if (rotation === 180) return [w - dx, h - dy];
    if (rotation === 270) return [dy, h - dx];
    return [dx, dy];
  }

  inkCanonicalToDisplay(meta, x, y) {
    const { width: w, height: h, rotation } = meta;
    if (rotation === 90) return [y, w - x];
    if (rotation === 180) return [w - x, h - y];
    if (rotation === 270) return [h - y, x];
    return [x, y];
  }

  inkPointFromEvent(event, overlay) {
    const meta = this.inkPageMeta(overlay.pageNo);
    const rect = overlay.canvas.getBoundingClientRect();
    if (!meta || rect.width < 1 || rect.height < 1) return null;
    const dx = ((event.clientX - rect.left) / rect.width) * meta.displayWidth;
    const dy = (1 - (event.clientY - rect.top) / rect.height) * meta.displayHeight;
    const [x, y] = this.inkDisplayToCanonical(meta, dx, dy);
    if (!Number.isFinite(x) || !Number.isFinite(y)) return null;
    return {
      x: Math.max(0, Math.min(meta.width, x)),
      y: Math.max(0, Math.min(meta.height, y)),
      pressure: event.pressure > 0 && event.pressure < 1 ? event.pressure : 0.5,
      t: 0,
    };
  }

  inkPointToCanvas(point, overlay) {
    const meta = this.inkPageMeta(overlay.pageNo);
    const rect = overlay.canvas.getBoundingClientRect();
    if (!meta || rect.width < 1) return null;
    const [dx, dy] = this.inkCanonicalToDisplay(meta, point.x, point.y);
    return [(dx / meta.displayWidth) * rect.width, (1 - dy / meta.displayHeight) * rect.height];
  }

  inkToolCode() {
    if (this.inkState.tool === "highlighter") return 1;
    if (this.inkState.tool === "marker") return 2;
    return 0;
  }

  inkAlpha(tool) {
    if (tool === 1) return 0.32;
    if (tool === 2) return 0.85;
    return 1;
  }

  inkCssColor(hex, alpha) {
    const value = String(hex || "#111827").replace("#", "");
    const full = value.length === 3 ? value.split("").map((c) => c + c).join("") : value.padEnd(6, "0").slice(0, 6);
    const r = parseInt(full.slice(0, 2), 16) || 0;
    const g = parseInt(full.slice(2, 4), 16) || 0;
    const b = parseInt(full.slice(4, 6), 16) || 0;
    return `rgba(${r}, ${g}, ${b}, ${alpha})`;
  }

  inkRgbaInt(hex) {
    const value = String(hex || "#111827").replace("#", "");
    const full = value.length === 3 ? value.split("").map((c) => c + c).join("") : value.padEnd(6, "0").slice(0, 6);
    const r = parseInt(full.slice(0, 2), 16) || 0;
    const g = parseInt(full.slice(2, 4), 16) || 0;
    const b = parseInt(full.slice(4, 6), 16) || 0;
    return ((r << 24) | (g << 16) | (b << 8) | 0xff) >>> 0;
  }

  inkWidthForPoint(stroke, point) {
    const pressure = Number(point.pressure);
    const scale = Number.isFinite(pressure) ? 0.2 + 0.8 * Math.max(0, Math.min(1, pressure)) : 1;
    return Math.max(0.5, stroke.width * scale);
  }

  drawInkDot(overlay, stroke, point) {
    const pos = this.inkPointToCanvas(point, overlay);
    if (!pos) return;
    const ctx = overlay.ctx;
    const radius = this.inkWidthForPoint(stroke, point) / 2;
    ctx.save();
    ctx.globalAlpha = this.inkAlpha(stroke.tool);
    ctx.fillStyle = stroke.css;
    ctx.beginPath();
    ctx.arc(pos[0], pos[1], Math.max(0.6, radius), 0, Math.PI * 2);
    ctx.fill();
    ctx.restore();
  }

  drawInkSegment(overlay, stroke, from, to) {
    const a = this.inkPointToCanvas(from, overlay);
    const b = this.inkPointToCanvas(to, overlay);
    if (!a || !b) return;
    const ctx = overlay.ctx;
    ctx.save();
    ctx.globalAlpha = this.inkAlpha(stroke.tool);
    ctx.strokeStyle = stroke.css;
    ctx.lineCap = "round";
    ctx.lineJoin = "round";
    ctx.lineWidth = this.inkWidthForPoint(stroke, to);
    ctx.beginPath();
    ctx.moveTo(a[0], a[1]);
    ctx.lineTo(b[0], b[1]);
    ctx.stroke();
    ctx.restore();
  }

  redrawPageOverlay(overlay) {
    const state = this.inkState;
    const ctx = overlay.ctx;
    const rect = overlay.canvas.getBoundingClientRect();
    ctx.clearRect(0, 0, rect.width, rect.height);
    for (const stroke of state.local.get(overlay.pageNo) || []) {
      if (!stroke.points.length) continue;
      if (stroke.points.length === 1) {
        this.drawInkDot(overlay, stroke, stroke.points[0]);
        continue;
      }
      for (let index = 1; index < stroke.points.length; index += 1) {
        this.drawInkSegment(overlay, stroke, stroke.points[index - 1], stroke.points[index]);
      }
    }
    this.drawLaserTrails(overlay);
    if (state.lasso && state.lasso.page === overlay.pageNo) {
      this.drawLassoPath(overlay, state.lasso.points);
    }
  }

  drawLaserTrails(overlay) {
    const trails = this.inkState.laser.get(overlay.pageNo) || [];
    if (!trails.length) return;
    const now = performance.now();
    for (const trail of trails) {
      const age = now - trail.createdAt;
      if (age >= 850) continue;
      const alpha = age <= 260 ? 1 : 1 - (age - 260) / 590;
      const ctx = overlay.ctx;
      ctx.save();
      ctx.globalAlpha = Math.max(0, alpha);
      ctx.strokeStyle = trail.color;
      ctx.lineCap = "round";
      ctx.lineJoin = "round";
      ctx.lineWidth = trail.width;
      ctx.beginPath();
      let started = false;
      for (const point of trail.points) {
        const pos = this.inkPointToCanvas(point, overlay);
        if (!pos) continue;
        if (!started) {
          ctx.moveTo(pos[0], pos[1]);
          started = true;
        } else {
          ctx.lineTo(pos[0], pos[1]);
        }
      }
      if (started) ctx.stroke();
      ctx.restore();
    }
  }

  drawLassoPath(overlay, points) {
    if (!points || points.length < 2) return;
    const ctx = overlay.ctx;
    ctx.save();
    ctx.strokeStyle = "rgba(124, 58, 237, 0.95)";
    ctx.fillStyle = "rgba(124, 58, 237, 0.08)";
    ctx.lineWidth = 1.4;
    ctx.setLineDash([5, 4]);
    ctx.beginPath();
    let started = false;
    for (const point of points) {
      const pos = this.inkPointToCanvas(point, overlay);
      if (!pos) continue;
      if (!started) {
        ctx.moveTo(pos[0], pos[1]);
        started = true;
      } else {
        ctx.lineTo(pos[0], pos[1]);
      }
    }
    if (started) {
      ctx.closePath();
      ctx.fill();
      ctx.stroke();
    }
    ctx.restore();
  }

  inkPointerDown(event, overlay) {
    if (!this.inkActive()) return;
    if (event.button !== undefined && event.button !== 0) return;
    event.preventDefault();
    event.stopPropagation();
    overlay.canvas.setPointerCapture(event.pointerId);
    const point = this.inkPointFromEvent(event, overlay);
    if (!point) return;
    const state = this.inkState;
    if (state.tool === "laser") {
      overlay.laser = {
        points: [point],
        color: "#ff3b30",
        width: Math.max(2, Number(state.width) || 2.5),
        createdAt: performance.now(),
      };
      return;
    }
    if (state.tool === "lasso") {
      state.lasso = { page: overlay.pageNo, points: [point] };
      this.redrawPageOverlay(overlay);
      return;
    }
    if (state.tool === "eraser") {
      state.erasing = true;
      state.eraseSeen = new Set();
      void this.eraseInkAt(overlay, point);
      return;
    }
    point.t = 0;
    const stroke = {
      id: this.inkUuid(),
      page: overlay.pageNo,
      tool: this.inkToolCode(),
      color: this.inkRgbaInt(state.color),
      css: this.inkCssColor(state.color, 1),
      width: Number(state.width) || 2.2,
      points: [point],
      startedAt: performance.now(),
      serverId: null,
    };
    overlay.drawing = stroke;
    state.local.set(overlay.pageNo, [...(state.local.get(overlay.pageNo) || []), stroke]);
    this.drawInkDot(overlay, stroke, point);
  }

  inkPointerMove(event, overlay) {
    const state = this.inkState;
    if (!this.inkActive()) return;
    if (overlay.laser) {
      event.preventDefault();
      event.stopPropagation();
      const point = this.inkPointFromEvent(event, overlay);
      if (!point) return;
      const last = overlay.laser.points[overlay.laser.points.length - 1];
      if (last && Math.hypot(point.x - last.x, point.y - last.y) < 0.05) return;
      overlay.laser.points.push(point);
      const ctx = overlay.ctx;
      const a = this.inkPointToCanvas(last, overlay);
      const b = this.inkPointToCanvas(point, overlay);
      if (a && b) {
        ctx.save();
        ctx.strokeStyle = overlay.laser.color;
        ctx.lineCap = "round";
        ctx.lineWidth = overlay.laser.width;
        ctx.beginPath();
        ctx.moveTo(a[0], a[1]);
        ctx.lineTo(b[0], b[1]);
        ctx.stroke();
        ctx.restore();
      }
      return;
    }
    if (state.lasso && state.lasso.page === overlay.pageNo) {
      event.preventDefault();
      event.stopPropagation();
      const events = typeof event.getCoalescedEvents === "function" ? event.getCoalescedEvents() : [event];
      for (const sample of events) {
        const point = this.inkPointFromEvent(sample, overlay);
        if (!point) continue;
        const last = state.lasso.points[state.lasso.points.length - 1];
        if (last && Math.hypot(point.x - last.x, point.y - last.y) < 0.1) continue;
        state.lasso.points.push(point);
      }
      this.redrawPageOverlay(overlay);
      return;
    }
    if (state.erasing) {
      event.preventDefault();
      event.stopPropagation();
      const point = this.inkPointFromEvent(event, overlay);
      if (point) void this.eraseInkAt(overlay, point);
      return;
    }
    const drawing = overlay.drawing;
    if (!drawing) return;
    event.preventDefault();
    event.stopPropagation();
    const events = typeof event.getCoalescedEvents === "function" ? event.getCoalescedEvents() : [event];
    for (const sample of events) {
      const point = this.inkPointFromEvent(sample, overlay);
      if (!point) continue;
      point.t = Math.max(0, Math.min(65535, Math.round(performance.now() - drawing.startedAt)));
      const last = drawing.points[drawing.points.length - 1];
      if (last && Math.hypot(point.x - last.x, point.y - last.y) < 0.05) continue;
      drawing.points.push(point);
      this.drawInkSegment(overlay, drawing, last, point);
    }
  }

  inkPointerUp(event, overlay) {
    const state = this.inkState;
    try { overlay.canvas.releasePointerCapture(event.pointerId); } catch (_) {}
    if (overlay.laser) {
      const trail = overlay.laser;
      overlay.laser = null;
      if (trail.points.length >= 2) {
        const page = overlay.pageNo;
        const list = state.laser.get(page) || [];
        list.push(trail);
        state.laser.set(page, list);
        this.startLaserFade();
      }
      return;
    }
    if (state.lasso) {
      const lasso = state.lasso;
      state.lasso = null;
      this.redrawPageOverlay(overlay);
      void this.finishLasso(overlay, lasso.points);
      return;
    }
    if (state.erasing) {
      state.erasing = false;
      return;
    }
    const drawing = overlay.drawing;
    if (!drawing) return;
    overlay.drawing = null;
    event.preventDefault();
    event.stopPropagation();
    if (!drawing.points.length) return;
    if (drawing.points.length === 1) {
      const point = drawing.points[0];
      drawing.points.push({ ...point, x: point.x + 0.01, y: point.y + 0.01 });
      this.drawInkSegment(overlay, drawing, point, drawing.points[1]);
    }
    if (state.tool === "shape") {
      const shape = this.recognizeInkShape(drawing);
      if (shape) {
        drawing.points = shape.points;
        this.redrawPageOverlay(overlay);
      }
    }
    void this.commitInkStroke(drawing);
  }

  startLaserFade() {
    const state = this.inkState;
    if (state.laserTimer) return;
    state.laserTimer = window.setInterval(() => {
      const now = performance.now();
      let any = false;
      for (const [page, trails] of state.laser) {
        const alive = trails.filter((trail) => now - trail.createdAt < 850);
        if (alive.length) {
          state.laser.set(page, alive);
          any = true;
        } else {
          state.laser.delete(page);
        }
      }
      for (const overlay of state.overlays.values()) this.redrawPageOverlay(overlay);
      if (!any) {
        window.clearInterval(state.laserTimer);
        state.laserTimer = null;
      }
    }, 60);
  }

  recognizeInkShape(stroke) {
    const points = (stroke.points || []).filter((p) => Number.isFinite(p.x) && Number.isFinite(p.y));
    if (points.length < 3) return null;
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
    let pathLength = 0;
    for (let i = 0; i < points.length; i += 1) {
      const p = points[i];
      minX = Math.min(minX, p.x); maxX = Math.max(maxX, p.x);
      minY = Math.min(minY, p.y); maxY = Math.max(maxY, p.y);
      if (i > 0) pathLength += Math.hypot(p.x - points[i - 1].x, p.y - points[i - 1].y);
    }
    const width = maxX - minX;
    const height = maxY - minY;
    const diagonal = Math.hypot(width, height);
    if (diagonal < 8 || pathLength < diagonal * 0.6) return null;
    let pressure = 0;
    for (const p of points) pressure += Number(p.pressure) || 0.5;
    pressure = Math.max(0.05, Math.min(1, pressure / points.length));
    const duration = Math.max(0, points[points.length - 1].t || 0);
    const sample = (list) => list.map(([x, y], index) => ({
      x, y, pressure,
      t: Math.round(duration * index / Math.max(1, list.length - 1)),
    }));
    const first = points[0];
    const last = points[points.length - 1];
    const closed = Math.hypot(last.x - first.x, last.y - first.y) <= Math.max(8, diagonal * 0.24);
    if (closed) {
      let border = 0;
      for (const p of points) {
        const distance = Math.min(
          Math.abs(p.x - minX), Math.abs(p.x - maxX),
          Math.abs(p.y - minY), Math.abs(p.y - maxY),
        );
        if (distance <= diagonal * 0.12) border += 1;
      }
      if (border / points.length >= 0.68) {
        return { kind: "rectangle", points: sample([
          [minX, minY], [maxX, minY], [maxX, maxY], [minX, maxY], [minX, minY],
        ]) };
      }
      const cx = (minX + maxX) / 2;
      const cy = (minY + maxY) / 2;
      const rx = Math.max(0.1, width / 2);
      const ry = Math.max(0.1, height / 2);
      let mean = 0;
      const radial = [];
      for (const p of points) {
        const value = Math.hypot((p.x - cx) / rx, (p.y - cy) / ry);
        radial.push(value);
        mean += value;
      }
      mean /= radial.length;
      let variance = 0;
      for (const value of radial) variance += (value - mean) ** 2;
      const deviation = Math.sqrt(variance / radial.length);
      if (mean > 0.78 && mean < 1.22 && deviation / Math.max(0.2, mean) < 0.16) {
        const ellipse = [];
        for (let i = 0; i <= 64; i += 1) {
          const angle = (Math.PI * 2 * i) / 64;
          ellipse.push([cx + rx * Math.cos(angle), cy + ry * Math.sin(angle)]);
        }
        return { kind: "ellipse", points: sample(ellipse) };
      }
      return null;
    }
    const chord = Math.hypot(last.x - first.x, last.y - first.y);
    if (chord < 8) return null;
    let maxDeviation = 0;
    let totalDeviation = 0;
    const nx = -(last.y - first.y) / chord;
    const ny = (last.x - first.x) / chord;
    for (const p of points) {
      const deviation = Math.abs((p.x - first.x) * nx + (p.y - first.y) * ny);
      maxDeviation = Math.max(maxDeviation, deviation);
      totalDeviation += deviation;
    }
    if (maxDeviation <= chord * 0.08 && totalDeviation / points.length <= chord * 0.045) {
      const line = [];
      for (let i = 0; i < 12; i += 1) {
        const t = i / 11;
        line.push([first.x + (last.x - first.x) * t, first.y + (last.y - first.y) * t]);
      }
      return { kind: "line", points: sample(line) };
    }
    return null;
  }

  pointInPolygon(point, polygon) {
    let inside = false;
    for (let i = 0, j = polygon.length - 1; i < polygon.length; j = i, i += 1) {
      const xi = polygon[i].x, yi = polygon[i].y;
      const xj = polygon[j].x, yj = polygon[j].y;
      if (((yi > point.y) !== (yj > point.y)) &&
          point.x < ((xj - xi) * (point.y - yi)) / (yj - yi) + xi) {
        inside = !inside;
      }
    }
    return inside;
  }

  async finishLasso(overlay, points) {
    const state = this.inkState;
    if (!state.docId || points.length < 4) {
      this.setInkStatus("套索范围太小");
      return;
    }
    const polygon = points;
    const server = state.server.get(overlay.pageNo) || [];
    const ids = new Set();
    for (const stroke of server) {
      const bbox = stroke.bbox || [];
      if (bbox.length < 4) continue;
      const center = { x: (Number(bbox[0]) + Number(bbox[2])) / 2, y: (Number(bbox[1]) + Number(bbox[3])) / 2 };
      if (this.pointInPolygon(center, polygon)) ids.add(stroke.id);
    }
    for (const stroke of state.local.get(overlay.pageNo) || []) {
      if (!stroke.serverId) continue;
      let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
      for (const p of stroke.points) {
        minX = Math.min(minX, p.x); maxX = Math.max(maxX, p.x);
        minY = Math.min(minY, p.y); maxY = Math.max(maxY, p.y);
      }
      const center = { x: (minX + maxX) / 2, y: (minY + maxY) / 2 };
      if (this.pointInPolygon(center, polygon)) ids.add(stroke.serverId);
    }
    if (!ids.size) {
      this.setInkStatus("套索未选中笔迹");
      return;
    }
    let deleted = 0;
    for (const id of ids) {
      try {
        await this.deleteInkStroke(state.docId, id);
        deleted += 1;
        state.undo.push({ type: "deleted", id });
      } catch (error) {
        new Notice(`Vessel PDF 套索删除失败：${describeError(error)}`, 6000);
      }
    }
    if (!deleted) return;
    state.redo = [];
    state.server.set(overlay.pageNo, server.filter((stroke) => !ids.has(stroke.id)));
    state.local.set(overlay.pageNo, (state.local.get(overlay.pageNo) || []).filter((stroke) => !ids.has(stroke.serverId)));
    this.redrawPageOverlay(overlay);
    this.setInkStatus(`已删除 ${deleted} 笔`);
    this.scheduleInkRefresh(state.view, state.docId);
  }

  async commitInkStroke(stroke) {
    const state = this.inkState;
    const view = state.view;
    if (!view) return;
    try {
      const docId = state.docId || (await this.resolveDocId(view.file));
      state.docId = docId;
      const result = await this.postInkStroke(docId, stroke);
      stroke.serverId = result.stroke_id;
      state.undo.push({ type: "added", id: stroke.serverId });
      state.redo = [];
      this.setInkStatus("已提交 · 等待烘焙");
      this.scheduleInkRefresh(view, docId);
    } catch (error) {
      const page = state.local.get(stroke.page) || [];
      state.local.set(stroke.page, page.filter((item) => item.id !== stroke.id));
      for (const overlay of state.overlays.values()) {
        if (overlay.pageNo === stroke.page) this.redrawPageOverlay(overlay);
      }
      this.setInkStatus("提交失败");
      new Notice(`Vessel PDF 笔迹提交失败：${describeError(error)}`, 8000);
    }
  }

  async postInkStroke(docId, stroke) {
    const base = trimUrl(this.settings.serverUrl);
    const response = await requestUrl({
      url: `${base}/api/v1/docs/${encodeURIComponent(docId)}/strokes`,
      method: "POST",
      headers: this.vaultHeaders({ "Content-Type": "application/json" }),
      body: JSON.stringify({
        id: stroke.id,
        page: stroke.page,
        tool: stroke.tool,
        color: stroke.color,
        width: stroke.width,
        author: `obsidian:${this.vaultName()}`.slice(0, 64),
        points: stroke.points.map((point) => [point.x, point.y, point.pressure, point.t]),
      }),
      throw: false,
    });
    if (response.status !== 200) {
      const detail = response.json && response.json.error && response.json.error.message;
      throw new Error(`${response.status}${detail ? `：${detail}` : ""}`);
    }
    return response.json || {};
  }

  async deleteInkStroke(docId, strokeId) {
    const base = trimUrl(this.settings.serverUrl);
    const response = await requestUrl({
      url: `${base}/api/v1/docs/${encodeURIComponent(docId)}/strokes/${encodeURIComponent(strokeId)}`,
      method: "DELETE",
      headers: this.vaultHeaders(),
      throw: false,
    });
    if (response.status !== 200) throw new Error(`删除笔迹失败 (${response.status})`);
    return response.json || {};
  }

  async restoreInkStroke(docId, strokeId) {
    const base = trimUrl(this.settings.serverUrl);
    const response = await requestUrl({
      url: `${base}/api/v1/docs/${encodeURIComponent(docId)}/strokes/${encodeURIComponent(strokeId)}/restore`,
      method: "POST",
      headers: this.vaultHeaders(),
      throw: false,
    });
    if (response.status !== 200) throw new Error(`恢复笔迹失败 (${response.status})`);
    return response.json || {};
  }

  async fetchInkStrokes(docId) {
    const base = trimUrl(this.settings.serverUrl);
    const response = await requestUrl({
      url: `${base}/api/v1/docs/${encodeURIComponent(docId)}/strokes?points=1`,
      method: "GET",
      headers: this.vaultHeaders(),
      throw: false,
    });
    if (response.status !== 200) return;
    const state = this.inkState;
    state.server = new Map();
    for (const stroke of response.json.strokes || []) {
      const page = Number(stroke.page);
      const list = state.server.get(page) || [];
      list.push(stroke);
      state.server.set(page, list);
    }
  }

  async eraseInkAt(overlay, point) {
    const state = this.inkState;
    if (!state.docId) return;
    const tolerance = 2.5;
    const seen = state.eraseSeen || new Set();
    for (const stroke of state.local.get(overlay.pageNo) || []) {
      if (!stroke.serverId || seen.has(stroke.serverId)) continue;
      if (!this.inkBBoxHit(stroke.points, point, tolerance)) continue;
      seen.add(stroke.serverId);
      try {
        await this.deleteInkStroke(state.docId, stroke.serverId);
        state.local.set(overlay.pageNo, (state.local.get(overlay.pageNo) || []).filter((item) => item.id !== stroke.id));
        state.undo.push({ type: "deleted", id: stroke.serverId });
        state.redo = [];
        this.redrawPageOverlay(overlay);
        this.scheduleInkRefresh(state.view, state.docId);
      } catch (error) {
        new Notice(`Vessel PDF 擦除失败：${describeError(error)}`, 6000);
      }
    }
    for (const stroke of state.server.get(overlay.pageNo) || []) {
      if (seen.has(stroke.id) || !this.inkBBoxHitBox(stroke.bbox || [], point, tolerance)) continue;
      seen.add(stroke.id);
      try {
        await this.deleteInkStroke(state.docId, stroke.id);
        state.server.set(overlay.pageNo, (state.server.get(overlay.pageNo) || []).filter((item) => item.id !== stroke.id));
        state.undo.push({ type: "deleted", id: stroke.id });
        state.redo = [];
        this.scheduleInkRefresh(state.view, state.docId);
      } catch (error) {
        new Notice(`Vessel PDF 擦除失败：${describeError(error)}`, 6000);
      }
    }
  }

  inkBBoxHit(points, point, tolerance) {
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
    for (const p of points) {
      minX = Math.min(minX, p.x); maxX = Math.max(maxX, p.x);
      minY = Math.min(minY, p.y); maxY = Math.max(maxY, p.y);
    }
    return this.inkBBoxHitBox([minX, minY, maxX, maxY], point, tolerance);
  }

  inkBBoxHitBox(bbox, point, tolerance) {
    if (!Array.isArray(bbox) || bbox.length < 4) return false;
    return point.x >= Number(bbox[0]) - tolerance && point.x <= Number(bbox[2]) + tolerance &&
      point.y >= Number(bbox[1]) - tolerance && point.y <= Number(bbox[3]) + tolerance;
  }

  async undoInkEdit() {
    const state = this.inkState;
    if (!state.docId || !state.undo.length) {
      this.setInkStatus("没有可撤销的操作");
      return;
    }
    const action = state.undo.pop();
    try {
      if (action.type === "added") {
        await this.deleteInkStroke(state.docId, action.id);
      } else if (action.type === "deleted") {
        await this.restoreInkStroke(state.docId, action.id);
      }
      state.redo.push(action);
      if (state.view) this.scheduleInkRefresh(state.view, state.docId);
      this.setInkStatus("已撤销");
    } catch (error) {
      state.undo.push(action);
      new Notice(`Vessel PDF 撤销失败：${describeError(error)}`, 6000);
    }
  }

  async redoInkEdit() {
    const state = this.inkState;
    if (!state.docId || !state.redo.length) {
      this.setInkStatus("没有可重做的操作");
      return;
    }
    const action = state.redo.pop();
    try {
      if (action.type === "added") {
        await this.restoreInkStroke(state.docId, action.id);
      } else if (action.type === "deleted") {
        await this.deleteInkStroke(state.docId, action.id);
      }
      state.undo.push(action);
      if (state.view) this.scheduleInkRefresh(state.view, state.docId);
      this.setInkStatus("已重做");
    } catch (error) {
      state.redo.push(action);
      new Notice(`Vessel PDF 重做失败：${describeError(error)}`, 6000);
    }
  }

  setInkStatus(text) {
    const hint = this.inkState && this.inkState.toolbar &&
      this.inkState.toolbar.querySelector(".vessel-ink-hint");
    if (hint) hint.textContent = text;
  }

  scheduleInkRefresh(view, docId) {
    const state = this.inkState;
    if (state.refreshing) return;
    state.refreshing = true;
    const binding = view.file ? this.bindingFor(view.file) : null;
    const before = Number(
      this.target && this.target.lastRev !== null
        ? this.target.lastRev
        : binding && binding.inkRev,
    );
    let attempts = 0;
    const poll = async () => {
      attempts += 1;
      if (!state.active || state.view !== view || attempts > 30) {
        state.refreshing = false;
        return;
      }
      try {
        const revision = await this.readRevision(docId);
        if (Number.isFinite(revision) && revision !== before) {
          if (this.target) this.target.lastRev = revision;
          await this.refreshPdf({ leaf: view.leaf, view, file: view.file });
          this.clearInkAfterBake(view);
          state.refreshing = false;
          return;
        }
      } catch (_) {}
      window.setTimeout(poll, 500);
    };
    window.setTimeout(poll, 700);
  }

  clearInkAfterBake(view) {
    const state = this.inkState;
    state.local = new Map();
    state.eraseSeen = new Set();
    for (const overlay of state.overlays.values()) this.redrawPageOverlay(overlay);
    if (state.docId) this.fetchInkStrokes(state.docId).catch(() => {});
  }

  inkUuid() {
    try {
      if (globalThis.crypto && typeof globalThis.crypto.randomUUID === "function") return globalThis.crypto.randomUUID();
    } catch (_) {}
    return "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx".replace(/[xy]/g, (c) => {
      const r = (Math.random() * 16) | 0;
      return (c === "x" ? r : (r & 0x3) | 0x8).toString(16);
    });
  }

  ensureInkToolbar(view) {
    const state = this.inkState;
    if (state.toolbar) state.toolbar.remove();
    const bar = document.createElement("div");
    bar.className = this.pdfPlusEnabled() ? "vessel-ink-bar with-pdf-plus" : "vessel-ink-bar";
    bar.setAttribute("role", "toolbar");
    bar.setAttribute("aria-label", "笔迹工具");
    bar.setAttribute("aria-orientation", "horizontal");
    bar.addEventListener("pointerdown", (event) => event.stopPropagation());
    bar.addEventListener("mousedown", (event) => event.stopPropagation());
    bar.addEventListener("wheel", (event) => event.stopPropagation(), { passive: true });
    const addSeparator = () => {
      const separator = document.createElement("span");
      separator.className = "vessel-ink-sep";
      separator.setAttribute("aria-hidden", "true");
      bar.appendChild(separator);
    };
    const addTool = (tool, icon, label) => {
      const button = document.createElement("button");
      button.type = "button";
      button.dataset.tool = tool;
      button.setAttribute("aria-label", label);
      button.setAttribute("title", label);
      setIcon(button, icon);
      button.addEventListener("click", () => {
        state.tool = tool;
        this.settings.inkTool = tool;
        this.saveData(this.settings).catch(() => {});
        this.updateInkToolbar();
      });
      bar.appendChild(button);
    };
    addTool("pen", "pencil", "钢笔");
    addTool("highlighter", "highlighter", "荧光笔");
    addTool("marker", "brush", "马克笔");
    addTool("shape", "shapes", "形状笔");
    addTool("laser", "zap", "激光笔");
    addTool("eraser", "eraser", "橡皮");
    addTool("lasso", "lasso", "套索选择");
    addSeparator();
    const color = document.createElement("input");
    color.type = "color";
    color.value = state.color;
    color.title = "笔迹颜色";
    color.setAttribute("aria-label", "笔迹颜色");
    color.addEventListener("input", () => {
      state.color = color.value;
      this.settings.inkColor = color.value;
      this.saveData(this.settings).catch(() => {});
    });
    bar.appendChild(color);
    const width = document.createElement("input");
    width.type = "range";
    width.min = "0.5"; width.max = "12"; width.step = "0.5";
    width.value = String(state.width);
    width.title = "笔宽（pt）";
    width.setAttribute("aria-label", "笔宽（pt）");
    width.addEventListener("input", () => {
      state.width = Number(width.value) || 2.2;
      this.settings.inkWidth = state.width;
      this.saveData(this.settings).catch(() => {});
    });
    bar.appendChild(width);
    addSeparator();
    const hint = document.createElement("span");
    hint.className = "vessel-ink-hint";
    hint.textContent = "直接在页面上书写 · 自动同步";
    bar.appendChild(hint);
    const close = document.createElement("button");
    close.type = "button";
    close.setAttribute("aria-label", "退出笔迹编辑");
    close.setAttribute("title", "退出笔迹编辑");
    setIcon(close, "x");
    close.addEventListener("click", () => this.deactivateInkMode());
    bar.appendChild(close);
    view.containerEl.appendChild(bar);
    state.toolbar = bar;
    this.updateInkToolbar();
  }

  updateInkToolbar() {
    const state = this.inkState;
    if (!state.toolbar) return;
    for (const button of state.toolbar.querySelectorAll("button[data-tool]")) {
      const active = button.dataset.tool === state.tool;
      button.classList.toggle("is-active", active);
      button.setAttribute("aria-pressed", active ? "true" : "false");
    }
    for (const [view, element] of this.inkButtons) {
      element.classList.toggle("is-active", view === state.view);
    }
  }

  async refreshPdf(target) {
    const leaf = target.leaf;
    const view = target.view || (leaf && leaf.view);
    if (!leaf || !view) return;
    // The server, not the user, just changed this host file. Suppress the
    // vault modify handler so it does not look like a local conflict.
    this.guardWrite(target.file.path);

    // Give Obsidian's own vault watcher a chance first: it may re-read the
    // file without touching the current page/zoom.
    this.app.vault.trigger("modify", target.file);

    if (this.settings.refreshMode === "reopen") {
      await this.reopenView(leaf, target.file);
      this.setInkStatus("已同步");
      return;
    }

    // Obsidian's PDF view is a wrapper around PDF.js. Reloading the wrapper
    // keeps the leaf alive; a plain vault modify event often leaves PDF.js
    // holding its previous document bytes. Preserve the page and zoom.
    const child = view.viewer && view.viewer.child;
    const pdfViewer = child && child.pdfViewer && child.pdfViewer.pdfViewer;
    if (child && typeof child.loadFile === "function") {
      const page = Number(pdfViewer && pdfViewer.currentPageNumber);
      const scale = pdfViewer && pdfViewer.currentScaleValue;
      try {
        await child.loadFile(target.file);
        await sleep(180);
        if (pdfViewer) {
          try {
            if (scale) pdfViewer.currentScaleValue = scale;
            if (Number.isInteger(page) && page > 0) {
              pdfViewer.currentPageNumber = page;
            }
          } catch (_) {
            // Page/zoom restoration is best-effort.
          }
        }
        this.clearInkAfterBake(view);
        this.setInkStatus("已同步");
        return;
      } catch (error) {
        console.warn("Vessel PDF child.loadFile failed", error);
      }
    }

    // Fallback for older Obsidian PDF views without a direct child loader.
    for (const method of ["onLoadFile", "loadFile", "reload", "load"]) {
      if (typeof view[method] !== "function") continue;
      try {
        await view[method](target.file);
        this.clearInkAfterBake(view);
        this.setInkStatus("已同步");
        return;
      } catch (_) {
        // Try the next hook.
      }
    }

    await this.reopenView(leaf, target.file);
    this.setInkStatus("已同步");
  }

  async reopenView(leaf, file) {
    const state = leaf.getViewState();
    try {
      await leaf.setViewState({ type: "empty", state: {} });
      await sleep(60);
    } catch (_) {
      // Some Obsidian versions do not expose the empty view; the same-state
      // set below still forces a FileView reload.
    }
    const next = Object.assign({}, state, { type: "pdf" });
    next.state = Object.assign({}, state.state, { file: file.path });
    await leaf.setViewState(next);
  }
}

class VesselPdfSyncSettingTab extends PluginSettingTab {
  constructor(app, plugin) {
    super(app, plugin);
    this.plugin = plugin;
  }

  display() {
    const { containerEl } = this;
    containerEl.empty();
    containerEl.createEl("h2", { text: "Vessel PDF Sync" });

    new Setting(containerEl)
      .setName("服务端地址")
      .setDesc("Vessel PDF 服务端地址，例如 http://127.0.0.1:7801")
      .addText((text) =>
        text
          .setPlaceholder(DEFAULTS.serverUrl)
          .setValue(this.plugin.settings.serverUrl)
          .onChange(async (value) => {
            this.plugin.settings.serverUrl = value;
            await this.plugin.saveSettings();
          }),
      );

    new Setting(containerEl)
      .setName("访问令牌")
      .setDesc("与服务端 INKLAYER_TOKEN 一致")
      .addText((text) => {
        text.inputEl.type = "password";
        text
          .setPlaceholder("dev")
          .setValue(this.plugin.settings.token)
          .onChange(async (value) => {
            this.plugin.settings.token = value;
            await this.plugin.saveSettings();
          });
      });

    new Setting(containerEl)
      .setName("轮询间隔（秒）")
      .setDesc("低频率检查 ink_rev；烘焙默认有 3 秒防抖，2 秒轮询足够。")
      .addText((text) =>
        text
          .setPlaceholder("2")
          .setValue(String(this.plugin.settings.pollSeconds))
          .onChange(async (value) => {
            const parsed = Math.max(1, Math.min(30, Number(value) || 2));
            this.plugin.settings.pollSeconds = parsed;
            await this.plugin.saveSettings();
          }),
      );

    new Setting(containerEl)
      .setName("刷新方式")
      .setDesc("自动优先使用 PDF 视图内部重载；失败时重新打开视图。")
      .addDropdown((dropdown) =>
        dropdown
          .addOption("auto", "自动")
          .addOption("reopen", "重新打开视图")
          .setValue(this.plugin.settings.refreshMode)
          .onChange(async (value) => {
            this.plugin.settings.refreshMode = value;
            await this.plugin.saveSettings();
          }),
      );

    new Setting(containerEl)
      .setName("自动同步 PDF")
      .setDesc(
        "开启后：新 PDF 自动上传为托管副本；服务端 ink_rev 变化时自动下载并替换本地。本地与服务端同时修改时按修改时间用较新版本覆盖较旧版本（单用户时间优先策略）。",
      )
      .addToggle((toggle) =>
        toggle
          .setValue(Boolean(this.plugin.settings.autoSync))
          .onChange(async (value) => {
            this.plugin.settings.autoSync = value;
            await this.plugin.saveSettings();
            if (value) {
              new Notice(
                "Vessel PDF：自动同步已开启；可运行“扫描 vault 中的 PDF 并绑定到服务端”导入现有文件。",
                8000,
              );
            }
          }),
      );

    containerEl.createEl("p", {
      text: "共享路径模式：服务端直接读写 vault 路径；托管副本模式：用命令面板上传/下载，或开启自动同步。",
      cls: "setting-item-description",
    });
  }
}

module.exports = VesselPdfSyncPlugin;
