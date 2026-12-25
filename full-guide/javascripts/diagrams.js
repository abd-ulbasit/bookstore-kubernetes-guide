/* The buttons under a drawn diagram: enlarge it, walk through a sequence step
 * by step, let dots run along the lines. The drawing and its text are complete
 * without this file, so it adds the buttons itself: a reader without
 * JavaScript never sees one that does nothing. */
(() => {
  const still = matchMedia("(prefers-reduced-motion: reduce)");
  const SVG = "http://www.w3.org/2000/svg";

  const make = (tag, className, text) => {
    const element = document.createElement(tag);
    element.className = className;
    if (text) element.textContent = text;
    return element;
  };
  const button = (text, action) => {
    const b = make("button", "dg-button", text);
    b.type = "button";
    b.addEventListener("click", action);
    return b;
  };

  /* One dialog for the page. The drawing itself moves into it and back, with
   * its buttons, so a step or the dots stay as they are. */
  let dialog, whole;
  function enlarge(figure, view, tools, opener) {
    if (!dialog) {
      dialog = make("dialog", "dg dg-dialog");
      dialog.addEventListener("click", (event) => { if (event.target === dialog) dialog.close(); });
      document.body.append(dialog);
      whole = button("Whole drawing", () => fit(!dialog.classList.contains("dg-fit")));
    }
    const close = button("Close", () => dialog.close());
    const text = figure.querySelector(".dg-text");
    figure.style.minHeight = `${figure.offsetHeight}px`; // the page behind does not jump
    dialog.setAttribute("aria-label", view.querySelector("title").textContent);
    dialog.style.cssText = figure.style.cssText;
    dialog.style.minHeight = "";
    opener.hidden = true;
    const box = view.querySelector("svg").viewBox.baseVal;
    view.style.setProperty("--dg-ratio", box.width / box.height);
    fit(false);
    tools.append(whole, close);
    dialog.append(tools, view);
    dialog.showModal();
    whole.hidden = view.scrollWidth <= view.clientWidth + 1 && view.scrollHeight <= view.clientHeight + 1;
    close.focus();
    dialog.addEventListener("close", () => {
      close.remove();
      whole.remove();
      opener.hidden = false;
      figure.insertBefore(view, text);
      figure.insertBefore(tools, text);
      figure.style.minHeight = "";
      scrollable(view);
      opener.focus({ preventScroll: true });
    }, { once: true });
  }

  /* All of a drawing at once, however small, or at a size to read. */
  function fit(on) {
    dialog.classList.toggle("dg-fit", on);
    whole.setAttribute("aria-pressed", String(on));
  }

  /* A box that scrolls must be reachable with the keyboard. */
  function scrollable(view) {
    if (view.scrollWidth > view.clientWidth + 1) view.tabIndex = 0;
    else view.removeAttribute("tabindex");
  }

  function steps(svg, tools) {
    const all = [...svg.querySelectorAll(".s")];
    if (all.length < 2) return;
    let now = 0; // 0: everything is shown
    const status = make("span", "dg-status");
    status.setAttribute("role", "status");
    const back = button("Back", () => show(Math.max(1, now - 1)));
    const next = button("Next step", () => show(now + 1));
    const reset = button("Show all", () => { show(0); next.focus(); });
    function show(step) {
      now = step;
      svg.classList.toggle("dg-walk", now > 0);
      all.forEach((s, i) => {
        s.classList.toggle("on", i < now);
        s.classList.toggle("now", i === now - 1);
      });
      if (now) {
        const words = [...all[now - 1].querySelectorAll("text:not(.count)")].map((t) => t.textContent).join(" ");
        status.innerHTML = `Step ${now} of ${all.length}<span class="dg-sr"></span>`;
        status.lastChild.textContent = `: ${words}`;
        all[now - 1].scrollIntoView({ block: "nearest", inline: "nearest" });
      } else {
        status.textContent = "";
      }
      if (now === all.length && document.activeElement === next) back.focus();
      if (now < 2 && document.activeElement === back) next.focus();
      back.disabled = now < 2;
      next.disabled = now === all.length;
      reset.hidden = now === 0;
    }
    show(0);
    tools.append(back, next, reset, status);
  }

  function dots(svg, tools) {
    const lines = [...svg.querySelectorAll(".e:not(.still)")];
    if (!lines.length) return;
    let running = [];
    const toggle = button("Moving dots", () => set(!running.length));
    function set(on) {
      running.forEach((dot) => dot.remove());
      running = on ? lines.map((line, i) => {
        const dot = document.createElementNS(SVG, "circle");
        const move = document.createElementNS(SVG, "animateMotion");
        dot.setAttribute("class", "dg-dot");
        dot.setAttribute("r", "3.6");
        const attributes = { path: line.getAttribute("d"), dur: `${Math.max(1.4, line.getTotalLength() / 90).toFixed(2)}s`,
          begin: `${-(i % 5) * 0.4}s`, repeatCount: "indefinite" };
        for (const [name, value] of Object.entries(attributes)) move.setAttribute(name, value);
        dot.append(move);
        line.after(dot);
        return dot;
      }) : [];
      toggle.setAttribute("aria-pressed", String(on));
    }
    const allow = () => {
      if (still.matches) set(false);
      toggle.hidden = still.matches;
    };
    set(false);
    allow();
    still.addEventListener("change", allow);
    tools.append(toggle);
  }

  for (const figure of document.querySelectorAll("figure.dg")) {
    const view = figure.querySelector(".dg-view");
    const svg = view.querySelector("svg");
    const tools = make("div", "dg-tools");
    const opener = button("Enlarge", () => enlarge(figure, view, tools, opener));
    tools.append(opener);
    dots(svg, tools);
    steps(svg, tools);
    view.after(tools);
    view.addEventListener("click", () => {
      if (!view.closest("dialog") && !String(getSelection())) opener.click();
    });
    scrollable(view);
    new ResizeObserver(() => scrollable(view)).observe(view);
  }
  document.documentElement.classList.add("dg-ready");
})();
