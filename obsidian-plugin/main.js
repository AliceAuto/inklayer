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
  bindings: {},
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
    this.uploadTimers = new Map();
    this.writeGuards = new Map();
    this.conflictNotices = new Set();

    if (!this.settings.bindings || typeof this.settings.bindings !== "object") {
      this.settings.bindings = {};
    }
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
    for (const element of this.remoteButtons.values()) {
      try {
        element.remove();
      } catch (_) {
        // The view may already be gone.
      }
    }
    this.remoteButtons.clear();
  }

  async loadSettings() {
    this.settings = Object.assign({}, DEFAULTS, await this.loadData());
  }

  async saveSettings() {
    await this.saveData(this.settings);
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

  notifyConflict(file) {
    if (this.conflictNotices.has(file.path)) return;
    this.conflictNotices.add(file.path);
    new Notice(
      `Vessel PDF：${file.name} 在本地被修改，已跳过自动上传，避免覆盖服务端笔迹。` +
        "请先下载服务端版本或手动处理冲突。",
      10000,
    );
  }

  async autoUploadNow(file) {
    const binding = this.bindingFor(file);
    if (binding) {
      const size = await this.fileSize(file);
      let hash;
      try {
        if (size > 8 * 1024 * 1024 && this.canUseNodeFs()) {
          hash = await this.streamFileHash(file);
        } else {
          const bytes = await this.app.vault.adapter.readBinary(file.path);
          hash = await this.hashBytes(bytes);
        }
      } catch (_) {
        return;
      }
      if (binding.localHash && binding.localHash === hash) return;
      if (binding.managed) this.notifyConflict(file);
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

  async uploadLargeFile(file, total) {
    const base = trimUrl(this.settings.serverUrl);
    const headers = { Authorization: `Bearer ${this.settings.token}` };
    const initResponse = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/uploads`,
        method: "POST",
        headers: { ...headers, "Content-Type": "application/json" },
        body: JSON.stringify({ name: file.name, total_bytes: total }),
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
    this.settings.bindings[file.path] = {
      docId: doc.doc_id,
      inkRev: Number(doc.ink_rev) || 0,
      localHash: hash,
      managed: true,
      updatedAt: Date.now(),
    };
    this.conflictNotices.delete(file.path);
    await this.saveData(this.settings);
    if (!options.silent) {
      new Notice(`Vessel PDF：已绑定托管副本 ${doc.doc_id.slice(0, 12)}…`);
    }
    return this.settings.bindings[file.path];
  }

  async uploadSingle(file, bytes) {
    const base = trimUrl(this.settings.serverUrl);
    const response = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/docs/import?name=${encodeURIComponent(file.name)}`,
        method: "POST",
        headers: {
          Authorization: `Bearer ${this.settings.token}`,
          "Content-Type": "application/pdf",
        },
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

  async uploadChunked(file, bytes) {
    const base = trimUrl(this.settings.serverUrl);
    const headers = { Authorization: `Bearer ${this.settings.token}` };
    const init = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/uploads`,
        method: "POST",
        headers: { ...headers, "Content-Type": "application/json" },
        body: JSON.stringify({
          name: file.name,
          total_bytes: bytes.byteLength,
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
    if (size > 8 * 1024 * 1024 && this.canUseNodeFs()) {
      try {
        const doc = await this.uploadLargeFile(file, size);
        const hash = await this.streamFileHash(file);
        return this.rememberUploaded(file, doc, hash, options);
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
    return this.uploadBytes(file, bytes, hash, options);
  }

  async uploadBytes(file, bytes, hash, options = {}) {
    const doc =
      bytes.byteLength > 8 * 1024 * 1024
        ? await this.uploadChunked(file, bytes)
        : await this.uploadSingle(file, bytes);
    return this.rememberUploaded(file, doc, hash, options);
  }

  async downloadManagedPdf(file, docId, inkRev, options = {}) {
    const base = trimUrl(this.settings.serverUrl);
    const response = await withTimeout(
      requestUrl({
        url: `${base}/api/v1/docs/${encodeURIComponent(docId)}/download`,
        method: "GET",
        headers: { Authorization: `Bearer ${this.settings.token}` },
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
      updatedAt: Date.now(),
    };
    await this.saveData(this.settings);
    const adapter = this.app.vault.adapter;
    const tempPath = `${file.path}.vessel-tmp`;
    await adapter.writeBinary(tempPath, data);
    if (typeof adapter.rename === "function") {
      await adapter.rename(tempPath, file.path);
    } else {
      await adapter.writeBinary(file.path, data);
      await adapter.remove(tempPath).catch(() => {});
    }
    this.conflictNotices.delete(file.path);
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
        headers: { Authorization: `Bearer ${this.settings.token}` },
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
        headers: {
          Authorization: `Bearer ${this.settings.token}`,
          "Content-Type": "application/json",
        },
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
        headers: { Authorization: `Bearer ${this.settings.token}` },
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
      headers: { Authorization: `Bearer ${this.settings.token}` },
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
        const revision = await this.readRevision(binding.docId);
        this.offline = false;
        if (binding.inkRev !== revision || force) {
          await this.downloadManagedPdf(pdf.file, binding.docId, revision, {
            leaf: pdf.leaf,
            view: pdf.view,
            notice: false,
          });
        }
        return;
      }
      if (!this.target || this.target.file.path !== pdf.file.path) {
        this.target = await this.resolveTarget(pdf);
        this.target.lastRev = await this.readRevision(this.target.docId);
        this.offline = false;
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
      headers: { Authorization: `Bearer ${this.settings.token}` },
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

  async refreshPdf(target) {
    const leaf = target.leaf;
    const view = target.view || (leaf && leaf.view);
    if (!leaf || !view) return;

    // Give Obsidian's own vault watcher a chance first: it may re-read the
    // file without touching the current page/zoom.
    this.app.vault.trigger("modify", target.file);

    if (this.settings.refreshMode === "reopen") {
      await this.reopenView(leaf, target.file);
      new Notice("Vessel PDF 已刷新");
      return;
    }

    // Internal FileView hooks are stable at runtime across Obsidian PDF
    // versions; try them before falling back to a full view reopen.
    for (const method of ["onLoadFile", "loadFile", "reload", "load"]) {
      if (typeof view[method] !== "function") continue;
      try {
        await view[method](target.file);
        new Notice("Vessel PDF 已刷新");
        return;
      } catch (_) {
        // Try the next hook.
      }
    }

    await this.reopenView(leaf, target.file);
    new Notice("Vessel PDF 已刷新");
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
        "开启后：新 PDF 自动上传为托管副本；服务端 ink_rev 变化时自动下载并替换本地。已绑定文件在本地被外部修改时会跳过自动上传，避免覆盖服务端笔迹。",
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
