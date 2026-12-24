import * as RadixSwitch from "@radix-ui/react-switch";
import { cx } from "../cx";
import styles from "./Switch.module.css";

export interface SwitchProps {
  checked: boolean;
  onCheckedChange: (checked: boolean) => void;
  disabled?: boolean;
  title?: string;
  id?: string;
  class?: string;
  "aria-label"?: string;
}

export function Switch({ checked, onCheckedChange, disabled, title, id, class: extra, "aria-label": ariaLabel }: SwitchProps) {
  return (
    <RadixSwitch.Root
      id={id}
      checked={checked}
      onCheckedChange={onCheckedChange}
      disabled={disabled}
      title={title}
      aria-label={ariaLabel}
      className={cx(styles.switch, extra)}
    >
      <RadixSwitch.Thumb className={styles.thumb} />
    </RadixSwitch.Root>
  );
}
