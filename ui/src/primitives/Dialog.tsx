import type { ComponentChildren } from "preact";
import * as RadixDialog from "@radix-ui/react-dialog";
import { cx } from "../cx";
import { Button } from "./Button";
import styles from "./Dialog.module.css";

export interface DialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title?: string;
  description?: string;
  children?: ComponentChildren;
  class?: string;
}

/** Accessible modal dialog powered by @radix-ui/react-dialog (focus trap, Escape, backdrop, return focus). */
export function Dialog({ open, onOpenChange, title, description, children, class: extra }: DialogProps) {
  return (
    <RadixDialog.Root open={open} onOpenChange={onOpenChange}>
      <RadixDialog.Portal>
        <RadixDialog.Overlay className={styles.backdrop} />
        <RadixDialog.Content className={cx(styles.dialog, extra)}>
          {title && <RadixDialog.Title className={styles.title}>{title}</RadixDialog.Title>}
          {description && <RadixDialog.Description className={styles.description}>{description}</RadixDialog.Description>}
          {children}
        </RadixDialog.Content>
      </RadixDialog.Portal>
    </RadixDialog.Root>
  );
}

/** The row of buttons at the bottom of a Dialog. */
export function DialogButtons({ children }: { children: ComponentChildren }) {
  return <div class={styles.buttons}>{children}</div>;
}

export interface ModalButton {
  id: string;
  label: string;
  primary?: boolean;
  danger?: boolean;
}

export interface ModalProps {
  title: string;
  message: string;
  buttons: ModalButton[];
  onChoose: (id: string) => void;
}

/** Convenience confirmation/choice modal backed by Dialog. Escape and backdrop click choose "cancel". */
export function Modal({ title, message, buttons, onChoose }: ModalProps) {
  return (
    <Dialog
      open
      onOpenChange={(next) => {
        if (!next) onChoose("cancel");
      }}
      title={title}
      description={message}
    >
      <DialogButtons>
        {buttons.map((b) => (
          <Button
            key={b.id}
            variant={b.danger ? "danger" : b.primary ? "primary" : undefined}
            onClick={() => onChoose(b.id)}
          >
            {b.label}
          </Button>
        ))}
      </DialogButtons>
    </Dialog>
  );
}
