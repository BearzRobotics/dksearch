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
      // As if the Search button were pressed: it carries the chosen search type (Images, Docs, ...), which a
      // submit with no button would leave out.
      area.form.requestSubmit(area.form.querySelector('button[type="submit"]'));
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
    area.style.height = "";
    if (area.scrollHeight > area.clientHeight) area.style.height = area.scrollHeight + "px"; // the style sheet caps it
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
  area.dispatchEvent(new Event("input")); // what was brought back may need a taller box
  // Choosing a file is enough: there is no second button to press.
  var pick = document.querySelector('.ask input[type="file"]');
  if (pick && form.requestSubmit) pick.addEventListener("change", function () { if (pick.files.length) form.requestSubmit(); });
})();

// Speaking a question: record, make it the 16 kHz WAV the model takes, and put the words in the box to be looked over.
// Browsers give the microphone only to pages from this machine or over HTTPS.
"use strict";
(function () {
  var mic = document.querySelector(".ask .mic"), area = document.querySelector(".ask textarea[name=q]");
  var Ctx = window.AudioContext || window.webkitAudioContext;
  if (!mic || !area || !window.MediaRecorder || !Ctx || !window.OfflineAudioContext || !navigator.mediaDevices) return;
  mic.hidden = false;
  var recorder = null, timer = 0, usual = area.placeholder;
  function say(text) { area.placeholder = text || usual; }
  function wav(samples, rate) {
    var view = new DataView(new ArrayBuffer(44 + samples.length * 2));
    function text(at, s) { for (var i = 0; i < s.length; i++) view.setUint8(at + i, s.charCodeAt(i)); }
    text(0, "RIFF"); view.setUint32(4, 36 + samples.length * 2, true); text(8, "WAVE");
    text(12, "fmt "); view.setUint32(16, 16, true); view.setUint16(20, 1, true); view.setUint16(22, 1, true);
    view.setUint32(24, rate, true); view.setUint32(28, rate * 2, true); view.setUint16(32, 2, true); view.setUint16(34, 16, true);
    text(36, "data"); view.setUint32(40, samples.length * 2, true);
    for (var i = 0; i < samples.length; i++) view.setInt16(44 + i * 2, Math.max(-1, Math.min(1, samples[i])) * 32767, true);
    return view.buffer;
  }
  function send(blob) {
    say("Writing down what you said\u2026");
    mic.disabled = true;
    var ctx = new Ctx();
    blob.arrayBuffer()
      .then(function (bytes) { return ctx.decodeAudioData(bytes); })
      .then(function (sound) {
        var rate = 16000, off = new OfflineAudioContext(1, Math.ceil(Math.min(sound.duration, 30) * rate), rate);
        var from = off.createBufferSource();
        from.buffer = sound;
        from.connect(off.destination);
        from.start();
        return off.startRendering();
      })
      .then(function (done) {
        return fetch("/chat/dictate", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "audio/wav" }, body: wav(done.getChannelData(0), 16000) });
      })
      .then(function (r) {
        return r.text().then(function (words) {
          if (!r.ok) throw new Error(words);
          area.value = (area.value ? area.value + " " : "") + words;
          say();
          area.dispatchEvent(new Event("input"));
          area.focus();
        });
      })
      .catch(function (e) { say("Not taken down: " + (e.message || "try again").trim()); })
      .then(function () { mic.disabled = false; ctx.close(); });
  }
  mic.addEventListener("click", function () {
    if (recorder) { recorder.stop(); return; }
    mic.disabled = true;
    navigator.mediaDevices.getUserMedia({ audio: true }).then(function (stream) {
      var parts = [];
      recorder = new MediaRecorder(stream);
      recorder.ondataavailable = function (e) { parts.push(e.data); };
      recorder.onstop = function () {
        clearTimeout(timer);
        stream.getTracks().forEach(function (t) { t.stop(); });
        var blob = new Blob(parts, { type: recorder.mimeType });
        recorder = null;
        mic.setAttribute("aria-pressed", "false");
        send(blob);
      };
      recorder.start();
      timer = setTimeout(function () { if (recorder) recorder.stop(); }, 30000);
      mic.disabled = false;
      mic.setAttribute("aria-pressed", "true");
      say("Listening\u2026 press the microphone again when you are done");
    }, function () {
      mic.disabled = false;
      say("The browser did not allow the microphone.");
    });
  });
})();

