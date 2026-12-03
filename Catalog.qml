import QtQuick
import Quickshell.Io
import qs.Commons as Commons

// Wraps Omarchy's native Commons.Translations (i18n/*.json, live I18n.language
// tracking, regional base-language fallback, CLDR plurals) with an optional
// per-plugin language override from Settings → Language.
QtObject {
  id: root

  property string overrideLanguage: ""

  readonly property var languageNames: ({
    nb: "Norsk",
    en: "English",
    sv: "Svenska",
    de: "Deutsch",
    da: "Dansk",
    fi: "Suomi",
    es: "Español",
    it: "Italiano"
  })

  readonly property var pinnedOrder: ["nb", "en"]

  // Omarchy's locale registry uses "no" for Norwegian, while older saved
  // nrkreviews.json settings and the picker use "nb". Map both to i18n/no.json.
  function catalogCode(code) {
    var norm = String(code || "").trim().split(/[-_]/)[0].toLowerCase()
    if (norm === "nb" || norm === "no") return "no"
    return Object.prototype.hasOwnProperty.call(root.languageNames, norm) ? norm : ""
  }

  readonly property string activeOverrideCode: root.catalogCode(root.overrideLanguage)
  readonly property string directoryPath: {
    var raw = Qt.resolvedUrl("i18n").toString().replace(/^file:\/\//, "").replace(/\/+$/, "")
    try { return decodeURIComponent(raw) } catch (e) { return raw }
  }

  function availableLanguages() {
    var codes = Object.keys(root.languageNames)
    var pinned = root.pinnedOrder.filter(function(c) { return codes.indexOf(c) !== -1 })
    var rest = codes.filter(function(c) { return root.pinnedOrder.indexOf(c) === -1 })
      .sort(function(a, b) { return root.languageNames[a].localeCompare(root.languageNames[b]) })
    return pinned.concat(rest).map(function(c) {
      return { code: c, name: root.languageNames[c] }
    })
  }

  property Commons.Translations systemCatalog: Commons.Translations {
    directory: Qt.resolvedUrl("i18n")
  }

  property FileView overrideFile: FileView {
    path: root.activeOverrideCode !== "" ? root.directoryPath + "/" + root.activeOverrideCode + ".json" : ""
    watchChanges: true
    printErrors: false
    blockLoading: true
    onFileChanged: reload()
  }

  readonly property var overrideStrings: {
    if (root.activeOverrideCode === "") return ({})
    try {
      var parsed = JSON.parse(overrideFile.text() || "{}")
      return (parsed && typeof parsed === "object" && !Array.isArray(parsed)) ? parsed : ({})
    } catch (e) {
      return ({})
    }
  }

  function t(key) {
    if (root.activeOverrideCode !== "") {
      var val = root.overrideStrings[key]
      if (val && typeof val === "object") val = val.other
      if (typeof val === "string" && val.length > 0) return val
    }
    return systemCatalog.t(key)
  }

  // Plural lookup: uses Omarchy's CLDR Plural rules via systemCatalog.tn() for
  // System mode, and selects `one` vs `other` (sufficient for all 8 shipped
  // European languages) when an explicit override catalog is active.
  function tn(key, count) {
    if (root.activeOverrideCode !== "") {
      var entry = root.overrideStrings[key]
      if (typeof entry === "string" && entry.length > 0) return entry
      if (entry && typeof entry === "object") {
        var cat = Math.abs(Number(count)) === 1 ? "one" : "other"
        var form = entry[cat] !== undefined ? entry[cat] : entry.other
        if (typeof form === "string" && form.length > 0) return form
      }
    }
    return systemCatalog.tn(key, count)
  }
}
