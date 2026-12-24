import type { ComponentChildren } from "preact";
import { cx } from "../cx";
import styles from "./Toolbar.module.css";

export interface ToolbarProps {
  children?: ComponentChildren;
  class?: string;
}

export function Toolbar({ children, class: extra }: ToolbarProps) {
  return <div class={cx(styles.toolbar, extra)}>{children}</div>;
}
