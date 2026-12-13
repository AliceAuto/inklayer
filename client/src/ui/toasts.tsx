/** Transient notifications: a queue hook plus the bottom-centre host. */

import { useCallback, useRef, useState, type JSX } from "react";
import { Icon } from "./icons";

export type ToastTone = "info" | "success" | "error";

export interface Toast {
  id: number;
  message: string;
  tone: ToastTone;
  /** True while the exit animation plays. */
  leaving?: boolean;
}

export type Notify = (message: string, tone?: ToastTone) => void;

export interface Toasts {
  toasts: readonly Toast[];
  notify: Notify;
  dismiss: (id: number) => void;
}

/** Must match `toast-out` in styles.css. */
export const TOAST_EXIT_MS = 180;

export function useToasts(): Toasts {
  const [toasts, setToasts] = useState<Toast[]>([]);
  const nextId = useRef(1);
  const timers = useRef(new Map<number, number>());

  const dismiss = useCallback((id: number): void => {
    if (timers.current.has(id)) return;
    setToasts((current) =>
      current.map((toast) => (toast.id === id ? { ...toast, leaving: true } : toast)),
    );
    const timer = window.setTimeout(() => {
      timers.current.delete(id);
      setToasts((current) => current.filter((toast) => toast.id !== id));
    }, TOAST_EXIT_MS);
    timers.current.set(id, timer);
  }, []);

  const notify = useCallback<Notify>(
    (message, tone = "info") => {
      const id = nextId.current;
      nextId.current += 1;
      setToasts((current) => [...current.slice(-2), { id, message, tone }]);
      window.setTimeout(() => dismiss(id), tone === "error" ? 6000 : 3200);
    },
    [dismiss],
  );

  return { toasts, notify, dismiss };
}

export function ToastHost(props: {
  toasts: readonly Toast[];
  onDismiss: (id: number) => void;
}): JSX.Element | null {
  if (props.toasts.length === 0) return null;
  return (
    <div className="toasts" role="status" aria-live="polite">
      {props.toasts.map((toast) => (
        <div
          key={toast.id}
          className={`toast ${toast.tone}${toast.leaving ? " leaving" : ""}`}
        >
          {toast.tone === "error" ? <Icon name="alert" size={16} /> : null}
          {toast.tone === "success" ? <Icon name="check" size={16} /> : null}
          <span className="toast-message">{toast.message}</span>
          <button
            className="icon-btn sm"
            aria-label="关闭提示"
            onClick={() => props.onDismiss(toast.id)}
          >
            <Icon name="close" size={14} />
          </button>
        </div>
      ))}
    </div>
  );
}
