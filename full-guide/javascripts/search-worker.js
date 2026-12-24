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
const RECORDS = 30         // sections read for one question
const SECOND = 0.3         // what further sections of one page add to its first
const FEW_PAGES = 3        // with fewer than this, ask again with one word left out
const WORD_LEFT_OUT = 0.4  // what such an answer counts
const EXCERPT = 26         // words

// Words of a question that say nothing about the subject.
const SMALL = new Set((
  "a an and are be between can difference do does doing for from get how i if in into is it its my not of on one " +
  "or our should so that the their then there these this to use using vs versus was we what when where which who " +
  "why will with you your").split(" "))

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

/* The ways to ask: as typed, and with "node pool" as "nodepool" where the
 * chapters know that word too. */
function read(question, index) {
  const typed = question.toLowerCase().split(/[^a-z0-9.\-_/]+/).filter(Boolean)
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

async function find(question, index) {
  const ways = read(question, index)
  const words = ways[0]
  const ask = async list => (await index.pagefind.search(list.join(" "))).results.slice(0, RECORDS)

  // For a word it has not seen, Pagefind takes the nearest beginning of a word.
  // A name or a number (runAsNonRoot, 137) is meant as it is typed.
  const exact = words.filter(word => !index.known.has(word) && !index.words.some(other => other.startsWith(word)))
  const says = (record, word) =>
    `${record.content} ${Object.values(record.meta).join(" ")}`.toLowerCase().includes(word)

  const best = new Map()
  for (const way of ways)
    for (const result of await ask(way))
      if (!(best.get(result.id)?.score >= result.score)) best.set(result.id, result)
  const found = [...best.values()].sort((a, b) => b.score - a.score).slice(0, RECORDS)

  const pages = new Map()
  const add = async (results, share, missing) => {
    const records = await Promise.all(results.map(result => result.data()))
    records.forEach((record, i) => {
      if (exact.some(word => word !== missing && !says(record, word))) return
      const address = record.url.replace(/#.*/, "")
      const score = results[i].score * share
      const page = pages.get(address)
      if (!page) {
        pages.set(address, { address, score, missing, sections: [{ record, score }] })
      } else if (!page.sections.some(section => section.record.url === record.url)) {
        page.sections.push({ record, score })
        page.score += score * SECOND / page.sections.length
      }
    })
  }
  await add(found, 1)
  if (pages.size < FEW_PAGES && words.length > 1)
    for (const missing of words)
      await add((await ask(words.filter(word => word !== missing))).slice(0, 8), WORD_LEFT_OUT, missing)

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
  const [{ record }] = page.sections
  const terms = Object.fromEntries(words.map(word => [word, word !== page.missing]))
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

/* The rest of the word being typed, for Material's grey suggestion. */
function suggest(question, { words }) {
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
