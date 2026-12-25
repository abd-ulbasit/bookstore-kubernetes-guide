/* The short view of a chapter, "Essentials".
 *
 * The build wraps the sections that the short view closes in <div class="es-body">
 * and puts the switch under the title (tools/essentials). A small script beside
 * the switch has already set the reader's choice on <html>, so the page is
 * painted right the first time. This file makes it work: it opens and closes
 * sections, opens what a link points at, and keeps the choice. Only the choice
 * is kept, in this browser, and nothing about what was read.
 */
(() => {
  "use strict";

  const KEY = "guide-view";
  const root = document.documentElement;
  const content = document.querySelector(".md-content__inner");
  const switcher = content?.querySelector(".es-switch");
  if (!switcher) return;

  const sections = new Map();      // heading id -> { head, body, open }
  for (const body of content.querySelectorAll(".es-body")) {
    const head = document.getElementById(body.dataset.es);
    body.id = `es-${head.id}`;
    sections.set(head.id, { head, body, open: false });
  }

  const short = () => root.classList.contains("es-short");

  /* The closed section that an element is, or is in. */
  function sectionOf(element) {
    const body = element.closest(".es-body");
    return sections.get(body ? body.dataset.es : element.id);
  }

  function draw(section) {
    const { head, body, open } = section;
    head.classList.toggle("es-open", open);
    head.querySelector(".es-toggle")?.setAttribute("aria-expanded", String(open));
    if (short() && !open) body.setAttribute("hidden", "until-found");   // the browser's search still finds it
    else body.removeAttribute("hidden");
  }

  /* What is closed right now: the marks on links, the menu, the line on top. */
  function note() {
    const shut = (id) => {
      const target = id && document.getElementById(id);
      const section = target && sectionOf(target);
      return Boolean(section && !section.open);
    };
    for (const link of content.querySelectorAll("a.es-to")) {
      link.classList.toggle("es-seen", !shut(decodeURIComponent(link.hash.slice(1))));
    }
    for (const link of document.querySelectorAll('.md-nav--secondary a[href^="#"]')) {
      link.classList.toggle("es-quiet", short() && shut(decodeURIComponent(link.hash.slice(1))));
    }
    const count = [...sections.values()].filter((section) => !section.open).length;
    content.querySelector(".es-line").textContent =
      count === 0 ? "All sections are open."
        : count === 1 ? "1 section is closed. Its title opens it."
          : `${count} sections are closed. Their titles open them.`;
  }

  function open(section, on) {
    if (section.open === on) return;
    section.open = on;
    draw(section);
    note();
  }

  /* In the short view a closed section's title is a button. */
  function button(section, wanted) {
    const { head, body } = section;
    const found = head.querySelector(".es-toggle");
    if (wanted && !found) {
      const toggle = document.createElement("button");
      toggle.type = "button";
      toggle.className = "es-toggle";
      toggle.setAttribute("aria-controls", body.id);
      toggle.append(...[...head.childNodes].filter((node) => !node.classList?.contains("headerlink")));
      head.prepend(toggle);
    } else if (!wanted && found) {
      found.replaceWith(...found.childNodes);
    }
  }

  /* A term marked in a closed section has a second mark further on, which is
     plain text in the full view (tools/reader/meanings.py). */
  function meanings() {
    for (const term of content.querySelectorAll("a.es-meaning")) {
      term.classList.toggle("meaning", short());
      if (short()) {
        term.setAttribute("href", term.dataset.href);
        term.setAttribute("aria-describedby", term.dataset.card);
      } else {
        term.removeAttribute("href");
        term.removeAttribute("aria-describedby");
      }
    }
  }

  /* An answer between two questions of a self-test ends the list, and the next
     one starts at 1 again. The line above names questions by their numbers, so
     the short view counts on; the full one stays as it was. */
  function numbers() {
    for (const list of content.querySelectorAll("ol[data-es-from]")) {
      if (short()) list.setAttribute("start", list.dataset.esFrom);
      else list.removeAttribute("start");
    }
  }

  function apply() {
    for (const choice of switcher.querySelectorAll("button")) {
      choice.setAttribute("aria-pressed", String((choice.dataset.esView === "essentials") === short()));
    }
    for (const section of sections.values()) {
      button(section, short());
      draw(section);
    }
    meanings();
    numbers();
    note();
  }

  function choose(view) {
    root.classList.toggle("es-short", view === "essentials");
    apply();
  }

  /* Open what an address points at, and its parents; then show it. */
  function go(hash) {
    let id;
    try { id = decodeURIComponent(hash.slice(1)); } catch { return; }
    const target = id && document.getElementById(id);
    if (!target || !content.contains(target)) return;
    const section = sectionOf(target);
    if (section) open(section, true);
    if (!short()) return;                    // the browser has done the rest
    for (let box = target.closest("details"); box; box = box.parentElement.closest("details")) box.open = true;
    requestAnimationFrame(() => target.scrollIntoView());
  }

  switcher.addEventListener("click", (event) => {
    const choice = event.target.closest("button");
    if (!choice) return;
    try { localStorage.setItem(KEY, choice.dataset.esView); } catch { /* the choice lasts this page */ }
    choose(choice.dataset.esView);
  });

  for (const section of sections.values()) {
    // A click on the button always counts. One beside it does not while text is
    // selected: the reader may have just selected the title.
    section.head.addEventListener("click", (event) => {
      if (!short() || event.target.closest("a")) return;
      if (event.target.closest(".es-toggle") || !String(getSelection())) open(section, !section.open);
    });
    // The browser found text in a closed section and is about to show it.
    section.body.addEventListener("beforematch", () => {
      section.open = true;
      draw(section);
      note();
    });
  }

  /* A long block shows its first lines. */
  function whole(button) {
    const block = button.closest(".es-long");
    block.classList.add("es-all");
    return block.querySelector("pre > code");
  }
  content.addEventListener("click", (event) => {
    const more = event.target.closest("button.es-more");
    if (!more) return;
    const code = whole(more);
    code.tabIndex = -1;
    code.focus({ preventScroll: true });
  });
  // The browser scrolls a shortened block to something it found in it: show it all.
  content.addEventListener("scroll", (event) => {
    const block = event.target.closest?.(".es-long:not(.es-all)");
    if (block && short() && event.target.scrollTop > 0) {
      event.target.scrollTop = 0;
      whole(block.querySelector(".es-more"));
    }
  }, true);

  // A link to where the address already is changes nothing, so clicks count too.
  document.addEventListener("click", (event) => {
    const link = event.target.closest?.("a[href]");
    if (link && link.hash && link.pathname === location.pathname && link.host === location.host) {
      setTimeout(go, 0, link.hash);
    }
  });
  addEventListener("hashchange", () => go(location.hash));

  // Back from another page: the choice may have changed there.
  addEventListener("pageshow", (event) => {
    if (!event.persisted) return;
    try { choose(localStorage.getItem(KEY) === "essentials" ? "essentials" : "full"); } catch { /* as it was */ }
  });

  apply();
  root.classList.add("es-ready");
  go(location.hash);
  if (location.hash) addEventListener("load", () => go(location.hash), { once: true });
})();
