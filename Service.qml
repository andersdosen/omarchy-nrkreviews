import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons

// Singleton background service (kinds: ["service", ...] in manifest.json)
// — instantiated once regardless of how many monitors the bar renders on,
// unlike the bar-widget (Panel.qml), which is a fully separate component
// instance per monitor. Owns everything that must only ever run once:
// settings persistence, stale-while-revalidate feed cache, the periodic
// new-review poll, thumbnail cache pruning/optional prefetch, the
// suspend/resume watcher, and desktop notifications.
Item {
  id: root

  // Injected by the host once available — not present at construction.
  property var shell: null

  function resolvedLocalPath(rel) {
    var raw = Qt.resolvedUrl(rel).toString().replace(/^file:\/\//, "")
    try { return decodeURIComponent(raw) } catch (e) { return raw }
  }

  readonly property string fetchReviewsHelper: root.resolvedLocalPath("fetch-reviews")
  readonly property string fetchImageHelper: root.resolvedLocalPath("fetch-image")

  // --image loads an arbitrary sender-supplied file through
  // Security.localImageUrl (whereas -i/--icon only matches system icon themes
  // or installed .desktop entries).
  readonly property string notificationIcon: root.resolvedLocalPath("icon.svg")

  readonly property string thumbCacheHome: Quickshell.env("XDG_CACHE_HOME") || (Quickshell.env("HOME") + "/.cache")
  readonly property string thumbCacheDir: root.thumbCacheHome + "/omarchy-nrkreviews/thumbs"

  Catalog {
    id: catalog
    overrideLanguage: root.languageOverride
  }

  function tr(key) { return catalog.t(key) }
  function trn(key, count) { return catalog.tn(key, count) }

  // ---------- cached "All" feed (stale-while-revalidate) ----------

  property var cachedAllResults: []
  property string cachedAllCursor: ""
  property bool cachedAllHasNextPage: false

  function updateCachedAll(items, cursor, hasNextPage) {
    if (!Array.isArray(items)) return
    root.cachedAllResults = items.slice()
    root.cachedAllCursor = String(cursor || "")
    root.cachedAllHasNextPage = !!(hasNextPage && root.cachedAllCursor)
  }

  function mergePolledIntoCache(plugs, pollCursor, pollHasNextPage) {
    if (!Array.isArray(plugs) || plugs.length === 0) return
    if (root.cachedAllResults.length === 0) {
      root.updateCachedAll(plugs, pollCursor, pollHasNextPage)
      return
    }
    var seen = ({})
    var merged = []
    for (var i = 0; i < plugs.length && merged.length < 10; i++) {
      var u = String(plugs[i].url || "")
      if (!u || seen[u]) continue
      seen[u] = true
      merged.push(plugs[i])
    }
    for (var j = 0; j < root.cachedAllResults.length && merged.length < 10; j++) {
      var cu = String(root.cachedAllResults[j].url || "")
      if (!cu || seen[cu]) continue
      seen[cu] = true
      merged.push(root.cachedAllResults[j])
    }
    root.cachedAllResults = merged
  }

  // ---------- settings persistence ----------

  // Persisted across shell restarts under ~/.local/state/omarchy/settings/,
  // NOT under the plugin's own directory (which is watched by inotify).
  property string lastSeenUrl: ""
  property var seenUrls: []
  property bool settingsLoaded: false
  property bool hasUnseen: false
  property int openPanelCount: 0
  property string _lastSavedJson: ""
  property var _inFlightSettings: null
  property string _inFlightJson: ""
  property var _queuedSettings: null
  property bool _flushScheduled: false
  property bool _reconcilingAfterSaveFailure: false
  property string settingsErrorKey: ""
  signal settingsSaveFailed()

  // Options the settings-panel slider snaps to (minutes).
  // Fail closed (false) until settingsFile finishes loading so background
  // requests never start before a persisted "off" preference is read.
  readonly property var refreshIntervalOptions: [10, 20, 30, 60]
  property bool backgroundRefreshEnabled: false
  property int refreshIntervalMinutes: 20
  property bool notificationsEnabled: true
  // Empty array means "notify for all categories".
  property var notifyCategories: []
  // Prefetch thumbnails for polled reviews in the background (on by default
  // on first run while background refresh is enabled; fails closed on read error).
  property bool prefetchThumbnailsEnabled: false

  // "" means "System" (follow Omarchy's I18n.language); otherwise a code from
  // Catalog.qml.
  property string languageOverride: ""

  function cloneSettingsSnapshot(snap) {
    return {
      lastSeenUrl: snap.lastSeenUrl,
      seenUrls: Array.isArray(snap.seenUrls) ? snap.seenUrls.slice() : [],
      hasUnseen: snap.hasUnseen,
      backgroundRefreshEnabled: snap.backgroundRefreshEnabled,
      refreshIntervalMinutes: snap.refreshIntervalMinutes,
      notificationsEnabled: snap.notificationsEnabled,
      notifyCategories: Array.isArray(snap.notifyCategories) ? snap.notifyCategories.slice() : [],
      prefetchThumbnailsEnabled: snap.prefetchThumbnailsEnabled,
      languageOverride: snap.languageOverride
    }
  }

  function currentSettingsSnapshot() {
    return root.cloneSettingsSnapshot({
      lastSeenUrl: root.lastSeenUrl,
      seenUrls: root.seenUrls,
      hasUnseen: root.hasUnseen,
      backgroundRefreshEnabled: root.backgroundRefreshEnabled,
      refreshIntervalMinutes: root.refreshIntervalMinutes,
      notificationsEnabled: root.notificationsEnabled,
      notifyCategories: root.notifyCategories,
      prefetchThumbnailsEnabled: root.prefetchThumbnailsEnabled,
      languageOverride: root.languageOverride
    })
  }

  function latestDesiredSettings() {
    return root._queuedSettings || root._inFlightSettings || root.currentSettingsSnapshot()
  }

  function applySettingsSnapshot(snap, allowPrefetchKickoff) {
    var prevPrefetch = root.prefetchThumbnailsEnabled
    root.lastSeenUrl = snap.lastSeenUrl
    root.seenUrls = snap.seenUrls
    root.hasUnseen = snap.hasUnseen
    root.backgroundRefreshEnabled = snap.backgroundRefreshEnabled
    root.refreshIntervalMinutes = snap.refreshIntervalMinutes
    root.notificationsEnabled = snap.notificationsEnabled
    root.notifyCategories = snap.notifyCategories
    root.prefetchThumbnailsEnabled = snap.prefetchThumbnailsEnabled
    root.languageOverride = snap.languageOverride
    if (root.backgroundRefreshEnabled) {
      root.startResumeWatcher()
      if (!root.prefetchThumbnailsEnabled) {
        root.stopThumbnailPrefetch()
      } else if (allowPrefetchKickoff && !prevPrefetch && root.cachedAllResults.length > 0) {
        root.enqueueThumbnailPrefetch(root.cachedAllResults.slice(0, root.pollCount))
      }
    } else {
      root.stopBackgroundWork()
    }
  }

  function applyFailClosedDefaults() {
    root._lastSavedJson = ""
    root._queuedSettings = null
    root._reconcilingAfterSaveFailure = false
    root.lastSeenUrl = ""
    root.seenUrls = []
    root.hasUnseen = false
    root.backgroundRefreshEnabled = false
    root.refreshIntervalMinutes = 20
    root.notificationsEnabled = true
    root.notifyCategories = []
    root.prefetchThumbnailsEnabled = false
    root.languageOverride = ""
    root.settingsErrorKey = "settingsLoadFailed"
    root.settingsLoaded = true
    root.stopBackgroundWork()
  }

  function applyFirstRunDefaults() {
    root._lastSavedJson = ""
    root._queuedSettings = null
    root._reconcilingAfterSaveFailure = false
    root.lastSeenUrl = ""
    root.seenUrls = []
    root.hasUnseen = false
    root.backgroundRefreshEnabled = true
    root.refreshIntervalMinutes = 20
    root.notificationsEnabled = true
    root.notifyCategories = []
    root.prefetchThumbnailsEnabled = true
    root.languageOverride = ""
    root.settingsErrorKey = ""
    root.settingsLoaded = true
    root.startResumeWatcher()
  }

  readonly property var categoryTypesMap: ({
    list: [],
    literature: ["literature"],
    filmAndSeries: ["film", "series"],
    games: ["games"],
    art: ["art"],
    stageArts: ["musical", "opera", "theater", "dance"],
    music: ["music", "concert"],
    humor: ["humor"],
    show: ["show"],
    architecture: ["architecture"]
  })

  function sanitizeNotifyCategories(raw) {
    if (!Array.isArray(raw)) return []
    var out = []
    for (var i = 0; i < raw.length; i++) {
      var id = String(raw[i] || "")
      if (Object.prototype.hasOwnProperty.call(root.categoryTypesMap, id) && out.indexOf(id) < 0)
        out.push(id)
    }
    return out
  }

  function itemMatchesNotifyCategories(item) {
    if (!root.notifyCategories || root.notifyCategories.length === 0) return true
    if (!item) return false
    var rt = String(item.reviewType || "")
    for (var i = 0; i < root.notifyCategories.length; i++) {
      var catId = root.notifyCategories[i]
      if (catId === "list" && item.type === "review-collection") return true
      var types = root.categoryTypesMap[catId]
      if (types && types.indexOf(rt) >= 0) return true
    }
    return false
  }

  FileView {
    id: settingsFile
    path: Quickshell.env("HOME") + "/.local/state/omarchy/settings/nrkreviews.json"
    watchChanges: true
    atomicWrites: true
    printErrors: false
    onLoaded: {
      var wasReconciling = root._reconcilingAfterSaveFailure
      var raw = String(text() || "")
      if (root.settingsLoaded && !wasReconciling
          && (raw === root._lastSavedJson || (root._inFlightJson !== "" && raw === root._inFlightJson)))
        return
      root._reconcilingAfterSaveFailure = false
      try {
        var data = JSON.parse(raw)
        if (!data || typeof data !== "object" || Array.isArray(data))
          throw new Error("invalid settings object")
        var lastUrl = (typeof data.lastSeenUrl === "string") ? data.lastSeenUrl : ""
        var seen = Array.isArray(data.seenUrls)
          ? data.seenUrls
              .filter(function(u) { return typeof u === "string" && u.length > 0 })
              .slice(0, root.pollCount)
          : (lastUrl ? [lastUrl] : [])
        if (!root._inFlightSettings && !wasReconciling) root._queuedSettings = null
        root._lastSavedJson = raw
        if (!wasReconciling) root.settingsErrorKey = ""
        root.settingsLoaded = true
        root.applySettingsSnapshot({
          lastSeenUrl: lastUrl,
          seenUrls: seen,
          hasUnseen: typeof data.hasUnseen === "boolean" ? data.hasUnseen : false,
          backgroundRefreshEnabled: typeof data.backgroundRefreshEnabled === "boolean"
            ? data.backgroundRefreshEnabled : true,
          refreshIntervalMinutes: root.refreshIntervalOptions.indexOf(data.refreshIntervalMinutes) >= 0
            ? data.refreshIntervalMinutes : 20,
          notificationsEnabled: typeof data.notificationsEnabled === "boolean"
            ? data.notificationsEnabled : true,
          notifyCategories: root.sanitizeNotifyCategories(data.notifyCategories),
          prefetchThumbnailsEnabled: typeof data.prefetchThumbnailsEnabled === "boolean"
            ? data.prefetchThumbnailsEnabled : true,
          languageOverride: typeof data.languageOverride === "string" ? data.languageOverride : ""
        }, false)
        if (wasReconciling && root._queuedSettings && !root._flushScheduled) {
          root._flushScheduled = true
          Qt.callLater(root._drainSettingsQueue)
        }
      } catch (e) {
        // Corrupt or unreadable preference file: fail closed so background
        // requests do not silently resume if the user had turned them off.
        root.applyFailClosedDefaults()
      }
    }
    onLoadFailed: function(error) {
      var wasReconciling = root._reconcilingAfterSaveFailure
      var queuedRetry = wasReconciling ? root._queuedSettings : null
      if (error === FileViewError.FileNotFound) {
        root.applyFirstRunDefaults()
        if (wasReconciling) {
          root.settingsErrorKey = "settingsSaveFailed"
          if (queuedRetry && !root._flushScheduled) {
            root._queuedSettings = queuedRetry
            root._flushScheduled = true
            Qt.callLater(root._drainSettingsQueue)
          }
        }
      } else {
        // Real I/O or permission error: keep background requests off and
        // surface the failure in Settings.
        root.applyFailClosedDefaults()
      }
    }
    onSaved: {
      var committed = root._inFlightSettings
      var committedJson = root._inFlightJson
      root._inFlightSettings = null
      root._inFlightJson = ""
      if (committed) {
        root._lastSavedJson = committedJson
        root.settingsErrorKey = ""
        root.applySettingsSnapshot(committed, true)
      } else {
        root.settingsErrorKey = ""
      }
      if (root._queuedSettings && !root._flushScheduled) {
        root._flushScheduled = true
        Qt.callLater(root._drainSettingsQueue)
      }
    }
    onSaveFailed: function(error) {
      // Leave committed UI properties at their last persisted values so
      // switches never falsely claim a change was saved. Reload the actual
      // file after this callback returns so FileView's cached text does not
      // retain the failed write bytes and swallow a subsequent retry.
      root._inFlightSettings = null
      root._inFlightJson = ""
      root._queuedSettings = null
      root._reconcilingAfterSaveFailure = true
      root.settingsErrorKey = "settingsSaveFailed"
      root.settingsSaveFailed()
      Qt.callLater(root._reconcileAfterSaveFailure)
    }
    onFileChanged: if (!root._inFlightSettings && !root._flushScheduled && !root._reconcilingAfterSaveFailure) reload()
  }

  // FileView's implicit first read can race component construction and
  // never fire onLoaded/onLoadFailed — self-correct with one bounded retry.
  Timer {
    interval: 1200
    running: !root.settingsLoaded
    onTriggered: if (!root.settingsLoaded) settingsFile.reload()
  }

  function _reconcileAfterSaveFailure() {
    if (!root._reconcilingAfterSaveFailure) return
    settingsFile.reload()
  }

  function _drainSettingsQueue() {
    root._flushScheduled = false
    if (!root.settingsLoaded || root._inFlightSettings || root._reconcilingAfterSaveFailure || !root._queuedSettings) return
    var next = root._queuedSettings
    root._queuedSettings = null
    root._startSettingsWrite(next)
  }

  function _startSettingsWrite(snap) {
    if (!root.settingsLoaded || root._reconcilingAfterSaveFailure) return false
    var frozen = root.cloneSettingsSnapshot(snap)
    var payload = JSON.stringify({
      lastSeenUrl: frozen.lastSeenUrl,
      seenUrls: frozen.seenUrls,
      hasUnseen: frozen.hasUnseen,
      backgroundRefreshEnabled: frozen.backgroundRefreshEnabled,
      refreshIntervalMinutes: frozen.refreshIntervalMinutes,
      notificationsEnabled: frozen.notificationsEnabled,
      notifyCategories: frozen.notifyCategories,
      prefetchThumbnailsEnabled: frozen.prefetchThumbnailsEnabled,
      languageOverride: frozen.languageOverride
    })
    if (root._lastSavedJson !== "" && payload === root._lastSavedJson) {
      // FileView.setText() is a no-op for byte-identical content and will not
      // emit onSaved; settle immediately since these exact bytes are already
      // persisted on disk.
      root.settingsErrorKey = ""
      root.applySettingsSnapshot(frozen, true)
      return true
    }
    root._inFlightSettings = frozen
    root._inFlightJson = payload
    settingsFile.setText(payload)
    return true
  }

  function enqueueSettingsSnapshot(snap) {
    if (!root.settingsLoaded) return false
    if (root._inFlightSettings || root._flushScheduled || root._reconcilingAfterSaveFailure) {
      root._queuedSettings = root.cloneSettingsSnapshot(snap)
      return true
    }
    return root._startSettingsWrite(snap)
  }

  function persistSettings() {
    var next = root.cloneSettingsSnapshot(root.latestDesiredSettings())
    next.lastSeenUrl = root.lastSeenUrl
    next.seenUrls = Array.isArray(root.seenUrls) ? root.seenUrls.slice() : []
    next.hasUnseen = root.hasUnseen
    root.enqueueSettingsSnapshot(next)
  }

  function requestSettingsUpdate(patch) {
    if (!root.settingsLoaded) return
    var next = root.cloneSettingsSnapshot(root.latestDesiredSettings())
    for (var k in patch) next[k] = patch[k]
    root.enqueueSettingsSnapshot(next)
  }

  function setLanguageOverride(code) {
    var next = String(code || "")
    var cur = root.latestDesiredSettings().languageOverride
    if (next === cur) return
    root.requestSettingsUpdate({ languageOverride: next })
  }

  function setBackgroundRefreshEnabled(enabled) {
    var next = !!enabled
    var cur = root.latestDesiredSettings().backgroundRefreshEnabled
    if (next === cur) return
    root.requestSettingsUpdate({ backgroundRefreshEnabled: next })
  }

  function setRefreshIntervalMinutes(minutes) {
    if (root.refreshIntervalOptions.indexOf(minutes) < 0) return
    var cur = root.latestDesiredSettings().refreshIntervalMinutes
    if (minutes === cur) return
    root.requestSettingsUpdate({ refreshIntervalMinutes: minutes })
  }

  function setNotificationsEnabled(enabled) {
    var next = !!enabled
    var cur = root.latestDesiredSettings().notificationsEnabled
    if (next === cur) return
    root.requestSettingsUpdate({ notificationsEnabled: next })
  }

  function setNotifyCategories(categories) {
    var next = root.sanitizeNotifyCategories(categories)
    var cur = root.latestDesiredSettings().notifyCategories
    if (JSON.stringify(next) === JSON.stringify(cur)) return
    root.requestSettingsUpdate({ notifyCategories: next })
  }

  function setPrefetchThumbnailsEnabled(enabled) {
    var next = !!enabled
    var cur = root.latestDesiredSettings().prefetchThumbnailsEnabled
    if (next === cur) return
    root.requestSettingsUpdate({ prefetchThumbnailsEnabled: next })
  }

  function panelOpened() {
    root.openPanelCount += 1
  }

  function panelClosed() {
    root.openPanelCount = Math.max(0, root.openPanelCount - 1)
  }

  // Records the newest items from a just-fetched "All"-category page as
  // seen, clearing the badge. Storing up to pollCount URLs protects against
  // a single retracted/unpinned top item causing all remaining items to look
  // "new".
  function markSeen(url, recentUrls) {
    var urls = []
    if (Array.isArray(recentUrls)) {
      for (var i = 0; i < recentUrls.length && urls.length < root.pollCount; i++) {
        var u = String(recentUrls[i] || "")
        if (u && urls.indexOf(u) < 0) urls.push(u)
      }
    }
    var primary = String(url || "")
    if (primary && urls.indexOf(primary) < 0) urls.unshift(primary)
    if (urls.length === 0) return
    urls = urls.slice(0, root.pollCount)
    var changed = root.lastSeenUrl !== urls[0]
      || root.hasUnseen !== false
      || JSON.stringify(root.seenUrls) !== JSON.stringify(urls)
    root.lastSeenUrl = urls[0]
    root.seenUrls = urls
    root.hasUnseen = false
    if (changed) root.persistSettings()
  }

  function clearUnseen() {
    if (!root.hasUnseen) return
    root.hasUnseen = false
    root.persistSettings()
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

  // Omarchy's notification daemon renders notification bodies with
  // Text.StyledText after decoding HTML entities (up to 3 passes) and
  // linkifying bare http(s):// URLs (notifications/Markup.js). Neutralize
  // angle brackets, entity prefixes, and URL schemes so untrusted API titles
  // always render as literal text.
  function sanitizeNotificationText(raw) {
    var s = String(raw || "")
      .replace(/[\x00-\x1f\x7f-\x9f]+/g, " ")
      .trim()
      .slice(0, 500)
    s = s.replace(/</g, "\u2039").replace(/>/g, "\u203a")
    s = s.replace(/&(?=#|[a-z]+;)/gi, "&\u200b")
    s = s.replace(/(https?):\/\//gi, "$1:\u200b//")
    return s
  }

  function notifyNewReviews(newItems, countUnknown) {
    if (!newItems || newItems.length === 0) return
    if (!root.notificationsEnabled) return
    var headline = newItems.length === 1 ? root.tr("notifyTitleOne") : root.tr("notifyTitleMany")
    var body = root.sanitizeNotificationText(newItems[0].title)
    if (newItems.length > 1) {
      var extraCount = newItems.length - 1
      body += countUnknown
        ? " (" + root.tr("notifyAndMore") + ")"
        : " (" + root.trn("notifyMore", extraCount).arg(I18n.formatNumber(extraCount)) + ")"
    }
    if (body.charAt(0) === "-") body = " " + body
    var clickArgv = (newItems.length === 1 && root.isTrustedReviewUrl(newItems[0].url))
      ? ["omarchy-launch-browser", String(newItems[0].url)]
      : ["omarchy-shell", "shell", "summon", "andersdosen.nrkreviews", "{}"]
    Util.execArgv([
      "omarchy-notification-send", "--app-name", "NRK Anmeldelser",
      "--image", root.notificationIcon,
      headline, body,
      "--exec"
    ].concat(clickArgv))
  }

  // ---------- optional thumbnail prefetch ----------

  property var _prefetchQueue: []

  function thumbSrcForItem(item) {
    if (!item || !item.imgSrcSet) return ""
    var variants = []
    var re = /(\S+)\s+(\d+)w/g
    var m
    while ((m = re.exec(String(item.imgSrcSet || ""))) !== null)
      variants.push({ url: m[1], width: parseInt(m[2], 10) })
    if (variants.length === 0) return ""
    for (var i = 0; i < variants.length; i++)
      if (variants[i].width === 160) return variants[i].url
    variants.sort(function(a, b) { return a.width - b.width })
    return variants[0].url
  }

  function thumbKeyForUrl(url) {
    var m = /^https:\/\/bilder\.nrk\.no\/([A-Za-z0-9_-]+)\?/.exec(String(url || ""))
    return (m && /^[A-Za-z0-9_-]+$/.test(m[1])) ? m[1] : ""
  }

  function stopThumbnailPrefetch() {
    root._prefetchQueue = []
    prefetchProc.running = false
  }

  function stopBackgroundWork() {
    root.stopResumeWatcher()
    pollProc.running = false
    root.stopThumbnailPrefetch()
  }

  function enqueueThumbnailPrefetch(items) {
    if (!root.backgroundRefreshEnabled || !root.prefetchThumbnailsEnabled || !Array.isArray(items)) return
    var queue = root._prefetchQueue.slice()
    for (var i = 0; i < items.length && queue.length < root.pollCount; i++) {
      var src = root.thumbSrcForItem(items[i])
      var key = root.thumbKeyForUrl(src)
      if (!key || !root.isTrustedImageSrc(src)) continue
      var outPath = root.thumbCacheDir + "/" + key + ".jpg"
      var duplicate = false
      for (var j = 0; j < queue.length; j++) {
        if (queue[j].outPath === outPath) { duplicate = true; break }
      }
      if (!duplicate) queue.push({ src: src, outPath: outPath })
    }
    root._prefetchQueue = queue
    root.pumpPrefetchQueue()
  }

  function pumpPrefetchQueue() {
    if (!root.backgroundRefreshEnabled || !root.prefetchThumbnailsEnabled || prefetchProc.running) return
    if (!root._prefetchQueue || root._prefetchQueue.length === 0) return
    var next = root._prefetchQueue[0]
    root._prefetchQueue = root._prefetchQueue.slice(1)
    prefetchProc.command = [root.fetchImageHelper, next.src, next.outPath]
    prefetchProc.running = true
  }

  Process {
    id: prefetchProc
    onExited: root.pumpPrefetchQueue()
  }

  // ---------- thumbnail cache pruning ----------

  // Keeps ~/.cache/omarchy-nrkreviews/thumbs/ bounded: removes stale files
  // older than 30 days (including any leftover .part.* files) and caps the
  // cache at the 200 most recently modified thumbnails.
  function pruneThumbCache() {
    if (cachePruneProc.running) return
    cachePruneProc.command = [
      "bash", "-c",
      "dir=\"$1\"; [[ -d \"$dir\" ]] || exit 0; "
        + "find \"$dir\" -maxdepth 1 -type f -name '*.part*' -mmin +60 -delete 2>/dev/null || true; "
        + "find \"$dir\" -maxdepth 1 -type f -name '*.jpg' -mtime +30 -delete 2>/dev/null || true; "
        + "count=0; "
        + "while IFS= read -r -d '' entry; do "
        + "  count=$((count + 1)); "
        + "  (( count > 200 )) && rm -f -- \"${entry#* }\"; "
        + "done < <(find \"$dir\" -maxdepth 1 -type f -name '*.jpg' -printf '%T@ %p\\0' 2>/dev/null | sort -z -rn)",
      "nrkreviews-cache-prune",
      root.thumbCacheDir
    ]
    cachePruneProc.running = true
  }

  Process {
    id: cachePruneProc
  }

  Timer {
    id: cachePruneStartup
    interval: 10000
    running: true
    onTriggered: root.pruneThumbCache()
  }

  Timer {
    id: cachePruneDaily
    interval: 24 * 60 * 60 * 1000
    running: true
    repeat: true
    onTriggered: root.pruneThumbCache()
  }

  // ---------- background polling ----------

  readonly property int pollCount: 5

  function startPoll() {
    if (!root.backgroundRefreshEnabled || pollProc.running) return
    pollProc.command = [root.fetchReviewsHelper,
      "https://www.nrk.no/komponenter/api/autonomous-content/plugs.json?type=reviews&count=" + root.pollCount]
    pollProc.running = true
  }

  Process {
    id: pollProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (!root.settingsLoaded || !root.backgroundRefreshEnabled) return
        try {
          var data = JSON.parse(String(text || ""))
          var plugs = ((data && data.plugs) || []).filter(function(p) { return p && p.url && p.title })
          if (plugs.length === 0) return
          // Seed or merge into the stale-while-revalidate cache so opening the
          // panel immediately reflects newly polled reviews.
          var pollCursor = (data && typeof data.cursor === "string") ? data.cursor : ""
          root.mergePolledIntoCache(plugs, pollCursor, !!(data && data.hasNextPage && pollCursor))
          var plugUrls = plugs.map(function(p) { return String(p.url) })
          if (root.lastSeenUrl === "" && root.seenUrls.length === 0) {
            root.markSeen(plugUrls[0], plugUrls)
            if (root.prefetchThumbnailsEnabled) root.enqueueThumbnailPrefetch(plugs)
            return
          }
          var idx = -1
          for (var i = 0; i < plugs.length; i++) {
            var u = String(plugs[i].url)
            if (u === root.lastSeenUrl || root.seenUrls.indexOf(u) >= 0) {
              idx = i
              break
            }
          }
          if (idx === 0) {
            if (root.lastSeenUrl !== plugUrls[0]) root.markSeen(plugUrls[0], plugUrls)
            return
          }
          if (root.openPanelCount > 0) {
            root.markSeen(plugUrls[0], plugUrls)
            return
          }
          var rawNewItems = idx > 0 ? plugs.slice(0, idx) : plugs
          var matchingItems = rawNewItems.filter(function(item) { return root.itemMatchesNotifyCategories(item) })
          root.lastSeenUrl = plugUrls[0]
          root.seenUrls = plugUrls.slice(0, root.pollCount)
          if (matchingItems.length > 0) {
            root.hasUnseen = true
            root.persistSettings()
            root.notifyNewReviews(matchingItems, idx < 0 && root.notifyCategories.length === 0)
          } else {
            root.persistSettings()
          }
          if (root.prefetchThumbnailsEnabled) root.enqueueThumbnailPrefetch(rawNewItems)
        } catch (e) {
          // Transient — the next scheduled poll will retry.
        }
      }
    }
  }

  Timer {
    id: pollTimer
    interval: root.refreshIntervalMinutes * 60 * 1000
    running: root.settingsLoaded && root.backgroundRefreshEnabled
    repeat: true
    triggeredOnStart: true
    onTriggered: root.startPoll()
  }

  // Brief settle delay after PrepareForSleep(false) so Wi-Fi/DHCP/DNS has
  // time to come back up before polling.
  Timer {
    id: resumePollDelay
    interval: 5000
    onTriggered: {
      if (root.settingsLoaded && root.backgroundRefreshEnabled)
        pollTimer.restart()
    }
  }

  Process {
    id: resumeWatcher
    running: false
    command: ["dbus-monitor", "--system",
      "type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Manager',member='PrepareForSleep'"]
    stdout: SplitParser {
      onRead: function(line) {
        if (String(line).indexOf("boolean false") >= 0) {
          resumePollDelay.restart()
        }
      }
    }
    onExited: if (root.backgroundRefreshEnabled) resumeWatcherRestart.restart()
  }

  Timer {
    id: resumeWatcherRestart
    interval: 5000
    onTriggered: root.startResumeWatcher()
  }

  function startResumeWatcher() {
    if (!root.backgroundRefreshEnabled || resumeWatcher.running) return
    resumeWatcher.running = true
  }

  function stopResumeWatcher() {
    resumePollDelay.stop()
    resumeWatcherRestart.stop()
    resumeWatcher.running = false
  }

  Component.onDestruction: {
    resumePollDelay.stop()
    resumeWatcherRestart.stop()
    cachePruneStartup.stop()
    cachePruneDaily.stop()
    resumeWatcher.running = false
    pollProc.running = false
    prefetchProc.running = false
    cachePruneProc.running = false
  }
}
