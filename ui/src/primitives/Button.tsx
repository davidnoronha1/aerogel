import type { ComponentProps } from "preact";
import { forwardRef } from "preact/compat";
import { cx } from "../cx";
import styles from "./Button.module.css";

export type ButtonVariant = "default" | "primary" | "ghost" | "danger" | "icon";

export interface ButtonProps extends Omit<ComponentProps<"button">, "type" | "ref"> {
  variant?: ButtonVariant;
  active?: boolean;
  type?: "button" | "submit" | "reset";
  disabled?: boolean;
}

export const Button = forwardRef<HTMLButtonElement, ButtonProps>(function Button(
  { variant, active, class: extra, className, type = "button", ...props },
  ref,
) {
  const cls = cx(
    styles.button,
    variant && variant !== "default" && styles[variant],
    active && styles.active,
    typeof extra === "string" ? extra : undefined,
    typeof className === "string" ? className : undefined,
  );
  return <button ref={ref} type={type} class={cls} {...props} />;
});

export const IconButton = forwardRef<HTMLButtonElement, Omit<ButtonProps, "variant">>(function IconButton(props, ref) {
  return <Button ref={ref} variant="icon" {...props} />;
});
