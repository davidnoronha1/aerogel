import type { ComponentChildren } from "preact";
import { cx } from "../cx";
import { Button } from "../primitives/Button";
import styles from "./TitleBar.module.css";

export interface TitleBarProps {
  title: string;
  titleId?: string;
  subtitle?: string;
  subtitleId?: string;
  start?: ComponentChildren;
  children?: ComponentChildren;
  onClose?: () => void;
  class?: string;
}

/**
 * The client-side title bar. The apps draw it because compositors such as niri with
 * `prefer-no-csd` leave app windows without one. `onClose` defaults to closing the window.
 */
export function TitleBar({ title, titleId, subtitle, subtitleId, start, children, onClose, class: extra }: TitleBarProps) {
  return (
    <header class={cx(styles.bar, extra)}>
      {start}
      <div class={styles.title}>
        <span id={titleId} class={styles.main} title={title}>
          {title}
        </span>
        {subtitle && (
          <span id={subtitleId} class={styles.sub}>
            {subtitle}
          </span>
        )}
      </div>
      <div class={styles.controls}>
        {children}
        <Button
          variant="ghost"
          class={styles.close}
          title="Close window"
          aria-label="Close window"
          onClick={onClose || (() => window.close())}
        >
          ✕
        </Button>
      </div>
    </header>
  );
}
