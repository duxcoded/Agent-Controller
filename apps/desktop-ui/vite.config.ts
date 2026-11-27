import { defineConfig } from 'vite';

// Fixed port that tauri.conf.json's devUrl points at. src-tauri is never served or watched
// (a Rust build writes thousands of files into src-tauri/target).
export default defineConfig({
  define: { __APP_VERSION__: JSON.stringify(process.env.npm_package_version ?? '') },
  clearScreen: false,
  base: './',
  server: { port: 1432, strictPort: true, watch: { ignored: ['**/src-tauri/**'] } },
  build: { target: 'es2022', outDir: 'dist', emptyOutDir: true },
});
