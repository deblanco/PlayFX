// The help page's behaviour (help/index.html): which edition's text shows, search over the guide's sections and
// questions, and the contents list marking where you are. Without it, the page is the whole guide.

const $ = (selector, root = document) => root.querySelector(selector)
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)]

const params = new URLSearchParams(location.search)
const content = $("#help-content")
const search = $("#help-search")
const results = $("#help-results")
const empty = $("#help-empty")
const clear = $("#help-search-clear")
const searchKey = $("#help-search-key")
const shortcuts = $("#shortcuts")
const toc = $("#toc")

// Edition. The app's Help button says which edition asked (?edition=…), and that's the only one the page shows: the
// App Store edition's page has no switch, so it never shows the GitHub downloads. Opened from anywhere else, you
// pick, and the page remembers.
const editions = ["github", "app-store"]
const stored = "playfx-help-edition"
const asked = editions.includes(params.get("edition")) ? params.get("edition") : null
let edition = asked ?? (editions.includes(localStorage.getItem(stored)) ? localStorage.getItem(stored) : "github")

const showEdition = () => {
  for (const block of $$("[data-edition]", content)) block.hidden = block.dataset.edition !== edition
  for (const button of $$("[data-choose]")) button.setAttribute("aria-checked", String(button.dataset.choose === edition))
}

if (!asked) {
  $("#edition").hidden = false
  for (const button of $$("[data-choose]")) {
    button.addEventListener("click", () => {
      edition = button.dataset.choose
      localStorage.setItem(stored, edition)
      showEdition()
      find()
    })
  }
}
showEdition()

// Search. Every word has to appear in a block: a question (its heading and answer) or a section's own text. A
// section shows while its text or any of its questions match; the matches are marked.
const unmark = () => {
  for (const mark of $$("mark", content)) mark.replaceWith(...mark.childNodes)
  content.normalize()
}

const markWords = (root, words) => {
  const pattern = new RegExp(words.map((w) => w.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|"), "gi")
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
    acceptNode: (node) => (node.parentElement.closest("[hidden]") ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT),
  })
  const nodes = []
  while (walker.nextNode()) nodes.push(walker.currentNode)
  for (const node of nodes) {
    const text = node.nodeValue
    pattern.lastIndex = 0
    if (!pattern.test(text)) continue
    const parts = document.createDocumentFragment()
    let last = 0
    text.replace(pattern, (match, at) => {
      parts.append(text.slice(last, at))
      const mark = document.createElement("mark")
      mark.textContent = match
      parts.append(mark)
      last = at + match.length
      return match
    })
    parts.append(text.slice(last))
    node.replaceWith(parts)
  }
}

/** The text a block shows, without the parts for the other edition. */
const visibleText = (element) => {
  const copy = element.cloneNode(true)
  for (const hidden of $$("[hidden]", copy)) hidden.remove()
  return copy.textContent.toLowerCase()
}

const matches = (element, words) => {
  const text = visibleText(element)
  return words.every((w) => text.includes(w))
}

const find = () => {
  const query = search.value.trim()
  const words = query.toLowerCase().split(/\s+/).filter(Boolean)
  unmark()
  clear.hidden = query === ""
  searchKey.hidden = query !== ""
  shortcuts.hidden = query !== ""
  shortcuts.previousElementSibling.hidden = query !== ""

  let found = 0
  for (const section of $$('[data-block="section"]', content)) {
    const heading = $("h2", section)
    const intro = $("[data-intro]", section)
    const questions = $$('[data-block="question"]', section)
    if (words.length === 0) {
      section.hidden = false
      intro.hidden = false
      for (const q of questions) q.hidden = false
      continue
    }
    let shown = 0
    for (const q of questions) {
      q.hidden = !matches(q, words)
      if (!q.hidden) shown++
    }
    const own = matches(heading, words) || matches(intro, words)
    intro.hidden = !own && shown > 0
    section.hidden = !own && shown === 0
    if (!section.hidden) found += shown + (own ? 1 : 0)
    if (!section.hidden) {
      markWords(heading, words)
      if (!intro.hidden) markWords(intro, words)
      for (const q of questions) if (!q.hidden) markWords(q, words)
    }
  }

  results.textContent = words.length === 0 ? "" : found === 0 ? "" : found === 1 ? `1 place in the guide mentions “${query}”` : `${found} places in the guide mention “${query}”`
  empty.hidden = words.length === 0 || found > 0

  // The contents lists follow: only what the search left.
  for (const link of $$("[data-toc]")) {
    const target = document.getElementById(link.dataset.toc)
    link.parentElement.hidden = Boolean(target?.closest("[hidden]"))
  }

  const url = new URL(location.href)
  if (query) url.searchParams.set("q", query)
  else url.searchParams.delete("q")
  history.replaceState(null, "", url)
}

search.addEventListener("input", find)
search.addEventListener("keydown", (event) => {
  if (event.key === "Escape" && search.value) {
    search.value = ""
    find()
  } else if (event.key === "Enter") {
    // Go to the first match.
    $("[data-block]:not([hidden]) mark", content)?.scrollIntoView({ block: "center" })
  }
})
clear.addEventListener("click", () => {
  search.value = ""
  find()
  search.focus()
})
// "/" jumps to the search, as on most help sites.
document.addEventListener("keydown", (event) => {
  if (event.key !== "/" || event.metaKey || event.ctrlKey || event.altKey) return
  if (event.target instanceof HTMLElement && event.target.closest("input, textarea, [contenteditable]")) return
  event.preventDefault()
  search.focus()
  search.select()
})

if (params.get("q")) {
  search.value = params.get("q")
  find()
}

// Contents: the heading you're reading is marked. A heading counts as current once it's under the sticky search
// bar, until the next one gets there.
const links = new Map($$("[data-toc]", toc).map((link) => [link.dataset.toc, link]))
const headings = $$("h2[id], h3[id]", content)
let current = null
const mark = () => {
  const line = 140
  let active = null
  for (const heading of headings) {
    if (heading.closest("[hidden]")) continue
    if (heading.getBoundingClientRect().top <= line) active = heading
    else break
  }
  const link = active ? links.get(active.id) : null
  if (link === current) return
  current?.removeAttribute("aria-current")
  link?.setAttribute("aria-current", "location")
  // Keep it in view in the contents list, without moving the page.
  if (link) {
    const box = toc.getBoundingClientRect()
    const at = link.getBoundingClientRect()
    if (at.top < box.top || at.bottom > box.bottom) toc.scrollTop += at.top - box.top - box.height / 3
  }
  current = link
}
let pending = false
addEventListener(
  "scroll",
  () => {
    if (pending) return
    pending = true
    requestAnimationFrame(() => {
      pending = false
      mark()
    })
  },
  { passive: true },
)
mark()
