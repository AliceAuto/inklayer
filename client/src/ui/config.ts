/** Connection settings persisted in localStorage. */

import { isTauri } from "../platform/tauri";

export interface Config {
  serverUrl: string;
  token: string;
}

const CONFIG_KEY = "inklayer:config";

function defaultServerUrl(): string {
  return isTauri() ? "http://127.0.0.1:7801" : "";
}

export function loadConfig(): Config {
  try {
    const raw = localStorage.getItem(CONFIG_KEY);
    if (raw) {
      const parsed: unknown = JSON.parse(raw);
      if (typeof parsed === "object" && parsed !== null) {
        const record = parsed as Record<string, unknown>;
        return {
          serverUrl:
            typeof record["serverUrl"] === "string" ? record["serverUrl"] : defaultServerUrl(),
          token: typeof record["token"] === "string" ? record["token"] : "",
        };
      }
    }
  } catch {
    // Corrupted entry: fall through to defaults.
  }
  return { serverUrl: defaultServerUrl(), token: "" };
}

export function saveConfig(config: Config): void {
  try {
    localStorage.setItem(CONFIG_KEY, JSON.stringify(config));
  } catch {
    // Storage unavailable: the session still works, it just will not persist.
  }
}
