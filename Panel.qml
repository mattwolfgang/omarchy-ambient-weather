import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Panel {
  id: root
  moduleName: "io.github.mattwolfgang.ambient-weather"
  ipcTarget: "io.github.mattwolfgang.ambient-weather"
  manageIpc: false

  property var anchorItem: null
  // The bar identifies panels by the widget mounted in its slot
  // (BarWidget.qml), so hand that to KeyboardPanel as the owner.
  property var hostWidget: null
  readonly property var barIdentity: hostWidget || root

  // Keys, station and location live in config.json; sensor layout lives in
  // layout.json (see fetch.py). Only the refresh interval is a shell.json setting.
  readonly property int refreshMinutes: Math.max(2, parseInt(setting("refreshMinutes", 5), 10) || 5)
  readonly property string fetchScript: String(Qt.resolvedUrl("fetch.py")).replace(/^file:\/\//, "")

  // ---- Data. Last good values are kept when a fetch fails.
  property var station: null
  property string stationError: ""
  property bool needsSetup: false
  property var forecast: null
  property string forecastError: ""
  property bool loading: false

  readonly property var periods: forecast && forecast.periods ? forecast.periods : []
  readonly property string forecastPlace: forecast && forecast.place ? forecast.place : ""
  readonly property string currentIcon: periods.length > 0 ? periods[0].icon : ""

  // Bar label: forecast condition glyph plus the station's outdoor temp
  // (falling back to the forecast temp when the station is unavailable).
  readonly property string barTemp: {
    var t = station && station.tempF !== null ? station.tempF : (periods.length > 0 ? periods[0].temp : null)
    return (t === null || t === undefined) ? "" : Math.round(t) + "°"
  }
  readonly property string barIcon: currentIcon !== "" ? currentIcon : (barTemp === "" && needsSetup ? "\uf013" : "")
  readonly property string label: {
    if (barTemp === "") return barIcon
    return barIcon !== "" ? (barIcon + "  " + barTemp) : barTemp
  }

  readonly property color dim: Qt.darker(root.bar ? root.bar.foreground : Commons.Color.foreground, 1.5)
  readonly property color fg: root.bar ? root.bar.foreground : Commons.Color.foreground
  readonly property string fontFamily: root.bar ? root.bar.fontFamily : Style.font.family

  // ---- Settings view state.
  property bool showSettings: false
  property var savedConfig: null
  property string settingsMessage: ""
  property bool settingsError: false
  property var locationResults: []
  readonly property bool saving: saveHelper.waiting
  readonly property bool searching: geocodeHelper.waiting

  // ---- Saved & draft sensor layout state.
  // savedLayout === null means "unset: use the upstream default layout".
  property var savedLayout: null
  property var savedSensorNames: ({})
  property int layoutRevision: 0
  property int fetchLayoutRevision: 0

  property bool editingLayout: false
  property var draftLayout: []
  property bool draftIsDefault: false
  property var draftNames: ({})
  property var forgottenChannels: ({})
  property string layoutMessage: ""
  property bool layoutError: false
  readonly property bool savingLayout: layoutSaveHelper.waiting

  // Inline rename state for custom extra channels (1..10).
  property int renamingChannel: -1
  property real renameAnchorX: 0
  property real renameAnchorY: 0

  // Canonical catalog order for built-in sensors.
  readonly property var coreBuiltinIds: [
    "feelsLike", "humidity", "dewPoint",
    "wind", "gust", "pressure",
    "rainDaily", "uv", "solar"
  ]
  readonly property var optionalBuiltinIds: [
    "indoor",
    "rainRate", "rainEvent", "rainWeekly", "rainMonthly", "rainYearly",
    "maxDailyGust", "windAvg10m", "baromAbs",
    "indoorFeelsLike", "indoorDewPoint",
    "pm25", "pm25In", "co2", "lightningDay"
  ]

  // Active grid IDs (either the live edit draft or the saved/default layout).
  readonly property var displayedSensorIds: {
    if (root.editingLayout) return root.draftLayout
    if (root.savedLayout !== null) return root.savedLayout
    return root.defaultLayoutIds()
  }

  readonly property var displayedSensors: {
    var ids = root.displayedSensorIds
    var out = []
    for (var i = 0; i < ids.length; i++) {
      var info = root.sensorInfo(ids[i])
      if (info) out.push(info)
    }
    return out
  }

  readonly property var disabledSensors: {
    if (!root.station) return []
    var active = {}
    var ids = root.editingLayout ? root.draftLayout : root.displayedSensorIds
    for (var i = 0; i < ids.length; i++) active[ids[i]] = true

    var out = []
    var c
    for (c = 0; c < root.coreBuiltinIds.length; c++) {
      var cid = root.coreBuiltinIds[c]
      if (!active[cid]) out.push(root.sensorInfo(cid))
    }
    for (c = 0; c < root.optionalBuiltinIds.length; c++) {
      var oid = root.optionalBuiltinIds[c]
      if (!active[oid]) {
        var oinfo = root.sensorInfo(oid)
        if (oinfo && oinfo.available) out.push(oinfo)
      }
    }
    // Extra console channels 1..10 that are reporting or have a custom name.
    var names = root.editingLayout ? root.draftNames : root.savedSensorNames
    var extras = root.list(root.station.extras, 64) || []
    var seenExtra = {}
    for (var e = 0; e < extras.length; e++) {
      var ch = extras[e].channel
      if (ch >= 1 && ch <= 10) seenExtra[ch] = true
    }
    for (var n = 1; n <= 10; n++) {
      var eid = "extra:" + n
      if (active[eid]) continue
      if (root.editingLayout && root.forgottenChannels[String(n)]) continue
      var hasName = !!(names && names[String(n)])
      if (!seenExtra[n] && !hasName) continue
      var einfo = root.sensorInfo(eid)
      if (einfo) out.push(einfo)
    }
    return out
  }

  function open() {
    root.controller.show()
    refresh()
  }

  function close() {
    root.controller.hide()
    closeSettings()
    cancelLayoutEdit()
  }
  function toggle() { root.opened ? root.close() : root.open() }

  function refresh() {
    if (fetchHelper.waiting) return
    fetchLayoutRevision = layoutRevision
    loading = fetchHelper.run([], "")
  }

  function openSettings() {
    if (!root.opened) root.controller.show()
    cancelLayoutEdit()
    settingsMessage = ""
    settingsError = false
    locationResults = []
    apiKeyField.text = ""
    appKeyField.text = ""
    showSettings = true
    configHelper.run(["--show-config"], "")
    Qt.callLater(function() { appKeyField.field.forceActiveFocus() })
  }

  function closeSettings() {
    showSettings = false
    apiKeyField.text = ""
    appKeyField.text = ""
    keyCatcher.forceActiveFocus()
  }

  function openLayoutEditor() {
    if (!root.station) return
    if (!root.opened) root.controller.show()
    closeSettings()
    layoutDrag.reset()
    clearRename()
    layoutMessage = ""
    layoutError = false
    forgottenChannels = ({})
    if (root.savedLayout !== null) {
      draftLayout = root.savedLayout.slice()
      draftIsDefault = false
    } else {
      draftLayout = root.defaultLayoutIds()
      draftIsDefault = true
    }
    draftNames = cloneMap(root.savedSensorNames)
    editingLayout = true
    keyCatcher.forceActiveFocus()
  }

  function cancelLayoutEdit() {
    layoutDrag.reset()
    clearRename()
    editingLayout = false
    layoutMessage = ""
    layoutError = false
    forgottenChannels = ({})
    keyCatcher.forceActiveFocus()
  }

  function resetLayoutToDefault() {
    layoutDrag.reset()
    clearRename()
    draftLayout = root.defaultLayoutIds()
    draftIsDefault = true
    layoutMessage = "Reset to default (click Save to apply)"
    layoutError = false
  }

  function saveLayoutEdit() {
    if (savingLayout) return
    commitOpenRename()
    layoutMessage = "Saving…"
    layoutError = false
    var payload = {
      sensorLayout: root.draftIsDefault ? null : root.draftLayout.slice(),
      sensorNames: root.cleanNamesMap(root.draftNames)
    }
    // Writes ~/.local/state/<plugin>/layout.json (outside ~/.config/omarchy/plugins/)
    // so saving layout never triggers Omarchy's plugin hot-reload watcher.
    layoutSaveHelper.run(["--save-layout"], JSON.stringify(payload))
  }

  // A real JS array copy of value (at most limit items), or null if it isn't
  // a list. Since Qt 6.12, an array inside an object passed through a `var`
  // signal argument (Helper's done) arrives as a list wrapper for which
  // Array.isArray is false, so check for array-like values too.
  function list(value, limit) {
    if (!value || typeof value !== "object" || typeof value.length !== "number") return null
    return Array.prototype.slice.call(value, 0, limit)
  }

  function str(value, limit) {
    return typeof value === "string" ? value.slice(0, limit || 200) : ""
  }

  function cloneMap(obj) {
    var out = {}
    if (!obj || typeof obj !== "object") return out
    var keys = Object.keys(obj)
    for (var i = 0; i < keys.length; i++) out[keys[i]] = obj[keys[i]]
    return out
  }

  function hasNum(v) {
    return v !== null && v !== undefined
  }

  function cleanNamesMap(map) {
    var out = {}
    if (!map || typeof map !== "object") return out
    for (var n = 1; n <= 10; n++) {
      var key = String(n)
      var name = map[key]
      if (typeof name === "string") {
        var clean = name.replace(/\s+/g, " ").trim().slice(0, 40)
        if (clean !== "" && clean !== ("Sensor " + n)) out[key] = clean
      }
    }
    return out
  }

  function applyLayoutConfig(cfg) {
    if (!cfg || typeof cfg !== "object") return
    if (cfg.sensorLayout === null) {
      root.savedLayout = null
    } else if (cfg.sensorLayout !== undefined) {
      var arr = root.list(cfg.sensorLayout, 64)
      if (arr !== null) root.savedLayout = arr
    }
    if (cfg.sensorNames !== undefined && cfg.sensorNames !== null && typeof cfg.sensorNames === "object") {
      root.savedSensorNames = root.cleanNamesMap(cfg.sensorNames)
    }
  }

  function defaultLayoutIds() {
    var ids = root.coreBuiltinIds.slice()
    if (root.station && root.hasNum(root.station.indoorTempF)) {
      ids.push("indoor")
    }
    return ids
  }

  function extraFor(channel) {
    if (!root.station) return null
    var extras = root.list(root.station.extras, 64) || []
    for (var i = 0; i < extras.length; i++) {
      if (extras[i].channel === channel) return extras[i]
    }
    return null
  }

  function fmt(value, digits, suffix) {
    if (value === null || value === undefined) return "—"
    return Number(value).toFixed(digits) + (suffix || "")
  }

  function sensorValue(sensor) {
    if (!sensor) return "—"
    var parts = []
    if (hasNum(sensor.tempF)) parts.push(Math.round(sensor.tempF) + "°")
    if (hasNum(sensor.humidity)) parts.push(Math.round(sensor.humidity) + "%")
    return parts.length > 0 ? parts.join(" · ") : "—"
  }

  function sensorInfo(id) {
    var s = root.station
    if (typeof id === "string" && id.indexOf("extra:") === 0) {
      var ch = parseInt(id.slice(6), 10)
      if (!(ch >= 1 && ch <= 10)) return null
      var extra = root.extraFor(ch)
      var names = root.editingLayout ? root.draftNames : root.savedSensorNames
      var customName = names && names[String(ch)] ? names[String(ch)] : ""
      var label = customName || ("Sensor " + ch)
      var reporting = extra ? !!extra.reporting : false
      return {
        id: id,
        title: label,
        value: root.sensorValue(extra),
        renameable: true,
        channel: ch,
        reporting: reporting,
        available: reporting || customName !== ""
      }
    }

    switch (id) {
      case "feelsLike":
        return { id: id, title: "FEELS", value: s ? fmt(s.feelsLikeF, 0, "°") : "—", renameable: false, channel: 0, reporting: true, available: true }
      case "humidity":
        return { id: id, title: "HUMID", value: s ? fmt(s.humidity, 0, "%") : "—", renameable: false, channel: 0, reporting: true, available: true }
      case "dewPoint":
        return { id: id, title: "DEW PT", value: s ? fmt(s.dewPointF, 0, "°") : "—", renameable: false, channel: 0, reporting: true, available: true }
      case "wind":
        return { id: id, title: "WIND", value: s ? (compass(s.windDir) + " " + fmt(s.windMph, 0, " mph")).trim() : "—", renameable: false, channel: 0, reporting: true, available: true }
      case "gust":
        return { id: id, title: "GUST", value: s ? fmt(s.gustMph, 0, " mph") : "—", renameable: false, channel: 0, reporting: true, available: true }
      case "pressure":
        return { id: id, title: "PRESSURE", value: s ? fmt(s.pressureInHg, 2, " in") : "—", renameable: false, channel: 0, reporting: true, available: true }
      case "rainDaily":
        return { id: id, title: "RAIN TODAY", value: s ? fmt(s.rainDailyIn, 2, " in") : "—", renameable: false, channel: 0, reporting: true, available: true }
      case "uv":
        return { id: id, title: "UV", value: s ? fmt(s.uv, 0) : "—", renameable: false, channel: 0, reporting: true, available: true }
      case "solar":
        return { id: id, title: "SOLAR", value: s ? fmt(s.solarWm2, 0, " W/m²") : "—", renameable: false, channel: 0, reporting: true, available: true }
      case "indoor":
        return {
          id: id, title: "INDOOR",
          value: s ? (hasNum(s.indoorTempF) ? fmt(s.indoorTempF, 0, "°") + (hasNum(s.indoorHumidity) ? " · " + fmt(s.indoorHumidity, 0, "%") : "") : "—") : "—",
          renameable: false, channel: 0, reporting: !!(s && hasNum(s.indoorTempF)), available: !!(s && hasNum(s.indoorTempF))
        }
      case "rainRate":
        return { id: id, title: "RAIN RATE", value: s ? fmt(s.rainRateInHr, 2, " in/hr") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.rainRateInHr)), available: !!(s && hasNum(s.rainRateInHr)) }
      case "rainEvent":
        return { id: id, title: "RAIN EVENT", value: s ? fmt(s.rainEventIn, 2, " in") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.rainEventIn)), available: !!(s && hasNum(s.rainEventIn)) }
      case "rainWeekly":
        return { id: id, title: "RAIN WEEK", value: s ? fmt(s.rainWeeklyIn, 2, " in") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.rainWeeklyIn)), available: !!(s && hasNum(s.rainWeeklyIn)) }
      case "rainMonthly":
        return { id: id, title: "RAIN MONTH", value: s ? fmt(s.rainMonthlyIn, 2, " in") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.rainMonthlyIn)), available: !!(s && hasNum(s.rainMonthlyIn)) }
      case "rainYearly":
        return { id: id, title: "RAIN YEAR", value: s ? fmt(s.rainYearlyIn, 2, " in") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.rainYearlyIn)), available: !!(s && hasNum(s.rainYearlyIn)) }
      case "maxDailyGust":
        return { id: id, title: "MAX GUST", value: s ? fmt(s.maxDailyGustMph, 0, " mph") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.maxDailyGustMph)), available: !!(s && hasNum(s.maxDailyGustMph)) }
      case "windAvg10m":
        return {
          id: id, title: "WIND 10M",
          value: s && hasNum(s.windAvg10mMph) ? ((hasNum(s.windDirAvg10m) ? compass(s.windDirAvg10m) + " " : "") + fmt(s.windAvg10mMph, 0, " mph")).trim() : "—",
          renameable: false, channel: 0, reporting: !!(s && hasNum(s.windAvg10mMph)), available: !!(s && hasNum(s.windAvg10mMph))
        }
      case "baromAbs":
        return { id: id, title: "ABS PRESS", value: s ? fmt(s.baromAbsInHg, 2, " in") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.baromAbsInHg)), available: !!(s && hasNum(s.baromAbsInHg)) }
      case "indoorFeelsLike":
        return { id: id, title: "IN FEELS", value: s ? fmt(s.indoorFeelsLikeF, 0, "°") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.indoorFeelsLikeF)), available: !!(s && hasNum(s.indoorFeelsLikeF)) }
      case "indoorDewPoint":
        return { id: id, title: "IN DEW PT", value: s ? fmt(s.indoorDewPointF, 0, "°") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.indoorDewPointF)), available: !!(s && hasNum(s.indoorDewPointF)) }
      case "pm25":
        return { id: id, title: "PM2.5", value: s ? fmt(s.pm25, 1, " µg/m³") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.pm25)), available: !!(s && hasNum(s.pm25)) }
      case "pm25In":
        return { id: id, title: "IN PM2.5", value: s ? fmt(s.pm25In, 1, " µg/m³") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.pm25In)), available: !!(s && hasNum(s.pm25In)) }
      case "co2":
        return { id: id, title: "CO2", value: s ? fmt(s.co2, 0, " ppm") : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.co2)), available: !!(s && hasNum(s.co2)) }
      case "lightningDay":
        return { id: id, title: "LIGHTNING", value: s ? fmt(s.lightningDay, 0) : "—", renameable: false, channel: 0, reporting: !!(s && hasNum(s.lightningDay)), available: !!(s && hasNum(s.lightningDay)) }
      default:
        return null
    }
  }

  // ---- Draft layout mutation helpers (instant, in-memory, no shell reload).
  function moveDraftSensor(fromIdx, toIdx) {
    var next = root.draftLayout.slice()
    if (fromIdx < 0 || fromIdx >= next.length) return
    var clampedTo = Math.max(0, Math.min(next.length - 1, toIdx))
    if (fromIdx === clampedTo) return
    var moved = next.splice(fromIdx, 1)[0]
    next.splice(clampedTo, 0, moved)
    root.draftLayout = next
    root.draftIsDefault = false
    root.layoutMessage = ""
  }

  function enableDraftSensor(id, toIdx) {
    var next = root.draftLayout.slice()
    if (next.indexOf(id) >= 0) return
    var clampedTo = Math.max(0, Math.min(next.length, toIdx))
    next.splice(clampedTo, 0, id)
    root.draftLayout = next
    root.draftIsDefault = false
    root.layoutMessage = ""
  }

  function disableDraftSensor(id) {
    var next = root.draftLayout.filter(function(item) { return item !== id })
    if (next.length === root.draftLayout.length) return
    root.draftLayout = next
    root.draftIsDefault = false
    root.layoutMessage = ""
  }

  function renameExtraChannel(channel, rawName) {
    var clean = String(rawName || "").replace(/\s+/g, " ").trim().slice(0, 40)
    if (clean === "") return
    var next = cloneMap(root.draftNames)
    if (clean === ("Sensor " + channel)) delete next[String(channel)]
    else next[String(channel)] = clean
    root.draftNames = next
    root.layoutMessage = ""
  }

  function forgetExtraChannel(channel) {
    var eid = "extra:" + channel
    root.draftLayout = root.draftLayout.filter(function(item) { return item !== eid })
    var nextNames = cloneMap(root.draftNames)
    delete nextNames[String(channel)]
    root.draftNames = nextNames
    var nextForgotten = cloneMap(root.forgottenChannels)
    nextForgotten[String(channel)] = true
    root.forgottenChannels = nextForgotten
    root.draftIsDefault = false
    root.layoutMessage = ""
    if (root.renamingChannel === channel) clearRename()
  }

  function beginRename(channel, currentName, anchorX, anchorY) {
    layoutDrag.reset()
    renamingChannel = channel
    renameAnchorX = anchorX
    renameAnchorY = anchorY
    renameInput.text = currentName
    Qt.callLater(function() {
      if (root.renamingChannel !== channel) return
      renameInput.forceActiveFocus()
      renameInput.cursorPosition = renameInput.text.length
    })
  }

  function commitOpenRename() {
    if (root.renamingChannel <= 0) return
    var value = renameInput.text.trim()
    if (value !== "") root.renameExtraChannel(root.renamingChannel, value)
    clearRename()
  }

  function clearRename() {
    renamingChannel = -1
    if (root.editingLayout) keyCatcher.forceActiveFocus()
  }

  function fillSettings(config) {
    savedConfig = config
    macField.text = str(config.deviceMac)
    ipField.text = str(config.stationIp)
    locationField.text = str(config.locationName)
    latField.text = str(config.latitude, 32)
    lonField.text = str(config.longitude, 32)
  }

  function searchLocation() {
    var q = locationField.text.trim().slice(0, 100)
    if (q.length < 2 || searching) return
    locationResults = []
    settingsMessage = "Searching…"
    settingsError = false
    geocodeHelper.run(["--geocode", q], "")
  }

  function pickLocation(place) {
    locationField.text = str(place.name)
    latField.text = String(Number(place.latitude))
    lonField.text = String(Number(place.longitude))
    locationResults = []
    settingsMessage = ""
  }

  function saveSettings() {
    if (saving) return
    settingsMessage = "Saving…"
    settingsError = false
    // Omit sensorLayout and sensorNames so fetch.py preserves the saved layout.
    var payload = {
      apiKey: apiKeyField.text.trim(),
      applicationKey: appKeyField.text.trim(),
      deviceMac: macField.text.trim(),
      stationIp: ipField.text.trim(),
      locationName: locationField.text.trim(),
      latitude: latField.text.trim(),
      longitude: lonField.text.trim()
    }
    // Keys travel over stdin, never argv. Blank key fields keep the saved keys.
    saveHelper.run(["--save-config"], JSON.stringify(payload))
  }

  function compass(deg) {
    if (deg === null || deg === undefined) return ""
    var dirs = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]
    return dirs[Math.round(((deg % 360) + 360) % 360 / 22.5) % 16]
  }

  function observedText() {
    if (!station || !station.observedAt) return ""
    var d = new Date(station.observedAt)
    var mins = Math.round((Date.now() - d.getTime()) / 60000)
    return "Updated " + Qt.formatTime(d, "h:mm AP") + (mins >= 2 ? " (" + mins + " min ago)" : "")
  }

  // Each helper has a deadline and a reply size limit (see Helper.qml);
  // fetch.py also bounds every network, file and clipboard read itself.
  Helper {
    id: fetchHelper
    script: root.fetchScript
    // Three network requests of at most 15 s each, plus slack.
    timeoutMs: 60000
    onDone: function(data, error) {
      root.loading = false
      if (!data) {
        root.stationError = root.forecastError = "Fetch failed (" + error + ")"
        return
      }
      if (root.fetchLayoutRevision === root.layoutRevision && data.layout && typeof data.layout === "object") {
        root.applyLayoutConfig(data.layout)
      }
      var station = data.station && typeof data.station === "object" ? data.station : null
      var forecast = data.forecast && typeof data.forecast === "object" ? data.forecast : null
      if (station && !station.error) {
        root.station = station
        root.stationError = ""
        root.needsSetup = false
      } else {
        root.stationError = station ? root.str(station.error) : "No station data"
        root.needsSetup = !!(station && station.needsSetup)
        if (root.needsSetup) root.station = null
      }
      var periods = forecast && !forecast.error ? root.list(forecast.periods, 16) : null
      if (periods) {
        root.forecast = { place: root.str(forecast.place, 120), periods: periods }
        root.forecastError = ""
      } else {
        root.forecastError = forecast ? root.str(forecast.error) || "No forecast data" : "No forecast data"
      }
    }
  }

  Helper {
    id: configHelper
    script: root.fetchScript
    timeoutMs: 10000
    onDone: function(data, error) {
      if (data && data.config && typeof data.config === "object") root.fillSettings(data.config)
      else {
        root.settingsMessage = "Couldn't read settings (" + error + ")"
        root.settingsError = true
      }
    }
  }

  Helper {
    id: saveHelper
    script: root.fetchScript
    // Reading the MAC from the console takes up to 3 s.
    timeoutMs: 20000
    onDone: function(result, error) {
      if (result && result.ok) {
        root.fillSettings(result.config && typeof result.config === "object" ? result.config : {})
        var message = root.str(result.message) || "Saved"
        root.settingsMessage = message
        root.settingsError = false
        apiKeyField.text = ""
        appKeyField.text = ""
        root.station = null
        root.forecast = null
        root.refresh()
        if (message === "Saved") root.closeSettings()
      } else {
        root.settingsMessage = result ? root.str(result.message) || "Couldn't save settings"
          : "Couldn't save settings (" + error + ")"
        root.settingsError = true
      }
    }
  }

  // Dedicated helper for layout saves: writes ~/.local/state/<plugin>/layout.json
  // and applies the new layout in place with zero shell reload.
  Helper {
    id: layoutSaveHelper
    script: root.fetchScript
    timeoutMs: 10000
    onDone: function(result, error) {
      if (result && result.ok) {
        root.layoutRevision++
        if (result.layout && typeof result.layout === "object") {
          root.applyLayoutConfig(result.layout)
        }
        root.layoutMessage = ""
        root.layoutError = false
        root.editingLayout = false
        root.forgottenChannels = ({})
        keyCatcher.forceActiveFocus()
      } else {
        root.layoutMessage = result ? root.str(result.message) || "Couldn't save layout"
          : "Couldn't save layout (" + error + ")"
        root.layoutError = true
      }
    }
  }

  Helper {
    id: geocodeHelper
    script: root.fetchScript
    timeoutMs: 15000
    onDone: function(result, error) {
      var places = (result && root.list(result.results, 6)) || []
      root.locationResults = places
      if (!result) root.settingsMessage = "Location search failed (" + error + ")"
      else if (result.error) root.settingsMessage = root.str(result.error)
      else root.settingsMessage = places.length === 0 ? "No places found" : ""
      root.settingsError = !result || !!result.error || places.length === 0
    }
  }

  Timer {
    interval: root.refreshMinutes * 60 * 1000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  IpcHandler {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): void { root.refresh() }
    function settings(): void { root.openSettings() }
  }

  // ---- Shared drag coordinator for the left grid and right disabled box.
  QtObject {
    id: layoutDrag
    property string sensorId: ""
    property string title: ""
    property string value: ""
    property bool fromDisabled: false
    property int fromIndex: -1
    property bool active: false
    property real pressMainX: 0
    property real pressMainY: 0
    property real grabOffsetX: 0
    property real grabOffsetY: 0
    property real ghostX: 0
    property real ghostY: 0
    property real ghostWidth: Style.space(104)
    property real ghostHeight: Style.space(52)
    property int targetIndex: -1
    property bool overDisabled: false

    function reset() {
      sensorId = ""
      title = ""
      value = ""
      fromDisabled = false
      fromIndex = -1
      active = false
      targetIndex = -1
      overDisabled = false
    }

    function begin(info, isDisabled, idx, mainPt, localX, localY, w, h) {
      root.clearRename()
      sensorId = info.id
      title = info.title
      value = info.value
      fromDisabled = isDisabled
      fromIndex = idx
      active = false
      pressMainX = mainPt.x
      pressMainY = mainPt.y
      grabOffsetX = localX
      grabOffsetY = localY
      ghostWidth = w
      ghostHeight = h
      ghostX = mainPt.x - grabOffsetX
      ghostY = mainPt.y - grabOffsetY
      targetIndex = -1
      overDisabled = false
    }

    function move(mainPt) {
      if (sensorId === "") return
      if (!active) {
        var dx = mainPt.x - pressMainX
        var dy = mainPt.y - pressMainY
        if (dx * dx + dy * dy < 16) return
        active = true
      }
      ghostX = mainPt.x - grabOffsetX
      ghostY = mainPt.y - grabOffsetY

      // Check Disabled Sensors drop zone on the right.
      var dPt = mainView.mapToItem(disabledBox, mainPt.x, mainPt.y)
      var inDisabled = dPt.x >= 0 && dPt.x <= disabledBox.width
        && dPt.y >= 0 && dPt.y <= disabledBox.height
      overDisabled = inDisabled

      // Check active 3-column sensor grid on the left.
      var gPt = mainView.mapToItem(sensorGridBox, mainPt.x, mainPt.y)
      var inGrid = !inDisabled
        && gPt.x >= -Style.space(8) && gPt.x <= sensorGridBox.width + Style.space(8)
        && gPt.y >= -Style.space(8) && gPt.y <= sensorGridBox.height + Style.space(8)
      if (inGrid && sensorGridBox.cellWidth > 0 && sensorGridBox.cellHeight > 0) {
        var col = Math.max(0, Math.min(sensorGridBox.columns - 1, Math.floor(gPt.x / sensorGridBox.cellWidth)))
        var row = Math.max(0, Math.min(sensorGridBox.displayRows - 1, Math.floor(gPt.y / sensorGridBox.cellHeight)))
        var maxIdx = fromDisabled ? root.draftLayout.length : Math.max(0, root.draftLayout.length - 1)
        targetIndex = Math.max(0, Math.min(maxIdx, row * sensorGridBox.columns + col))
      } else {
        targetIndex = -1
      }
    }

    function finish() {
      if (sensorId === "") return
      var sid = sensorId
      var wasActive = active
      var wasFromDisabled = fromDisabled
      var srcIdx = fromIndex
      var toDisabled = overDisabled
      var toIdx = targetIndex
      reset()
      if (!wasActive) return

      if (wasFromDisabled) {
        if (!toDisabled && toIdx >= 0) root.enableDraftSensor(sid, toIdx)
      } else if (toDisabled) {
        root.disableDraftSensor(sid)
      } else if (toIdx >= 0) {
        root.moveDraftSensor(srcIdx, toIdx)
      }
    }
  }

  // ---- Small reusable pieces.
  component Caption: Text {
    textFormat: Text.PlainText
    color: root.dim
    font.family: root.fontFamily
    font.pixelSize: Style.font.bodySmall
    font.letterSpacing: 1
  }

  // One sensor cell used in both the live 3-column station grid and the right
  // disabled-sensors pool. In normal mode it renders as a plain Stat; in
  // layout edit mode it becomes draggable (and custom channels are renameable).
  component SensorCell: Item {
    id: cell
    property var info: ({ id: "", title: "", value: "—", renameable: false, channel: 0, reporting: true })
    property bool fromDisabled: false
    property int cellIndex: 0
    property bool editMode: false

    readonly property bool isDragged: layoutDrag.active && layoutDrag.sensorId === info.id
    readonly property bool isRenaming: editMode && info.renameable && root.renamingChannel === info.channel
    readonly property real innerPadX: Style.space(6)
    readonly property bool nameTooLong: titleMeasure.implicitWidth > Math.max(0, width - 2 * innerPadX)

    opacity: isDragged ? 0.25 : 1.0

    // Hover fill in edit mode so every draggable cell feels tactile.
    Rectangle {
      anchors.fill: parent
      anchors.margins: 1
      visible: cell.editMode && (dragArea.containsMouse || cell.isRenaming) && !cell.isDragged
      color: Style.hoverFillFor(root.fg, Commons.Color.accent)
      opacity: cell.isRenaming ? 0.85 : 0.45
    }

    // Whole-cell drag handler in edit mode.
    MouseArea {
      id: dragArea
      anchors.fill: parent
      enabled: cell.editMode && root.renamingChannel <= 0
      hoverEnabled: true
      preventStealing: true
      cursorShape: layoutDrag.active && layoutDrag.sensorId === cell.info.id
        ? Qt.ClosedHandCursor : Qt.OpenHandCursor
      onPressed: function(mouse) {
        var pt = mapToItem(mainView, mouse.x, mouse.y)
        layoutDrag.begin(cell.info, cell.fromDisabled, cell.cellIndex, pt, mouse.x, mouse.y, cell.width, cell.height)
      }
      onPositionChanged: function(mouse) {
        if (!pressed) return
        var pt = mapToItem(mainView, mouse.x, mouse.y)
        layoutDrag.move(pt)
      }
      onReleased: layoutDrag.finish()
      onCanceled: layoutDrag.reset()
    }

    Text {
      id: titleMeasure
      visible: false
      textFormat: Text.PlainText
      text: cell.info.title.toUpperCase()
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      font.letterSpacing: 1
    }

    Column {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: cell.innerPadX
      anchors.rightMargin: cell.innerPadX
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(3)

      Item {
        width: parent.width
        height: titleText.implicitHeight

        Text {
          id: titleText
          width: Math.max(0, parent.width - rightBadge.width - (rightBadge.width > 0 ? Style.space(3) : 0))
          textFormat: Text.PlainText
          text: cell.info.title.toUpperCase()
          color: cell.editMode && cell.info.renameable && nameClickArea.containsMouse ? root.fg : root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          font.letterSpacing: 1
          font.underline: cell.editMode && cell.info.renameable && nameClickArea.containsMouse
          elide: Text.ElideRight

          MouseArea {
            id: nameClickArea
            visible: cell.editMode && cell.info.renameable
            x: 0
            y: -Style.space(2)
            width: Math.min(titleText.width, titleText.implicitWidth)
            height: titleText.height + Style.space(4)
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: {
              var pt = cell.mapToItem(mainView, 0, 0)
              root.beginRename(cell.info.channel, cell.info.title, pt.x, pt.y)
            }

            PanelToolTip {
              visible: nameClickArea.containsMouse && !layoutDrag.active
              text: "Click to rename (ch " + cell.info.channel + ")"
            }
          }
        }

        // Subtle channel tag + warning/forget controls in edit mode for custom sensors.
        Row {
          id: rightBadge
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(3)
          visible: cell.editMode && cell.info.renameable

          Text {
            visible: cell.nameTooLong
            text: "\uf071"
            textFormat: Text.PlainText
            color: root.bar && root.bar.urgent ? root.bar.urgent : root.fg
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }

          Text {
            visible: !cell.info.reporting
            text: "✗"
            textFormat: Text.PlainText
            color: forgetMouse.containsMouse ? root.fg : root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            MouseArea {
              id: forgetMouse
              anchors.fill: parent
              anchors.margins: -Style.space(2)
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.forgetExtraChannel(cell.info.channel)

              PanelToolTip {
                visible: forgetMouse.containsMouse && !layoutDrag.active
                text: "Remove offline sensor"
              }
            }
          }

          Text {
            text: "(" + cell.info.channel + ")"
            textFormat: Text.PlainText
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }
        }
      }

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: (cell.editMode && cell.info.renameable && !cell.info.reporting) ? "offline" : cell.info.value
        color: (cell.editMode && cell.info.renameable && !cell.info.reporting) ? root.dim : root.fg
        font.family: root.fontFamily
        font.pixelSize: (cell.editMode && cell.info.renameable && !cell.info.reporting) ? Style.font.bodySmall : Style.font.title
        elide: Text.ElideRight
      }
    }
  }

  // A labelled text input for the settings form.
  component Field: Column {
    property alias label: fieldLabel.text
    property string hint: ""
    property alias field: input
    property alias text: input.text
    property alias placeholderText: input.placeholderText
    property alias password: input.password
    signal accepted()
    spacing: Style.space(4)
    Caption { id: fieldLabel }
    BoundedTextField {
      id: input
      width: parent.width
      helperScript: root.fetchScript
      foreground: root.fg
      font.family: root.fontFamily
      onAccepted: parent.accepted()
    }
    Caption {
      id: fieldHint
      text: input.pasteError !== "" ? input.pasteError : parent.hint
      visible: text !== ""
      width: parent.width
      wrapMode: Text.WordWrap
      font.letterSpacing: 0
      font.italic: true
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.barIdentity
    bar: root.bar
    open: root.opened
    centerOnBar: true
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(760))
    contentHeight: panel.fittedContentHeight(scroll.contentHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      // Settings and inline sensor renaming need every key for typing.
      blocked: root.showSettings || root.renamingChannel > 0
      onReturnRequested: {
        if (!root.editingLayout) root.refresh()
      }
      onCloseRequested: {
        if (root.editingLayout) root.cancelLayoutEdit()
        else root.close()
      }
      onTabRequested: function(direction) {
        if (!root.editingLayout && root.bar && typeof root.bar.switchPanelFrom === "function") {
          root.bar.switchPanelFrom(root.barIdentity, direction)
        }
      }

      Flickable {
        id: scroll
        anchors.fill: parent
        contentWidth: width
        contentHeight: root.showSettings ? settingsForm.implicitHeight
          : Math.max(stationColumn.implicitHeight,
                     root.editingLayout ? disabledColumn.implicitHeight : forecastColumn.implicitHeight)
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentHeight > height && !layoutDrag.active

        // Settings / Close toggle, top-right corner of the panel. Inset by 11px
        // (instead of 16px) so the glyph inside the 23px hover box aligns its
        // visible right edge pixel-for-pixel with the forecast temperatures at
        // scroll.width - 16.
        PanelActionButton {
          id: settingsToggleBtn
          z: 10
          x: scroll.width - width - Style.space(11)
          iconText: (root.showSettings || root.editingLayout) ? "\uf00d" : "\uf013" // nf-fa-close / nf-fa-cog
          tooltipText: root.showSettings ? "Close settings"
            : (root.editingLayout ? "Cancel layout edit" : "Settings")
          foreground: root.dim
          hoverColor: root.fg
          fontFamily: root.fontFamily
          onClicked: {
            if (root.showSettings) root.closeSettings()
            else if (root.editingLayout) root.cancelLayoutEdit()
            else root.openSettings()
          }
        }

        Item {
          id: mainView
          visible: !root.showSettings
          width: scroll.width
          height: scroll.contentHeight

          // ================= Left: weather station =================
          Column {
            id: stationColumn
            x: Style.space(16)
            width: scroll.width * 0.46 - Style.space(16)
            spacing: Style.space(14)

            Row {
              height: settingsToggleBtn.implicitHeight
              spacing: Style.space(6)
              Caption { anchors.verticalCenter: parent.verticalCenter; text: "\uf015"; font.pixelSize: Style.font.body } // nf-fa-home
              Caption { anchors.verticalCenter: parent.verticalCenter; text: (root.station ? root.station.name : "Weather Station").toUpperCase(); font.pixelSize: Style.font.body }
            }

            Row {
              visible: !!root.station
              spacing: Style.space(2)
              Text {
                id: bigTemp
                textFormat: Text.PlainText
                text: root.station ? root.fmt(root.station.tempF, 1) : ""
                color: root.fg
                font.family: root.fontFamily
                font.pixelSize: 56
                font.bold: true
              }
              Text {
                text: "°F"
                color: root.fg
                font.family: root.fontFamily
                font.pixelSize: Style.font.display
                anchors.top: bigTemp.top
                anchors.topMargin: Style.space(10)
              }
            }

            // Unified 3-column sensor grid. In edit mode, dashed grid lines
            // wrap and divide every cell and expand/shrink rows dynamically.
            Item {
              id: sensorGridHolder
              visible: !!root.station && (root.editingLayout || root.displayedSensors.length > 0)
              width: parent.width
              height: sensorGridBox.height

              Item {
                id: sensorGridBox
                // Outset slightly by the cell inner horizontal padding so
                // column 0's text stays flush with the big temperature above.
                x: -Style.space(6)
                width: parent.width + Style.space(12)
                readonly property int columns: 3
                readonly property real cellWidth: width / columns
                readonly property real cellHeight: Style.space(52)
                readonly property int displayRows: {
                  var count = root.displayedSensors.length
                  if (!root.editingLayout) return Math.ceil(count / columns)
                  if (layoutDrag.active && layoutDrag.fromDisabled) {
                    return Math.max(1, Math.ceil((count + 1) / columns))
                  }
                  return Math.max(1, Math.ceil(count / columns))
                }
                height: displayRows * cellHeight

                DashedGrid {
                  visible: root.editingLayout
                  anchors.fill: parent
                  columns: sensorGridBox.columns
                  rows: sensorGridBox.displayRows
                  lineColor: root.dim
                  opacity: 0.7
                  dash: 6
                  gap: 4
                  thickness: 1
                }

                Caption {
                  visible: root.editingLayout && root.displayedSensors.length === 0
                  anchors.centerIn: parent
                  width: parent.width - Style.space(16)
                  horizontalAlignment: Text.AlignHCenter
                  wrapMode: Text.WordWrap
                  font.letterSpacing: 0
                  font.italic: true
                  text: "Drag sensors here to display them."
                }

                Repeater {
                  model: root.displayedSensors
                  SensorCell {
                    required property int index
                    required property var modelData
                    x: (index % sensorGridBox.columns) * sensorGridBox.cellWidth
                    y: Math.floor(index / sensorGridBox.columns) * sensorGridBox.cellHeight
                    width: sensorGridBox.cellWidth
                    height: sensorGridBox.cellHeight
                    info: modelData
                    fromDisabled: false
                    cellIndex: index
                    editMode: root.editingLayout
                  }
                }

                // Active drop-target highlight over the destination cell.
                DashedBox {
                  z: 4
                  visible: root.editingLayout && layoutDrag.active
                    && !layoutDrag.overDisabled && layoutDrag.targetIndex >= 0
                  x: (layoutDrag.targetIndex % sensorGridBox.columns) * sensorGridBox.cellWidth
                  y: Math.floor(layoutDrag.targetIndex / sensorGridBox.columns) * sensorGridBox.cellHeight
                  width: sensorGridBox.cellWidth
                  height: sensorGridBox.cellHeight
                  lineColor: Commons.Color.accent
                  fillColor: Style.hoverFillFor(root.fg, Commons.Color.accent)
                  dash: 6
                  gap: 4
                  thickness: 1.5
                }
              }
            }

            Caption {
              width: parent.width
              wrapMode: Text.WordWrap
              font.italic: true
              text: root.stationError !== "" ? root.stationError
                : (root.station ? root.observedText() : (root.loading ? "Reading station…" : ""))
            }

            Button {
              visible: root.needsSetup
              text: "Set up station"
              iconText: "\uf013" // nf-fa-cog
              bordered: true
              foreground: root.fg
              fontFamily: root.fontFamily
              onClicked: root.openSettings()
            }
          }

          // Divider between the two halves.
          Rectangle {
            x: scroll.width * 0.48
            width: Style.spacing.hairline
            height: scroll.contentHeight
            color: root.fg
            opacity: 0.12
          }

          // ================= Right (normal): forecast =================
          Column {
            id: forecastColumn
            visible: !root.editingLayout
            x: scroll.width * 0.5
            width: scroll.width * 0.5 - Style.space(16)

            // Fill the left column: eight periods as before, and more as the
            // sensor grid makes it taller, stopping cleanly before overhanging
            // the bottom of stationColumn.
            readonly property real rowHeight: Style.space(34)
            readonly property real wrappedRowHeight: Style.space(48)
            readonly property real baseSpacing: Style.space(10)
            readonly property int approxCharsPerLine: Math.max(20,
              Math.floor((width - Style.space(86)) / (Style.font.body * 0.6)))

            function periodHeightFor(period) {
              if (!period || typeof period.short !== "string") return rowHeight
              return period.short.length > approxCharsPerLine ? wrappedRowHeight : rowHeight
            }

            readonly property int rowCount: {
              var total = root.periods.length
              if (total === 0) return 0
              var minRows = Math.min(8, total)
              var budget = stationColumn.implicitHeight - forecastHeader.implicitHeight
              var used = 0
              var count = 0
              for (var i = 0; i < total; i++) {
                var nextUsed = used + baseSpacing + periodHeightFor(root.periods[i])
                if (count >= minRows && nextUsed > budget) break
                used = nextUsed
                count++
              }
              return Math.max(minRows, count)
            }
            // Spread leftover vertical room across the Column's gaps (header
            // plus each period row) using the actual estimated row heights.
            readonly property real forecastSpacing: {
              if (rowCount <= 0) return baseSpacing
              var rowsH = 0
              for (var i = 0; i < rowCount; i++) rowsH += periodHeightFor(root.periods[i])
              var room = stationColumn.implicitHeight - forecastHeader.implicitHeight
              var gap = (room - rowsH) / rowCount
              return Math.max(baseSpacing, Math.min(Style.space(18), gap))
            }
            spacing: forecastSpacing

            Row {
              id: forecastHeader
              width: Math.max(0, (settingsToggleBtn.x - forecastColumn.x) - Style.space(8))
              height: settingsToggleBtn.implicitHeight
              spacing: Style.space(6)
              Caption {
                id: forecastPin
                anchors.verticalCenter: parent.verticalCenter
                text: "\uf041" // nf-fa-map_marker
                font.pixelSize: Style.font.body
              }
              Caption {
                anchors.verticalCenter: parent.verticalCenter
                width: Math.max(0, parent.width - forecastPin.implicitWidth - parent.spacing)
                elide: Text.ElideRight
                text: (root.forecastPlace !== "" ? root.forecastPlace + " forecast" : "Forecast").toUpperCase()
                font.pixelSize: Style.font.body
              }
            }

            Repeater {
              model: root.periods.slice(0, forecastColumn.rowCount)

              Item {
                required property var modelData
                width: forecastColumn.width
                height: Math.max(forecastColumn.rowHeight, periodIcon.implicitHeight, periodText.implicitHeight)

                Text {
                  id: periodIcon
                  width: Style.space(34)
                  textFormat: Text.PlainText
                  text: modelData.icon
                  color: root.fg
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.display
                  anchors.verticalCenter: parent.verticalCenter
                }

                Column {
                  id: periodText
                  anchors.left: periodIcon.right
                  anchors.leftMargin: Style.space(8)
                  anchors.right: tempText.left
                  anchors.rightMargin: Style.space(8)
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(1)

                  // Put precipitation chance on the caption line beside the
                  // period name so it never orphans onto a second line below
                  // the forecast summary.
                  Row {
                    width: parent.width
                    spacing: Style.space(8)
                    Caption {
                      text: modelData.name.toUpperCase()
                      font.pixelSize: Style.font.caption
                    }
                    Caption {
                      visible: modelData.precip > 0
                      text: "\uf043 " + modelData.precip + "%" // nf-fa-tint
                      font.pixelSize: Style.font.caption
                      font.letterSpacing: 0.5
                    }
                  }
                  Text {
                    width: parent.width
                    textFormat: Text.PlainText
                    text: modelData.short
                    wrapMode: Text.WordWrap
                    maximumLineCount: 2
                    elide: Text.ElideRight
                    color: root.fg
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                  }
                }

                Text {
                  id: tempText
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  textFormat: Text.PlainText
                  text: modelData.temp + "°"
                  color: modelData.isDaytime ? root.fg : root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.heading
                  font.bold: modelData.isDaytime
                }
              }
            }

            Caption {
              visible: root.forecastError !== "" || root.periods.length === 0
              width: parent.width
              wrapMode: Text.WordWrap
              font.italic: true
              text: root.forecastError !== "" ? root.forecastError : "Fetching forecast…"
            }
          }

          // ================= Right (edit mode): disabled sensors =================
          Column {
            id: disabledColumn
            visible: root.editingLayout
            x: scroll.width * 0.5
            width: scroll.width * 0.5 - Style.space(16)
            spacing: Style.space(10)

            Row {
              width: parent.width - Style.space(36)
              height: settingsToggleBtn.implicitHeight
              spacing: Style.space(6)
              Caption { anchors.verticalCenter: parent.verticalCenter; text: "\uf040"; font.pixelSize: Style.font.body } // nf-fa-pencil
              Caption {
                anchors.verticalCenter: parent.verticalCenter
                text: "DISABLED SENSORS" + (root.disabledSensors.length > 0 ? " (" + root.disabledSensors.length + ")" : "")
                font.pixelSize: Style.font.body
              }
            }

            Caption {
              width: parent.width
              wrapMode: Text.WordWrap
              font.letterSpacing: 0
              font.italic: true
              text: "Drag sensors onto the grid to show or reorder, or drop here to hide. Click multi-channel sensor names to rename."
            }

            Item {
              id: disabledBox
              width: parent.width
              readonly property int columns: 3
              readonly property real pad: Style.space(6)
              readonly property real cellWidth: Math.max(0, (width - 2 * pad) / columns)
              readonly property real cellHeight: Style.space(52)
              readonly property int rows: Math.max(1, Math.ceil(root.disabledSensors.length / columns))
              height: Math.max(Style.space(180), rows * cellHeight + 2 * pad)

              DashedBox {
                anchors.fill: parent
                lineColor: layoutDrag.overDisabled ? Commons.Color.accent : root.dim
                fillColor: layoutDrag.overDisabled ? Style.hoverFillFor(root.fg, Commons.Color.accent) : "transparent"
                opacity: layoutDrag.overDisabled ? 1.0 : 0.75
                dash: 6
                gap: 4
                thickness: layoutDrag.overDisabled ? 1.5 : 1
              }

              Caption {
                visible: root.disabledSensors.length === 0
                anchors.centerIn: parent
                width: parent.width - Style.space(24)
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.WordWrap
                font.letterSpacing: 0
                font.italic: true
                text: "All available sensors are on your grid.\nDrag a sensor here to hide it."
              }

              Item {
                x: disabledBox.pad
                y: disabledBox.pad
                width: disabledBox.width - 2 * disabledBox.pad
                height: disabledBox.rows * disabledBox.cellHeight

                Repeater {
                  model: root.disabledSensors
                  SensorCell {
                    required property int index
                    required property var modelData
                    x: (index % disabledBox.columns) * disabledBox.cellWidth
                    y: Math.floor(index / disabledBox.columns) * disabledBox.cellHeight
                    width: disabledBox.cellWidth
                    height: disabledBox.cellHeight
                    info: modelData
                    fromDisabled: true
                    cellIndex: index
                    editMode: true
                  }
                }
              }
            }

            Row {
              spacing: Style.space(8)
              Button {
                id: saveLayoutButton
                text: root.savingLayout ? "Saving…" : "Save"
                iconText: "\uf00c" // nf-fa-check
                bordered: true
                focusable: true
                enabled: !root.savingLayout
                foreground: root.fg
                fontFamily: root.fontFamily
                onClicked: root.saveLayoutEdit()
              }
              Button {
                height: saveLayoutButton.height
                text: "Cancel"
                bordered: true
                focusable: true
                enabled: !root.savingLayout
                foreground: root.fg
                fontFamily: root.fontFamily
                onClicked: root.cancelLayoutEdit()
              }
              Button {
                height: saveLayoutButton.height
                text: "Reset"
                bordered: true
                focusable: true
                enabled: !root.savingLayout && !root.draftIsDefault
                foreground: root.fg
                fontFamily: root.fontFamily
                onClicked: root.resetLayoutToDefault()
              }
            }

            Caption {
              visible: root.layoutMessage !== ""
              width: parent.width
              wrapMode: Text.WordWrap
              text: root.layoutMessage
              color: root.layoutError ? (root.bar && root.bar.urgent ? root.bar.urgent : Commons.Color.foreground) : root.dim
              font.letterSpacing: 0
            }
          }

          // Floating drag ghost rendered above both columns so tiles travel
          // cleanly across the center divider without clipping.
          Rectangle {
            id: dragGhost
            z: 50
            visible: root.editingLayout && layoutDrag.active
            x: layoutDrag.ghostX
            y: layoutDrag.ghostY
            width: layoutDrag.ghostWidth
            height: layoutDrag.ghostHeight
            radius: Style.cornerRadius
            color: Commons.Color.popups.background
            border.color: Commons.Color.accent
            border.width: 1

            Rectangle {
              anchors.fill: parent
              radius: parent.radius
              color: Style.hoverFillFor(root.fg, Commons.Color.accent)
              opacity: 0.65
            }

            Column {
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.leftMargin: Style.space(6)
              anchors.rightMargin: Style.space(6)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(3)
              Caption {
                width: parent.width
                text: layoutDrag.title.toUpperCase()
                elide: Text.ElideRight
              }
              Text {
                width: parent.width
                textFormat: Text.PlainText
                text: layoutDrag.value
                color: root.fg
                font.family: root.fontFamily
                font.pixelSize: Style.font.title
                elide: Text.ElideRight
              }
            }
          }

          // Backdrop for inline custom-sensor rename popover.
          MouseArea {
            z: 59
            anchors.fill: parent
            visible: root.editingLayout && root.renamingChannel > 0
            onClicked: root.commitOpenRename()
          }

          // Spacious inline rename popover anchored to the clicked custom tile.
          Rectangle {
            id: renamePopover
            z: 60
            visible: root.editingLayout && root.renamingChannel > 0
            width: Style.space(230)
            height: renameCol.implicitHeight + Style.space(16)
            x: Math.max(Style.space(12), Math.min(mainView.width - width - Style.space(12), root.renameAnchorX))
            y: Math.max(Style.space(8), Math.min(mainView.height - height - Style.space(8), root.renameAnchorY))
            radius: Style.cornerRadius
            color: Commons.Color.popups.background
            border.color: Commons.Color.accent
            border.width: 1

            // Absorb clicks inside the popover so the backdrop doesn't dismiss it.
            MouseArea { anchors.fill: parent }

            Text {
              id: renameMeasure
              visible: false
              textFormat: Text.PlainText
              text: renameInput.text.toUpperCase()
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              font.letterSpacing: 1
            }

            Column {
              id: renameCol
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.margins: Style.space(8)
              spacing: Style.space(6)

              Row {
                width: parent.width
                spacing: Style.space(6)
                Caption {
                  text: "RENAME CHANNEL " + root.renamingChannel
                  font.pixelSize: Style.font.caption
                }
                Caption {
                  visible: renameMeasure.implicitWidth > Math.max(0, sensorGridBox.cellWidth - Style.space(12))
                  text: "\uf071 may elide"
                  color: root.bar && root.bar.urgent ? root.bar.urgent : root.fg
                  font.pixelSize: Style.font.caption
                  font.letterSpacing: 0
                }
              }

              Item {
                width: parent.width
                height: renameInput.implicitHeight

                BoundedTextField {
                  id: renameInput
                  anchors.left: parent.left
                  anchors.right: renameButtons.left
                  anchors.rightMargin: Style.space(8)
                  anchors.verticalCenter: parent.verticalCenter
                  verticalPadding: Style.space(3)
                  horizontalPadding: Style.space(6)
                  maximumLength: 40
                  helperScript: root.fetchScript
                  foreground: root.fg
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  onAccepted: root.commitOpenRename()
                  Keys.onEscapePressed: function(event) {
                    event.accepted = true
                    root.clearRename()
                  }
                  Keys.onTabPressed: function(event) {
                    event.accepted = true
                    root.commitOpenRename()
                  }
                  Keys.onBacktabPressed: function(event) {
                    event.accepted = true
                    root.commitOpenRename()
                  }
                }

                Row {
                  id: renameButtons
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(8)

                  Text {
                    text: "✓"
                    textFormat: Text.PlainText
                    color: commitRenameMouse.containsMouse ? Commons.Color.accent : root.fg
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    MouseArea {
                      id: commitRenameMouse
                      anchors.fill: parent
                      anchors.margins: -Style.space(3)
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: root.commitOpenRename()
                    }
                  }
                  Text {
                    text: "✗"
                    textFormat: Text.PlainText
                    color: cancelRenameMouse.containsMouse ? Commons.Color.accent : root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    MouseArea {
                      id: cancelRenameMouse
                      anchors.fill: parent
                      anchors.margins: -Style.space(3)
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: root.clearRename()
                    }
                  }
                }
              }
            }
          }
        }

        // ================= Settings =================
        FocusScope {
          id: settingsScope
          visible: root.showSettings
          x: Style.space(16)
          width: scroll.width - Style.space(32)
          height: settingsForm.implicitHeight
          Keys.onEscapePressed: function(event) { root.closeSettings(); event.accepted = true }

          Column {
            id: settingsForm
            width: parent.width
            spacing: Style.space(14)

            Row {
              height: settingsToggleBtn.implicitHeight
              spacing: Style.space(6)
              Caption { anchors.verticalCenter: parent.verticalCenter; text: "\uf013"; font.pixelSize: Style.font.body } // nf-fa-cog
              Caption { anchors.verticalCenter: parent.verticalCenter; text: "STATION SETTINGS"; font.pixelSize: Style.font.body }
            }

            Text {
              width: parent.width - Style.space(40)
              wrapMode: Text.WordWrap
              textFormat: Text.StyledText
              color: root.dim
              linkColor: root.fg
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              text: "Create both keys at <a href=\"https://ambientweather.net/account/keys\">ambientweather.net/account/keys</a>. "
                + "They're saved only in this plugin's config.json, readable by you alone."
              onLinkActivated: function(link) { Qt.openUrlExternally(link) }
              HoverHandler { cursorShape: parent.hoveredLink !== "" ? Qt.PointingHandCursor : Qt.ArrowCursor }
            }

            Grid {
              width: parent.width
              columns: 2
              columnSpacing: Style.space(20)
              rowSpacing: Style.space(12)

              Field {
                id: appKeyField
                width: (parent.width - parent.columnSpacing) / 2
                label: "APPLICATION KEY"
                password: true
                placeholderText: root.savedConfig && root.savedConfig.hasApplicationKey ? "Saved; leave blank to keep" : "Required"
                onAccepted: root.saveSettings()
              }
              Field {
                id: apiKeyField
                width: (parent.width - parent.columnSpacing) / 2
                label: "API KEY"
                password: true
                placeholderText: root.savedConfig && root.savedConfig.hasApiKey ? "Saved; leave blank to keep" : "Required"
                onAccepted: root.saveSettings()
              }
              Field {
                id: macField
                width: (parent.width - parent.columnSpacing) / 2
                label: "STATION MAC (OPTIONAL)"
                placeholderText: "AA:BB:CC:DD:EE:FF"
                hint: "Picks a station when your account has more than one."
                onAccepted: root.saveSettings()
              }
              Field {
                id: ipField
                width: (parent.width - parent.columnSpacing) / 2
                label: "STATION IP (OPTIONAL)"
                placeholderText: "192.168.1.50"
                hint: "With the MAC blank, the MAC is read from the console on save."
                onAccepted: root.saveSettings()
              }
            }

            Item {
              width: parent.width
              height: locationField.height

              Field {
                id: locationField
                width: parent.width - searchButton.width - Style.space(10)
                label: "FORECAST LOCATION"
                placeholderText: "Search for a US city, then pick a result"
                onAccepted: root.searchLocation()
              }
              Button {
                id: searchButton
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                anchors.bottomMargin: locationField.hint !== "" ? Style.space(20) : 0
                text: "Search"
                iconText: "\uf002" // nf-fa-search
                bordered: true
                focusable: true
                foreground: root.fg
                fontFamily: root.fontFamily
                onClicked: root.searchLocation()
              }
            }

            Column {
              visible: root.locationResults.length > 0
              width: parent.width
              spacing: Style.space(2)
              Repeater {
                model: root.locationResults
                Button {
                  required property var modelData
                  width: parent.width
                  leftAlign: true
                  focusable: true
                  text: root.str(modelData.name, 160) + "   " + Number(modelData.latitude) + ", " + Number(modelData.longitude)
                  iconText: "\uf041" // nf-fa-map_marker
                  foreground: root.fg
                  fontFamily: root.fontFamily
                  onClicked: root.pickLocation(modelData)
                }
              }

              // Credit for the place search, beside its results.
              Text {
                width: parent.width
                wrapMode: Text.WordWrap
                textFormat: Text.StyledText
                color: root.dim
                linkColor: root.fg
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                text: "Place search by <a href=\"https://open-meteo.com/\">Open-Meteo.com</a> "
                  + "(<a href=\"https://creativecommons.org/licenses/by/4.0/\">CC BY 4.0</a>), "
                  + "with location data from <a href=\"https://www.geonames.org/\">GeoNames</a>."
                onLinkActivated: function(link) { Qt.openUrlExternally(link) }
                HoverHandler { cursorShape: parent.hoveredLink !== "" ? Qt.PointingHandCursor : Qt.ArrowCursor }
              }
            }

            Grid {
              width: parent.width
              columns: 2
              columnSpacing: Style.space(20)
              Field {
                id: latField
                width: (parent.width - parent.columnSpacing) / 2
                label: "LATITUDE"
                placeholderText: "36.0081"
                onAccepted: root.saveSettings()
              }
              Field {
                id: lonField
                width: (parent.width - parent.columnSpacing) / 2
                label: "LONGITUDE"
                placeholderText: "-93.1866"
                onAccepted: root.saveSettings()
              }
            }

            Caption {
              width: parent.width
              wrapMode: Text.WordWrap
              font.letterSpacing: 0
              font.italic: true
              text: "Leave the location blank to use Omarchy's weather location, or else the coordinates saved on your Ambient station. "
                + "The forecast is from the US National Weather Service."
            }

            Column {
              visible: !!root.station
              width: parent.width
              spacing: Style.space(4)

              Caption { text: "DASHBOARD LAYOUT" }

              Button {
                text: "Edit Layout and Sensors"
                iconText: "\uf040" // nf-fa-pencil
                bordered: true
                focusable: true
                foreground: root.fg
                fontFamily: root.fontFamily
                onClicked: root.openLayoutEditor()
              }

              Caption {
                width: parent.width
                wrapMode: Text.WordWrap
                font.letterSpacing: 0
                font.italic: true
                text: "Drag and drop to rearrange or hide readings, and rename multi-channel sensors (add-on probes)."
              }
            }

            Row {
              spacing: Style.space(10)
              Button {
                id: saveButton
                text: root.saving ? "Saving…" : "Save"
                iconText: "\uf00c" // nf-fa-check
                bordered: true
                focusable: true
                enabled: !root.saving
                foreground: root.fg
                fontFamily: root.fontFamily
                onClicked: root.saveSettings()
              }
              Button {
                // Match Save's height: its icon's line height makes it taller
                // than a text-only button, and the two must share a baseline.
                height: saveButton.height
                text: "Cancel"
                bordered: true
                focusable: true
                foreground: root.fg
                fontFamily: root.fontFamily
                onClicked: root.closeSettings()
              }
              Caption {
                anchors.verticalCenter: parent.verticalCenter
                text: root.settingsMessage
                color: root.settingsError ? (root.bar && root.bar.urgent ? root.bar.urgent : Commons.Color.foreground) : root.dim
                font.letterSpacing: 0
              }
            }
          }
        }
      }
    }
  }
}
