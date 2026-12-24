/* Opens the meaning of a glossary term next to it.
 *
 * The build marks the terms as links to Appendix B and puts their definitions
 * at the end of the page (tools/reader/meanings.py). A mouse over a term, the
 * Tab key or a tap opens a copy right after the term, so that Tab goes on into
 * its links. Escape, a tap elsewhere or leaving closes it. Without this file the
 * links still lead to the glossary.
 */
(() => {
  "use strict";

  const WAIT = 250;          // a mouse that only passes by opens nothing
  const LINGER = 250;        // time to move the mouse from the term to the card
  const EDGE = 12;           // px kept free at each side of the screen
  const GAP = 6;             // px between the term and the card

  let term = null;
  let card = null;
  let timer = 0;
  let touch = false;

  function place() {
    const lines = term.getClientRects();
    const first = lines[0];
    const last = lines[lines.length - 1];
    const bar = document.querySelector(".md-header");
    const top = Math.max(bar ? bar.getBoundingClientRect().bottom : 0, 0) + GAP;
    const bottom = window.innerHeight - EDGE;
    if (last.bottom < top || first.top > window.innerHeight) return close();

    const below = bottom - last.bottom - GAP;
    const above = first.top - GAP - top;
    card.style.maxHeight = "";
    const under = card.offsetHeight <= below || below >= above;
    card.style.maxHeight = `${Math.max(under ? below : above, 0)}px`;
    const side = document.documentElement.clientWidth - EDGE - card.offsetWidth;
    card.style.left = `${Math.max(EDGE, Math.min(under ? last.left : first.left, side))}px`;
    card.style.top = `${under ? last.bottom + GAP : first.top - GAP - card.offsetHeight}px`;
  }

  function open(link) {
    clearTimeout(timer);
    if (link === term) return;
    close();
    const text = document.getElementById(link.getAttribute("aria-describedby"));
    if (!text) return;
    card = text.parentElement.cloneNode(true);
    card.querySelectorAll("[id]").forEach((part) => part.removeAttribute("id"));
    card.setAttribute("role", "group");
    card.setAttribute("aria-label", `Meaning of ${link.textContent}`);
    term = link;
    term.after(card);
    term.classList.add("meaning--open");
    place();
  }

  function close() {
    clearTimeout(timer);
    if (!card) return;
    term.classList.remove("meaning--open");
    card.remove();
    term = card = null;
  }

  const link = (event) => event.target.closest?.("a.meaning");
  const inside = (node) => Boolean(card && node && (card.contains(node) || term.contains(node)));

  document.addEventListener("pointerdown", (event) => {
    touch = event.pointerType !== "mouse";
    if (!link(event) && !inside(event.target)) close();
  });
  document.addEventListener("click", (event) => {
    const found = link(event);
    if (!found || !touch) return;
    event.preventDefault();
    if (found === term) close(); else open(found);
  });
  document.addEventListener("pointerover", (event) => {
    if (event.pointerType !== "mouse") return;
    const found = link(event);
    if (found && found !== term) {
      clearTimeout(timer);
      timer = setTimeout(open, WAIT, found);
    } else if (inside(event.target)) {
      clearTimeout(timer);
    }
  });
  document.addEventListener("pointerout", (event) => {
    if (event.pointerType !== "mouse" || inside(event.relatedTarget)) return;
    if (link(event) || inside(event.target)) {
      clearTimeout(timer);
      if (card && !card.contains(document.activeElement)) timer = setTimeout(close, LINGER);
    }
  });
  document.addEventListener("focusin", (event) => {
    const found = link(event);
    if (found && found.matches(":focus-visible")) open(found);
    else if (!inside(event.target)) close();
  });
  document.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || !card) return;
    if (card.contains(document.activeElement)) {
      const back = term;
      close();
      back.focus({ preventScroll: true });
      close();                             // the focus opened it again
    } else {
      close();
    }
  });
  addEventListener("scroll", () => card && place(), { passive: true, capture: true });
  addEventListener("resize", () => card && place());
})();
