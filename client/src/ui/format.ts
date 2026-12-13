/** Small display helpers shared by the library and the viewer. */

/** Path segments without the Windows `\\?\` extended-length prefix. */
function segments(path: string): string[] {
  return path
    .replace(/^\\\\\?\\/, "")
    .split(/[\\/]/)
    .filter(Boolean);
}

export function basename(path: string): string {
  const parts = segments(path);
  return parts[parts.length - 1] ?? path;
}

export function dirname(path: string): string {
  return segments(path).slice(0, -1).join(" / ");
}

export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return "0 B";
  const units = ["B", "KB", "MB", "GB"];
  let value = bytes;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit += 1;
  }
  return `${unit === 0 || value >= 10 ? Math.round(value) : value.toFixed(1)} ${units[unit]}`;
}

/** True when the event target is a text field, so single-key shortcuts must be skipped. */
export function isTypingTarget(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false;
  return (
    target.tagName === "INPUT" ||
    target.tagName === "TEXTAREA" ||
    target.tagName === "SELECT" ||
    target.isContentEditable
  );
}
