import type { InputHTMLAttributes } from "preact";
import { forwardRef } from "preact/compat";
import { cx } from "../cx";
import styles from "./Input.module.css";

export interface InputProps extends Omit<InputHTMLAttributes<HTMLInputElement>, "type" | "ref" | "role"> {
  type?: "text" | "password" | "search" | "email" | "url" | "tel" | "number";
}

export const Input = forwardRef<HTMLInputElement, InputProps>(function Input(
  { class: extra, className, type = "text", ...props },
  ref,
) {
  const inputProps = {
    ...props,
    type,
    class: cx(
      styles.input,
      typeof extra === "string" ? extra : undefined,
      typeof className === "string" ? className : undefined,
    ),
  } as InputHTMLAttributes<HTMLInputElement>;
  return <input ref={ref} {...inputProps} />;
});
