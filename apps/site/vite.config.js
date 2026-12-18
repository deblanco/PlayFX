// The project's GitHub Pages site (https://deblanco.github.io/PlayFX/), deployed by .github/workflows/pages.yml.
import { resolve } from "node:path"
import tailwindcss from "@tailwindcss/vite"
import { defineConfig } from "vite"

export default defineConfig({
  // Relative URLs: the site is served from /PlayFX/, and works from any folder in `vite preview` too.
  base: "./",
  plugins: [tailwindcss()],
  build: {
    rollupOptions: {
      // The home page, and the three pages App Store Connect links to (Support, Privacy Policy and terms URLs).
      input: {
        main: resolve(import.meta.dirname, "index.html"),
        support: resolve(import.meta.dirname, "support/index.html"),
        privacy: resolve(import.meta.dirname, "privacy/index.html"),
        terms: resolve(import.meta.dirname, "terms/index.html"),
      },
    },
  },
})
