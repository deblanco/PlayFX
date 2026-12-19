// The project's GitHub Pages site (https://deblanco.github.io/PlayFX/), deployed by .github/workflows/pages.yml.
import { resolve } from "node:path"
import tailwindcss from "@tailwindcss/vite"
import { defineConfig } from "vite"
import { renderHelp } from "./render-help.js"

const helpSource = resolve(import.meta.dirname, "../../docs/HELP.md")

/** Fills help/index.html's <!-- help:… --> slots from docs/HELP.md, and reloads the dev server when it changes. */
const help = () => ({
  name: "playfx-help",
  transformIndexHtml(html, { filename }) {
    if (!filename.endsWith("help/index.html")) return html
    const { lead, content, toc } = renderHelp(helpSource)
    return html
      .replace("<!-- help:lead -->", lead)
      .replace("<!-- help:content -->", content)
      .replaceAll("<!-- help:toc -->", toc)
  },
  configureServer(server) {
    server.watcher.add(helpSource)
    server.watcher.on("change", (file) => {
      if (file === helpSource) server.ws.send({ type: "full-reload" })
    })
  },
})

export default defineConfig({
  // Relative URLs: the site is served from /PlayFX/, and works from any folder in `vite preview` too.
  base: "./",
  plugins: [tailwindcss(), help()],
  build: {
    rollupOptions: {
      // The home page, the players' help (from docs/HELP.md), and the three pages App Store Connect links to
      // (Support, Privacy Policy and terms URLs).
      input: {
        main: resolve(import.meta.dirname, "index.html"),
        help: resolve(import.meta.dirname, "help/index.html"),
        support: resolve(import.meta.dirname, "support/index.html"),
        privacy: resolve(import.meta.dirname, "privacy/index.html"),
        terms: resolve(import.meta.dirname, "terms/index.html"),
      },
    },
  },
})
