// The PDF reader of a project: page pictures with their words over them, highlights and notes kept with the file,
// and passages or parts of a page copied into a note. The file itself is never written.
(function () {
  "use strict";
  var root = document.querySelector(".pdf-reader");
  if (!root) return;
  var id = root.dataset.id, n = root.dataset.n, name = root.dataset.name, count = +root.dataset.pages;
  var pages = root.querySelector(".pdf-pages"), list = root.querySelector(".pdf-marks"), said = root.querySelector(".pdf-said");
  var into = root.querySelector(".pdf-into"), areaButton = root.querySelector(".pdf-area"), bar = document.createElement("div");
  var spots = [], sheets = [], area = false, pick = null;
  var here = "projects/file?id=" + id + "&n=" + n;
  var at = "file?id=" + id + "&n=" + n;

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined) e.textContent = text;
    return e;
  }
  function button(text, cls, act) {
    var b = el("button", cls, text);
    b.type = "button";
    b.addEventListener("click", act);
    return b;
  }
  function tell(text) { said.textContent = text; }
  function post(fields) {
    fields.id = id;
    fields.n = n;
    return fetch("../projects", {
      method: "POST", credentials: "same-origin",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams(fields).toString()
    }).then(function (r) {
      if (!r.ok) throw new Error(r.status === 413 ? "It does not fit: the note or the list of highlights is full." : "It could not be saved (" + r.status + ").");
      return r.json();
    }).catch(function (e) { tell(e.message); throw e; });
  }

  // Lines of a selection as one rectangle each, in ten-thousandths of the page.
  function merge(rects) {
    rects.sort(function (a, b) { return a.y - b.y || a.x - b.x; });
    var out = [];
    rects.forEach(function (r) {
      var last = out[out.length - 1];
      if (last && Math.abs(last.y - r.y) < r.h / 2) {
        var right = Math.max(last.x + last.w, r.x + r.w);
        last.x = Math.min(last.x, r.x);
        last.w = right - last.x;
        last.h = Math.max(last.h, r.h);
      } else out.push(r);
    });
    return out.slice(0, 200);
  }
  function inPage(box, sheet) {
    var p = sheet.getBoundingClientRect();
    var x = Math.max(0, box.left - p.left), y = Math.max(0, box.top - p.top);
    var w = Math.min(p.width, box.right - p.left) - x, h = Math.min(p.height, box.bottom - p.top) - y;
    if (w <= 1 || h <= 1) return null;
    function part(v, of) { return Math.round(v / of * 10000); }
    return { x: part(x, p.width), y: part(y, p.height), w: part(w, p.width), h: part(h, p.height) };
  }
  function written(rects) { return rects.map(function (r) { return [r.x, r.y, r.w, r.h].join(","); }).join(";"); }

  function draw() {
    sheets.forEach(function (sheet) { sheet.querySelectorAll(".pdf-spot").forEach(function (s) { s.remove(); }); });
    spots.forEach(function (spot, i) {
      var sheet = sheets[spot.page - 1];
      if (!sheet) return;
      spot.rects.forEach(function (r) {
        var box = el("div", "pdf-spot c" + spot.color);
        box.dataset.at = i;
        box.style.left = r.x / 100 + "%";
        box.style.top = r.y / 100 + "%";
        box.style.width = r.w / 100 + "%";
        box.style.height = r.h / 100 + "%";
        sheet.appendChild(box);
      });
    });
    list.textContent = "";
    if (!spots.length) list.appendChild(el("p", "muted small", "Select words to highlight them, or use Area for a picture or a scanned page."));
    spots.map(function (s, i) { return { s: s, i: i }; }).sort(function (a, b) { return a.s.page - b.s.page || a.s.rects[0].y - b.s.rects[0].y; }).forEach(function (both) {
      var spot = both.s, i = both.i, item = el("div", "pdf-mark c" + spot.color);
      item.dataset.at = i;
      item.appendChild(button("p. " + spot.page, "pdf-goto", function () { go(spot.page, spot.rects[0].y); }));
      if (spot.words) item.appendChild(el("blockquote", "", spot.words.length > 220 ? spot.words.slice(0, 220) + "…" : spot.words));
      var note = item.appendChild(el("textarea", ""));
      note.value = spot.note;
      note.rows = 2;
      note.placeholder = "Your note";
      note.setAttribute("aria-label", "Note on page " + spot.page);
      note.addEventListener("change", function () {
        post({ action: "spot-note", at: i, note: note.value }).then(function (got) { spots = got.spots; draw(); tell("Saved."); });
      });
      var row = item.appendChild(el("div", "row"));
      row.appendChild(button("To note", "btn secondary small", function () { capture(spot); }));
      row.appendChild(button("Remove", "btn secondary small", function () {
        post({ action: "unspot", at: i }).then(function (got) { spots = got.spots; draw(); });
      }));
      list.appendChild(item);
    });
  }

  function plain(text) { return text.replace(/\s+/g, " ").trim().replace(/[\\`*_\[\]<>#|~]/g, "\\$&"); }
  function capture(spot) {
    var title = name.replace(/[\[\]]/g, " ") + ", p. " + spot.page;
    var back = "[" + title + "](" + here + "&view=1#page-" + spot.page + ")";
    var text;
    if (spot.words) text = "> " + plain(spot.words) + "\n>\n> — " + back;
    else {
      var r = spot.rects[0];
      text = "![" + title + "](" + here + "&page=" + spot.page + "&crop=" + written([r]) + ")\n\n" + back;
    }
    if (spot.note) text += "\n\n" + spot.note;
    post({ action: "capture", note: into.value, title: "Notes on " + name, text: text }).then(function (got) {
      if (into.value === "0") {
        var option = into.appendChild(el("option", "", "Notes on " + name));
        option.value = got.note;
        into.value = got.note;
      }
      tell("");
      said.appendChild(document.createTextNode("Added to "));
      var link = said.appendChild(el("a", "", into.options[into.selectedIndex].textContent));
      link.href = "../projects?id=" + id + "&note=" + got.note;
      link.target = "_blank";
    });
  }

  function hide() { bar.hidden = true; pick = null; pages.querySelectorAll(".pdf-drag").forEach(function (d) { d.remove(); }); }
  function add(color, then) {
    if (!pick) return;
    var made = pick;
    window.getSelection().removeAllRanges();
    hide();
    var waiting = made.map(function (spot) {
      return function () {
        return post({ action: "spot", page: spot.page, color: color, rects: written(spot.rects), words: spot.words, note: "" }).then(function (got) {
          spots = got.spots;
          draw();
        });
      };
    });
    waiting.reduce(function (p, f) { return p.then(f); }, Promise.resolve()).then(function () { if (then) then(spots.length - 1); });
  }
  bar.className = "pdf-pick";
  bar.hidden = true;
  ["yellow", "green", "blue", "pink"].forEach(function (colour, i) {
    var b = bar.appendChild(button("", "swatch c" + i, function () { add(i); }));
    b.title = "Highlight " + colour;
    b.setAttribute("aria-label", "Highlight " + colour);
  });
  bar.appendChild(button("Note", "btn small", function () {
    add(0, function (i) {
      var note = list.querySelector('.pdf-mark[data-at="' + i + '"] textarea');
      if (note) { note.scrollIntoView({ block: "center" }); note.focus(); }
    });
  }));
  bar.appendChild(button("To note", "btn small", function () {
    if (!pick) return;
    var made = pick;
    window.getSelection().removeAllRanges();
    hide();
    made.forEach(function (spot) { capture({ page: spot.page, rects: spot.rects, words: spot.words, note: "" }); });
  }));
  root.appendChild(bar);
  function offer(x, y) {
    var r = root.getBoundingClientRect();
    bar.hidden = false;
    bar.style.left = Math.max(0, Math.min(x - r.left, r.width - 220)) + "px";
    bar.style.top = y - r.top + 8 + "px";
  }

  function selected() {
    var sel = window.getSelection();
    if (!sel.rangeCount || sel.isCollapsed || !pages.contains(sel.anchorNode)) return;
    var range = sel.getRangeAt(0), made = [], boxes = Array.from(range.getClientRects());
    sheets.forEach(function (sheet, i) {
      var spans = Array.from(sheet.querySelectorAll(".pdf-text span")).filter(function (s) { return range.intersectsNode(s); });
      if (!spans.length) return;
      // Only the chosen part of the first and last words.
      var words = spans.map(function (s) {
        var t = s.firstChild, from = t === range.startContainer ? range.startOffset : 0, to = t === range.endContainer ? range.endOffset : t.length;
        return t.data.slice(from, to);
      }).join("").trim();
      var rects = boxes.filter(function (b) { return b.width > 1 && b.height > 1 && b.height < sheet.clientHeight / 5; }).map(function (b) { return inPage(b, sheet); }).filter(Boolean);
      if (words && rects.length) made.push({ page: i + 1, words: words.slice(0, 4000), rects: merge(rects) });
    });
    if (!made.length) return;
    pick = made;
    var last = boxes[boxes.length - 1];
    offer(last.right, last.bottom);
  }

  // Area: drag a box over a page.
  var drag = null;
  pages.addEventListener("pointerdown", function (event) {
    if (bar.contains(event.target)) return;
    hide();
    var sheet = event.target.closest(".pdf-page");
    if (!area || !sheet || event.button !== 0) return;
    event.preventDefault();
    drag = { sheet: sheet, x: event.clientX, y: event.clientY, box: sheet.appendChild(el("div", "pdf-drag")) };
  });
  function dragged(event) {
    return { left: Math.min(drag.x, event.clientX), top: Math.min(drag.y, event.clientY), right: Math.max(drag.x, event.clientX), bottom: Math.max(drag.y, event.clientY) };
  }
  window.addEventListener("pointermove", function (event) {
    if (!drag) return;
    var r = inPage(dragged(event), drag.sheet);
    if (!r) return;
    drag.box.style.left = r.x / 100 + "%";
    drag.box.style.top = r.y / 100 + "%";
    drag.box.style.width = r.w / 100 + "%";
    drag.box.style.height = r.h / 100 + "%";
  });
  window.addEventListener("pointerup", function (event) {
    if (bar.contains(event.target)) return;
    if (drag) {
      var sheet = drag.sheet, r = inPage(dragged(event), sheet);
      drag = null;
      if (!r || r.w < 50 || r.h < 50) return hide();
      pick = [{ page: sheets.indexOf(sheet) + 1, words: "", rects: [r] }];
      offer(event.clientX, event.clientY);
    } else if (!area && pages.contains(event.target)) setTimeout(selected, 0);
  });
  pages.addEventListener("click", function (event) {
    var sheet = event.target.closest(".pdf-page");
    if (!sheet || !window.getSelection().isCollapsed) return;
    var hit = Array.from(sheet.querySelectorAll(".pdf-spot")).find(function (s) {
      var b = s.getBoundingClientRect();
      return event.clientX >= b.left && event.clientX <= b.right && event.clientY >= b.top && event.clientY <= b.bottom;
    });
    if (!hit) return;
    var item = list.querySelector('.pdf-mark[data-at="' + hit.dataset.at + '"]');
    if (item) { item.scrollIntoView({ block: "nearest" }); item.querySelector("textarea").focus({ preventScroll: true }); }
  });
  areaButton.addEventListener("click", function () {
    area = !area;
    areaButton.setAttribute("aria-pressed", area);
    pages.classList.toggle("area", area);
    hide();
  });

  // The words over a page, so they can be selected.
  function words(sheet, page) {
    fetch(at + "&words=" + page, { credentials: "same-origin" }).then(function (r) { return r.ok ? r.text() : ""; }).then(function (xml) {
      var doc = new DOMParser().parseFromString(xml, "text/html"), size = doc.querySelector("page");
      if (!size) return;
      var W = +size.getAttribute("width"), H = +size.getAttribute("height");
      var layer = el("div", "pdf-text"), made = [];
      doc.querySelectorAll("word").forEach(function (word) {
        var x = +word.getAttribute("xmin"), y = +word.getAttribute("ymin"), w = word.getAttribute("xmax") - x, h = word.getAttribute("ymax") - y;
        var span = layer.appendChild(el("span", "", word.textContent + " "));
        span.style.left = x / W * 100 + "%";
        span.style.top = y / H * 100 + "%";
        span.style.fontSize = h / W * 100 * 0.9 + "cqw";
        made.push([span, w / W]);
      });
      sheet.appendChild(layer);
      var wide = sheet.clientWidth;
      made.map(function (m) { return [m[0], m[1] * wide / (m[0].offsetWidth || 1)]; }).forEach(function (m) { m[0].style.transform = "scaleX(" + m[1] + ")"; });
    });
  }
  var seen = new IntersectionObserver(function (entries) {
    entries.forEach(function (entry) {
      if (!entry.isIntersecting) return;
      var sheet = entry.target, page = sheets.indexOf(sheet) + 1;
      seen.unobserve(sheet);
      var picture = sheet.querySelector("img"), tries = 0;
      picture.addEventListener("error", function () {
        if (++tries < 6) setTimeout(function () { picture.src = at + "&page=" + page + "&try=" + tries; }, 700 * tries);
      });
      picture.addEventListener("load", function () {
        sheet.style.aspectRatio = picture.naturalWidth + " / " + picture.naturalHeight;
        words(sheet, page);
      }, { once: true });
      picture.src = at + "&page=" + page;
    });
  }, { root: pages, rootMargin: "600px 0px" });
  for (var i = 1; i <= count; i++) {
    var sheet = pages.appendChild(el("div", "pdf-page"));
    sheet.id = "page-" + i;
    sheet.appendChild(el("img")).alt = "Page " + i;
    sheets.push(sheet);
    seen.observe(sheet);
  }

  var number = root.querySelector(".pdf-number");
  function go(page, y) {
    var sheet = sheets[Math.min(Math.max(page, 1), count) - 1];
    if (sheet) pages.scrollTop = sheet.offsetTop - pages.offsetTop + (y ? y / 10000 * sheet.offsetHeight - 60 : 0);
  }
  number.addEventListener("change", function () { go(+number.value); });
  pages.addEventListener("scroll", function () {
    hide();
    var top = pages.scrollTop + pages.offsetTop + pages.clientHeight / 3;
    for (var i = sheets.length - 1; i >= 0; i--) if (sheets[i].offsetTop <= top) { number.value = i + 1; break; }
  });
  var zoom = 100;
  function zoomBy(step) {
    zoom = Math.min(Math.max(zoom + step, 50), 250);
    sheets.forEach(function (s) { s.style.width = zoom + "%"; });
    // The words are placed for the new width.
    sheets.forEach(function (s) {
      var layer = s.querySelector(".pdf-text");
      if (layer) { layer.remove(); words(s, sheets.indexOf(s) + 1); }
    });
    hide();
  }
  root.querySelector(".pdf-out").addEventListener("click", function () { zoomBy(-25); });
  root.querySelector(".pdf-in").addEventListener("click", function () { zoomBy(25); });

  fetch(at + "&spots=1", { credentials: "same-origin" }).then(function (r) { return r.json(); }).then(function (got) {
    spots = got.spots;
    draw();
    var wanted = /^#page-(\d+)$/.exec(window.location.hash);
    if (wanted) setTimeout(function () { go(+wanted[1]); }, 300);
  });
})();
