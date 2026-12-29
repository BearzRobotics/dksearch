// The library beside a draft (docs/decisions/0126). Everything from the library is set as text, never as markup.
"use strict";
(function () {
  // In OnlyOffice this is its plugin; beside Collabora it asks the page around it to do the writing.
  var outside = !window.Asc;
  // OnlyOffice adds its own words to the address, so only the letters that follow `kind=` are read.
  var kind = (/[?&]kind=([a-z]+)/.exec(location.search) || ["", "word"])[1];

  function ask(what, text) {
    window.parent.postMessage({ dk: what, text: text }, location.origin);
  }

  function insert(text) {
    if (outside) ask("insert", text);
    else window.Asc.plugin.executeMethod("PasteText", [text]);
  }

  function footnote(text) {
    if (outside) {
      ask("footnote", text);
      return;
    }
    window.Asc.scope.text = text;
    window.Asc.plugin.callCommand(function () {
      var note = Api.GetDocument().AddFootnote();
      if (note) note.GetElement(0).AddText(Asc.scope.text);
    }, false, true);
  }

  function add(parent, tag, text, name) {
    var e = document.createElement(tag);
    if (text) e.textContent = text;
    if (name) e.className = name;
    parent.appendChild(e);
    return e;
  }

  function button(parent, label, press) {
    var b = add(parent, "button", label);
    b.type = "button";
    b.addEventListener("click", press);
  }

  function show(answer) {
    var found = document.getElementById("found");
    found.textContent = "";
    document.getElementById("notice").textContent = answer.notice;
    answer.items.forEach(function (item) {
      var a = add(found, "article");
      add(a, "h3", item.heading);
      if (item.text) add(a, "blockquote", item.text);
      add(a, "div", item.cite, "cite");
      if (item.note) add(a, "div", item.note, "note");
      button(a, "Cite", function () { insert(item.cite); });
      // Only a word processor has footnotes.
      if (kind === "word") button(a, "Footnote", function () { footnote(item.cite); });
      if (item.text) button(a, "Quote", function () { insert("\u201c" + item.text + "\u201d " + item.cite); });
      if (item.href) {
        var link = add(a, "a", "Read");
        link.href = item.href;
        link.target = "_blank";
        link.rel = "noopener";
      }
    });
  }

  function find(words) {
    var notice = document.getElementById("notice");
    notice.textContent = "Looking\u2026";
    fetch("find?q=" + encodeURIComponent(words), { credentials: "omit" })
      .then(function (r) {
        if (!r.ok) throw new Error(r.status === 401 ? "This page is too old: close the draft and open it again." : "The library did not answer.");
        return r.json();
      })
      .then(show)
      .catch(function (e) { notice.textContent = e.message; });
  }

  if (!outside) {
    window.Asc.plugin.init = function () {};
    window.Asc.plugin.button = function () {};
  }

  document.addEventListener("DOMContentLoaded", function () {
    document.getElementById("ask").addEventListener("submit", function (e) {
      e.preventDefault();
      find(document.getElementById("q").value.trim());
    });
    document.getElementById("sources").addEventListener("click", function () { find(""); });
    find("");
  });
})();
