/** Resolve a user-entered server base. Empty means same-origin (Vite proxy in dev). */
export function resolveServerBase(input: string): string {
  const trimmed = input.trim().replace(/\/+$/, "");
  if (trimmed) return trimmed;
  if (typeof window !== "undefined") return window.location.origin;
  return "http://127.0.0.1:7801";
}

export function resolveWebSocketBase(input: string): string {
  const base = resolveServerBase(input);
  return base.replace(/^http/, "ws");
}
