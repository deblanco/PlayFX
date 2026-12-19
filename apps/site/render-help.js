// Builds the site's help page (help/index.html) from the players' guide, docs/HELP.md, so the two can't drift apart.
// Each `## section` becomes a <section> and each `### question` an <article>, the blocks the page's search shows and
// hides; the contents list is made from the same headings. Anchors are GitHub's, so links into HELP.md (from the
// app, the support page, Discord) work on both. `<!-- edition: github -->` … `<!-- /edition -->` around top-level
// blocks marks what applies to one edition only.
import { readFileSync } from "node:fs"
import { marked } from "marked"

const repo = "https://github.com/deblanco/PlayFX"

/** GitHub's heading anchor: lower case, punctuation dropped, spaces as hyphens. */
export const slug = (text) =>
  text
    .toLowerCase()
    .replace(/[*`_]/g, "")
    .replace(/[^\p{L}\p{N}\s-]/gu, "")
    .trim()
    .replace(/\s/g, "-")

/** Links between the repo's Markdown files point at GitHub, since only HELP.md is on the site. */
const fixLinks = (html) =>
  html
    .replace(/href="\.\.\/README\.md"/g, `href="${repo}#readme"`)
    .replace(/href="([A-Z_]+\.md)(#[^"]*)?"/g, (_, file, hash = "") => `href="${repo}/blob/main/docs/${file}${hash}"`)
    .replace(/href="https:\/\/deblanco\.github\.io\/PlayFX\/support\/"/g, 'href="../support/"')

/** "Enter / Space", "W A S D", "⌥ + click" as keycaps (the keyboard table's first column). */
const keycaps = (cell) =>
  cell
    .split(" / ")
    .map((alt) =>
      alt
        .split(" + ")
        .map((part) => {
          if (/^(pointer|click)$/.test(part)) return part
          const keys = part.split(" ")
          return keys.every((k) => [...k].length === 1) ? keys.map((k) => `<kbd>${k}</kbd>`).join(" ") : `<kbd>${part}</kbd>`
        })
        .join(" + "),
    )
    .join(" / ")

const editionMark = /^<!--\s*edition:\s*(github|app-store)\s*-->\s*$/
const editionEnd = /^<!--\s*\/edition\s*-->\s*$/

/** Renders a run of top-level tokens, wrapping the edition-only stretches in <div data-edition>. */
const renderBlocks = (tokens, links) => {
  let html = ""
  let run = []
  const flush = () => {
    if (run.length === 0) return
    run.links = links
    html += marked.parser(run)
    run = []
  }
  for (const token of tokens) {
    const edition = token.type === "html" ? editionMark.exec(token.raw.trim()) : null
    if (edition) {
      flush()
      html += `<div data-edition="${edition[1]}">`
    } else if (token.type === "html" && editionEnd.test(token.raw.trim())) {
      flush()
      html += "</div>"
    } else if (token.type !== "space") {
      run.push(token)
    }
  }
  flush()
  return html
}

const heading = (token) => ({ id: slug(token.text), html: marked.parseInline(token.text) })

/** The guide as { lead, content, toc } HTML. */
export const renderHelp = (path) => {
  const tokens = marked.lexer(readFileSync(path, "utf8"))
  const { links } = tokens

  // Before the first section: the title, the lead paragraphs and HELP.md's own contents list (the page makes its own).
  const first = tokens.findIndex((t) => t.type === "heading" && t.depth === 2)
  const lead = tokens.slice(0, first).filter((t) => t.type === "paragraph").map((t) => marked.parser(Object.assign([t], { links }))).join("")

  const sections = []
  for (const token of tokens.slice(first)) {
    if (token.type === "heading" && token.depth === 2) sections.push({ ...heading(token), intro: [], questions: [] })
    else if (token.type === "heading" && token.depth === 3) sections.at(-1).questions.push({ ...heading(token), body: [] })
    else {
      const section = sections.at(-1)
      ;(section.questions.at(-1)?.body ?? section.intro).push(token)
    }
  }

  const content = sections
    .map((s) => {
      let body = renderBlocks(s.intro, links)
      if (s.id === "keyboard-as-controller") body = body.replace(/<tr>\s*<td>(.*?)<\/td>/g, (_, cell) => `<tr><td>${keycaps(cell)}</td>`)
      const questions = s.questions
        .map((q) => `<article data-block="question"><h3 id="${q.id}"><a href="#${q.id}">${q.html}</a></h3>${renderBlocks(q.body, links)}</article>`)
        .join("")
      return `<section data-block="section" aria-labelledby="${s.id}"><h2 id="${s.id}"><a href="#${s.id}">${s.html}</a></h2><div data-intro>${body}</div>${questions}</section>`
    })
    .join("")

  const toc = sections
    .map((s) => {
      const sub = s.questions.length
        ? `<ul>${s.questions.map((q) => `<li><a href="#${q.id}" data-toc="${q.id}">${q.html}</a></li>`).join("")}</ul>`
        : ""
      return `<li><a href="#${s.id}" data-toc="${s.id}">${s.html}</a>${sub}</li>`
    })
    .join("")

  return { lead: fixLinks(lead), content: fixLinks(content), toc }
}
