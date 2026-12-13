/** Self-hosted release channel helpers (server `/api/v1/releases/latest`). */

import { resolveServerBase } from "./base";

export interface ReleaseFile {
  platform: string;
  kind: string;
  name: string;
  size?: number;
  sha256?: string;
  url: string;
}

export interface ReleaseInfo {
  version: string;
  notes?: string;
  published?: string;
  files: ReleaseFile[];
}

export const APP_VERSION: string =
  typeof __APP_VERSION__ === "string" ? __APP_VERSION__ : "0.1.0";

/** Numeric semver comparison; prerelease suffixes are ignored. */
export function compareVersions(a: string, b: string): number {
  const parse = (value: string): number[] =>
    value
      .replace(/^v/i, "")
      .split("-")[0]!
      .split(".")
      .map((part) => Number.parseInt(part, 10) || 0);
  const left = parse(a);
  const right = parse(b);
  for (let index = 0; index < Math.max(left.length, right.length); index += 1) {
    const diff = (left[index] ?? 0) - (right[index] ?? 0);
    if (diff !== 0) return diff;
  }
  return 0;
}

export function isNewerVersion(candidate: string, current = APP_VERSION): boolean {
  return compareVersions(candidate, current) > 0;
}

export async function fetchLatestRelease(
  serverUrl: string,
  token: string,
): Promise<ReleaseInfo | null> {
  const response = await fetch(`${resolveServerBase(serverUrl)}/api/v1/releases/latest`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  if (!response.ok) return null;
  const parsed = (await response.json()) as Partial<ReleaseInfo>;
  if (typeof parsed.version !== "string" || !Array.isArray(parsed.files)) return null;
  return {
    version: parsed.version,
    notes: typeof parsed.notes === "string" ? parsed.notes : "",
    published: typeof parsed.published === "string" ? parsed.published : "",
    files: parsed.files.filter(
      (file): file is ReleaseFile =>
        typeof file === "object" &&
        file !== null &&
        typeof file.url === "string" &&
        typeof file.name === "string" &&
        typeof file.platform === "string",
    ),
  };
}

export function releaseDownloadUrl(
  serverUrl: string,
  token: string,
  file: ReleaseFile,
): string {
  const base = resolveServerBase(serverUrl);
  const separator = file.url.includes("?") ? "&" : "?";
  return `${base}${file.url}${separator}token=${encodeURIComponent(token)}`;
}
