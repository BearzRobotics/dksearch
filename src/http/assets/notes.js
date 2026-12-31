// The projects pages: the note editor (buttons that write the Markdown, tables, a preview as you type) and the
// dictionary panel.
(function () {
  "use strict";

  // The dictionary opens beside the work, so a word can be looked up without leaving it.
  var panel = document.querySelector(".pj-dict"), lookup = document.querySelector("form.pj-lookup");
  if (panel && lookup) {
    var latest = 0;
    function look(source) {
      var query = new URLSearchParams(new FormData(source));
      query.set("panel", "1");
      var mine = ++latest;
      panel.hidden = false;
      panel.classList.add("waiting");
      fetch(lookup.action + "?" + query.toString(), { credentials: "same-origin" })
        .then(function (r) { return r.ok ? r.text() : null; })
        .then(function (html) {
          if (mine !== latest) return;
          panel.classList.remove("waiting");
          // The server's own page, with the dictionary's words made safe.
          panel.innerHTML = '<p class="pj-dict-head"><strong>Dictionary</strong> <button type="button" class="btn secondary small">Close</button></p>' + (html === null ? "<p>It could not be looked up.</p>" : html);
          panel.querySelectorAll("a").forEach(function (a) { a.target = "_blank"; });
        }).catch(function () { panel.classList.remove("waiting"); });
    }
    lookup.addEventListener("submit", function (event) { event.preventDefault(); look(lookup); });
    panel.addEventListener("submit", function (event) { event.preventDefault(); look(event.target); });
    panel.addEventListener("change", function (event) { if (event.target.name === "d") look(event.target.form); });
    panel.addEventListener("click", function (event) { if (event.target.closest(".pj-dict-head button")) panel.hidden = true; });
  }
  document.querySelectorAll("form.note-editor").forEach(function (form) {
    var box = form.querySelector("textarea");
    var bar = form.querySelector(".md-bar");
    var preview = form.querySelector(".md-preview");
    if (!box || !bar) return;
    bar.hidden = false;

    // A small form over the editor. `fields` are [name, label, value]; `done` is given the values by name.
    function ask(title, fields, done) {
      var dialog = document.createElement("dialog"), inner = document.createElement("form"), inputs = {};
      var from = box.selectionStart, to = box.selectionEnd;
      dialog.className = "md-ask";
      inner.method = "dialog";
      inner.appendChild(document.createElement("h3")).textContent = title;
      fields.forEach(function (f) {
        var label = inner.appendChild(document.createElement("label"));
        label.textContent = f[1];
        var input = label.appendChild(document.createElement("input"));
        input.value = f[2];
        inputs[f[0]] = input;
      });
      var row = inner.appendChild(document.createElement("p"));
      var ok = row.appendChild(document.createElement("button"));
      ok.className = "btn small"; ok.value = "ok"; ok.textContent = "Insert";
      var no = row.appendChild(document.createElement("button"));
      no.className = "btn secondary small"; no.value = ""; no.type = "button"; no.textContent = "Cancel";
      no.addEventListener("click", function () { dialog.close(""); });
      dialog.appendChild(inner);
      document.body.appendChild(dialog);
      dialog.addEventListener("close", function () {
        var values = {};
        Object.keys(inputs).forEach(function (k) { values[k] = inputs[k].value.trim(); });
        var said = dialog.returnValue === "ok";
        dialog.remove();
        box.focus();
        box.setSelectionRange(from, to);
        if (said) done(values);
      });
      dialog.showModal();
      inner.querySelector("input").select();
    }

    // The table the cursor is in: its cells, and the row and column of the cursor.
    function tableAt() {
      var lines = box.value.split("\n"), starts = [], at = 0, row = 0;
      lines.forEach(function (line, n) { starts.push(at); if (box.selectionStart >= at) row = n; at += line.length + 1; });
      function isRow(n) { return n >= 0 && n < lines.length && /^\s*\|/.test(lines[n]); }
      if (!isRow(row)) return null;
      var first = row, last = row;
      while (isRow(first - 1)) first--;
      while (isRow(last + 1)) last++;
      function cells(line) {
        var out = line.trim().replace(/^\|/, "").replace(/\|$/, "").split(/(?<!\\)\|/);
        return out.map(function (c) { return c.trim(); });
      }
      var rows = lines.slice(first, last + 1).map(cells);
      var before = lines[row].slice(0, box.selectionStart - starts[row]);
      var col = Math.max(0, before.split(/(?<!\\)\|/).length - 2);
      return { from: starts[first], to: starts[last] + lines[last].length, rows: rows, row: row - first, col: col };
    }
    function isRule(row) { return row.every(function (c) { return /^:?-+:?$/.test(c); }); }
    // Writes the table with its columns lined up, and selects the cell at `row`, `col`.
    function writeTable(t, rows, row, col) {
      var cols = Math.max.apply(null, rows.map(function (r) { return r.length; }));
      var widths = [];
      for (var c = 0; c < cols; c++) widths.push(Math.max.apply(null, rows.map(function (r) { return isRule(r) ? 3 : (r[c] || "").length; }).concat(3)));
      var picked = 0, length = 0, at = 0;
      var out = rows.map(function (r, n) {
        var rule = n > 0 && isRule(r), line = "|";
        for (var c = 0; c < cols; c++) {
          var cell = rule ? "-".repeat(widths[c]) : r[c] || "";
          if (n === row && c === col) { picked = at + line.length + 1; length = cell.length; }
          line += " " + cell + " ".repeat(widths[c] - cell.length) + " |";
        }
        at += line.length + 1;
        return line;
      }).join("\n");
      put(out, t.from, t.to);
      box.setSelectionRange(t.from + picked, t.from + picked + length);
    }
    function blankRow(rows) { return rows[0].map(function () { return ""; }); }
    function tableEdit(what) {
      var t = tableAt();
      if (!t) return;
      var rows = t.rows.map(function (r) { return r.slice(); }), row = t.row, col = t.col;
      if (what === "row") { row = Math.max(row + 1, 2); rows.splice(row, 0, blankRow(rows)); }
      if (what === "col") { col++; rows.forEach(function (r) { r.splice(col, 0, isRule(r) ? "---" : ""); }); }
      if (what === "norow" && row > 1) { rows.splice(row, 1); row = Math.min(row, rows.length - 1); }
      if (what === "nocol" && rows[0].length > 1) { rows.forEach(function (r) { r.splice(col, 1); }); col = Math.max(0, col - 1); }
      writeTable(t, rows, row, col);
    }
    // Tab: the next cell (Shift: the one before), with a new row after the last.
    function tableStep(back) {
      var t = tableAt();
      if (!t) return false;
      var rows = t.rows, row = t.row, col = t.col + (back ? -1 : 1);
      if (col >= rows[0].length) { col = 0; row++; }
      if (col < 0) { col = rows[0].length - 1; row--; }
      if (row === 1) row += back ? -1 : 1;
      if (row < 0) return true;
      if (row >= rows.length) rows.push(blankRow(rows));
      writeTable(t, rows, row, col);
      return true;
    }
    // Enter in a list or quotation continues it; on an empty item it ends it.
    function continueList() {
      var from = box.value.lastIndexOf("\n", box.selectionStart - 1) + 1;
      var line = box.value.slice(from, box.selectionStart);
      var m = /^(\s*)([-*] \[[ xX]\] |[-*] |(\d+)\. |> )(.*)$/.exec(line);
      if (!m) return false;
      if (!m[4].trim()) { put("", from, box.selectionStart); return true; }
      var mark = m[3] ? +m[3] + 1 + ". " : m[2].replace(/\[[xX]\]/, "[ ]");
      put("\n" + m[1] + mark, box.selectionStart, box.selectionEnd);
      return true;
    }
    function indent(back) {
      var from = box.value.lastIndexOf("\n", box.selectionStart - 1) + 1;
      var line = box.value.slice(from).split("\n")[0];
      if (!/^\s*([-*]|\d+\.) /.test(line)) return false;
      var here = box.selectionStart, out = back ? line.replace(/^ {1,3}/, "") : "   " + line;
      put(out, from, from + line.length);
      box.setSelectionRange(here + out.length - line.length, here + out.length - line.length);
      return true;
    }

    // Replaces the selection, keeping the browser's undo where it can.
    function put(text, from, to) {
      box.focus();
      box.setSelectionRange(from, to);
      if (!document.execCommand || !document.execCommand("insertText", false, text)) box.setRangeText(text, from, to, "end");
      changed();
    }
    function selection() { return box.value.slice(box.selectionStart, box.selectionEnd); }
    function wrap(mark, filler) {
      var from = box.selectionStart, text = selection() || filler;
      put(mark + text + mark, from, box.selectionEnd);
      box.setSelectionRange(from + mark.length, from + mark.length + text.length);
    }
    // Puts `prefix` before every line the selection touches.
    function lines(prefix) {
      var from = box.value.lastIndexOf("\n", box.selectionStart - 1) + 1;
      var to = box.value.indexOf("\n", box.selectionEnd);
      if (to < 0) to = box.value.length;
      var out = box.value.slice(from, to).split("\n").map(function (line, n) {
        if (prefix.charAt(0) === "#") line = line.replace(/^#{1,6} /, "");
        return (prefix === "1. " ? n + 1 + ". " : prefix) + line;
      });
      put(out.join("\n"), from, to);
    }
    // A block on lines of its own.
    function block(text) {
      var before = box.value.slice(0, box.selectionStart);
      var lead = before === "" || /\n\n$/.test(before) ? "" : /\n$/.test(before) ? "\n" : "\n\n";
      put(lead + text + "\n\n", box.selectionStart, box.selectionEnd);
    }
    function label(text) { return text.replace(/[\[\]]/g, " ").trim(); }
    function address(url) { return url.trim().replace(/ /g, "%20").replace(/\(/g, "%28").replace(/\)/g, "%29"); }
    function link(text, url) {
      put("[" + label(selection() || text) + "](" + address(url) + ")", box.selectionStart, box.selectionEnd);
    }

    var act = {
      h1: function () { lines("# "); },
      h2: function () { lines("## "); },
      h3: function () { lines("### "); },
      bold: function () { wrap("**", "bold words"); },
      italic: function () { wrap("*", "italic words"); },
      strike: function () { wrap("~~", "struck words"); },
      bullets: function () { lines("- "); },
      numbers: function () { lines("1. "); },
      tasks: function () { lines("- [ ] "); },
      quote: function () { lines("> "); },
      code: function () { if (selection().indexOf("\n") < 0) wrap("`", "code"); else block("```\n" + selection() + "\n```"); },
      rule: function () { block("---"); },
      table: function () {
        ask("Insert a table", [["cols", "Columns", "3"], ["rows", "Rows", "2"]], function (v) {
          var cols = Math.min(Math.max(+v.cols || 1, 1), 12), rows = Math.min(Math.max(+v.rows || 1, 1), 50);
          var head = [], cells = [];
          for (var c = 0; c < cols; c++) { head.push("Heading " + (c + 1)); cells.push(""); }
          var all = [head, cells.map(function () { return "---"; })];
          for (var r = 0; r < rows; r++) all.push(cells);
          var before = box.value.slice(0, box.selectionStart);
          var lead = before === "" || /\n\n$/.test(before) ? "" : /\n$/.test(before) ? "\n" : "\n\n";
          put(lead + "|\n\n", box.selectionStart, box.selectionEnd);
          var at = box.selectionStart - 3;
          writeTable({ from: at, to: at + 1 }, all, 0, 0);
        });
      },
      row: function () { tableEdit("row"); },
      col: function () { tableEdit("col"); },
      norow: function () { tableEdit("norow"); },
      nocol: function () { tableEdit("nocol"); },
      link: function () {
        ask("Insert a link", [["text", "Words shown", selection()], ["url", "Address", "https://"]], function (v) {
          if (v.url && v.url !== "https://") put("[" + label(v.text || v.url) + "](" + address(v.url) + ")", box.selectionStart, box.selectionEnd);
        });
      },
      citation: function () {
        ask("Cite", [["cite", "Citation (MCL 600.5805, John 3:16, 459 Mich 23 …)", selection()]], function (v) {
          if (v.cite) put("[" + label(v.cite) + "](cite?q=" + encodeURIComponent(v.cite).replace(/\(/g, "%28").replace(/\)/g, "%29") + ")", box.selectionStart, box.selectionEnd);
        });
      },
      footnote: function () {
        ask("Add a footnote", [["said", "Footnote", ""]], function (v) {
          if (!v.said) return;
          var n = 1;
          while (box.value.indexOf("[^" + n + "]") >= 0) n++;
          put("[^" + n + "]", box.selectionEnd, box.selectionEnd);
          var end = box.value.length, here = box.selectionStart;
          put((/\n$/.test(box.value) ? "\n" : "\n\n") + "[^" + n + "]: " + v.said, end, end);
          box.setSelectionRange(here, here);
        });
      }
    };
    bar.addEventListener("click", function (event) {
      var button = event.target.closest("button[data-md]");
      if (button && act[button.dataset.md]) act[button.dataset.md]();
    });
    bar.querySelectorAll("select").forEach(function (list) {
      list.addEventListener("change", function () {
        var chosen = list.options[list.selectedIndex];
        if (list.value) link(chosen.textContent, list.value);
        list.selectedIndex = 0;
      });
    });
    var split = form.querySelector(".md-split"), inTable = form.querySelector(".md-table");
    function view(name) {
      split.dataset.view = name;
      bar.querySelectorAll("button[data-view]").forEach(function (b) { b.setAttribute("aria-pressed", b.dataset.view === name); });
      try { localStorage.setItem("note-view", name); } catch (e) {}
      show();
    }
    bar.querySelectorAll("button[data-view]").forEach(function (b) { b.addEventListener("click", function () { view(b.dataset.view); }); });
    // The table buttons are shown while the cursor is in a table.
    function where() { if (inTable) inTable.hidden = !tableAt(); }
    ["keyup", "click", "input"].forEach(function (e) { box.addEventListener(e, where); });
    box.addEventListener("keydown", function (event) {
      if (event.key === "Enter" && !event.shiftKey && !event.ctrlKey && !event.isComposing && continueList()) event.preventDefault();
      if (event.key === "Tab" && !event.ctrlKey && (tableStep(event.shiftKey) || indent(event.shiftKey))) event.preventDefault();
      if (!(event.ctrlKey || event.metaKey)) return;
      var key = event.key.toLowerCase();
      var name = key === "b" ? "bold" : key === "i" ? "italic" : key === "k" ? "link" : "";
      if (name) { event.preventDefault(); act[name](); }
      if (key === "s") { event.preventDefault(); form.requestSubmit(); }
    });

    var timer, asked = 0, dirty = false;
    function show() {
      if (!preview || (split && split.dataset.view === "write")) return;
      var mine = ++asked;
      fetch("projects", {
        method: "POST",
        credentials: "same-origin",
        headers: { "content-type": "application/x-www-form-urlencoded" },
        body: new URLSearchParams({ action: "preview", text: box.value }).toString()
      }).then(function (r) { return r.ok ? r.text() : null; }).then(function (html) {
        // The server makes it safe, as it does a saved note.
        if (html !== null && mine === asked) preview.innerHTML = html;
      }).catch(function () {});
    }
    function changed() {
      dirty = true;
      clearTimeout(timer);
      timer = setTimeout(show, 400);
    }
    box.addEventListener("input", changed);
    var kept = "split";
    try { kept = localStorage.getItem("note-view") || kept; } catch (e) {}
    view(/^(write|split|preview)$/.test(kept) ? kept : "split");
    where();
    form.addEventListener("submit", function () { dirty = false; });
    window.addEventListener("beforeunload", function (event) { if (dirty) event.preventDefault(); });
  });
})();
