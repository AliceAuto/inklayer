/** Keep a component mounted while its exit animation plays. */

import { useEffect, useRef, useState } from "react";

export interface Presence {
  /** Render the element. */
  mounted: boolean;
  /** True while the exit animation is running. */
  closing: boolean;
}

export function usePresence(open: boolean, exitMs = 180): Presence {
  const [mounted, setMounted] = useState(open);
  const [closing, setClosing] = useState(false);
  const timerRef = useRef(0);

  useEffect(() => {
    window.clearTimeout(timerRef.current);
    if (open) {
      setMounted(true);
      setClosing(false);
      return;
    }
    if (!mounted) return;
    setClosing(true);
    timerRef.current = window.setTimeout(() => {
      setMounted(false);
      setClosing(false);
    }, exitMs);
    return () => window.clearTimeout(timerRef.current);
  }, [open, mounted, exitMs]);

  return { mounted, closing };
}
