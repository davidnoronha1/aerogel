// Re-export signals separately so apps without live state don't pull them in.
export { signal, effect, batch, computed, type Signal, type ReadonlySignal } from "@preact/signals";
