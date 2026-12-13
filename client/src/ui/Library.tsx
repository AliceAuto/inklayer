/** Document library: search, rescan, and pick a PDF from the server index. */

import { useCallback, useEffect, useMemo, useRef, useState, type CSSProperties, type JSX } from "react";
import { resolveServerBase } from "../platform/base";
import type { Config } from "./config";
import { basename, dirname, formatBytes } from "./format";
import { Icon } from "./icons";
import type { Notify } from "./toasts";

export interface DocSummary {
  doc_id: string;
  path: string;
  page_count: number;
  ink_rev: number;
  status: string;
  byte_size: number;
}

export interface LibraryProps {
  config: Config;
  activeDocId: string | null;
  onPick: (docId: string) => void;
  onClose: () => void;
  notify: Notify;
  /** True while the drawer plays its exit animation. */
  closing?: boolean;
}

function statusLabel(status: string): string {
  if (status === "missing") return "文件缺失";
  if (status === "quarantined") return "已隔离";
  return status;
}

export function Library(props: LibraryProps): JSX.Element {
  const { config, notify } = props;
  const [docs, setDocs] = useState<DocSummary[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [query, setQuery] = useState("");
  const [scanning, setScanning] = useState(false);
  const searchRef = useRef<HTMLInputElement | null>(null);

  const load = useCallback(async (): Promise<void> => {
    setLoading(true);
    try {
      const response = await fetch(`${resolveServerBase(config.serverUrl)}/api/v1/docs?limit=200`, {
        headers: { Authorization: `Bearer ${config.token}` },
      });
      if (!response.ok) {
        throw new Error(`服务端返回 ${response.status}`);
      }
      const body = (await response.json()) as { docs: DocSummary[] };
      setDocs(body.docs);
      setError(null);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "加载文档失败");
    } finally {
      setLoading(false);
    }
  }, [config.serverUrl, config.token]);

  useEffect(() => {
    void load();
  }, [load]);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent): void => {
      if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "k") {
        event.preventDefault();
        // The sidebar may still be hidden on this frame; focus after it renders.
        requestAnimationFrame(() => {
          searchRef.current?.focus();
          searchRef.current?.select();
        });
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, []);

  const rescan = async (): Promise<void> => {
    setScanning(true);
    try {
      const response = await fetch(`${resolveServerBase(config.serverUrl)}/api/v1/docs/scan`, {
        method: "POST",
        headers: { Authorization: `Bearer ${config.token}` },
      });
      if (!response.ok) {
        throw new Error(`扫描失败（${response.status}）`);
      }
      await load();
      notify("已重新扫描 watch_root", "success");
    } catch (cause) {
      notify(cause instanceof Error ? cause.message : "扫描失败", "error");
    } finally {
      setScanning(false);
    }
  };

  const filtered = useMemo(() => {
    const needle = query.trim().toLowerCase();
    if (!needle) return docs;
    return docs.filter((doc) => doc.path.toLowerCase().includes(needle));
  }, [docs, query]);

  return (
    <aside
      className={props.closing ? "library closing" : "library"}
      aria-label="文档库"
    >
      <div className="library-head">
        <h2>文档库</h2>
        <span className="count">{docs.length}</span>
        <span className="spacer" />
        <button className="icon-btn" title="刷新列表" aria-label="刷新列表" onClick={() => void load()}>
          <Icon name="refresh" size={16} />
        </button>
        <button
          className="icon-btn"
          title="重新扫描 watch_root"
          aria-label="重新扫描 watch_root"
          disabled={scanning}
          onClick={() => void rescan()}
        >
          <Icon name="scan" size={16} />
        </button>
        <button className="icon-btn mobile-only" aria-label="收起文档库" onClick={props.onClose}>
          <Icon name="close" size={16} />
        </button>
      </div>

      <div className="search">
        <Icon name="search" size={15} />
        <input
          ref={searchRef}
          value={query}
          placeholder="搜索 PDF…"
          aria-label="搜索文档"
          onChange={(event) => setQuery(event.target.value)}
        />
        {query ? (
          <button className="icon-btn sm" aria-label="清除搜索" onClick={() => setQuery("")}>
            <Icon name="close" size={13} />
          </button>
        ) : (
          <kbd className="kbd">⌘K</kbd>
        )}
      </div>

      <div className="doc-list">
        {loading ? (
          Array.from({ length: 6 }, (_, index) => (
            <div className="doc-row skeleton" key={index} aria-hidden="true">
              <span className="doc-icon" />
              <span className="doc-body">
                <span className="bar w-60" />
                <span className="bar w-90" />
                <span className="bar w-40" />
              </span>
            </div>
          ))
        ) : error ? (
          <div className="list-state error">
            <Icon name="alert" size={20} />
            <p>{error}</p>
            <button className="btn subtle" onClick={() => void load()}>
              重试
            </button>
          </div>
        ) : filtered.length === 0 ? (
          <div className="list-state">
            <Icon name={query ? "search" : "file"} size={20} />
            <p>{query ? "没有匹配的 PDF" : "文档库是空的"}</p>
            <span className="muted">
              {query ? "换个关键词试试" : "把 PDF 放进 watch_root，然后重新扫描"}
            </span>
            {query ? null : (
              <button className="btn subtle" disabled={scanning} onClick={() => void rescan()}>
                重新扫描
              </button>
            )}
          </div>
        ) : (
          filtered.map((doc, index) => (
            <button
              key={doc.doc_id}
              className={doc.doc_id === props.activeDocId ? "doc-row active" : "doc-row"}
              style={{ "--row-index": Math.min(index, 12) } as CSSProperties}
              onClick={() => props.onPick(doc.doc_id)}
            >
              <span className="doc-icon">
                <Icon name="file" size={18} />
              </span>
              <span className="doc-body">
                <span className="doc-name">{basename(doc.path)}</span>
                <span className="doc-path">{dirname(doc.path)}</span>
                <span className="doc-meta">
                  {doc.page_count} 页 · {formatBytes(doc.byte_size)} · 批注 {doc.ink_rev}
                </span>
              </span>
              {doc.status === "live" ? null : (
                <span className={`chip ${doc.status}`}>{statusLabel(doc.status)}</span>
              )}
            </button>
          ))
        )}
      </div>
    </aside>
  );
}
