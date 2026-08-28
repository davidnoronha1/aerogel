import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'

// https://vite.dev/config/
export default defineConfig({
  plugins: [react()],
  server: {
    // Fixed and strict: aerogel.cfg.json points the browser at this exact port.
    // A silent fallback to another port here would produce a blank window
    // with no obvious error.
    port: 5174,
    strictPort: true,
  },
  build: {
    sourcemap: false,
  },
})
