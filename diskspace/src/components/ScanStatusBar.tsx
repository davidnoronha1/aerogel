import type { ScanProgress } from "../hooks/useScan";
import { humanSize } from "../lib/format";

export interface ScanStatusBarProps {
  progress: ScanProgress;
}

// Visible only while scanning — vanishes the instant scan_progress.done flips true,
// at which point polling has already stopped (see useScan.ts).
export default function ScanStatusBar({ progress }: ScanStatusBarProps) {
  return (
    <div className="scan-status-bar">
      <span className="scan-status-bar__spinner" aria-hidden="true" />
      <span>
        Scanning… {progress.filesScanned.toLocaleString()} files, {progress.dirsScanned.toLocaleString()} dirs,{" "}
        {humanSize(progress.bytesScanned)}
      </span>
      <span className="scan-status-bar__path" title={progress.currentPath}>
        {progress.currentPath}
      </span>
    </div>
  );
}
