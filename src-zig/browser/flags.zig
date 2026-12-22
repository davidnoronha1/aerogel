//! Command-line flags Aerogel passes to Chromium, shared by every place that
//! starts it.

/// No first-run page, default-browser prompt or "outdated build" bar.
pub const quiet = [_][]const u8{
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-features=OutdatedBuildDetector",
};

/// For a browser that shows app windows: Window Controls Overlay for custom
/// titlebars, and the experimental PWA domain of the DevTools protocol.
pub const app_windows = quiet ++ [_][]const u8{
    "--enable-features=WindowControlsOverlay",
    "--enable-devtools-pwa-handler",
};

/// For a throwaway headless run that installs a PWA over the DevTools pipe.
pub const headless_install = [_][]const u8{
    "--headless=new",
    "--remote-debugging-pipe",
    "--enable-devtools-pwa-handler",
} ++ quiet;
