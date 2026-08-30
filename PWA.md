# Progressive Web Apps (PWA) & Window Controls Overlay in Aerogel

This document details the complete architecture, installation lifecycle, CDP pipe transport, Window Controls Overlay (WCO) integration, and OS shortcut creation for Progressive Web Apps running under Aerogel.

---

## 1. Overview & Motivation

Aerogel allows web applications to run as first-class desktop software. To achieve native window aesthetics and system integration without bloated frameworks (like Electron):

1. **Custom Window Decorations (Window Controls Overlay)**: The web page takes over the top edge of the window, drawing custom titles, search bars, tabs, or drag handles, while the OS/browser places native caption buttons (minimize, maximize, close / macOS traffic lights) directly within the overlay.
2. **True Standalone App Windows**: The app launches directly into Chromium's native PWA frame (frame 0) without standard browser headers or navigation controls.
3. **Clean Native OS Shortcuts**: Standard desktop launchers are created on Linux (`.desktop`), Windows (Start Menu `.lnk` / `.bat`), and macOS (`.app`) pointing directly to `aerogel --config ...`.

---

## 2. Chromium Launch Modes: `--app` vs `--app-id`

Chromium provides two distinct command-line modes for opening web pages without full browser chrome:

| Mode | Command Line | Window Behavior | Window Controls Overlay Support |
| :--- | :--- | :--- | :--- |
| **Generic App Window** | `--app=http://localhost:5183/` | Opens a basic browser window with standard headers and OS window frame. | **No** (ignores `display_override` without user install). |
| **Installed PWA Window** | `--app-id=<32_char_hash>` | Opens the registered desktop web application window (frame 0). | **Yes** (activates `(display-mode: standalone)` and `env(titlebar-area-*)`). |

### How Chromium Stores Installed PWAs
When a PWA is installed, Chromium registers metadata in its user data profile directory:
```
<profile_dir>/Default/Web Applications/Manifest Resources/<32_character_app_id>/
```
For example: `idhcnddocgjoiklkgcdejclbieabmdnb`.

---

## 3. Pipe-Based CDP Transport (`--remote-debugging-pipe`)

In modern Chromium releases, the `PWA` DevTools domain (`PWA.install`, `PWA.changeAppUserSettings`, `PWA.launch`, `PWA.uninstall`) is restricted and requires a direct pipe debugging transport rather than open network WebSocket ports.

Aerogel implements pipe-based Chrome DevTools Protocol communication using POSIX pipes:
- **Child FD 3**: Browser reads JSON-RPC messages from parent (Aerogel host write pipe).
- **Child FD 4**: Browser writes JSON-RPC messages to parent (Aerogel host read pipe).
- **Framing**: Messages are formatted as standard UTF-8 JSON-RPC strings delimited by null bytes (`\0`).

---

## 4. Lifecycle & Execution Flows

### Flow A: Direct PWA Launch (Silent Headless Pre-install)

When an application has `"pwa": true` in `aerogel.cfg.json`:

```mermaid
sequenceDiagram
    participant User as User / CLI
    participant Host as Aerogel Host (Zig)
    participant Headless as Silent Headless Chromium
    participant Profile as Profile Directory
    participant GUI as GUI Standalone Window

    User->>Host: aerogel --config aerogel.cfg.json
    Host->>Profile: Check for existing App ID in Manifest Resources

    alt First Launch (Not yet installed in profile)
        Host->>Headless: Spawn --headless=new --remote-debugging-pipe --enable-devtools-pwa-handler
        Headless->>Headless: Load page and parse <link rel="manifest">
        Host->>Headless: PWA.install(manifestId, installUrl)
        Host->>Headless: PWA.changeAppUserSettings(manifestId, displayMode: standalone)
        Headless-->>Profile: Write Web Applications DB & Manifest Resources
        Host->>Headless: Terminate headless process (~500ms)
    else Subsequent Launches (Already installed)
        Note over Host,Profile: Skipped — instant discovery
    end

    Host->>Profile: Read registered 32-character App ID
    Host->>GUI: Spawn with --app-id={app_id} --enable-features=WindowControlsOverlay
    Host->>GUI: Attach DevTools pipe & inject JS bridge shim
    GUI-->>User: Displays standalone PWA window with custom titlebar
```

---

### Flow B: Interactive In-App Installer (`performInstallOnFirstRun`)

For applications that display a dedicated installer card on first run:

```mermaid
sequenceDiagram
    participant User as User
    participant UI as Installer UI (HTML/JS)
    participant Bridge as JS Bridge (window["🦆"])
    participant Host as Aerogel Host (Zig)
    participant OS as OS Desktop / Start Menu

    User->>Host: Initial execution (first run)
    Host->>UI: Serve installer/index.html
    User->>UI: Clicks "Install Application"
    UI->>Bridge: window["🦆"].installer.install()
    Bridge->>Host: WebSocket message: _aerogel/installer/install
    Host->>OS: platform.createShortcut(appId, name, exec_cmd, icon)
    OS-->>Host: Shortcut created (~/.local/share/applications/<appId>.desktop)
    Host-->>UI: ACK install completed
    UI->>User: Displays "Installed successfully!"
```

