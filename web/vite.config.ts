import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import { viteSingleFile } from "vite-plugin-singlefile";

// `npm run build` produces one self-contained dist/index.html, which
// zig/build.zig embeds in the soma binary. `npm run dev` proxies the API to
// a running soma (SOMA_URL, default http://localhost:6680).
export default defineConfig({
  plugins: [react(), viteSingleFile()],
  server: {
    proxy: { "/api": process.env.SOMA_URL ?? "http://localhost:6680" },
  },
});
