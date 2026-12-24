import { Flex, IconButton, Text } from "@radix-ui/themes";
import { X } from "lucide-preact";
import type { ComponentChildren } from "preact";
import { cx } from "../cx";
import styles from "./TitleBar.module.css";

export interface TitleBarProps {
  title: string;
  titleId?: string;
  subtitle?: string;
  subtitleId?: string;
  start?: ComponentChildren;
  children?: ComponentChildren;
  onClose?: () => void;
  class?: string;
}

/**
 * The client-side title bar. The apps draw it because compositors such as niri with
 * `prefer-no-csd` leave app windows without one. `onClose` defaults to closing the window.
 */
export function TitleBar({ title, titleId, subtitle, subtitleId, start, children, onClose, class: extra }: TitleBarProps) {
  return (
    <header class={cx(styles.bar, extra)}>
      {start}
      <Flex align="baseline" gap="2" flexGrow="1" minWidth="0">
        <Text id={titleId} size="2" weight="bold" truncate title={title}>
          {title}
        </Text>
        {subtitle && (
          <Text id={subtitleId} size="1" color="gray" wrap="nowrap">
            {subtitle}
          </Text>
        )}
      </Flex>
      <Flex wrap="wrap" align="center" gap="2">
        {children}
        <IconButton
          variant="soft"
          color="gray"
          size="1"
          className={styles.close}
          title="Close window"
          aria-label="Close window"
          onClick={onClose || (() => window.close())}
        >
          <X size={14} />
        </IconButton>
      </Flex>
    </header>
  );
}
