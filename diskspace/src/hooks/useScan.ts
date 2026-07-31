import { useCallback, useEffect, useRef, useState } from "react";
import { scanStep, startScan } from "../services/diskscan";

export interface ScanProgress {
  done: boolean;
  filesScanned: number;
  dirsScanned: number;
  bytesScanned: number;
  currentPath: string;
}

const POLL_INTERVAL_MS = 200;
// Refetch the visible tree every 3rd poll (~600ms) while scanning — bounded to the
// active-scan window only, not sustained/indefinite polling.
const REFRESH_EVERY_N_POLLS = 3;

export function useScan() {
  const [progress, setProgress] = useState<ScanProgress | null>(null);
  const [scanning, setScanning] = useState(false);
  const [scanError, setScanError] = useState<string | null>(null);
  // Bumped whenever the frontend should refetch the currently-visible tree node(s).
  const [refreshTick, setRefreshTick] = useState(0);

  const pollCountRef = useRef(0);
  const intervalRef = useRef<number | null>(null);

  const stopPolling = useCallback(() => {
    if (intervalRef.current !== null) {
      window.clearInterval(intervalRef.current);
      intervalRef.current = null;
    }
  }, []);

  const poll = useCallback(async () => {
    try {
      const p = await scanStep();
      setProgress(p);
      pollCountRef.current += 1;
      if (p.done || pollCountRef.current % REFRESH_EVERY_N_POLLS === 0) {
        setRefreshTick((t) => t + 1);
      }
      if (p.done) {
        setScanning(false);
        stopPolling();
      }
    } catch (e) {
      setScanError(e instanceof Error ? e.message : String(e));
      setScanning(false);
      stopPolling();
    }
  }, [stopPolling]);

  const begin = useCallback(
    async (path: string): Promise<boolean> => {
      stopPolling();
      setScanError(null);
      setProgress(null);
      pollCountRef.current = 0;

      const ack = await startScan(path);
      if (!ack.ok) {
        setScanError(ack.error || "Failed to start scan");
        return false;
      }

      setScanning(true);
      setRefreshTick((t) => t + 1); // paint the (still empty) root immediately
      intervalRef.current = window.setInterval(poll, POLL_INTERVAL_MS);
      return true;
    },
    [poll, stopPolling],
  );

  // Stop polling on unmount — the whole point of this design is that polling
  // never runs longer than an active scan.
  useEffect(() => stopPolling, [stopPolling]);

  return { progress, scanning, scanError, refreshTick, begin };
}
