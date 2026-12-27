// Good and bad marks on the results, for the owner signed in (the server puts data-feedback on the list only then): they are
// sent to /feedback and kept in the data directory for `dksearch eval`. Nothing here works without the server's say-so.
"use strict";
(function () {
  var list = document.querySelector("ol.results[data-feedback]");
  if (!list || !window.fetch) return;
  var query = list.getAttribute("data-q") || "";
  function send(url, grade, done) {
    var body = "q=" + encodeURIComponent(query) + "&url=" + encodeURIComponent(url) + "&grade=" + grade;
    fetch("/feedback", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: body })
      .then(function (r) { done(r.ok); })
      .catch(function () { done(false); });
  }
  Array.prototype.forEach.call(list.querySelectorAll("li"), function (li) {
    var shown = li.querySelector(".url");
    if (!shown) return;
    var url = shown.textContent.trim();
    var bar = document.createElement("span");
    bar.className = "fb";
    var state = 0;
    [["good", 1, "A good answer to this search"], ["bad", -1, "This should not have been shown for this search"]].forEach(function (d) {
      var b = document.createElement("button");
      b.type = "button";
      b.textContent = d[0];
      b.title = d[2];
      b.className = "fb-" + d[0];
      b.addEventListener("click", function () {
        var next = state === d[1] ? 0 : d[1]; // the same button again takes the mark back
        send(url, next, function (ok) {
          if (!ok) { bar.setAttribute("data-failed", "1"); return; }
          bar.removeAttribute("data-failed");
          state = next;
          Array.prototype.forEach.call(bar.children, function (c) { c.classList.remove("on"); });
          if (next !== 0) b.classList.add("on");
        });
      });
      bar.appendChild(b);
    });
    shown.appendChild(bar);
  });
})();

// The owner's "a site is missing" form under the results: the address is sent to /suggest, which adds it to the sites to
// crawl and keeps it as a good answer for this search.
"use strict";
(function () {
  var form = document.querySelector("form.suggest[data-q]");
  if (!form || !window.fetch) return;
  var msg = form.querySelector(".msg");
  form.addEventListener("submit", function (e) {
    e.preventDefault();
    var url = form.elements["url"].value.trim();
    if (!url) return;
    msg.textContent = "…";
    fetch("/suggest", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: "q=" + encodeURIComponent(form.getAttribute("data-q")) + "&url=" + encodeURIComponent(url) })
      .then(function (r) { return r.text().then(function (t) { msg.textContent = t.trim(); if (r.ok) form.elements["url"].value = ""; }); })
      .catch(function () { msg.textContent = "could not reach the server"; });
  });
  // A text area: Enter is a new line, Ctrl+Enter (or Cmd+Enter) sends, and the box grows with what is pasted.
  var area = form.elements["url"];
  function fit() { area.style.height = "auto"; area.style.height = Math.min(area.scrollHeight + 2, 240) + "px"; }
  area.addEventListener("input", fit);
  area.addEventListener("keydown", function (e) {
    if (e.key === "Enter" && (e.ctrlKey || e.metaKey) && !e.isComposing && form.requestSubmit) { e.preventDefault(); form.requestSubmit(); }
  });
})();

// The search box as a multi-line field: Enter searches, Shift+Enter starts a new line, and the box grows with its text.
// The page works without this file (a one-line box that searches on Enter); this only upgrades it.
"use strict";
(function () {
  var box = document.querySelector('form.search input[name="q"]');
  if (!box || !window.HTMLFormElement || !HTMLFormElement.prototype.requestSubmit) return;

  var area = document.createElement("textarea");
  area.name = "q";
  area.rows = 1;
  if (box.maxLength > 0) area.maxLength = box.maxLength;
  area.value = box.value;
  area.className = box.className;
  area.setAttribute("aria-label", box.getAttribute("aria-label") || "Search");
  area.setAttribute("spellcheck", "true");
  area.setAttribute("enterkeyhint", "search");
  var focused = document.activeElement === box || box.hasAttribute("autofocus");

  function fit() {
    area.style.height = "auto";
    area.style.height = area.scrollHeight + 2 + "px";
  }
  area.addEventListener("keydown", function (e) {
    // Enter searches; Shift+Enter (or an input method still composing) is left alone: it is a line break.
    if (e.key === "Enter" && !e.shiftKey && !e.isComposing && area.form) {
      e.preventDefault();
      area.form.requestSubmit();
    }
  });
  area.addEventListener("input", fit);
  box.replaceWith(area);
  fit();
  if (focused) {
    area.focus();
    area.setSelectionRange(area.value.length, area.value.length);
  }
})();

// A picture that cannot be loaded (a dead link on a page of the web) is left out of the gallery instead of showing a
// broken-image icon.
(function () {
  var imgs = document.querySelectorAll(".gallery img");
  Array.prototype.forEach.call(imgs, function (img) {
    function drop() {
      var li = img.closest ? img.closest("li") : null;
      if (li) li.hidden = true;
    }
    img.addEventListener("error", drop);
    // It may already have failed before this script ran.
    if (img.complete && img.currentSrc && img.naturalWidth === 0) drop();
  });
})();

