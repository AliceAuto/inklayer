/**
 * Tauri bridge.
 *
 * OS-level links (`inklayer://…`) are delivered by `tauri-plugin-deep-link`:
 *   - cold start: `getCurrent()` returns the URL from the launch arguments;
 *   - warm start: `onOpenUrl` fires.
 *
 * The single-instance plugin forwards a second launch's argv into the running
 * webview as a `inklayer:deep-link` DOM event.
 */

import { getCurrent, onOpenUrl } from "@tauri-apps/plugin-deep-link";

export function isTauri(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

export interface DeepLinkEventDetail {
  url: string;
}

export async function installDeepLinkBridge(listener: (url: string) => void): Promise<() => void> {
  const disposers: (() => void)[] = [];
  try {
    const unlisten = await onOpenUrl((urls) => {
      for (const url of urls) listener(url);
    });
    disposers.push(unlisten);
  } catch {
    // The live listener can be unavailable on some platforms; the launch URL
    // poll below still covers cold start.
  }

  // Cold start can race the intent handoff: the plugin may not have the launch
  // URL ready on the first tick. Poll briefly before giving up.
  for (let attempt = 0; attempt < 4; attempt += 1) {
    try {
      const current = await getCurrent();
      if (current && current.length > 0) {
        for (const url of current) listener(url);
        break;
      }
    } catch {
      // Plugin not ready yet; retry.
    }
    await new Promise((resolve) => setTimeout(resolve, 400));
  }
  const domHandler = (event: Event) => {
    const detail = (event as CustomEvent<DeepLinkEventDetail>).detail;
    if (detail && typeof detail.url === "string") listener(detail.url);
  };
  window.addEventListener("inklayer:deep-link", domHandler);
  disposers.push(() => window.removeEventListener("inklayer:deep-link", domHandler));
  return () => {
    for (const dispose of disposers) dispose();
  };
}

/** Ask the shell to reveal a document in the OS file manager (Phase 4 command). */
export async function revealInFileManager(docId: string): Promise<boolean> {
  if (!isTauri()) return false;
  try {
    const internals = (window as unknown as {
      __TAURI_INTERNALS__?: {
        invoke?: (command: string, args?: Record<string, unknown>) => Promise<unknown>;
      };
    }).__TAURI_INTERNALS__;
    if (!internals?.invoke) return false;
    await internals.invoke("plugin:inklayer|reveal_doc", { docId });
    return true;
  } catch {
    return false;
  }
}
