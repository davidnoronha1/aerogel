Preact 11.3.0 (`preact.mjs`, `hooks.mjs`) and htm 3.1.1 (`htm.mjs`): the ES modules from the
npm tarballs, so the demo needs no build step. The only edits:
`hooks.mjs` imports `./preact.mjs`, and source map comments are removed.
