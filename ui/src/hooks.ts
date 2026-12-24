import type { RefObject } from "preact";
import { useLayoutEffect, useRef } from "preact/hooks";

/**
 * Listens on `target` (an EventTarget, or a ref to an element) while mounted.
 * The handler may change on every render; the listener is added once and always calls the latest one.
 */
export function useEvent<K extends keyof WindowEventMap>(
  target: Window | Document | RefObject<HTMLElement | null>,
  type: K | string,
  handler: (event: any) => void,
  options?: AddEventListenerOptions | boolean,
): void {
  const latest = useRef(handler);
  latest.current = handler;
  useLayoutEffect(() => {
    const el = "current" in target ? target.current : target;
    if (!el) return undefined;
    const listener = (e: Event) => latest.current(e);
    el.addEventListener(type, listener, options);
    return () => el.removeEventListener(type, listener, options);
  }, []);
}
