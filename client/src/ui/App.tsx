/** Application shell: connection gate, top bar, library sidebar and the viewer. */

import { useCallback, useEffect, useRef, useState, type JSX } from "react";
import { DeepLinkRouter, type DeepLink } from "../deeplink/DeepLinkRouter";
import { isTauri, installDeepLinkBridge } from "../platform/tauri";
import { resolveServerBase } from "../platform/base";
import {
  APP_VERSION,
  fetchLatestRelease,
  isNewerVersion,
  releaseDownloadUrl,
  type ReleaseFile,
  type ReleaseInfo,
} from "../platform/updates";
import { BrandMark } from "./BrandMark";
import { loadConfig, saveConfig, type Config } from "./config";
import { ConnectScreen } from "./ConnectScreen";
import { basename, isTypingTarget } from "./format";
import { Icon } from "./icons";
import { Library } from "./Library";
import { ShortcutsDialog } from "./ShortcutsDialog";
import { useTheme } from "./theme";
import { ToastHost, useToasts } from "./toasts";
import { usePresence } from "./usePresence";
import { Viewer } from "./Viewer";

function initialDocId(): string | null {
  const params = new URLSearchParams(window.location.search);
  const doc = params.get("doc");
  return doc && /^[0-9a-f]{64}$/i.test(doc) ? doc.toLowerCase() : null;
}

function releaseLabel(file: ReleaseFile): string {
  const platform = file.platform.toLowerCase();
  if (platform.includes("android")) return "Android APK";
  if (platform.includes("windows")) {
    return file.kind.includes("installer") ? "Windows 安装包" : "Windows 绿色版";
  }
  if (platform.includes("macos") || platform.includes("darwin")) return "macOS";
  return `${file.platform} ${file.kind}`.trim();
}