// Good and bad on a chat answer and on each of its sources, for those allowed (the server writes p.marks only for them).
"use strict";
(function () {
  if (!window.fetch || !window.URLSearchParams) return;
  // Delegated: answers that arrive while the page is open are marked the same way. The buttons are made on demand.
  function fill(root) {
    Array.prototype.forEach.call(root.querySelectorAll("p.marks:not([data-ready])"), function (p) {
      p.setAttribute("data-ready", "1");
      [["good", 1], ["bad", -1]].forEach(function (d) {
        var b = document.createElement("button");
        b.type = "button";
        b.textContent = d[0];
        b.className = "fb-" + d[0];
        b.setAttribute("data-grade", d[1]);
        p.appendChild(b);
      });
    });
  }
  var main = document.querySelector("body.chat main");
  if (!main) return;
  fill(main);
  if (window.MutationObserver) new MutationObserver(function () { fill(main); }).observe(main, { childList: true, subtree: true });
  main.addEventListener("click", function (e) {
    var b = e.target, p = b.parentNode;
    if (!b.getAttribute || !b.getAttribute("data-grade") || !p.classList.contains("marks")) return;
    var taking = b.classList.contains("on"); // the same button again takes the mark back
    var body = new URLSearchParams({ q: p.getAttribute("data-q"), grade: taking ? 0 : b.getAttribute("data-grade") });
    if (p.hasAttribute("data-url")) body.set("url", p.getAttribute("data-url"));
    else {
      body.set("answer", p.getAttribute("data-answer"));
      body.set("mode", p.getAttribute("data-mode"));
      body.set("sources", p.getAttribute("data-sources"));
    }
    fetch("/feedback", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: body.toString() })
      .then(function (r) {
        if (!r.ok) { p.setAttribute("data-failed", "1"); return; }
        p.removeAttribute("data-failed");
        Array.prototype.forEach.call(p.children, function (c) { c.classList.remove("on"); });
        if (!taking) b.classList.add("on");
      })
      .catch(function () { p.setAttribute("data-failed", "1"); });
  });
})();

// A list with a search box (the templates page): what does not match is hidden as one types.
"use strict";
(function () {
  var box = document.querySelector("input[data-filter]");
  if (!box) return;
  box.addEventListener("input", function () {
    var words = box.value.toLowerCase().split(/\s+/);
    Array.prototype.forEach.call(document.querySelectorAll("li[data-name]"), function (li) {
      var name = li.getAttribute("data-name").toLowerCase();
      li.hidden = !words.every(function (w) { return name.indexOf(w) >= 0; });
    });
    Array.prototype.forEach.call(document.querySelectorAll("section"), function (s) {
      if (s.querySelector("li[data-name]")) s.hidden = !s.querySelector("li[data-name]:not([hidden])");
    });
  });
})();

