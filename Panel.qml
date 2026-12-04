import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Browse NRK's own review listings (https://www.nrk.no/anmeldelser) from the
// bar: a category dropdown mirrors the site's own filter, and each row opens
// the review on nrk.no. Backed by NRK's public (unauthenticated)
// autonomous-content plugs.json endpoint. Left click (or Enter) opens a
// review on NRK; right click (or Space) copies its URL; Up/Down or j/k
// navigates rows; 1–6 or Left/Right (h/l) adjusts minimum score; r refreshes.
Panel {
  id: root
  moduleName: "andersdosen.nrkreviews"
  ipcTarget: "andersdosen.nrkreviews"

  readonly property string icon: "\uf005" // nf-fa-star
  readonly property int thumbHeight: Style.space(40)

  // Nerd Font Material Design die glyphs 1–6 (nf-md-dice_1..nf-md-dice_6).
  function diceGlyph(score) {
    var n = Math.round(Number(score))
    if (n < 1 || n > 6) return ""
    return String.fromCodePoint(0xf01c9 + n)
  }

  // ---------- categories ----------

  readonly property var categories: [
    { id: "all", labelKey: "categoryAll", types: [] },
    { id: "list", labelKey: "categoryList", types: ["list"] },
    { id: "literature", labelKey: "categoryLiterature", types: ["literature"] },
    { id: "filmAndSeries", labelKey: "categoryFilmAndSeries", types: ["film", "series"] },
    { id: "games", labelKey: "categoryGames", types: ["games"] },
    { id: "art", labelKey: "categoryArt", types: ["art"] },
    { id: "stageArts", labelKey: "categoryStageArts", types: ["musical", "opera", "theater", "dance"] },
    { id: "music", labelKey: "categoryMusic", types: ["music", "concert"] },
    { id: "humor", labelKey: "categoryHumor", types: ["humor"] },
    { id: "show", labelKey: "categoryShow", types: ["show"] },
    { id: "architecture", labelKey: "categoryArchitecture", types: ["architecture"] }
  ]

  function categoryOptions() {
    return root.categories.map(function(c) {
      var label = root.tr(c.labelKey)
      return { value: c.id, label: c.id === root.selectedCategory ? "✓ " + label : label }
    })
  }

  function notifyCategoryOptions() {
    return root.categories
      .filter(function(c) { return c.id !== "all" })
      .map(function(c) { return { value: c.id, label: root.tr(c.labelKey) } })
  }

  property string selectedCategory: "all"

  function currentCategory() {
    for (var i = 0; i < root.categories.length; i++)
      if (root.categories[i].id === root.selectedCategory) return root.categories[i]
    return root.categories[0]
  }

  readonly property var typeLabelKeys: ({
    film: "typeFilm", series: "typeSeries", show: "typeShow", music: "typeMusic",
    concert: "typeConcert", musical: "typeMusical", opera: "typeOpera", theater: "typeTheater",
    dance: "typeDance", literature: "typeLiterature", games: "typeGames", art: "typeArt",
    architecture: "typeArchitecture", humor: "typeHumor"
  })

  function typeLabel(reviewType) {
    var key = root.typeLabelKeys[reviewType]
    return key ? root.tr(key) : ""
  }

  function categoryLabelFor(item) {
    if (!item) return ""
    return root.typeLabel(item.reviewType)
      || (item.type === "review-collection" ? root.tr("categoryList") : "")
      || root.tr(root.currentCategory().labelKey)
  }

  // ---------- listing state ----------

  property var results: []
  property string cursor: ""
  property bool hasNextPage: false
  property bool loading: false
  property bool fetchIsAppend: false
  property string errorKey: ""
  readonly property string errorText: root.errorKey ? root.tr(root.errorKey) : ""
  property int fetchRequestId: 0
  property int _activeFetchId: 0
  property bool _restartFetchOnExit: false
  property var _pendingFetchCommand: []
  property bool _fetchPreserveExisting: false

  // Unified keyboard + mouse cursor index over root.filteredResults, plus
  // one trailing slot (`filteredResults.length`) for the "Load more" button
  // when available.
  property int cursorIndex: -1
  readonly property bool hasLoadMoreButton: root.hasNextPage && !root.loading
    && (root.filteredResults.length > 0 || (root.scoreFilterActive && root.results.length > 0))
  readonly property bool cursorOnLoadMore: root.hasLoadMoreButton && root.cursorIndex === root.filteredResults.length

  function clampCursorIndex() {
    var total = root.filteredResults.length + (root.hasLoadMoreButton ? 1 : 0)
    if (total === 0) root.cursorIndex = -1
    else if (root.cursorIndex >= total) root.cursorIndex = total - 1
  }

  onHasLoadMoreButtonChanged: root.clampCursorIndex()

  // Keyed by image hash, persists across delegate rebuilds on root.
  property var thumbCacheKnownGood: ({})

  readonly property string thumbCacheHome: Quickshell.env("XDG_CACHE_HOME") || (Quickshell.env("HOME") + "/.cache")
  readonly property string thumbCacheDir: root.thumbCacheHome + "/omarchy-nrkreviews/thumbs"

  Process {
    id: thumbCacheDirProc
    command: ["mkdir", "-p", root.thumbCacheDir]
  }
  Component.onCompleted: thumbCacheDirProc.running = true

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // ---------- open/close & clipboard ----------

  function reviewUrl(item) {
    return item ? String(item.url || "") : ""
  }

  function isTrustedReviewUrl(url) {
    var s = String(url || "")
    if (!s || s.length > 4096) return false
    if (/[\x00-\x20\x7f-\x9f\\<>"']/.test(s)) return false
    return /^https:\/\/([a-z0-9-]+\.)*nrk\.no\//i.test(s)
  }

  function isTrustedImageSrc(url) {
    return /^https:\/\/bilder\.nrk\.no\//i.test(String(url || ""))
  }

  function openResult(item) {
    var url = root.reviewUrl(item)
    if (!url || !root.isTrustedReviewUrl(url)) return
    Util.execArgv(["omarchy-launch-browser", url])
  }

  property string copiedUrl: ""
  property bool showSettings: false
  onShowSettingsChanged: {
    if (!showSettings && root.opened && panel.loadedContent)
      panel.loadedContent.keyCatcher.forceActiveFocus()
  }

  function copyLink(item) {
    var url = root.reviewUrl(item)
    if (!url || !root.isTrustedReviewUrl(url)) return
    Util.execDetached("printf %s " + Util.shellQuote(url) + " | wl-copy")
    root.copiedUrl = url
    copiedTimer.restart()
  }

  Timer {
    id: copiedTimer
    interval: 2000
    onTriggered: root.copiedUrl = ""
  }

  // ---------- keyboard navigation ----------

  function moveCursor(delta) {
    var count = root.filteredResults.length
    var total = count + (root.hasLoadMoreButton ? 1 : 0)
    if (total === 0) {
      root.cursorIndex = -1
      return
    }
    var next
    if (root.cursorIndex < 0) {
      if (delta < 0) return
      next = 0
    } else {
      next = Math.max(0, Math.min(total - 1, root.cursorIndex + delta))
    }
    root.cursorIndex = next
    if (panel.loadedContent && panel.loadedContent.keyCatcher && !panel.loadedContent.keyCatcher.activeFocus)
      panel.loadedContent.keyCatcher.forceActiveFocus()
    var list = panel.loadedContent ? panel.loadedContent.resultsList : null
    if (list && count > 0) {
      if (next >= count) list.positionViewAtEnd()
      else list.positionViewAtIndex(next, ListView.Contain)
    }
  }

  function openCursorItem() {
    if (root.cursorOnLoadMore) {
      root.loadMore()
      return
    }
    if (root.cursorIndex < 0 || root.cursorIndex >= root.filteredResults.length) return
    root.openResult(root.filteredResults[root.cursorIndex])
  }

  function copyCursorItem() {
    if (root.cursorOnLoadMore) {
      root.loadMore()
      return
    }
    if (root.cursorIndex < 0 || root.cursorIndex >= root.filteredResults.length) return
    root.copyLink(root.filteredResults[root.cursorIndex])
  }

  // ---------- fetching ----------

  function resolvedLocalPath(rel) {
    var raw = Qt.resolvedUrl(rel).toString().replace(/^file:\/\//, "")
    try { return decodeURIComponent(raw) } catch (e) { return raw }
  }

  readonly property string fetchReviewsHelper: root.resolvedLocalPath("fetch-reviews")
  readonly property string fetchImageHelper: root.resolvedLocalPath("fetch-image")
  readonly property int pageSize: 10

  function buildUrl(cursorValue) {
    var params = "type=reviews&count=" + root.pageSize
    var cat = root.currentCategory()
    if (cat.types.length > 0)
      params += "&criteria=" + encodeURIComponent("reviewTypes:" + cat.types.join("+"))
    if (cursorValue) params += "&cursor=" + encodeURIComponent(cursorValue)
    return "https://www.nrk.no/komponenter/api/autonomous-content/plugs.json?" + params
  }

  function startFetchCommand(cmd) {
    var reqId = ++root.fetchRequestId
    root._activeFetchId = reqId
    fetchProc.requestId = reqId
    fetchProc.command = cmd
    fetchProc.running = true
  }

  function cancelFetch() {
    root._activeFetchId = 0
    root._restartFetchOnExit = false
    root._pendingFetchCommand = []
    root._fetchPreserveExisting = false
    fetchProc.running = false
    root.loading = false
  }

  function loadFirstPage(preserveExisting) {
    root.fetchIsAppend = false
    root._fetchPreserveExisting = !!preserveExisting
    if (!preserveExisting) {
      root.cursor = ""
      root.hasNextPage = false
    }
    root.errorKey = ""
    root.loading = true
    var cmd = [root.fetchReviewsHelper, root.buildUrl("")]
    if (fetchProc.running) {
      root._activeFetchId = 0
      root._pendingFetchCommand = cmd
      root._restartFetchOnExit = true
      fetchProc.running = false
      return
    }
    root.startFetchCommand(cmd)
  }

  function loadMore() {
    if (root.loading || !root.hasNextPage || !root.cursor) return
    root.fetchIsAppend = true
    root._fetchPreserveExisting = true
    root.errorKey = ""
    root.loading = true
    root.startFetchCommand([root.fetchReviewsHelper, root.buildUrl(root.cursor)])
  }

  function onCategoryChanged(value) {
    if (value === root.selectedCategory) return
    root.selectedCategory = value
    root.cursorIndex = -1
    root.results = []
    root.loadFirstPage(false)
  }

  function resetCategory() {
    root.selectedCategory = "all"
    var dd = panel.loadedContent ? panel.loadedContent.categoryDropdown : null
    if (dd && dd.value !== "all") dd.value = "all"
  }

  // ---------- score filter ----------

  property int scoreMin: 1
  readonly property bool scoreFilterApplicable: root.selectedCategory !== "list" && root.selectedCategory !== "architecture"
  readonly property bool scoreFilterActive: root.scoreMin > 1 && root.scoreFilterApplicable

  function filterByScore(list) {
    if (!root.scoreFilterActive) return list
    return list.filter(function(p) {
      return typeof p.reviewScore === "number" && p.reviewScore >= root.scoreMin
    })
  }

  readonly property var filteredResults: root.filterByScore(root.results)
  onFilteredResultsChanged: root.clampCursorIndex()

  function resetScoreMin() {
    root.scoreMin = 1
  }

  function setScoreMin(newMin) {
    root.scoreMin = newMin
  }

  // ---------- shared background service & i18n ----------

  readonly property var svc: bar && bar.shell ? bar.shell.serviceFor(moduleName) : null

  readonly property bool hasUnseen: svc ? svc.hasUnseen : false
  readonly property var refreshIntervalOptions: [10, 20, 30, 60]
  readonly property bool backgroundRefreshEnabled: svc ? svc.backgroundRefreshEnabled : false
  readonly property int refreshIntervalMinutes: svc ? svc.refreshIntervalMinutes : 20
  readonly property bool notificationsEnabled: svc ? svc.notificationsEnabled : true
  readonly property var notifyCategories: svc ? svc.notifyCategories : []
  readonly property bool prefetchThumbnailsEnabled: svc ? svc.prefetchThumbnailsEnabled : false
  readonly property string languageOverride: svc ? svc.languageOverride : ""
  readonly property string settingsErrorText: svc && svc.settingsErrorKey ? root.tr(svc.settingsErrorKey) : ""

  Catalog {
    id: catalog
    overrideLanguage: root.languageOverride
  }

  function tr(key) { return catalog.t(key) }
  function trn(key, count) { return catalog.tn(key, count) }

  onLanguageOverrideChanged: root.resyncLanguageDropdown()
  onNotifyCategoriesChanged: root.resyncNotifyCategoriesSelect()

  Connections {
    target: root.svc
    ignoreUnknownSignals: true
    function onSettingsSaveFailed() {
      root.resyncLanguageDropdown()
      root.resyncNotifyCategoriesSelect()
    }
  }

  function setLanguageOverride(code) {
    if (root.svc) root.svc.setLanguageOverride(code)
  }

  function languageOptions() {
    var systemLabel = root.tr("languageSystem")
    var opts = [{ value: "", label: root.languageOverride === "" ? "✓ " + systemLabel : systemLabel }]
    var langs = catalog.availableLanguages()
    for (var i = 0; i < langs.length; i++) {
      var l = langs[i]
      opts.push({ value: l.code, label: root.languageOverride === l.code ? "✓ " + l.name : l.name })
    }
    return opts
  }

  function resyncLanguageDropdown() {
    var dd = panel.loadedContent ? panel.loadedContent.languageDropdown : null
    if (dd && dd.value !== root.languageOverride) dd.value = root.languageOverride
  }

  function resyncNotifyCategoriesSelect() {
    var ms = panel.loadedContent ? panel.loadedContent.notifyCategoriesSelect : null
    if (ms && JSON.stringify(ms.values) !== JSON.stringify(root.notifyCategories))
      ms.values = root.notifyCategories
  }

  function setBackgroundRefreshEnabled(enabled) {
    if (root.svc) root.svc.setBackgroundRefreshEnabled(enabled)
  }

  function setRefreshIntervalMinutes(minutes) {
    if (root.svc) root.svc.setRefreshIntervalMinutes(minutes)
  }

  function setNotificationsEnabled(enabled) {
    if (root.svc) root.svc.setNotificationsEnabled(enabled)
  }

  function setNotifyCategories(categories) {
    if (root.svc && typeof root.svc.setNotifyCategories === "function")
      root.svc.setNotifyCategories(categories)
  }

  function setPrefetchThumbnailsEnabled(enabled) {
    if (root.svc && typeof root.svc.setPrefetchThumbnailsEnabled === "function")
      root.svc.setPrefetchThumbnailsEnabled(enabled)
  }

  function formatRefreshInterval(minutes) {
    if (minutes >= 60 && minutes % 60 === 0) {
      var hours = minutes / 60
      return root.trn("intervalHours", hours).arg(I18n.formatNumber(hours))
    }
    return root.tr("intervalMinutes").arg(I18n.formatNumber(minutes))
  }

  function resultsEqual(a, b) {
    if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false
    for (var i = 0; i < a.length; i++) {
      var x = a[i], y = b[i]
      if (!x || !y) return false
      if (String(x.url || "") !== String(y.url || "")
          || String(x.title || "") !== String(y.title || "")
          || x.reviewScore !== y.reviewScore
          || String(x.reviewType || "") !== String(y.reviewType || "")
          || String(x.type || "") !== String(y.type || "")
          || String(x.imgSrcSet || "") !== String(y.imgSrcSet || ""))
        return false
    }
    return true
  }

  Process {
    id: fetchProc
    property int requestId: 0
    onExited: {
      if (root._restartFetchOnExit) {
        var nextCmd = root._pendingFetchCommand
        root._restartFetchOnExit = false
        root._pendingFetchCommand = []
        if (root.opened && nextCmd && nextCmd.length > 0) root.startFetchCommand(nextCmd)
        else root.loading = false
      }
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (fetchProc.requestId !== root._activeFetchId || !root.opened) return
        root._activeFetchId = 0
        root.loading = false
        var wasAppend = root.fetchIsAppend
        var preserve = root._fetchPreserveExisting
        var list = panel.loadedContent ? panel.loadedContent.resultsList : null
        var savedContentY = (wasAppend && list) ? list.contentY : 0
        try {
          var data = JSON.parse(String(text || ""))
          var plugs = (data && data.plugs) || []
          var mapped = plugs.filter(function(p) { return p && p.url && p.title })
          if (wasAppend) {
            root.results = root.results.concat(mapped)
          } else if (!preserve || !root.resultsEqual(root.results, mapped)) {
            root.results = mapped
          }
          root.cursor = (data && typeof data.cursor === "string") ? data.cursor : ""
          root.hasNextPage = !!(data && data.hasNextPage && root.cursor)
          root.errorKey = root.results.length === 0 ? "noResults" : ""
          if (!wasAppend && root.selectedCategory === "all" && mapped.length > 0 && root.svc) {
            if (typeof root.svc.updateCachedAll === "function")
              root.svc.updateCachedAll(mapped, root.cursor, root.hasNextPage)
            var recentUrls = mapped.slice(0, 5).map(function(p) { return String(p.url) })
            root.svc.markSeen(recentUrls[0], recentUrls)
          }
        } catch (e) {
          if (!wasAppend && !preserve) root.results = []
          root.errorKey = "loadFailed"
        }
        if (wasAppend && list) Qt.callLater(function() { if (list) list.contentY = savedContentY })
      }
    }
  }

  onOpenedChanged: {
    if (opened) {
      if (root.svc) {
        if (typeof root.svc.panelOpened === "function") root.svc.panelOpened()
        root.svc.clearUnseen()
      }
      root.showSettings = false
      root.cursorIndex = -1
      root.resetCategory()
      root.resetScoreMin()
      root.resyncLanguageDropdown()
      root.resyncNotifyCategoriesSelect()
      root.errorKey = ""
      root.copiedUrl = ""
      // Stale-while-revalidate: show cached "All" reviews immediately when
      // available and refresh silently in the background.
      var cached = (root.svc && Array.isArray(root.svc.cachedAllResults) && root.svc.cachedAllResults.length > 0)
        ? root.svc.cachedAllResults : null
      if (cached) {
        root.results = cached
        root.cursor = root.svc.cachedAllCursor || ""
        root.hasNextPage = !!root.svc.cachedAllHasNextPage
        root.loadFirstPage(true)
      } else {
        root.results = []
        root.cursor = ""
        root.hasNextPage = false
        root.loadFirstPage(false)
      }
    } else {
      if (root.svc && typeof root.svc.panelClosed === "function") root.svc.panelClosed()
      root.cancelFetch()
      copiedTimer.stop()
    }
  }

  Component.onDestruction: {
    if (root.opened && root.svc && typeof root.svc.panelClosed === "function")
      root.svc.panelClosed()
    root.cancelFetch()
    thumbCacheDirProc.running = false
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.icon
    tooltipText: root.tr("barTooltip")
    onPressed: function(b) { root.toggle() }
  }

  Rectangle {
    visible: root.hasUnseen
    anchors.right: button.right
    anchors.rightMargin: Style.space(3)
    anchors.top: button.top
    anchors.topMargin: Style.space(5)
    width: Style.space(6)
    height: width
    radius: width / 2
    color: Commons.Color.accent
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent ? panel.loadedContent.keyCatcher : null
    contentWidth: panel.fittedContentWidth(Style.space(400))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Style.space(720))

    // Lazy content: defer building the popup UI tree on each monitor until
    // the first time the panel is actually opened.
    content: Component {
      Item {
        id: panelBody
        focus: true
        property alias keyCatcher: keyCatcher
        property alias categoryDropdown: categoryDropdown
        property alias languageDropdown: languageDropdown
        property alias notifyCategoriesSelect: notifyCategoriesSelect
        property alias resultsList: resultsList

        implicitHeight: column.implicitHeight

        Component.onCompleted: {
          if (root.opened) {
            Qt.callLater(function() {
              if (root.opened) keyCatcher.forceActiveFocus()
            })
          }
        }

        Item {
          id: keyCatcher
          anchors.fill: parent
          focus: true

          Keys.onPressed: function(event) {
            if (categoryDropdown.popupOpen || languageDropdown.popupOpen || notifyCategoriesSelect.popupOpen)
              return

            if (event.key === Qt.Key_Escape) {
              root.close()
              event.accepted = true
              return
            }
            if (event.key === Qt.Key_Tab || event.key === Qt.Key_Backtab) {
              root.switchPanel((event.modifiers & Qt.ShiftModifier) || event.key === Qt.Key_Backtab ? -1 : 1)
              event.accepted = true
              return
            }

            // In settings view, let focused Dropdown/MultiSelect/Toggle
            // controls own Enter/Space/arrow keys.
            if (root.showSettings) return

            if (event.key === Qt.Key_Down || event.text === "j") {
              root.moveCursor(1)
              event.accepted = true
              return
            }
            if (event.key === Qt.Key_Up || event.text === "k") {
              root.moveCursor(-1)
              event.accepted = true
              return
            }
            if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
              if (root.cursorIndex >= 0) {
                root.openCursorItem()
                event.accepted = true
              }
              return
            }
            if (event.key === Qt.Key_Space) {
              if (root.cursorIndex >= 0) {
                root.copyCursorItem()
                event.accepted = true
              }
              return
            }
            if (event.text === "r" && event.modifiers === Qt.NoModifier) {
              root.loadFirstPage(false)
              event.accepted = true
              return
            }
            if (root.scoreFilterApplicable && (event.modifiers & ~Qt.KeypadModifier) === Qt.NoModifier) {
              if (event.key >= Qt.Key_1 && event.key <= Qt.Key_6) {
                root.setScoreMin(event.key - Qt.Key_0)
                event.accepted = true
                return
              }
              var rk = Util.readingKey(event, true)
              if (rk === Qt.Key_Left) {
                root.setScoreMin(Math.max(1, root.scoreMin - 1))
                event.accepted = true
                return
              }
              if (rk === Qt.Key_Right) {
                root.setScoreMin(Math.min(6, root.scoreMin + 1))
                event.accepted = true
                return
              }
            }
          }

          Column {
            id: column
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            spacing: Style.space(10)

            Item {
              id: headerItem
              width: parent.width
              height: Math.max(headerRow.implicitHeight, headerActions.implicitHeight)

              Row {
                id: headerRow
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(8)

                Text {
                  textFormat: Text.PlainText
                  text: root.icon
                  color: root.barForeground
                  font.family: Style.font.family
                  font.pixelSize: Style.font.title
                  anchors.verticalCenter: parent.verticalCenter
                }

                Text {
                  textFormat: Text.PlainText
                  text: root.tr("barTooltip")
                  color: root.barForeground
                  font.family: Style.font.family
                  font.pixelSize: Style.font.title
                  font.bold: true
                  anchors.verticalCenter: parent.verticalCenter
                }
              }

              Row {
                id: headerActions
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(4)

                PanelActionButton {
                  id: refreshButton
                  visible: !root.showSettings
                  enabled: !root.loading
                  iconText: "󰑐" // nf-md-refresh
                  tooltipText: root.tr("refreshTooltip")
                  foreground: root.barForeground
                  onClicked: root.loadFirstPage(false)
                }

                PanelActionButton {
                  id: externalLinkButton
                  iconText: "" // nf-fa-external_link
                  tooltipText: root.tr("externalLinkTooltip")
                  foreground: root.barForeground
                  onClicked: Util.execArgv(["omarchy-launch-browser", "https://www.nrk.no/anmeldelser"])
                }

                PanelActionButton {
                  id: settingsButton
                  iconText: "" // nf-fa-cog
                  tooltipText: root.tr("settingsTooltip")
                  foreground: root.showSettings ? Commons.Color.accent : root.barForeground
                  onClicked: root.showSettings = !root.showSettings
                }
              }
            }

            PanelSeparator {
              foreground: root.barForeground
            }

            Column {
              id: reviewsSection
              visible: !root.showSettings
              width: parent.width
              spacing: Style.space(10)

              Dropdown {
                id: categoryDropdown
                width: parent.width
                label: root.tr("categoryLabel")
                foreground: root.barForeground
                background: Commons.Color.popups.background
                fontFamily: Style.font.family
                options: root.categoryOptions()
                value: root.selectedCategory
                onChanged: function(v) { root.onCategoryChanged(v) }
                onPopupOpenChanged: {
                  if (!popupOpen && root.opened && !root.showSettings) {
                    Qt.callLater(function() {
                      if (!categoryDropdown.popupOpen && root.opened && !root.showSettings)
                        keyCatcher.forceActiveFocus()
                    })
                  }
                }
              }

              Column {
                id: scoreFilterSection
                visible: root.scoreFilterApplicable
                width: parent.width
                spacing: Style.space(6)

                Item {
                  width: parent.width
                  height: Math.max(scoreLabel.implicitHeight, scoreHint.implicitHeight)

                  Text {
                    id: scoreLabel
                    textFormat: Text.PlainText
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    text: root.tr("scoreFilterLabel") + ": " + I18n.formatNumber(root.scoreMin)
                    color: Qt.darker(root.barForeground, 1.4)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: true
                  }

                  Text {
                    id: scoreHint
                    textFormat: Text.PlainText
                    anchors.left: scoreLabel.right
                    anchors.leftMargin: Style.space(8)
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    horizontalAlignment: Text.AlignRight
                    text: root.tr("scoreFilterHint")
                    color: Qt.darker(root.barForeground, 1.7)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                  }
                }

                PanelSlider {
                  id: scoreMinSlider
                  bar: root.bar
                  width: parent.width
                  minimum: 1
                  maximum: 6
                  step: 1
                  integer: true
                  tickCount: 6
                  value: root.scoreMin
                  onMoved: function(v) { root.setScoreMin(Math.round(v)) }
                }

                Item {
                  id: scoreTicks
                  width: parent.width
                  height: scoreTickMetrics.implicitHeight

                  Text {
                    id: scoreTickMetrics
                    visible: false
                    text: "1"
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }

                  Repeater {
                    model: 6
                    Text {
                      required property int index
                      readonly property real frac: LayoutMirroring.enabled ? 1 - (index / 5) : (index / 5)
                      readonly property real trackCenter: scoreMinSlider.knobSize / 2
                        + Math.max(0, scoreTicks.width - scoreMinSlider.knobSize) * frac
                      textFormat: Text.PlainText
                      text: I18n.formatNumber(index + 1)
                      color: Qt.darker(root.barForeground, 1.55)
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                      x: Math.max(0, Math.min(scoreTicks.width - implicitWidth,
                        trackCenter - implicitWidth / 2))
                    }
                  }
                }
              }

              Item {
                id: loadingSpinnerBox
                visible: root.loading && root.filteredResults.length === 0 && !root.fetchIsAppend
                width: parent.width
                height: root.thumbHeight

                Text {
                  anchors.centerIn: parent
                  textFormat: Text.PlainText
                  text: String.fromCodePoint(0xf0996) // nf-md-loading
                  color: root.barForeground
                  font.family: Style.font.family
                  font.pixelSize: Style.space(20)

                  RotationAnimator on rotation {
                    running: loadingSpinnerBox.visible && !Style.reduceMotion
                    from: 0
                    to: 360
                    duration: 800
                    loops: Animation.Infinite
                  }
                }
              }

              Column {
                visible: (!root.loading || root.fetchIsAppend) && root.scoreFilterActive && root.filteredResults.length === 0 && root.results.length > 0
                width: parent.width
                spacing: Style.space(6)

                Text {
                  width: parent.width
                  textFormat: Text.PlainText
                  text: root.tr("scoreFilterNoMatches")
                  color: Qt.darker(root.barForeground, 1.55)
                  wrapMode: Text.WordWrap
                  font.family: Style.font.family
                  font.pixelSize: Style.font.bodySmall
                }

                Button {
                  visible: root.hasNextPage || (root.loading && root.fetchIsAppend)
                  width: parent.width
                  enabled: !root.loading
                  hasCursor: root.cursorOnLoadMore
                  text: root.loading ? root.tr("loading") : root.tr("loadMore")
                  foreground: root.barForeground
                  fontFamily: Style.font.family
                  fontSize: Style.font.caption
                  horizontalPadding: Style.spacing.controlPaddingX
                  verticalPadding: Style.spacing.controlPaddingY
                  bordered: true
                  onHovered: function(h) {
                    if (h && root.hasLoadMoreButton) root.cursorIndex = root.filteredResults.length
                    else if (!h && root.cursorOnLoadMore) root.cursorIndex = -1
                  }
                  onClicked: root.loadMore()
                }
              }

              ListView {
                id: resultsList
                readonly property real maxListHeight: {
                  var cap = Style.space(440)
                  var effectiveCardHeight = panel.availableCardHeight > 0
                    ? Math.min(panel.availableCardHeight, Style.space(720))
                    : Style.space(720)
                  var chrome = panel.verticalContentInset
                    + headerItem.implicitHeight + Style.space(10) * 3
                    + categoryDropdown.implicitHeight
                    + (scoreFilterSection.visible ? scoreFilterSection.implicitHeight + Style.space(10) : 0)
                    + (errorSection.visible ? errorSection.implicitHeight + Style.space(10) : 0)
                  return Math.max(Style.space(120), Math.min(cap, effectiveCardHeight - chrome))
                }
                visible: root.filteredResults.length > 0
                width: parent.width
                height: Math.min(contentHeight, maxListHeight)
                spacing: Style.space(6)
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                interactive: contentHeight > height
                ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

                model: root.filteredResults
                delegate: ResultRow {
                  required property var modelData
                  required property int index
                  width: resultsList.width
                  item: modelData
                  rowIndex: index
                  hasCursor: index === root.cursorIndex
                }

                footer: Item {
                  width: resultsList.width
                  height: (root.hasNextPage || (root.loading && root.fetchIsAppend)) ? loadMoreButton.implicitHeight + Style.space(6) : 0

                  Button {
                    id: loadMoreButton
                    anchors.top: parent.top
                    anchors.topMargin: Style.space(6)
                    width: parent.width
                    visible: root.hasNextPage || (root.loading && root.fetchIsAppend)
                    enabled: !root.loading
                    hasCursor: root.cursorOnLoadMore
                    text: root.loading ? root.tr("loading") : root.tr("loadMore")
                    foreground: root.barForeground
                    fontFamily: Style.font.family
                    fontSize: Style.font.caption
                    horizontalPadding: Style.spacing.controlPaddingX
                    verticalPadding: Style.spacing.controlPaddingY
                    bordered: true
                    onHovered: function(h) {
                      if (h && root.hasLoadMoreButton) root.cursorIndex = root.filteredResults.length
                      else if (!h && root.cursorOnLoadMore) root.cursorIndex = -1
                    }
                    onClicked: root.loadMore()
                  }
                }
              }

              Column {
                id: errorSection
                visible: !root.loading && root.errorText !== ""
                width: parent.width
                spacing: Style.space(6)

                Text {
                  width: parent.width
                  textFormat: Text.PlainText
                  text: root.errorText
                  color: Commons.Color.urgent
                  wrapMode: Text.WordWrap
                  font.family: Style.font.family
                  font.pixelSize: Style.font.bodySmall
                }

                Button {
                  visible: root.errorKey === "loadFailed"
                  width: parent.width
                  text: root.tr("retry")
                  foreground: root.barForeground
                  fontFamily: Style.font.family
                  fontSize: Style.font.caption
                  horizontalPadding: Style.spacing.controlPaddingX
                  verticalPadding: Style.spacing.controlPaddingY
                  bordered: true
                  onClicked: {
                    if (root.fetchIsAppend && root.results.length > 0 && root.hasNextPage)
                      root.loadMore()
                    else
                      root.loadFirstPage(false)
                  }
                }
              }
            }

            Flickable {
              id: settingsFlickable
              visible: root.showSettings
              width: parent.width
              readonly property real maxSettingsHeight: {
                var effectiveCardHeight = panel.availableCardHeight > 0
                  ? Math.min(panel.availableCardHeight, Style.space(720))
                  : Style.space(720)
                var chrome = panel.verticalContentInset + headerItem.implicitHeight + Style.space(10) * 3
                return Math.max(Style.space(180), effectiveCardHeight - chrome)
              }
              height: Math.min(settingsSection.implicitHeight, maxSettingsHeight)
              contentWidth: width
              contentHeight: settingsSection.implicitHeight
              clip: contentHeight > height
              boundsBehavior: Flickable.StopAtBounds
              interactive: contentHeight > height
              ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

              Column {
                id: settingsSection
                width: parent.width
                spacing: Style.space(14)

                Text {
                  visible: root.settingsErrorText !== ""
                  width: parent.width
                  textFormat: Text.PlainText
                  text: root.settingsErrorText
                  color: Commons.Color.urgent
                  wrapMode: Text.WordWrap
                  font.family: Style.font.family
                  font.pixelSize: Style.font.bodySmall
                }

                Dropdown {
                  id: languageDropdown
                  width: parent.width
                  label: root.tr("languageLabel")
                  foreground: root.barForeground
                  background: Commons.Color.popups.background
                  fontFamily: Style.font.family
                  options: root.languageOptions()
                  value: root.languageOverride
                  onChanged: function(v) { root.setLanguageOverride(v) }
                }

                Toggle {
                  width: parent.width
                  label: root.tr("backgroundRefreshLabel")
                  description: root.tr("backgroundRefreshDescription")
                  foreground: root.barForeground
                  fontFamily: Style.font.family
                  checked: root.backgroundRefreshEnabled
                  onClicked: root.setBackgroundRefreshEnabled(!root.backgroundRefreshEnabled)
                }

                Column {
                  width: parent.width
                  visible: root.backgroundRefreshEnabled
                  spacing: Style.space(14)

                  Column {
                    width: parent.width
                    spacing: Style.space(6)

                    Text {
                      width: parent.width
                      textFormat: Text.PlainText
                      text: root.tr("refreshIntervalLabel") + ": " + root.formatRefreshInterval(root.refreshIntervalMinutes)
                      color: root.barForeground
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                    }

                    PanelSlider {
                      id: intervalSlider
                      bar: root.bar
                      width: parent.width
                      minimum: 0
                      maximum: root.refreshIntervalOptions.length - 1
                      step: 1
                      integer: true
                      tickCount: root.refreshIntervalOptions.length
                      value: root.refreshIntervalOptions.indexOf(root.refreshIntervalMinutes)
                      onMoved: function(v) { root.setRefreshIntervalMinutes(root.refreshIntervalOptions[Math.round(v)]) }
                    }

                    Item {
                      id: intervalTicks
                      width: parent.width
                      height: intervalTickMetrics.implicitHeight

                      Text {
                        id: intervalTickMetrics
                        visible: false
                        text: root.formatRefreshInterval(root.refreshIntervalOptions[0])
                        font.family: Style.font.family
                        font.pixelSize: Style.font.caption
                      }

                      Repeater {
                        model: root.refreshIntervalOptions
                        Text {
                          required property var modelData
                          required property int index
                          readonly property real rawFrac: index / Math.max(1, root.refreshIntervalOptions.length - 1)
                          readonly property real frac: LayoutMirroring.enabled ? 1 - rawFrac : rawFrac
                          readonly property real trackCenter: intervalSlider.knobSize / 2
                            + Math.max(0, intervalTicks.width - intervalSlider.knobSize) * frac
                          textFormat: Text.PlainText
                          text: root.formatRefreshInterval(modelData)
                          color: Qt.darker(root.barForeground, 1.55)
                          font.family: Style.font.family
                          font.pixelSize: Style.font.caption
                          x: Math.max(0, Math.min(intervalTicks.width - implicitWidth,
                            trackCenter - implicitWidth / 2))
                        }
                      }
                    }
                  }

                  Toggle {
                    width: parent.width
                    label: root.tr("notificationsLabel")
                    description: root.tr("notificationsDescription")
                    foreground: root.barForeground
                    fontFamily: Style.font.family
                    checked: root.notificationsEnabled
                    onClicked: root.setNotificationsEnabled(!root.notificationsEnabled)
                  }

                  MultiSelect {
                    id: notifyCategoriesSelect
                    width: parent.width
                    label: root.tr("notifyCategoriesLabel")
                    noSelectionText: root.tr("notifyCategoriesAll")
                    foreground: root.barForeground
                    background: Commons.Color.popups.background
                    fontFamily: Style.font.family
                    options: root.notifyCategoryOptions()
                    values: root.notifyCategories
                    onChanged: function(vals) { root.setNotifyCategories(vals) }
                  }

                  Toggle {
                    width: parent.width
                    label: root.tr("prefetchThumbsLabel")
                    description: root.tr("prefetchThumbsDescription")
                    foreground: root.barForeground
                    fontFamily: Style.font.family
                    checked: root.prefetchThumbnailsEnabled
                    onClicked: root.setPrefetchThumbnailsEnabled(!root.prefetchThumbnailsEnabled)
                  }
                }

                PanelSeparator {
                  foreground: root.barForeground
                }

                Button {
                  width: parent.width
                  iconText: "" // nf-fa-github
                  text: root.tr("visitGithubLabel")
                  foreground: root.barForeground
                  fontFamily: Style.font.family
                  fontSize: Style.font.caption
                  horizontalPadding: Style.spacing.controlPaddingX
                  verticalPadding: Style.spacing.controlPaddingY
                  bordered: true
                  onClicked: Util.execArgv(["omarchy-launch-browser", "https://github.com/andersdosen/omarchy-nrkreviews"])
                }
              }
            }
          }
        }
      }
    }
  }

  component ResultRow: Item {
    id: row
    property var item: null
    property int rowIndex: -1
    property bool hasCursor: false

    readonly property int score: (row.item && typeof row.item.reviewScore === "number" && row.item.reviewScore >= 1 && row.item.reviewScore <= 6)
      ? Math.round(row.item.reviewScore) : 0
    readonly property bool highScore: row.score >= 5

    implicitHeight: Math.max(thumb.height, textCol.implicitHeight, scoreBadge.visible ? scoreBadge.implicitHeight : 0) + Style.space(10)

    property string localThumbPath: ""
    property string currentThumbKey: ""
    property bool retriedMissingCache: false

    function parseImgSrcSet(srcset) {
      var out = []
      var re = /(\S+)\s+(\d+)w/g
      var m
      while ((m = re.exec(String(srcset || ""))) !== null) {
        out.push({ url: m[1], width: parseInt(m[2], 10) })
      }
      return out
    }

    function thumbImageSrc() {
      if (!row.item) return ""
      var variants = row.parseImgSrcSet(row.item.imgSrcSet)
      if (variants.length === 0) return ""
      for (var i = 0; i < variants.length; i++) {
        if (variants[i].width === 160) return variants[i].url
      }
      variants.sort(function(a, b) { return a.width - b.width })
      return variants[0].url
    }

    function thumbCacheKey(url) {
      var m = /^https:\/\/bilder\.nrk\.no\/([A-Za-z0-9_-]+)\?/.exec(String(url || ""))
      return (m && /^[A-Za-z0-9_-]+$/.test(m[1])) ? m[1] : ""
    }

    function startThumbFetch(isRetry) {
      row.localThumbPath = ""
      if (!isRetry) row.retriedMissingCache = false
      thumbFetchProc.running = false
      var src = row.thumbImageSrc()
      var key = row.thumbCacheKey(src)
      row.currentThumbKey = key
      if (!key || !root.isTrustedImageSrc(src)) return
      var outPath = root.thumbCacheDir + "/" + key + ".jpg"
      if (root.thumbCacheKnownGood[key]) {
        row.localThumbPath = Util.fileUrl(outPath)
        return
      }
      thumbFetchProc.command = [root.fetchImageHelper, src, outPath]
      thumbFetchProc.__outPath = outPath
      thumbFetchProc.__hash = key
      thumbFetchProc.running = true
    }

    onItemChanged: row.startThumbFetch(false)
    Component.onDestruction: thumbFetchProc.running = false

    Process {
      id: thumbFetchProc
      property string __outPath: ""
      property string __hash: ""
      onExited: function(exitCode) {
        if (exitCode === 0 && thumbFetchProc.__hash === row.currentThumbKey) {
          row.localThumbPath = Util.fileUrl(thumbFetchProc.__outPath)
          root.thumbCacheKnownGood[thumbFetchProc.__hash] = true
        }
      }
    }

    CursorSurface {
      anchors.fill: parent
      hasCursor: row.hasCursor
      foreground: root.barForeground
    }

    Item {
      id: thumb
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(6)
      width: Style.space(64)
      height: root.thumbHeight

      Rectangle {
        anchors.fill: parent
        radius: Style.cornerRadius
        color: Util.alpha(root.barForeground, 0.12)
        visible: thumbImg.status !== Image.Ready
      }

      Text {
        anchors.centerIn: parent
        textFormat: Text.PlainText
        text: root.icon
        color: Qt.darker(root.barForeground, 1.55)
        font.family: Style.font.family
        font.pixelSize: Style.font.body
        visible: thumbImg.status !== Image.Ready
      }

      Image {
        id: thumbImg
        anchors.fill: parent
        source: row.localThumbPath
        asynchronous: true
        fillMode: Image.PreserveAspectCrop
        sourceSize.width: thumb.width * 2
        sourceSize.height: thumb.height * 2
        visible: status === Image.Ready
        onStatusChanged: {
          if (status === Image.Error && row.currentThumbKey
              && root.thumbCacheKnownGood[row.currentThumbKey]
              && !row.retriedMissingCache) {
            row.retriedMissingCache = true
            delete root.thumbCacheKnownGood[row.currentThumbKey]
            row.startThumbFetch(true)
          }
        }
      }
    }

    Column {
      id: textCol
      anchors.left: thumb.right
      anchors.right: scoreBadge.visible ? scoreBadge.left : parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(8)
      spacing: Style.space(2)

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: row.item ? String(row.item.title || "") : ""
        color: root.barForeground
        font.family: Style.font.family
        font.pixelSize: Style.font.body
        font.bold: true
        wrapMode: Text.WordWrap
        elide: Text.ElideRight
        maximumLineCount: 2
      }

      Text {
        readonly property bool justCopied: row.item && root.reviewUrl(row.item) === root.copiedUrl
        width: parent.width
        textFormat: Text.PlainText
        text: justCopied ? root.tr("linkCopied") : (row.item ? root.categoryLabelFor(row.item) : "")
        color: justCopied ? Commons.Color.accent : Qt.darker(root.barForeground, 1.55)
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
        font.bold: justCopied
        wrapMode: Text.WordWrap
      }
    }

    Rectangle {
      id: scoreBadge
      visible: row.score > 0
      anchors.right: parent.right
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      radius: Style.cornerRadius
      color: row.highScore ? Util.alpha(Commons.Color.accent, 0.18) : Util.alpha(root.barForeground, 0.10)
      border.width: row.highScore ? 1 : 0
      border.color: Util.alpha(Commons.Color.accent, 0.45)
      implicitWidth: scoreBadgeRow.implicitWidth + Style.space(10)
      implicitHeight: scoreBadgeRow.implicitHeight + Style.space(6)
      width: implicitWidth
      height: implicitHeight

      Row {
        id: scoreBadgeRow
        anchors.centerIn: parent
        spacing: Style.space(4)

        Text {
          textFormat: Text.PlainText
          text: root.diceGlyph(row.score)
          color: row.highScore ? Commons.Color.accent : root.barForeground
          font.family: Style.font.family
          font.pixelSize: Style.font.body
          anchors.verticalCenter: parent.verticalCenter
        }

        Text {
          textFormat: Text.PlainText
          text: I18n.formatNumber(row.score)
          color: row.highScore ? Commons.Color.accent : root.barForeground
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
          font.bold: true
          anchors.verticalCenter: parent.verticalCenter
        }
      }
    }

    MouseArea {
      id: mouseArea
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      cursorShape: Qt.PointingHandCursor
      onEntered: root.cursorIndex = row.rowIndex
      onExited: if (root.cursorIndex === row.rowIndex) root.cursorIndex = -1
      onClicked: function(mouse) {
        if (!row.item) return
        if (mouse.button === Qt.RightButton) root.copyLink(row.item)
        else root.openResult(row.item)
      }
    }
  }
}
