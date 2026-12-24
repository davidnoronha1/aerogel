import "@radix-ui/themes/styles.css";
import "./AppTheme.css";
import { Theme, type ThemeProps } from "@radix-ui/themes";
import { useEffect, useState } from "preact/hooks";

const dark = matchMedia("(prefers-color-scheme: dark)");

/** Radix Themes, set up the same way for every app. Goes around the whole page, once. */
export function AppTheme(props: ThemeProps) {
  const [isDark, setIsDark] = useState(dark.matches);
  useEffect(() => {
    const update = () => setIsDark(dark.matches);
    dark.addEventListener("change", update);
    return () => dark.removeEventListener("change", update);
  }, []);

  return (
    <Theme
      appearance={isDark ? "dark" : "light"}
      accentColor="blue"
      grayColor="slate"
      radius="medium"
      panelBackground="solid"
      {...props}
    />
  );
}
