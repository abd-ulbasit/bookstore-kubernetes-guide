/* The search behind the site's search box.
 *
 * Material for MkDocs draws the box, the results and the keyboard shortcuts, and
 * talks to a worker: SETUP and READY once, then a QUERY for every change of the
 * text and a RESULT back. This file takes the place of Material's worker. It
 * asks Pagefind (https://pagefind.app), whose index lies on this site in small
 * pieces: the first letter typed loads the engine, a question loads only the
 * pieces it needs, and a page that nobody searches from loads none of it.
 *
 * tools/reader/records.py makes the index, tools/reader/hook.py puts this file in
 * the page, tools/reader/search-questions.json holds what it must find.
 */
"use strict"

const SETUP = 0, READY = 1, QUERY = 2, RESULT = 3

const VERSION = self.location.search.slice(1)
const INDEX = new URL("../pagefind/", self.location.href).href

const PAUSE = 100          // ms without a new letter before a question is asked
const SHORTEST = 2         // letters
const FIELD = 28           // letters that the field shows on a phone
const RECORDS = 30         // sections read for one question
const SECOND = 0.3         // what further sections of one page add to its first
const FEW_PAGES = 8        // with fewer than this, take sections that miss some of the words
const SOME_WORDS = 0.7     // what such an answer counts
const COVERS = 3           // what the chapter counts that Appendix B names for just this term
const EXCERPT = 26         // words

// Words of a question that say nothing about the subject.
const SMALL = new Set((
  "a an and are be been between can did difference do does doing for from get had has have how i if in into is it " +
  "its me must my not of on one or our should so that the their then there these this to use using vs versus was we " +
  "were what when where which who why will with you your").split(" "))

// What a pasted message says about the reader's own cluster and no chapter can
// know: "0/3" nodes, an address with its port, a digest, a Pod's name.
const OWN = /(?<![\w.\-/])(\d+\/\d+|\d+(\.\d+){3}([:/]\d+)?|[0-9a-f]{12,}|[\w-]+-[0-9a-f]{8,10}-[a-z0-9]{5})(?![\w.\-/])/g

// The scheduler ends a Pending message by saying what preemption would not do.
// Those words would lead to chapters about preemption.
const PREEMPTION = /(\S)\s*\bpreemption: \d+\/\d+ nodes are available\b.*$/is

/* Loading ------------------------------------------------------------------ */

let loading, latest = 0

async function load(tag) {
  const list = fetch(`${INDEX}words.txt?v=${VERSION}`).then(answer => {
    if (!answer.ok) throw new Error(`words.txt: ${answer.status}`)
    return answer.text()
  })
  list.catch(() => {})                // awaited below
  const pagefind = await import(`${INDEX}pagefind.js?v=${VERSION}`)
  await pagefind.options({
    basePath: INDEX,
    baseUrl: "/",
    noWorker: true,                   // this is a worker already
    metaCacheTag: tag,                // the same address on every page, so the browser's cache helps
    ranking: { metaWeights: { title: 5, chapter: 5, terms: 5 } }
  })
  const [text] = await Promise.all([list, pagefind.init()])
  const words = text.split(" ")
  return { pagefind, words, known: new Set(words) }
}

function engine() {
  loading ??= load(VERSION).catch(error => {
    loading = undefined
    throw error
  })
  return loading
}

/* A page that was open while the site was published anew can hold the address of
 * an index that is gone. Then load the index again, past the browser's cache. */
async function reload() {
  const { pagefind } = await engine()
  await pagefind.destroy()
  loading = load(`${VERSION}-${Date.now()}`)
  return loading
}

/* Reading the question ----------------------------------------------------- */

/* Letters to change, add, drop or swap to get from one word to the other, or
 * Infinity when that is more than `most`. */
function distance(from, to, most) {
  if (Math.abs(from.length - to.length) > most) return Infinity
  let before, row = Array.from({ length: to.length + 1 }, (_, j) => j)
  for (let i = 1; i <= from.length; i++) {
    const next = [i]
    for (let j = 1; j <= to.length; j++) {
      next[j] = Math.min(row[j] + 1, next[j - 1] + 1, row[j - 1] + (from[i - 1] === to[j - 1] ? 0 : 1))
      if (i > 1 && j > 1 && from[i - 1] === to[j - 2] && from[i - 2] === to[j - 1])
        next[j] = Math.min(next[j], before[j - 2] + 1)
    }
    if (Math.min(...next) > most) return Infinity
    before = row
    row = next
  }
  return row[to.length] <= most ? row[to.length] : Infinity
}

/* The word the reader meant: a word no chapter uses becomes the nearest one that
 * they do use. The list starts with the most used words, so those win a tie. */
