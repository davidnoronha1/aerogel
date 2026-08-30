import { humanSize } from "../lib/format";

export interface ScanStatusBarProps {
  path?: string | null;
  itemsCount?: number;
  totalSize?: number;
}

export default function ScanStatusBar({ path, itemsCount, totalSize }: ScanStatusBarProps) {
  return (
    <div className="scan-status-container">
      <div className="scan-status-bar">
        <div className="scan-status-bar__info">
          <span className="scan-status-bar__dot" aria-hidden="true" />
          <span className="scan-status-bar__label">Scanning filesystem…</span>
          {path && <span className="scan-status-bar__path">{path}</span>}
        </div>
        {itemsCount !== undefined && itemsCount > 0 && (
          <div className="scan-status-bar__stats">
            <span>{itemsCount} items</span>
            {totalSize !== undefined && totalSize > 0 && (
              <span>· {humanSize(totalSize)}</span>
            )}
          </div>
        )}
      </div>
      <div className="scan-progress-track">
        <div className="scan-progress-bar" />
      </div>
    </div>
  );
}
