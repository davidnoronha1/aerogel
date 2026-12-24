import type { JSX } from "preact";
import { useEffect, useRef, useState } from "preact/hooks";
import { Kbd } from "./Kbd";
import { Popover } from "./Popover";
import styles from "./CommandPalette.module.css";

export interface CommandPaletteProps<T> {
  items: T[];
  getKey: (item: T) => string | number;
  filter: (item: T, query: string) => boolean;
  renderItem: (item: T, active: boolean) => JSX.Element;
  onSelect: (item: T) => void;
  trigger: (open: boolean, toggle: () => void) => JSX.Element;
  placeholder?: string;
  emptyText?: string;
  maxResults?: number;
  shortcutKeys?: string[];
  width?: number | string;
  class?: string;
}

/** Reusable filtered command/search popup backed by Radix Popover with keyboard navigation. */
export function CommandPalette<T>({
  items,
  getKey,
  filter,
  renderItem,
  onSelect,
  trigger,
  placeholder = "Search…",
  emptyText = "No matching items",
  maxResults = 10,
  shortcutKeys = ["f", "k"],
  width = 360,
  class: extra,
}: CommandPaletteProps<T>) {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [selected, setSelected] = useState(0);
  const inputRef = useRef<HTMLInputElement>(null);

  const toggle = () => {
    setQuery("");
    setSelected(0);
    setOpen((prev) => !prev);
  };

  useEffect(() => {
    if (!shortcutKeys.length) return undefined;
    const onKeyDown = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && shortcutKeys.includes(e.key.toLowerCase())) {
        e.preventDefault();
        toggle();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [shortcutKeys.join(",")]);

  const trimmed = query.trim();
  const results = (trimmed ? items.filter((item) => filter(item, trimmed)) : items).slice(0, maxResults);

  const choose = (item: T) => {
    onSelect(item);
    setOpen(false);
  };

  const onInputKeyDown = (e: KeyboardEvent) => {
    const count = Math.max(1, results.length);
    if (e.key === "ArrowDown") {
      setSelected((s) => (s + 1) % count);
      e.preventDefault();
    } else if (e.key === "ArrowUp") {
      setSelected((s) => (s - 1 + count) % count);
      e.preventDefault();
    } else if (e.key === "Enter" && results[selected]) {
      choose(results[selected]);
      e.preventDefault();
    }
  };

  return (
    <Popover
      open={open}
      onOpenChange={(next) => {
        if (next) {
          setQuery("");
          setSelected(0);
        }
        setOpen(next);
      }}
      trigger={trigger(open, toggle)}
      class={extra}
      onOpenAutoFocus={(e) => {
        e.preventDefault();
        inputRef.current?.focus();
      }}
    >
      <div style={{ width: typeof width === "number" ? `${width}px` : width, maxWidth: "calc(100vw - 32px)" }}>
        <div class={styles.inputWrap}>
          <input
            ref={inputRef}
            class={styles.input}
            type="text"
            placeholder={placeholder}
            value={query}
            onInput={(e) => {
              setQuery(e.currentTarget.value);
              setSelected(0);
            }}
            onKeyDown={onInputKeyDown}
          />
          <Kbd>ESC</Kbd>
        </div>
        <div class={styles.results} role="listbox">
          {results.length === 0 ? (
            <div class={styles.empty}>{emptyText}</div>
          ) : (
            results.map((item, i) => (
              <div
                key={getKey(item)}
                role="option"
                aria-selected={i === selected}
                class={styles.item}
                onClick={() => choose(item)}
                onMouseEnter={() => setSelected(i)}
              >
                {renderItem(item, i === selected)}
              </div>
            ))
          )}
        </div>
      </div>
    </Popover>
  );
}
