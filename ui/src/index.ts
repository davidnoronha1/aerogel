// Aerogel's Preact + Radix UI components. Each one imports its own CSS module, and the design
// tokens come with this file, so an app that uses a component needs no stylesheet from here.
// base.css, a page reset, is separate because an app may not own its whole page.

import "./tokens.css";

export { cx } from "./cx";
export { useEvent } from "./hooks";

export { Button, IconButton, type ButtonProps, type ButtonVariant } from "./primitives/Button";
export { Input, type InputProps } from "./primitives/Input";
export { Switch, type SwitchProps } from "./primitives/Switch";
export {
  Select,
  type SelectProps,
  type SelectOption,
} from "./primitives/Select";
export { ListboxSelect, type ListboxSelectProps, type ListboxSelectOption } from "./primitives/ListboxSelect";
export { Kbd } from "./primitives/Kbd";
export { Dialog, DialogButtons, Modal, type DialogProps, type ModalProps, type ModalButton } from "./primitives/Dialog";
export { Popover, type PopoverProps } from "./primitives/Popover";
export { CommandPalette, type CommandPaletteProps } from "./primitives/CommandPalette";
export { Toast, type ToastProps } from "./primitives/Toast";
export { ProgressBar, type ProgressBarProps } from "./primitives/ProgressBar";
export { TreeBranch, type TreeBranchProps } from "./primitives/TreeView";

export { TitleBar, type TitleBarProps } from "./layout/TitleBar";
export { Toolbar, type ToolbarProps } from "./layout/Toolbar";
export { StartCard, type StartCardProps } from "./layout/StartCard";
