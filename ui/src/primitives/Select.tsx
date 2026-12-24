import type { SelectHTMLAttributes } from "preact";
import { cx } from "../cx";
import styles from "./Select.module.css";

export interface SelectOption {
  value: string;
  label: string;
}

export interface SelectProps extends Omit<SelectHTMLAttributes<HTMLSelectElement>, "onChange" | "value" | "ref" | "role"> {
  options: SelectOption[];
  value?: string;
  onChange?: (value: string) => void;
  disabled?: boolean;
}

/**
 * Accessible native <select> styled with design tokens.
 * Keeps native form/DOM semantics (e.g. direct `.value` assignment in E2E tests and OS menus).
 */
export function Select({ options, onChange, class: extra, className, ...props }: SelectProps) {
  return (
    <select
      class={cx(
        styles.select,
        typeof extra === "string" ? extra : undefined,
        typeof className === "string" ? className : undefined,
      )}
      {...(props as SelectHTMLAttributes<HTMLSelectElement>)}
      onChange={(e) => onChange?.(e.currentTarget.value)}
    >
      {options.map((o) => (
        <option key={o.value} value={o.value}>
          {o.label}
        </option>
      ))}
    </select>
  );
}
