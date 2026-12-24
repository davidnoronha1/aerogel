import type { ComponentChildren, JSX } from "preact";
import * as RadixPopover from "@radix-ui/react-popover";
import { cx } from "../cx";
import styles from "./Popover.module.css";

export interface PopoverProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  trigger: JSX.Element;
  children: ComponentChildren;
  align?: "start" | "center" | "end";
  sideOffset?: number;
  class?: string;
  onOpenAutoFocus?: (event: Event) => void;
}

/** Accessible popover powered by @radix-ui/react-popover (click-outside, Escape, positioning, portal). */
export function Popover({
  open,
  onOpenChange,
  trigger,
  children,
  align = "end",
  sideOffset = 6,
  class: extra,
  onOpenAutoFocus,
}: PopoverProps) {
  return (
    <RadixPopover.Root open={open} onOpenChange={onOpenChange}>
      <RadixPopover.Trigger asChild>{trigger}</RadixPopover.Trigger>
      <RadixPopover.Portal>
        <RadixPopover.Content
          align={align}
          sideOffset={sideOffset}
          className={cx(styles.popover, extra)}
          onOpenAutoFocus={onOpenAutoFocus}
        >
          {children}
        </RadixPopover.Content>
      </RadixPopover.Portal>
    </RadixPopover.Root>
  );
}
