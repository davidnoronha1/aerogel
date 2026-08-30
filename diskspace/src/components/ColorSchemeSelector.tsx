import { useState, useRef, useEffect, useCallback } from "react";
import { COLOR_SCHEMES, type ColorSchemeId } from "../lib/colorSchemes";

export interface ColorSchemeSelectorProps {
  value: ColorSchemeId;
  onChange: (scheme: ColorSchemeId) => void;
}

export default function ColorSchemeSelector({
  value,
  onChange,
}: ColorSchemeSelectorProps) {
  const [isOpen, setIsOpen] = useState(false);
  const containerRef = useRef<HTMLDivElement>(null);

  const currentScheme =
    COLOR_SCHEMES.find((s) => s.id === value) || COLOR_SCHEMES[0];

  const handleToggle = useCallback(() => {
    setIsOpen((prev) => !prev);
  }, []);

  const handleSelect = useCallback(
    (schemeId: ColorSchemeId) => {
      onChange(schemeId);
      setIsOpen(false);
    },
    [onChange],
  );

  // Click outside to close
  useEffect(() => {
    if (!isOpen) return;
    const onClickOutside = (e: MouseEvent) => {
      if (containerRef.current && !containerRef.current.contains(e.target as Node)) {
        setIsOpen(false);
      }
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        setIsOpen(false);
      }
    };
    document.addEventListener("mousedown", onClickOutside);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      document.removeEventListener("mousedown", onClickOutside);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [isOpen]);

  return (
    <div className="colorscheme-selector" ref={containerRef}>
      <button
        type="button"
        className={`colorscheme-selector__trigger ${
          isOpen ? "colorscheme-selector__trigger--active" : ""
        }`}
        onClick={handleToggle}
        title={`Color Scheme: ${currentScheme.label}`}
        aria-haspopup="listbox"
        aria-expanded={isOpen}
      >
        <span className="colorscheme-selector__swatch-preview">
          {currentScheme.previewColors.slice(0, 3).map((c, i) => (
            <span
              key={i}
              className="colorscheme-selector__dot"
              style={{ backgroundColor: c }}
            />
          ))}
        </span>
        <span className="colorscheme-selector__label">{currentScheme.label}</span>
        <svg
          className={`colorscheme-selector__chevron ${
            isOpen ? "colorscheme-selector__chevron--open" : ""
          }`}
          viewBox="0 0 16 16"
          fill="currentColor"
        >
          <path d="M4.427 6.427l3.396 3.396a.25.25 0 0 0 .354 0l3.396-3.396A.25.25 0 0 0 11.396 6H4.604a.25.25 0 0 0-.177.427z" />
        </svg>
      </button>

      {isOpen && (
        <div className="colorscheme-dropdown" role="listbox">
          <div className="colorscheme-dropdown__title">Theme & Colors</div>
          {COLOR_SCHEMES.map((scheme) => {
            const isSelected = scheme.id === value;
            return (
              <button
                key={scheme.id}
                type="button"
                role="option"
                aria-selected={isSelected}
                className={`colorscheme-option ${
                  isSelected ? "colorscheme-option--selected" : ""
                }`}
                onClick={() => handleSelect(scheme.id)}
              >
                <div className="colorscheme-option__left">
                  <div className="colorscheme-option__swatches">
                    {scheme.previewColors.map((color, idx) => (
                      <span
                        key={idx}
                        className="colorscheme-option__swatch"
                        style={{ backgroundColor: color }}
                      />
                    ))}
                  </div>
                  <div className="colorscheme-option__info">
                    <span className="colorscheme-option__label">{scheme.label}</span>
                    <span className="colorscheme-option__desc">
                      {scheme.description}
                    </span>
                  </div>
                </div>

                {isSelected && (
                  <svg
                    className="colorscheme-option__check"
                    viewBox="0 0 16 16"
                    fill="currentColor"
                  >
                    <path d="M12.78 4.22a.75.75 0 0 1 0 1.06l-6.5 6.5a.75.75 0 0 1-1.06 0l-3-3a.75.75 0 0 1 1.06-1.06L5.75 9.94l5.97-5.97a.75.75 0 0 1 1.06 0z" />
                  </svg>
                )}
              </button>
            );
          })}
        </div>
      )}
    </div>
  );
}
