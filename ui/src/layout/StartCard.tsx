import type { ComponentChildren } from "preact";
import { cx } from "../cx";
import styles from "./StartCard.module.css";

export interface StartCardProps {
  title: string;
  titleId?: string;
  subtitle?: string;
  icon?: ComponentChildren;
  actions?: ComponentChildren;
  children?: ComponentChildren;
  recents?: ComponentChildren;
  recentsTitle?: string;
  error?: ComponentChildren;
  class?: string;
}

/** Shared entry/start screen card pattern used by diskspace, md-wallpaper, and md-pdf. */
export function StartCard({
  title,
  titleId,
  subtitle,
  icon,
  actions,
  children,
  recents,
  recentsTitle = "Recent",
  error,
  class: extra,
}: StartCardProps) {
  return (
    <section class={cx(styles.card, extra)} aria-labelledby={titleId}>
      <div class={styles.header}>
        {icon}
        <div>
          <h1 id={titleId} class={styles.title}>
            {title}
          </h1>
          {subtitle && <p class={styles.subtitle}>{subtitle}</p>}
        </div>
      </div>
      {actions && <div class={styles.actions}>{actions}</div>}
      {children}
      {recents && (
        <div class={styles.recents}>
          <h2 class={styles.recentsTitle}>{recentsTitle}</h2>
          {recents}
        </div>
      )}
      {error}
    </section>
  );
}