function spell(word, { words, known }) {
  if (word.length < 4 || /\d/.test(word) || known.has(word) || words.some(other => other.startsWith(word)))
    return word
  const most = word.length >= 8 ? 2 : 1
  let best = word, least = Infinity
  for (const other of words) {
    const letters = distance(word, other, Math.min(most, least - 1))
    if (letters < least) [best, least] = [other, letters]
  }
  return best
}

const split = text =>
  text.toLowerCase().split(/[^a-z0-9.\-_/]+/).map(word => word.replace(/^[^a-z0-9]+|[^a-z0-9]+$/g, "")).filter(Boolean)

/* The ways to ask: as typed, and with "node pool" as "nodepool" where the
 * chapters know that word too. What is the reader's OWN is left out, unless there
 * is not much else. */
function read(asked, index) {
  const question = asked.replace(PREEMPTION, "$1")
  const others = split(question.replace(OWN, " "))
  const typed = others.length > 1 ? others : split(question)
  const joined = []
  for (let i = 0; i < typed.length; i++) {
    const [one, two] = [typed[i], typed[i + 1]]
    if (two && one.length > 2 && !SMALL.has(one) && !SMALL.has(two) && index.known.has(one + two)) {
      joined.push(one + two)
      i++
    } else {
      joined.push(one)
    }
  }
  const clean = list => {
    const kept = list.filter(word => !SMALL.has(word))
    return (kept.length ? kept : list).map(word => spell(word, index))
  }
  const ways = [clean(typed)]
  if (joined.length < typed.length) ways.push(clean(joined))
  return ways
}

/* Asking ------------------------------------------------------------------- */

const singular = text => text.replace(/(?<=[a-z]{2}[^s\W])s\b/g, "")

const says = (record, word) =>
  `${record.content} ${Object.values(record.meta).join(" ")}`.toLowerCase().includes(word)

/* Does this section cover just what was asked for, says Appendix B? Its terms look
 * like "CNI / Container Network Interface · Cohort (Kueue)": two, one with two names. */
function covers(record, asked) {
  return (record.meta.terms ?? "").toLowerCase().split(" · ")
    .some(term => term.replace(/ \(.*/, "").split(" / ").some(name => singular(name) === asked))
}

/* Sections with every word, whichever way it is asked: [{ result, score, missing }]. */
async function withAll(ways, search) {
  const best = new Map()
  for (const way of ways)
    for (const result of (await search(way)).slice(0, RECORDS))
      if (!(best.get(result.id)?.score >= result.score)) best.set(result.id, { result, score: result.score, missing: [] })
  return [...best.values()]
}

/* Sections with some of the words, those with the most first. A pasted message is
 * seldom in the guide word for word, and it can name what only the reader has. */
async function withSome(words, search, exact) {
  const some = new Map()
  for (const word of words) {
    let results = await search([word])
    if (exact.includes(word)) {
      results = results.slice(0, RECORDS)
      const records = await Promise.all(results.map(result => result.data()))
      results = results.filter((_, i) => says(records[i], word))
    }
    for (const result of results) {
      const { score, missing } = some.get(result.id) ?? { score: 0, missing: words }
      some.set(result.id, { result, score: score + result.score, missing: missing.filter(other => other !== word) })
    }
  }
  return [...some.values()].map(one =>
    ({ ...one, score: one.score * (1 - one.missing.length / words.length) ** 2 * SOME_WORDS }))
}

async function find(question, index) {
  const ways = read(question, index), words = [...new Set(ways[0])], asked = singular(words.join(" "))
  const search = async list => (await index.pagefind.search(list.join(" "))).results

  // For a word it has not seen, Pagefind takes the nearest beginning of a word.
  // A name or a number (runAsNonRoot, 137) is meant as it is typed.
  const exact = words.filter(word => !index.known.has(word) && !index.words.some(other => other.startsWith(word)))

  const pages = new Map()
  const add = async found => {
    found = found.sort((a, b) => b.score - a.score).slice(0, RECORDS)
    const records = await Promise.all(found.map(({ result }) => result.data()))
    records.forEach((record, i) => {
      const { score, missing } = found[i]
      if (exact.some(word => !missing.includes(word) && !says(record, word))) return
      const address = record.url.replace(/#.*/, "")
      const page = pages.get(address) ?? { address, sections: [] }
      if (page.sections.some(section => section.record.url === record.url)) return
      page.sections.push({ record, missing, score: covers(record, asked) ? score * COVERS : score })
      pages.set(address, page)
    })
  }
  await add(await withAll(ways, search))
  if (pages.size < FEW_PAGES && words.length > 1) await add(await withSome(words, search, exact))

  for (const page of pages.values()) {
    page.sections.sort((a, b) => b.score - a.score)
    page.score = page.sections.reduce((sum, { score }, i) => sum + (i ? score * SECOND / (i + 1) : score), 0)
  }
  return { words, pages: [...pages.values()].sort((a, b) => b.score - a.score) }
}

/* Showing ------------------------------------------------------------------ */

const escape = text => text.replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c])
const literal = text => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")