---

## 5. Web App Manifest Requirements

To ensure Chromium enables Window Controls Overlay, the application's `manifest.json` (or `manifest.webmanifest`) must specify `display_override`:

```json
{
  "name": "My Desktop App",
  "short_name": "App",
  "id": "/",
  "start_url": "/",
  "scope": "/",
  "display": "standalone",
  "display_override": ["window-controls-overlay"],
  "background_color": "#0f172a",
  "theme_color": "#0f172a",
  "icons": [
    {
      "src": "/icon.svg",
      "sizes": "any",
      "type": "image/svg+xml",
      "purpose": "any"
    },
    {
      "src": "/icon.png",
      "sizes": "512x512",
      "type": "image/png",
      "purpose": "any"
    }
  ]
}
```

In the HTML `<head>`:
```html
<link rel="manifest" href="/manifest.json" />
<link rel="icon" href="/icon.svg" type="image/svg+xml" />
<meta name="theme-color" content="#0f172a" />
```

---

## 6. Window Controls Overlay CSS & JS

### HTML Structure
```html
<header id="titlebar">
  <div class="titlebar-left">
    <img src="/icon.svg" class="app-icon" />
    <span class="app-title">My Desktop App</span>
  </div>
  <div class="titlebar-center">
    <!-- Optional search input or tabs -->
  </div>
</header>
<main id="app-content">
  <!-- Application content -->
</main>
```

### CSS Rules
```css
:root {
  --titlebar-height: 38px;
}

#titlebar {
  position: fixed;
  top: 0;
  left: env(titlebar-area-x, 0);
  width: env(titlebar-area-width, 100%);
  height: var(--titlebar-height);
  display: flex;
  align-items: center;
  /* Make titlebar draggable; window manager handles window movement */
  app-region: drag;
  -webkit-app-region: drag;
  user-select: none;
  z-index: 1000;
}

/* Interactive elements inside titlebar must opt out of dragging */
#titlebar button,
#titlebar input,
#titlebar a {
  app-region: no-drag;
  -webkit-app-region: no-drag;
}

#app-content {
  margin-top: var(--titlebar-height);
  padding: 1.5rem;
}
```

### JavaScript Dynamic Status
```javascript
if (navigator.windowControlsOverlay) {
  const updateOverlayGeometry = () => {
    const isVisible = navigator.windowControlsOverlay.visible;
    const titlebarRect = navigator.windowControlsOverlay.getTitlebarAreaRect();
    console.log(`WCO visible: ${isVisible}`, titlebarRect);
  };

  navigator.windowControlsOverlay.addEventListener('geometrychange', updateOverlayGeometry);
  updateOverlayGeometry();
}
```

---

## 7. OS Shortcut Creation

Aerogel creates standard desktop launchers directly without parsing or modifying third-party browser shortcuts:

### Linux (`~/.local/share/applications/<app_id>.desktop`)
```ini
[Desktop Entry]
Version=1.0
Type=Application
Name=My Desktop App
Comment=Aerogel Microapp
Exec="/path/to/aerogel" --config "/path/to/aerogel.cfg.json" --workingDir "/path/to/app"
Icon=/path/to/app/icon.svg
Path=/path/to/app
Terminal=false
Categories=Utility;Application;
StartupNotify=true
```

### Windows (`%APPDATA%\Microsoft\Windows\Start Menu\Programs\<Name>.bat` / `.lnk`)
```bat
@echo off
cd /d "C:\path\to\app"
start "" "C:\path\to\aerogel.exe" --config "C:\path\to\aerogel.cfg.json" --workingDir "C:\path\to\app"
```

### macOS (`~/Applications/<Name>.app`)
Generates a lightweight application bundle with executable launcher script pointing to Aerogel.

---

## 8. Configuration Reference (`aerogel.cfg.json`)

```json
{
  "appId": "c51f4156-f0bd-4130-88e4-8fb4f9f3cf97",
  "name": "My Desktop App",
  "port": 5183,
  "pwa": true,
  "performInstallOnFirstRun": true,
  "verifyShortcutsOnRun": true,
  "appDirectory": "hello",
  "variants": {
    "installer": {
      "port": 5183,
      "appDirectory": "installer",
      "appId": "c51f4156-f0bd-4130-88e4-8fb4f9f3cf97"
    }
  }
}
```

- **`pwa`**: Enables headless pre-installation and direct `--app-id` launching with Window Controls Overlay.
- **`performInstallOnFirstRun`**: Launches the `installer` variant UI on first run instead of the main app.
- **`verifyShortcutsOnRun`**: Ensures the OS application shortcut exists on subsequent runs.
- **`variants.installer`**: Configuration variant used when presenting the initial installer UI on first run.
