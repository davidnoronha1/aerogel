import { useCallback, useEffect, useRef, useState } from "react";
import { scanDirectory } from "../services/diskscan";

// How often to refetch the visible tree while a scan is running. start_scan's
// promise only resolves once the whole walk is done (see diskscan.ts) — the
// backend has no progress to poll — so incremental fill-in comes from calling
// get_tree_node ourselves on a timer instead. That call is a normal fast
// synchronous RPC and safe to run concurrently with an in-progress scan (see
// scan.c's per-scan mutex), so this costs nothing the scan wasn't already
// paying for.
const REFRESH_INTERVAL_MS = 500;

export function useScan() {
  const [scanning, setScanning] = useState(false);
  const [scanError, setScanError] = useState<string | null>(null);
  // Bumped whenever the frontend should refetch the currently-visible tree node(s).
  const [refreshTick, setRefreshTick] = useState(0);

  const intervalRef = useRef<number | null>(null);

  const stopRefresh = useCallback(() => {
    if (intervalRef.current !== null) {
      window.clearInterval(intervalRef.current);
      intervalRef.current = null;
    }
  }, []);

  // Fire-and-forget: start_scan's promise doesn't resolve until the whole walk is
  // done, so awaiting it here would block the caller from showing the tree until
  // scanning finishes — exactly the "watch it fill in live" UX this app wants.
  // The caller shows the (empty) tree immediately; success/failure surfaces later
  // through `scanning`/`scanError` state instead of a return value.
  const begin = useCallback(
    (path: string) => {
      stopRefresh();
      setScanError(null);
      setScanning(true);
      setRefreshTick((t) => t + 1); // paint the (still empty) root immediately
      intervalRef.current = window.setInterval(() => setRefreshTick((t) => t + 1), REFRESH_INTERVAL_MS);

      scanDirectory(path)
        .then((result) => {
          if (!result.ok) setScanError("Failed to scan directory");
        })
        .catch((e) => setScanError(e instanceof Error ? e.message : String(e)))
        .finally(() => {
          stopRefresh();
          setScanning(false);
          setRefreshTick((t) => t + 1); // final, complete refresh
        });
    },
    [stopRefresh],
  );

  // Stop refreshing on unmount — the whole point of this design is that it
  // never runs longer than an active scan.
  useEffect(() => stopRefresh, [stopRefresh]);

  return { scanning, scanError, refreshTick, begin };
}