function mark(text, words) {
  const some = words.filter(word => word.length > 1).map(literal).join("|")
  return some
    ? text.split(new RegExp(`((?<![A-Za-z0-9])(?:${some})[A-Za-z0-9]*)`, "gi"))
      .map((piece, i) => i % 2 ? `<mark data-md-highlight>${escape(piece)}</mark>` : escape(piece)).join("")
    : escape(text)
}

/* The words around the matches. A record's text starts with its heading, which
 * the result shows already. */
function excerpt(record, asked) {
  const words = record.content.split(/\s+/)
  const first = record.filters.title[0].split(/\s+/).length
  const hits = record.locations.filter(place => place >= first)
  let start = first, most = 0
  for (const place of hits) {
    const inside = hits.filter(other => other >= place && other < place + EXCERPT - 4).length
    if (inside > most) [start, most] = [Math.max(first, place - 4), inside]
  }
  const here = new Set(hits)
  const text = words.slice(start, start + EXCERPT).map((word, i) => {
    if (!here.has(start + i)) return escape(word)
    const marked = mark(word, asked)                      // "policies" for "policy": the whole word
    return marked.includes("<mark") ? marked : `<mark data-md-highlight>${marked}</mark>`
  }).join(" ")
  return text && `${start > first ? "… " : ""}${text}${start + EXCERPT < words.length ? " …" : ""}`
}

/* One page: a line for the page and, under it, the section that answers best.
 * Material shows what scores as high as the first entry, folds the rest into
 * "more on this page", and opens the highest score on Enter. */
function item(page, words, note) {
  const [{ record, missing }] = page.sections
  const terms = Object.fromEntries(words.map(word => [word, !missing.includes(word)]))
  const part = record.filters.part?.[0]
  const entry = {
    location: page.address.slice(1),
    title: note + (part ? `<span class="md-search-result__part">${escape(part)}</span> ` : "") +
      mark(record.filters.page[0], words),
    text: "",
    score: page.score - .01,
    terms
  }
  const sections = []
  for (const { record, score } of page.sections) {
    if (record.url.includes("#"))
      sections.push({
        location: record.url.slice(1),
        title: mark(record.filters.title[0], words),
        text: excerpt(record, words),
        score: sections.length || entry.text ? score / 2 : page.score,
        terms
      })
    else if (!sections.length)
      Object.assign(entry, { text: excerpt(record, words), score: page.score })
  }
  if (words.length === 1 && entry.title.includes(`>${words[0]}</mark>`) && /^\d\d\.\d\d$/.test(words[0]))
    entry.score = page.score + .01                        // "12.13": the chapter itself
  return entry.score >= page.score ? [entry, ...sections] : [...sections, entry]
}

/* The rest of the word being typed, for Material's grey suggestion. That is a
   second text under the field, and it does not scroll with it, so a question
   that may be wider than the field on a phone gets none. */
function suggest(question, { words }) {
  if (question.length > FIELD) return []
  const typed = question.toLowerCase().split(/[\s-]+/)
  const last = typed.pop()
  const whole = last.length > 2 && words.find(word => word.startsWith(last))
  return whole ? [...typed, whole] : []
}

const send = (items, more) => self.postMessage({ type: RESULT, data: { items, ...more } })

async function answer(question) {
  const turn = ++latest
  if (!question) return send([])
  const ready = engine()                                  // the first letter starts the loading
  ready.catch(() => {})                                   // reported below
  await new Promise(done => setTimeout(done, PAUSE))
  if (turn !== latest || question.length < SHORTEST) return
  try {
    let index = await ready, found
    try {
      found = await find(question, index)
    } catch {
      index = await reload()
      found = await find(question, index)
    }
    if (turn !== latest) return
    const { words, pages } = found
    const typed = question.toLowerCase()
    const spelled = words.filter(word => !typed.includes(word) && !typed.replace(/\s+/g, "").includes(word))
    const note = spelled.length
      ? `<span class="md-search-result__spelled">Results for “${escape(words.join(" "))}”</span> ` : ""
    send(pages.map((page, i) => item(page, words, i ? "" : note)), { suggest: suggest(question, index) })
  } catch (error) {
    if (turn !== latest) return
    console.error("search:", error)
    send([[{
      location: "contents/",
      title: "Search did not load",
      text: "Check the connection and type again, or open the table of contents.",
      score: 1,
      terms: {}
    }]])
  }
}

self.onmessage = ({ data }) => {
  if (data.type === SETUP) self.postMessage({ type: READY })
  if (data.type === QUERY) answer(data.data.trim())
}
