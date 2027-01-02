// Live progress for the administration dashboard. No data from the server is
// ever put into the page as markup: only textContent and attributes are set.
"use strict";
// Asks before a form that cannot be undone is sent (the page's security policy allows no inline handlers).
document.addEventListener("submit", function (e) {
  var ask = e.target.getAttribute("data-confirm");
  if (ask && !window.confirm(ask)) e.preventDefault();
});
(function () {
  var card, bar;
  var polling = false;
  var prev = null;
  var smoothRate = 0;

  function field(name) { return card.querySelector('[data-f="' + name + '"]'); }
  function setText(name, text) { var el = field(name); if (el) el.textContent = text; }
  function num(n) { return Number(n).toLocaleString(); }
  function duration(seconds) {
    if (!isFinite(seconds) || seconds < 0) return "unknown";
    seconds = Math.round(seconds);
    var h = Math.floor(seconds / 3600), m = Math.floor((seconds % 3600) / 60), s = seconds % 60;
    if (h > 0) return h + " h " + m + " min";
    if (m > 0) return m + " min " + s + " s";
    return s + " s";
  }

  function update(run) {
    var now = performance.now() / 1000;
    var elapsed = Math.max(0, Date.now() / 1000 - run.started_at);
    setText("docs", num(run.submitted));
    setText("elapsed", duration(elapsed));

    var total = run.progress_total || 0;
    var done = run.progress_done || 0;
    if (prev && now > prev.t) {
      var dt = now - prev.t;
      var inst = (run.submitted - prev.docs) / dt;
      smoothRate = smoothRate === 0 ? inst : smoothRate * 0.7 + inst * 0.3;
      setText("rate", smoothRate > 0 ? num(Math.round(smoothRate)) + " documents/s" : "waiting");
      if (total > 0 && done > prev.done) {
        var progressRate = (done - prev.done) / dt;
        prev.pr = prev.pr ? prev.pr * 0.7 + progressRate * 0.3 : progressRate;
        setText("eta", prev.pr > 0 ? duration((total - done) / prev.pr) : "estimating");
      }
    }
    var pr = prev ? prev.pr : 0;
    prev = { t: now, docs: run.submitted, done: done, pr: pr };

    if (bar) {
      if (total > 0) {
        bar.max = total;
        bar.value = Math.min(done, total);
        setText("percent", (100 * Math.min(done, total) / total).toFixed(1) + " %");
      } else {
        bar.removeAttribute("value"); // indeterminate: the source cannot say how much there is
        setText("percent", "size unknown");
        setText("eta", "unknown");
      }
    }
  }

  function poll() {
    fetch("/api/v1/admin/imports", { credentials: "same-origin", headers: { accept: "application/json" } })
      .then(function (r) { return r.ok ? r.json() : Promise.reject(new Error("status " + r.status)); })
      .then(function (d) {
        // The ZIM page follows the download, which runs beside whatever else does.
        var run = document.getElementById("zim-downloads") ? d.downloading : d.running;
        if (!run) { // finished: show how it ended
          polling = false;
          if (document.getElementById("zim-downloads")) refreshDownloads(); else window.location.reload();
          return;
        }
        update(run);
        window.setTimeout(poll, 1000);
      })
      .catch(function () { window.setTimeout(poll, 3000); });
  }

  function watch() {
    card = document.getElementById("import-live");
    bar = document.getElementById("import-bar");
    if (!card || polling) return;
    polling = true;
    prev = null;
    smoothRate = 0;
    poll();
  }

  // The ZIM page: only the part that says what is downloading and waiting is replaced, so the list stays where it is.
  function showDownloads(html) {
    var fresh = new DOMParser().parseFromString(html, "text/html").getElementById("zim-downloads");
    var old = document.getElementById("zim-downloads");
    if (!fresh || !old) return false;
    // What is above the list may grow or shrink: keep the reader's place.
    var height = old.offsetHeight, below = old.getBoundingClientRect().top < 0;
    old.replaceWith(document.adoptNode(fresh));
    if (below) window.scrollBy(0, fresh.offsetHeight - height);
    watch();
    return true;
  }

  function refreshDownloads() {
    fetch("/zim", { credentials: "same-origin" })
      .then(function (r) { return r.text(); })
      .then(showDownloads)
      .catch(function () {});
  }

  document.addEventListener("submit", function (e) {
    var form = e.target;
    var action = form.getAttribute("action");
    if ((action !== "/actions/zim" && action !== "/actions/zim-unqueue") || !document.getElementById("zim-downloads")) return;
    e.preventDefault();
    var button = form.querySelector("button");
    var label = button.textContent;
    button.disabled = true;
    fetch(action, { method: "POST", credentials: "same-origin", body: new URLSearchParams(new FormData(form)) })
      .then(function (r) {
        return r.text().then(function (html) {
          if (!r.ok || !showDownloads(html)) throw new Error("refused");
          if (action === "/actions/zim") {
            button.textContent = "Pending";
            button.classList.add("pending");
          }
        });
      })
      .catch(function () {
        // Send it the ordinary way, so that the server's reason is shown.
        button.disabled = false;
        button.textContent = label;
        form.submit();
      });
  });

  watch();
})();

