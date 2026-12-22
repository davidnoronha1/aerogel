# `aerogel app`: run a front-end-only web app

`aerogel app` runs a web app that needs nothing from aerogel beyond its static server and
Chromium. The app gets no bridge, no JS shim and no secret: the server is the plain file server.
Use it for apps that are ordinary web code (a service worker and a manifest, if installed).

## Serve and open a window

```sh
aerogel app --dir <webroot> [--port N] [--profile <dir>] [--browser <chromium>]
```

- Serves `<webroot>` and opens an `--app` window on the profile. Nothing is installed.
- `--port 0` (the default) takes any free port. A busy `--port` also falls back to a free one, and
  the CLI prints which port it used.
- The server runs while the profile's browser runs. When the window is handed to a Chromium that is
  already running on the same profile, the server keeps serving until that browser exits.
- The server stops when the browser exits. Stop the browser (close the window) to stop the server.

## Open a file in an installed app

```sh
aerogel app --dir <webroot> --port N --file <path> [--profile <dir>] [--browser <chromium>]
```

- The port is the app's identity (its origin), so `--port` is required and a busy port is an error.
- The folder is installed, or updated, headlessly on every run, the same way as
  `aerogel install-pwa`. The installed app is then started with the file's real path as an
  argument. The page receives a file handle through `window.launchQueue`, so its manifest needs
  `file_handlers`. It gets no path.
- The installed app needs no server, so none runs after the install.

## Profile

`--profile` defaults to `<aerogel data dir>/webapps` (`$XDG_DATA_HOME/aerogel/webapps`, or the
platform equivalent). It is the same profile `install-pwa` uses. Chromium writes its files there,
and the CLI writes `aerogel-app.log` next to them. Nothing is written into the webroot.

## Exit codes and errors

- A missing `--dir`, or `--file` without `--port`, is a usage error.
- A busy port in `--file` mode fails with `port N is in use; refusing to install under a different origin`.
- If the browser never takes the profile's `SingletonLock` within 20 seconds, the CLI fails with
  `browser did not start`.

## Platform notes

Linux and the POSIX systems are supported. The window-lifetime check reads Chromium's
`SingletonLock` and the holder's pid. On Windows the process probe is not implemented yet, so
the server stops at once after launch.

## Tests

`zig build test` covers the pure parts: `SingletonLock` pid parsing and the
pid probe that reaps an exited child. The window and install paths were checked by hand with
headless Chromium (`--browser` pointed at a wrapper that adds `--headless=new`):

- serve mode: the page is served, a second `aerogel app` on the same profile hands off and keeps
  its server up, and both servers stop when the browser is killed;
- a busy `--port` falls back to a free port and says so;
- `--file` with a busy port fails before any install.
