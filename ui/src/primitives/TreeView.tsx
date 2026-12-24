import type { ComponentChildren } from "preact";
import { cx } from "../cx";
import styles from "./TreeView.module.css";

export interface TreeBranchProps {
  label: ComponentChildren;
  expanded: boolean;
  onToggle: () => void;
  onClick?: () => void;
  selected?: boolean;
  badge?: ComponentChildren;
  children?: ComponentChildren;
  class?: string;
}

/** Generic expandable tree branch primitive; apps pass their own child rendering. */
export function TreeBranch({
  label,
  expanded,
  onToggle,
  onClick,
  selected = false,
  badge,
  children,
  class: extra,
}: TreeBranchProps) {
  return (
    <div class={cx(styles.branch, extra)}>
      <button
        type="button"
        class={cx(styles.row, selected && styles.selected)}
        aria-expanded={expanded}
        onClick={() => {
          onToggle();
          onClick?.();
        }}
      >
        <span class={cx(styles.chevron, expanded && styles.chevronOpen)} aria-hidden="true">
          ▶
        </span>
        <span class={styles.label}>
          {label}
        </span>
        {badge !== undefined && badge !== null && badge}
      </button>
      {expanded && <div class={styles.children}>{children}</div>}
    </div>
  );
}