// Accounts: the parts a helper looks after follow the type of account, and ticking one makes the account a helper,
// so that what the boxes show is what gets saved.
document.addEventListener("change", function (e) {
  var el = e.target;
  var form = el.form;
  if (!form || !form.classList.contains("userform") || !form.elements.type) return;
  var parts = ["library", "safety", "people"].map(function (n) { return form.elements[n]; });
  if (el.name === "type" && el.value !== "helper") {
    parts.forEach(function (box) { box.checked = el.value === "admin"; });
  } else if (parts.indexOf(el) >= 0 && form.elements.type.value !== "helper") {
    form.elements.type.value = "helper";
  }
});

// A search box and a kind filter above the list of sources. Without this script the whole list is shown.
(function () {
  var table = document.getElementById("sourcelist");
  if (!table || !table.tBodies.length) return;
  var rows = Array.prototype.slice.call(table.tBodies[0].rows);
  var bar = document.createElement("p"), box = document.createElement("input"), pick = document.createElement("select"), count = document.createElement("span");
  box.type = "search";
  box.placeholder = "Search sources";
  box.setAttribute("aria-label", "Search sources by name, kind, place or state");
  pick.setAttribute("aria-label", "Kind of source");
  count.className = "muted small";
  count.setAttribute("aria-live", "polite");
  function add(value, label) {
    var o = document.createElement("option");
    o.value = value;
    o.textContent = label;
    pick.appendChild(o);
  }
  add("", "All kinds");
  rows.map(function (r) { return r.cells[1].textContent; })
    .filter(function (k, i, all) { return all.indexOf(k) === i; })
    .sort()
    .forEach(function (k) { add(k, k); });
  // Name, kind, where from, documents and state: not the buttons, or "test" would match every row.
  var texts = rows.map(function (r) {
    return Array.prototype.slice.call(r.cells, 0, 5).map(function (c) { return c.textContent; }).join(" ").toLowerCase();
  });
  function apply() {
    var words = box.value.toLowerCase().split(/\s+/).filter(Boolean), shown = 0;
    rows.forEach(function (r, i) {
      var ok = (!pick.value || r.cells[1].textContent === pick.value) && words.every(function (w) { return texts[i].indexOf(w) >= 0; });
      r.hidden = !ok;
      if (ok) shown++;
    });
    count.textContent = shown === rows.length ? rows.length + " sources" : shown + " of " + rows.length + " sources";
  }
  box.addEventListener("input", apply);
  pick.addEventListener("change", apply);
  [box, pick, count].forEach(function (e) {
    bar.appendChild(e);
    bar.appendChild(document.createTextNode(" "));
  });
  table.parentNode.parentNode.insertBefore(bar, table.parentNode);
  apply();
})();
