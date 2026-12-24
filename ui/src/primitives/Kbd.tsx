import type { ComponentChildren } from "preact";
import styles from "./Kbd.module.css";

/** A keyboard key or shortcut. */
export function Kbd({ children }: { children: ComponentChildren }) {
  return <kbd class={styles.kbd}>{children}</kbd>;
}
