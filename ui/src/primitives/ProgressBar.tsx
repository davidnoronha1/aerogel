import { cx } from "../cx";
import styles from "./ProgressBar.module.css";

export interface ProgressBarProps {
  value?: number;
  pulsate?: boolean;
  thin?: boolean;
  class?: string;
  "aria-label"?: string;
}

export function ProgressBar({ value = 0, pulsate = false, thin = false, class: extra, "aria-label": ariaLabel }: ProgressBarProps) {
  const pct = Math.max(0, Math.min(100, value));
  return (
    <div
      class={cx(styles.track, thin && styles.thin, pulsate && styles.pulsate, extra)}
      role="progressbar"
      aria-label={ariaLabel}
      aria-valuemin={0}
      aria-valuemax={100}
      aria-valuenow={pulsate ? undefined : Math.round(pct)}
    >
      <div class={styles.fill} style={pulsate ? undefined : { width: `${pct}%` }} />
    </div>
  );
}
