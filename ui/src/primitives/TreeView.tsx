import { ChevronRight } from "lucide-preact";
import type { ComponentChildren } from "preact";
import { cx } from "../cx";
import styles from "./TreeView.module.css";

export interface TreeBranchProps {
  label: ComponentChildren;
  icon?: ComponentChildren;
  /** Shown at the end of the row: a count, a size. */
  badge?: ComponentChildren;
  title?: string;
  selected?: boolean;
  expanded?: boolean;
  /** Leave out for a leaf, which has no arrow. */
  onToggle?: () => void;
  /** Leave out to toggle by clicking anywhere on the row. */
  onClick?: () => void;
  onDblClick?: () => void;
  children?: ComponentChildren;
}

/** One row of a tree, with its children below it while expanded. */
export function TreeBranch({
  label,
  icon,
  badge,
  title,
  selected,
  expanded,
  onToggle,
  onClick = onToggle,
  onDblClick,
  children,
}: TreeBranchProps) {
  return (
    <div>
      <div class={cx(styles.row, selected && styles.selected)}>
        {onToggle ? (
          <button
            type="button"
            class={styles.toggle}
            aria-expanded={!!expanded}
            aria-label={expanded ? "Collapse" : "Expand"}
            onClick={onToggle}
          >
            <ChevronRight size={12} />
          </button>
        ) : (
          <span class={styles.toggle} />
        )}
        <button type="button" class={styles.main} title={title} onClick={onClick} onDblClick={onDblClick}>
          {icon}
          <span class={styles.label}>{label}</span>
          <span class={styles.badge}>{badge}</span>
        </button>
      </div>
      {expanded && <div class={styles.children}>{children}</div>}
    </div>
  );
}
