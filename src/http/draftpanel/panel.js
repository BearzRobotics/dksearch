// The library beside a draft (docs/decisions/0126). Everything from the library is set as text, never as markup.
"use strict";
(function () {
  function insert(text) {
    window.Asc.plugin.executeMethod("PasteText", [text]);
  }

  function footnote(text) {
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
      button(a, "Footnote", function () { footnote(item.cite); });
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

  window.Asc.plugin.init = function () {};
  window.Asc.plugin.button = function () {};

  document.addEventListener("DOMContentLoaded", function () {
    document.getElementById("ask").addEventListener("submit", function (e) {
      e.preventDefault();
      find(document.getElementById("q").value.trim());
    });
    document.getElementById("sources").addEventListener("click", function () { find(""); });
    find("");
  });
})();