// Spelling suggestions under the search box and the chat's question box, when the server has a word list
// (search.spelling_file). A tick box under the search form's Filters turns them off in this browser, for the chat too.
// Nothing is shown unless a word has a suggestion. Choosing a word puts it in the box.
"use strict";
(function () {
  var area = document.querySelector('form.search [name="q"], form.ask textarea[name="q"]');
  if (!area || !window.fetch) return;
  function get(text) {
    return fetch("/api/v1/spelling?q=" + encodeURIComponent(text), { credentials: "same-origin" })
      .then(function (r) { return r.ok ? r.json() : null; })
      .catch(function () { return null; });
  }
  get("").then(function (there) {
    if (!there) return;
    var on = true;
    try { on = localStorage.getItem("dk-spelling") !== "off"; } catch (e) {}
    var bar = document.createElement("div"), label = document.createElement("label"), tick = document.createElement("input"), list = document.createElement("span");
    bar.className = "spelling muted small";
    tick.type = "checkbox";
    tick.checked = on;
    label.className = "check";
    label.appendChild(tick);
    label.appendChild(document.createTextNode(" Suggest spellings"));
    list.setAttribute("aria-live", "polite");
    bar.hidden = true;
    bar.appendChild(list);
    var filters = area.form.querySelector(".filterrow > details");
    if (filters) filters.appendChild(label);
    if (area.form.classList.contains("ask")) area.parentNode.insertAdjacentElement("afterend", bar);
    else area.form.appendChild(bar);
    var timer = 0, asked = 0;
    function show(words) {
      list.textContent = "";
      bar.hidden = !words.length;
      words.forEach(function (w) {
        var one = document.createElement("span");
        one.appendChild(document.createTextNode(w.word + " \u2192 "));
        w.suggestions.forEach(function (s) {
          var b = document.createElement("button");
          b.type = "button";
          // Keep a capital the person typed.
          var put = w.word[0] !== w.word[0].toLowerCase() ? s[0].toUpperCase() + s.slice(1) : s;
          b.textContent = put;
          b.addEventListener("click", function () {
            var at = area.value.indexOf(w.word);
            if (at < 0) return;
            area.value = area.value.slice(0, at) + put + area.value.slice(at + w.word.length);
            area.dispatchEvent(new Event("input"));
            area.focus();
          });
          one.appendChild(b);
        });
        list.appendChild(one);
      });
    }
    function look() {
      var mine = ++asked;
      if (!tick.checked || !area.value.trim()) { show([]); return; }
      get(area.value.slice(0, 1000)).then(function (answer) { if (mine === asked && answer) show(answer.words); });
    }
    area.addEventListener("input", function () { clearTimeout(timer); timer = setTimeout(look, 500); });
    tick.addEventListener("change", function () {
      try { localStorage.setItem("dk-spelling", tick.checked ? "on" : "off"); } catch (e) {}
      look();
    });
    look();
  });
})();

// The list of dictionaries on a definition card: choosing one shows its entry in place.
"use strict";
(function () {
  var card = document.querySelector(".defcard"), form = card && card.querySelector("form");
  if (!form || !window.fetch || !window.DOMParser) return;
  var choice = form.querySelector("select"), asked = 0;
  form.querySelector("button").hidden = true;
  choice.addEventListener("change", function () {
    var mine = ++asked;
    var url = "/dictionary?panel=1&q=" + encodeURIComponent(form.querySelector('[name="q"]').value) + "&d=" + encodeURIComponent(choice.value);
    fetch(url, { credentials: "same-origin" })
      .then(function (r) { if (!r.ok) throw new Error(r.status); return r.text(); })
      .then(function (text) {
        var got = new DOMParser().parseFromString(text, "text/html").querySelector(".dictentry");
        if (mine !== asked) return;
        if (!got) throw new Error("no entry");
        card.querySelector(".dictentry").replaceWith(document.importNode(got, true));
      })
      // The dictionary page itself, when the entry could not be fetched.
      .catch(function () { if (mine === asked) form.submit(); });
  });
})();

// The Copy button of a code box, where the browser lets a page copy (this computer, or https).
"use strict";
(function () {
  if (!navigator.clipboard) return;
  function arm() {
    document.querySelectorAll(".codehead button[hidden]").forEach(function (b) { b.hidden = false; });
  }
  arm();
  // Answers arrive after the page.
  new MutationObserver(arm).observe(document.body, { childList: true, subtree: true });
  document.addEventListener("click", function (e) {
    var b = e.target.closest ? e.target.closest(".codehead button") : null;
    if (!b) return;
    navigator.clipboard.writeText(b.closest(".codebox").querySelector("pre").textContent).then(function () {
      b.textContent = "Copied";
      setTimeout(function () { b.textContent = "Copy"; }, 2000);
    });
  });
})();

// Choosing another order on a results page searches again at once. Without this script the Search button applies it.
(function () {
  var order = document.querySelector("form.search select.order");
  if (!order || document.body.classList.contains("home") || !order.form.requestSubmit) return;
  order.addEventListener("change", function () {
    var q = order.form.querySelector('[name="q"]');
    // The Search button is named as the sender: it carries the search type.
    if (q && q.value.trim()) order.form.requestSubmit(order.form.querySelector('button[type="submit"]'));
  });
})();
