import type { JSX } from "preact";
import * as RadixSelect from "@radix-ui/react-select";
import { cx } from "../cx";
import styles from "./ListboxSelect.module.css";

export interface ListboxSelectOption {
  value: string;
  label: string;
  description?: string;
  leading?: JSX.Element;
}

export interface ListboxSelectProps {
  value: string;
  onChange: (value: string) => void;
  options: ListboxSelectOption[];
  trigger: JSX.Element;
  title?: string;
  sideOffset?: number;
  align?: "start" | "center" | "end";
  class?: string;
}

/**
 * Rich custom dropdown listbox powered by @radix-ui/react-select.
 * Provides full keyboard navigation, typeahead, aria-selected, Escape handling, and portaling.
 */
export function ListboxSelect({
  value,
  onChange,
  options,
  trigger,
  title,
  sideOffset = 6,
  align = "end",
  class: extra,
}: ListboxSelectProps) {
  return (
    <RadixSelect.Root value={value} onValueChange={onChange}>
      <RadixSelect.Trigger asChild>{trigger}</RadixSelect.Trigger>
      <RadixSelect.Portal>
        <RadixSelect.Content
          position="popper"
          sideOffset={sideOffset}
          align={align}
          className={cx(styles.content, extra)}
        >
          <RadixSelect.Viewport className={styles.viewport}>
            {title && <div class={styles.title}>{title}</div>}
            {options.map((opt) => (
              <RadixSelect.Item key={opt.value} value={opt.value} className={styles.item}>
                <div class={styles.option}>
                  {opt.leading}
                  <div class={styles.text}>
                    <RadixSelect.ItemText>{opt.label}</RadixSelect.ItemText>
                    {opt.description && (
                      <span class={styles.description}>
                        {opt.description}
                      </span>
                    )}
                  </div>
                </div>
                <RadixSelect.ItemIndicator className={styles.check}>
                  ✓
                </RadixSelect.ItemIndicator>
              </RadixSelect.Item>
            ))}
          </RadixSelect.Viewport>
        </RadixSelect.Content>
      </RadixSelect.Portal>
    </RadixSelect.Root>
  );
}