export default function App(): JSX.Element {
  const [config, setConfig] = useState<Config>(loadConfig);
  const [docId, setDocId] = useState<string | null>(initialDocId);
  const [focus, setFocus] = useState<DeepLink | null>(null);
  const [libraryOpen, setLibraryOpen] = useState(
    () => !window.matchMedia("(max-width: 900px)").matches,
  );
  const [shortcutsOpen, setShortcutsOpen] = useState(false);
  const [dragActive, setDragActive] = useState(false);
  const [updateInfo, setUpdateInfo] = useState<ReleaseInfo | null>(null);
  const dismissedUpdateRef = useRef("");
  const routerRef = useRef<DeepLinkRouter>(new DeepLinkRouter());
  const stopRouterRef = useRef<(() => void) | null>(null);
  const { theme, toggle } = useTheme();
  const { toasts, notify, dismiss } = useToasts();
  const library = usePresence(libraryOpen, 200);

  const connected = config.token !== "";

  const checkUpdate = useCallback(async (): Promise<void> => {
    if (!config.token) return;
    try {
      const latest = await fetchLatestRelease(config.serverUrl, config.token);
      if (
        latest &&
        isNewerVersion(latest.version, APP_VERSION) &&
        latest.version !== dismissedUpdateRef.current
      ) {
        setUpdateInfo(latest);
      }
    } catch {
      // Offline or no release channel: not an error.
    }
  }, [config.serverUrl, config.token]);

  useEffect(() => {
    if (!connected) return;
    void checkUpdate();
    const timer = window.setInterval(() => void checkUpdate(), 6 * 60 * 60 * 1000);
    return () => window.clearInterval(timer);
  }, [connected, checkUpdate]);

  useEffect(() => {
    stopRouterRef.current = routerRef.current.start();
    const unsubscribe = routerRef.current.onLink((link) => {
      setDocId(link.doc);
      setFocus(link);
    });
    let unlisten: (() => void) | null = null;
    let cancelled = false;
    void installDeepLinkBridge((url) => {
      routerRef.current.handle(url);
    }).then((dispose) => {
      if (cancelled) dispose();
      else unlisten = dispose;
    });
    return () => {
      cancelled = true;
      unsubscribe();
      stopRouterRef.current?.();
      unlisten?.();
    };
  }, []);

  // Native desktop menu (Tauri) forwards items as a DOM event so the web UI
  // stays the single source of truth for state.
  useEffect(() => {
    const onMenu = (event: Event): void => {
      const id = (event as CustomEvent<{ id?: string }>).detail?.id;
      switch (id) {
        case "library":
          setLibraryOpen((open) => !open);
          break;
        case "shortcuts":
          setShortcutsOpen(true);
          break;
        case "theme":
          toggle();
          break;
        case "about":
          notify("Vessel PDF · 本地优先的 PDF 手写与双链");
          break;
        default:
          break;
      }
    };
    window.addEventListener("inklayer:menu", onMenu);
    return () => window.removeEventListener("inklayer:menu", onMenu);
  }, [toggle, notify]);

  // Native OS drag-and-drop: dropping a PDF from Explorer/Finder opens it when
  // the server process can read that host path.
  useEffect(() => {
    if (!connected || !isTauri()) return;
    let disposed = false;
    let unlisten: (() => void) | null = null;
    void (async () => {
      try {
        const { getCurrentWebview } = await import("@tauri-apps/api/webview");
        const stop = await getCurrentWebview().onDragDropEvent(async (event) => {
          const payload = event.payload;
          if (payload.type === "enter" || payload.type === "over") {
            setDragActive(true);
            return;
          }
          if (payload.type === "leave") {
            setDragActive(false);
            return;
          }
          setDragActive(false);
          const path = payload.paths.find((candidate) =>
            candidate.toLowerCase().endsWith(".pdf"),
          );
          if (!path) {
            notify("只支持拖入 PDF 文件");
            return;
          }
          try {
            const response = await fetch(
              `${resolveServerBase(config.serverUrl)}/api/v1/docs/by-path?path=${encodeURIComponent(path)}`,
              { headers: { Authorization: `Bearer ${config.token}` } },
            );
            if (!response.ok) {
              notify("服务端无法打开该 PDF（确认路径可读且是 PDF）");
              return;
            }
            const row = (await response.json()) as { doc_id?: string };
            if (!row.doc_id) {
              notify("无法识别拖入的文档");
              return;
            }
            setDocId(row.doc_id);
            setFocus(null);
            setLibraryOpen(true);
            notify(`已打开 ${basename(path)}`, "success");
          } catch {
            notify("打开拖入文件失败");
          }
        });
        if (disposed) stop();
        else unlisten = stop;
      } catch {
        // Shell without drag-drop support (web build).
      }
    })();
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, [connected, config.serverUrl, config.token, notify]);

  useEffect(() => {
    const url = new URL(window.location.href);
    if (docId) url.searchParams.set("doc", docId);
    else url.searchParams.delete("doc");
    window.history.replaceState(null, "", url);
  }, [docId]);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent): void => {
      if (event.defaultPrevented) return;
      const mod = event.ctrlKey || event.metaKey;
      const key = event.key.toLowerCase();
      if (mod && key === "b") {
        event.preventDefault();
        setLibraryOpen((open) => !open);
        return;
      }
      if (mod && key === "k") {
        // The library owns the focus; it only needs to be visible.
        setLibraryOpen(true);
        return;
      }
      if (!mod && !event.altKey && event.key === "?" && !isTypingTarget(event.target)) {
        event.preventDefault();
        setShortcutsOpen((open) => !open);
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, []);

  const closeShortcuts = useCallback(() => setShortcutsOpen(false), []);
  const closeLibrary = useCallback(() => setLibraryOpen(false), []);

  const pickDocument = (id: string): void => {
    setDocId(id);
    setFocus(null);
    if (window.matchMedia("(max-width: 900px)").matches) setLibraryOpen(false);
  };

  const connect = (next: Config): void => {
    setConfig(next);
    saveConfig(next);
  };

  const disconnect = (): void => {
    const next: Config = { serverUrl: config.serverUrl, token: "" };
    setConfig(next);
    saveConfig(next);
  };

  if (!connected) {
    return (
      <>
        <ConnectScreen
          config={config}
          theme={theme}
          onToggleTheme={toggle}
          onConnect={connect}
        />
        <ToastHost toasts={toasts} onDismiss={dismiss} />
      </>
    );
  }

  return (
    <div className="app">
      <header className="topbar">
        <button
          className="icon-btn"
          aria-label={libraryOpen ? "收起文档库" : "展开文档库"}
          title="文档库（Ctrl/⌘+B）"
          onClick={() => setLibraryOpen((open) => !open)}
        >
          <Icon name="panel" />
        </button>
        <div className="brand">
          <BrandMark size={20} />
          <span className="brand-name">Vessel PDF</span>
        </div>
        <span className="spacer" />
        <button
          className="icon-btn"
          aria-label="键盘快捷键"
          title="键盘快捷键（?）"
          onClick={() => setShortcutsOpen(true)}
        >
          <Icon name="keyboard" />
        </button>
        <button
          className="icon-btn"
          aria-label={theme === "dark" ? "切换到浅色" : "切换到深色"}
          title={theme === "dark" ? "切换到浅色" : "切换到深色"}
          onClick={toggle}
        >
          <Icon name={theme === "dark" ? "sun" : "moon"} />
        </button>
        <button className="icon-btn" aria-label="断开连接" title="断开连接" onClick={disconnect}>
          <Icon name="logout" />
        </button>
      </header>

      {updateInfo ? (
        <div className="update-banner" role="status">
          <Icon name="refresh" size={16} />
          <div className="update-copy">
            <strong>新版本 v{updateInfo.version} 可用</strong>
            <span>{updateInfo.notes || "下载对应平台的安装包完成更新"}</span>
          </div>
          <div className="update-actions">
            {updateInfo.files.map((file) => (
              <a
                key={file.name}
                className="btn subtle sm"
                href={releaseDownloadUrl(config.serverUrl, config.token, file)}
                target="_blank"
                rel="noreferrer"
                download={file.name}
              >
                {releaseLabel(file)}
              </a>
            ))}
            {updateInfo.files[0] ? (
              <button
                className="btn subtle sm"
                onClick={() => {
                  const file = updateInfo.files[0];
                  if (!file) return;
                  void navigator.clipboard
                    .writeText(releaseDownloadUrl(config.serverUrl, config.token, file))
                    .then(() => notify("下载链接已复制", "success"))
                    .catch(() => notify("无法复制下载链接"));
                }}
              >
                复制链接
              </button>
            ) : null}
            <button
              className="icon-btn sm"
              aria-label="忽略此版本"
              title="忽略此版本"
              onClick={() => {
                dismissedUpdateRef.current = updateInfo.version;
                setUpdateInfo(null);
              }}
            >
              <Icon name="close" size={14} />
            </button>
          </div>
        </div>
      ) : null}

      <div className="workspace">
        {library.mounted ? (
          <>
            <Library
              config={config}
              activeDocId={docId}
              onPick={pickDocument}
              onClose={closeLibrary}
              notify={notify}
              closing={library.closing}
            />
            <div
              className={library.closing ? "scrim closing" : "scrim"}
              onClick={closeLibrary}
            />
          </>
        ) : null}
        <main className="main">
          {docId ? (
            <Viewer
              key={docId}
              config={config}
              docId={docId}
              focus={focus && focus.doc === docId ? focus : null}
              onFocusHandled={() => setFocus(null)}
              onOpenShortcuts={() => setShortcutsOpen(true)}
              onUpdateAvailable={() => void checkUpdate()}
              notify={notify}
            />
          ) : (
            <div className="empty">
              <div className="empty-card">
                <span className="empty-icon">
                  <Icon name="file" size={26} />
                </span>
                <h2>选择一份 PDF 开始书写</h2>
                <p>PDF 始终留在你的磁盘上；服务端只负责烘焙与多端同步。</p>
                {libraryOpen ? null : (
                  <button className="btn primary" onClick={() => setLibraryOpen(true)}>
                    打开文档库
                  </button>
                )}
              </div>
            </div>
          )}
        </main>
      </div>

      <ToastHost toasts={toasts} onDismiss={dismiss} />
      {dragActive ? (
        <div className="drop-veil" role="status" aria-live="polite">
          <span className="drop-icon">
            <Icon name="file" size={28} />
          </span>
          <strong>松开以打开 PDF</strong>
          <span>路径需对服务端可见</span>
        </div>
      ) : null}
      <ShortcutsDialog open={shortcutsOpen} onClose={closeShortcuts} />
    </div>
  );
}