// The chat page: the question appears at once and the answer as it is written. The finished page is then loaded from the
// server, which shows that exchange without asking again. Without this the form loads the page when the answer is done.
(function () {
  var form = document.querySelector("form.ask");
  if (!form || !window.fetch || !window.ReadableStream || !window.TextDecoder || !window.URLSearchParams) return;
  // A page brought back with "Back" must not show a half-written answer.
  window.addEventListener("pageshow", function (e) { if (e.persisted) location.reload(); });
  form.addEventListener("submit", function (e) {
    e.preventDefault();
    var params = new URLSearchParams(new FormData(form));
    var button = form.querySelector("button[type=submit]");
    function add(parent, tag, cls, text) {
      var el = document.createElement(tag);
      el.className = cls;
      if (text) el.textContent = text;
      parent.appendChild(el);
      return el;
    }
    var old = document.getElementById("latest");
    if (old) old.removeAttribute("id");
    var turn = document.createElement("section");
    turn.className = "turn";
    turn.id = "latest";
    add(turn, "p", "you", params.get("q"));
    var bot = add(turn, "div", "bot", "");
    var status = add(bot, "p", "muted small", "Sending\u2026");
    status.setAttribute("role", "status");
    var words = add(bot, "div", "writing", "");
    form.parentNode.insertBefore(turn, form);
    button.disabled = true;
    var box = form.querySelector("textarea[name=q]");
    box.value = "";
    box.style.height = "";
    var intro = document.querySelector("body.chat main > p.muted:not(.small)");
    if (intro) intro.hidden = true;
    turn.scrollIntoView();

    var got = false, ended = false;
    function stop(why) {
      ended = true;
      status.textContent = why;
      box.value = params.get("q");
      button.disabled = false;
    }
    // The finished answer is put in the place of the words as they came, so that the page does not move and what is
    // already on it stays, even if the server no longer holds the earlier turns.
    function show(url) {
      fetch(url, { credentials: "same-origin" })
        .then(function (r) {
          if (!r.ok) throw new Error("no page");
          return r.text();
        })
        .then(function (html) {
          var page = new DOMParser().parseFromString(html, "text/html");
          var done = page.getElementById("latest");
          if (!done || !done.querySelector(".bot")) throw new Error("no answer in the page");
          var number = document.querySelectorAll("main > section.turn").length;
          // Its panel of sources gets a number no turn above it has.
          var panel = done.querySelector("aside.facts");
          if (panel) {
            var was = panel.id.slice("facts-".length);
            var renumber = function (text) {
              return text.replace("#facts-" + was, "#facts-" + number).replace("#src-" + was + "-", "#src-" + number + "-")
                .replace(/^facts-\d+$/, "facts-" + number).replace(/^src-\d+-/, "src-" + number + "-");
            };
            done.querySelectorAll("[id], a[href^='#']").forEach(function (el) {
              if (el.id) el.id = renumber(el.id);
              var href = el.getAttribute("href");
              if (href) el.setAttribute("href", renumber(href));
            });
          }
          // Only the newest turn has the floating button.
          document.querySelectorAll("a.facts-open").forEach(function (a) { a.remove(); });
          turn.replaceWith(document.adoptNode(done));
          var side = document.querySelector("nav.chat-side"), fresh = page.querySelector("nav.chat-side");
          if (side && fresh) side.replaceWith(document.adoptNode(fresh));
          var talk = form.querySelector("input[name=talk]");
          if (!talk) {
            talk = document.createElement("input");
            talk.type = "hidden";
            talk.name = "talk";
            form.appendChild(talk);
          }
          talk.value = params.get("talk");
          history.replaceState(null, "", url);
          button.disabled = false;
          box.focus({ preventScroll: true });
        })
        .catch(function () { location.assign(url + "#latest"); });
    }
    function read(line) {
      if (!line) return;
      var m = JSON.parse(line);
      got = true;
      if (m.s) status.textContent = m.s;
      if (m.t) {
        // Follow the words only while the reader is at the foot, and never past the start of the question.
        var below = window.innerHeight + window.scrollY >= document.body.scrollHeight - 80;
        words.textContent += m.t;
        if (below && turn.getBoundingClientRect().top > 60) window.scrollTo(0, document.body.scrollHeight);
      }
      if (m.note) stop(m.note);
      if (m.talk) {
        ended = true;
        params.set("talk", m.talk);
        show("/chat?" + params.toString());
      }
    }
    fetch("/chat/live?" + params.toString(), { credentials: "same-origin" })
      .then(function (r) {
        if (!r.ok || !r.body) throw new Error("no live answer");
        var reader = r.body.getReader(), decoder = new TextDecoder(), held = "";
        function next() {
          return reader.read().then(function (part) {
            held += decoder.decode(part.value || new Uint8Array(0), { stream: !part.done });
            var lines = held.split("\n");
            held = lines.pop();
            lines.forEach(read);
            if (!part.done) return next();
            if (!ended) stop("The connection was lost before the answer was finished.");
          });
        }
        return next();
      })
      .catch(function () {
        // Nothing arrived: send the form the ordinary way.
        if (!got) { box.value = params.get("q"); form.submit(); return; }
        stop("The connection was lost before the answer was finished.");
      });
  });
})();

// The chat's question box: Enter sends, Shift+Enter starts a new line; it grows as it fills, then scrolls.
"use strict";
(function () {
  var area = document.querySelector(".ask textarea[name=q]");
  if (!area) return;
  area.addEventListener("input", function () {
    area.style.height = "auto";
    area.style.height = area.scrollHeight + 2 + "px"; // the style sheet caps it
  });
  area.addEventListener("keydown", function (e) {
    if (e.key === "Enter" && !e.shiftKey && !e.isComposing && area.form.requestSubmit) {
      e.preventDefault();
      area.form.requestSubmit();
    }
  });
})();

// Attaching a file reloads the page: what was typed is kept across it.
"use strict";
(function () {
  var area = document.querySelector(".ask textarea[name=q]"), form = document.getElementById("attach");
  if (!area || !form || !window.sessionStorage) return;
  var typed = sessionStorage.getItem("dk-typed");
  if (typed) { area.value = typed; sessionStorage.removeItem("dk-typed"); }
  form.addEventListener("submit", function () { sessionStorage.setItem("dk-typed", area.value); });
})();
