import { useState, useRef, useEffect, useCallback, useMemo } from "react";
import { openNodeWithDefaultApp, type TreeNodeChild } from "../services/diskscan";
import { humanSize } from "../lib/format";

export interface SearchBarProps {
  children: TreeNodeChild[];
  onZoomToChild: (child: TreeNodeChild) => void;
}

export default function SearchBar({ children, onZoomToChild }: SearchBarProps) {
  const [isOpen, setIsOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [selectedIndex, setSelectedIndex] = useState(0);

  const containerRef = useRef<HTMLDivElement>(null);
  const inputRef = useRef<HTMLInputElement>(null);

  const filtered = useMemo(() => {
    if (!query.trim()) return children.slice(0, 8);
    const q = query.toLowerCase();
    return children
      .filter((c) => !c.isAggregate && c.name.toLowerCase().includes(q))
      .slice(0, 10);
  }, [children, query]);

  const handleOpen = useCallback(() => {
    setIsOpen(true);
    setQuery("");
    setSelectedIndex(0);
    setTimeout(() => inputRef.current?.focus(), 50);
  }, []);

  const handleClose = useCallback(() => {
    setIsOpen(false);
    setQuery("");
  }, []);

  const handleSelect = useCallback(
    (child: TreeNodeChild) => {
      onZoomToChild(child);
      handleClose();
    },
    [onZoomToChild, handleClose],
  );

  // Keyboard navigation & global shortcut (Cmd/Ctrl + F or Cmd/Ctrl + K)
  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && (e.key === "f" || e.key === "k")) {
        e.preventDefault();
        if (isOpen) {
          handleClose();
        } else {
          handleOpen();
        }
      } else if (e.key === "Escape" && isOpen) {
        handleClose();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [isOpen, handleOpen, handleClose]);

  // Click outside to close
  useEffect(() => {
    if (!isOpen) return;
    const onClickOutside = (e: MouseEvent) => {
      if (containerRef.current && !containerRef.current.contains(e.target as Node)) {
        handleClose();
      }
    };
    document.addEventListener("mousedown", onClickOutside);
    return () => document.removeEventListener("mousedown", onClickOutside);
  }, [isOpen, handleClose]);

  const handleInputKeyDown = (e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.key === "ArrowDown") {
      e.preventDefault();
      setSelectedIndex((prev) => (prev + 1) % Math.max(1, filtered.length));
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      setSelectedIndex((prev) => (prev - 1 + filtered.length) % Math.max(1, filtered.length));
    } else if (e.key === "Enter") {
      e.preventDefault();
      if (filtered[selectedIndex]) {
        handleSelect(filtered[selectedIndex]);
      }
    }
  };

  const handleItemDoubleClick = (item: TreeNodeChild) => {
    if (!item.isDir && !item.isArchive) {
      openNodeWithDefaultApp(item.nodeId);
      handleClose();
    }
  };

  return (
    <div className="search-bar-container" ref={containerRef}>
      <button
        type="button"
        className={`search-trigger-btn ${isOpen ? "search-trigger-btn--active" : ""}`}
        onClick={isOpen ? handleClose : handleOpen}
        title="Quick search in current folder (⌘F / Ctrl+F)"
        aria-label="Search"
      >
        <svg
          className="search-trigger-btn__icon"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          strokeWidth="2"
          strokeLinecap="round"
          strokeLinejoin="round"
        >
          <circle cx="11" cy="11" r="8" />
          <line x1="21" y1="21" x2="16.65" y2="16.65" />
        </svg>
        <span className="search-trigger-btn__text">Search</span>
        <kbd className="search-trigger-btn__shortcut">⌘F</kbd>
      </button>

      {isOpen && (
        <div className="search-popup">
          <div className="search-popup__input-wrap">
            <svg
              className="search-popup__search-icon"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="2"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <circle cx="11" cy="11" r="8" />
              <line x1="21" y1="21" x2="16.65" y2="16.65" />
            </svg>
            <input
              ref={inputRef}
              className="search-popup__input"
              type="text"
              placeholder="Type to search entries in view..."
              value={query}
              onChange={(e) => {
                setQuery(e.target.value);
                setSelectedIndex(0);
              }}
              onKeyDown={handleInputKeyDown}
            />
            <span className="search-popup__esc">ESC</span>
          </div>

          <div className="search-popup__results">
            {filtered.length === 0 ? (
              <div className="search-popup__empty">No matching files or folders</div>
            ) : (
              filtered.map((item, idx) => (
                <div
                  key={item.nodeId}
                  className={`search-popup__item ${idx === selectedIndex ? "search-popup__item--selected" : ""}`}
                  onClick={() => handleSelect(item)}
                  onDoubleClick={() => handleItemDoubleClick(item)}
                  onMouseEnter={() => setSelectedIndex(idx)}
                  title={item.isArchive ? `Archive: ${item.name}` : item.isDir ? `Folder: ${item.name}` : `${item.name}\nDouble-click to open`}
                >
                  <span className="search-popup__item-type" aria-hidden="true">
                    {item.isArchive ? (
                      <span style={{ fontSize: "14px", lineHeight: "1" }}>📦</span>
                    ) : item.isDir ? (
                      <svg
                        className="search-popup__item-svg"
                        viewBox="0 0 24 24"
                        fill="none"
                        stroke="currentColor"
                        strokeWidth="2"
                        strokeLinecap="round"
                        strokeLinejoin="round"
                      >
                        <path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z" />
                      </svg>
                    ) : (
                      <svg
                        className="search-popup__item-svg"
                        viewBox="0 0 24 24"
                        fill="none"
                        stroke="currentColor"
                        strokeWidth="2"
                        strokeLinecap="round"
                        strokeLinejoin="round"
                      >
                        <path d="M13 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V9z" />
                        <polyline points="13 2 13 9 20 9" />
                      </svg>
                    )}
                  </span>
                  <span className="search-popup__item-name">{item.name}</span>
                  <span className="search-popup__item-size">{humanSize(item.size)}</span>
                </div>
              ))
            )}
          </div>
        </div>
      )}
    </div>
  );
}
