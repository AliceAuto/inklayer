import { createRoot } from "react-dom/client";
import App from "./ui/App";
import "./styles.css";

const container = document.getElementById("root");
if (!container) {
  throw new Error("missing #root");
}

createRoot(container).render(<App />);

const isTauriWebview = "__TAURI_INTERNALS__" in window;

if (isTauriWebview) {
  // Make the WebView behave like an app window, not a browser tab.
  document.documentElement.dataset["tauri"] = "";
  window.addEventListener("contextmenu", (event) => {
    const target = event.target as HTMLElement | null;
    if (target?.closest("input, textarea, [contenteditable='true']")) return;
    event.preventDefault();
  });
  window.addEventListener(
    "wheel",
    (event) => {
      if (event.ctrlKey) event.preventDefault();
    },
    { passive: false },
  );
  window.addEventListener("dragstart", (event) => {
    const target = event.target as HTMLElement | null;
    if (!target?.closest("input, textarea, [contenteditable='true']")) {
      event.preventDefault();
    }
  });
}

// Never run the PWA service worker inside the Tauri shell: it would cache the
// embedded bundle and serve stale JS after an app update.
if (isTauriWebview && "serviceWorker" in navigator) {
  void navigator.serviceWorker
    .getRegistrations()
    .then((registrations) => Promise.all(registrations.map((entry) => entry.unregister())))
    .catch(() => undefined);
  void caches
    .keys()
    .then((keys) => Promise.all(keys.map((key) => caches.delete(key))))
    .catch(() => undefined);
} else if (import.meta.env.PROD && "serviceWorker" in navigator) {
  window.addEventListener("load", () => {
    void navigator.serviceWorker.register("/sw.js").catch(() => undefined);
  });
}
