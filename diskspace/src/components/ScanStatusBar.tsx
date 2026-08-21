// Visible only while a scan is running. There is no live progress to show —
// start_scan's promise doesn't resolve until the whole walk is done (see
// useScan.ts) — so this is deliberately just an indeterminate spinner; the
// tree itself fills in incrementally via useScan's own refresh timer.
export default function ScanStatusBar() {
  return (
    <div className="scan-status-bar">
      <span className="scan-status-bar__spinner" aria-hidden="true" />
      <span>Scanning…</span>
    </div>
  );
}
