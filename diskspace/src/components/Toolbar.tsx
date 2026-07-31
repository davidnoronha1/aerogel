import { useCallback, useState } from "react";
import { getNodePath, moveToTrash, openWithDefaultApp, revealInFileManager } from "../services/diskscan";
import type { TreeNodeChild } from "../services/diskscan";

export interface ToolbarProps {
  hovered: TreeNodeChild | null;
  onTrashed: (nodeId: number) => void;
}

// Acts on whichever node the mouse is currently over in the treemap. Resolves the
// real filesystem path on demand (get_node_path) rather than trusting any cached
// value — the tree doesn't mutate mid-session in v1, so this is cheap and safe.
export default function Toolbar({ hovered, onTrashed }: ToolbarProps) {
  const [busy, setBusy] = useState(false);
  const [confirmingTrash, setConfirmingTrash] = useState(false);
  const [message, setMessage] = useState<string | null>(null);

  const withPath = useCallback(
    async (fn: (path: string) => Promise<{ ok: boolean; error: string }>) => {
      if (!hovered || hovered.isAggregate) return;
      setBusy(true);
      setMessage(null);
      try {
        const resolved = await getNodePath(hovered.nodeId);
        if (!resolved.ok) {
          setMessage("Could not resolve path for this item");
          return;
        }
        const result = await fn(resolved.path);
        if (!result.ok) setMessage(result.error || "Operation failed");
      } finally {
        setBusy(false);
      }
    },
    [hovered],
  );

  const disabled = !hovered || hovered.isAggregate || busy;

  return (
    <div className="toolbar-actions">
      <button disabled={disabled} onClick={() => withPath(revealInFileManager)}>
        Reveal
      </button>
      <button disabled={disabled} onClick={() => withPath(openWithDefaultApp)}>
        Open
      </button>
      {!confirmingTrash ? (
        <button disabled={disabled} className="toolbar-actions__danger" onClick={() => setConfirmingTrash(true)}>
          Move to Trash
        </button>
      ) : (
        <span className="toolbar-actions__confirm">
          Delete "{hovered?.name}"?
          <button
            className="toolbar-actions__danger"
            onClick={async () => {
              const id = hovered?.nodeId;
              await withPath(moveToTrash);
              setConfirmingTrash(false);
              if (id !== undefined) onTrashed(id);
            }}
          >
            Confirm
          </button>
          <button onClick={() => setConfirmingTrash(false)}>Cancel</button>
        </span>
      )}
      {message && <span className="toolbar-actions__message">{message}</span>}
    </div>
  );
}
