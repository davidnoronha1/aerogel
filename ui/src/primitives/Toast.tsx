import { cx } from "../cx";
import styles from "./Toast.module.css";

export interface ToastProps {
  id?: string;
  message: string;
  kind?: "ok" | "err";
  show: boolean;
}

export function Toast({ id, message, kind = "ok", show }: ToastProps) {
  return (
    <div id={id} class={cx(styles.toast, styles[kind], show && styles.show)} role="status">
      {message}
    </div>
  );
}
