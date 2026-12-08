import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { resolve } from 'node:path';

export default defineConfig({
  plugins: [react()],
  resolve: {
    alias: {
      '@': resolve(process.cwd(), './src'),
    },
  },
  server: {
    // Local only by default. Vite 5's dev server has known file-read/cross-origin advisories (fixed only in
    // Vite 6.4.4+), so it must not be reachable by everyone on the same Wi-Fi. To test on a phone, opt in:
    //   PowerShell:  $env:TOPLINE_DEV_HOST='0.0.0.0'; npm run dev      bash:  TOPLINE_DEV_HOST=0.0.0.0 npm run dev
    host: process.env.TOPLINE_DEV_HOST || '127.0.0.1',
    port: 3000,
    hmr: process.env.DISABLE_HMR !== 'true',
    watch: process.env.DISABLE_HMR === 'true' ? null : {},
  },
  build: {
    target: 'es2020',
    cssCodeSplit: true,
    sourcemap: false,
    chunkSizeWarningLimit: 1000,
    // Never inline fonts as data: URIs. The production CSP (vercel.json) allows fonts only from 'self'
    // and Google Fonts, so an inlined font subset is blocked and silently falls back to a system font.
    assetsInlineLimit: (file) => (/\.(woff2?|ttf|otf|eot)$/i.test(file) ? false : undefined),
    rollupOptions: {
      output: {
        // Keep large, rarely-changing libraries in their own long-cached files so a normal deploy only
        // invalidates the app code (the single entry chunk was ~550 KB and re-downloaded after every release).
        manualChunks(id) {
          if (!id.includes('node_modules')) return undefined;
          if (/[\\/]node_modules[\\/](react|react-dom|scheduler)[\\/]/.test(id)) return 'vendor-react';
          if (/[\\/]node_modules[\\/]@supabase[\\/]/.test(id)) return 'vendor-supabase';
          return undefined;
        },
      },
    },
  },
});
