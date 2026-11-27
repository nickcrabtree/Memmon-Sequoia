#!/usr/bin/env swift
import AppKit
import Cocoa
import CoreGraphics

typealias AppPID = Int32  // see kCGWindowOwnerPID
typealias WinNum = Int  // see kCGWindowNumber (Int32) and NSWindow.windowNumber (Int)
typealias WinPos = (WinNum, CGRect)  // win-num, bounds
typealias WinConf = [AppPID: [WinPos]]  // app-pid, window-list
// A monitor configuration signature derived from connected display IDs and frames.
typealias DisplaySig = String

typealias SpaceId = WinNum  // see NSWindow.windowNumber (Int)

// MARK: - Named layouts
struct NamedWindow: Codable, Equatable {
  let appIdentifier: String  // bundle identifier, or app name when unavailable
  let title: String
  let order: Int
  var frame: CGRect
}

struct NamedLayout: Codable, Equatable {
  let name: String
  let savedAt: Date
  let signature: DisplaySig
  let windows: [NamedWindow]
}

/// Live indices, in saved-window order; nil means there is no partner.
func matchNamedWindows(_ saved: [NamedWindow], _ live: [NamedWindow]) -> [Int?] {
  var matches = [Int?](repeating: nil, count: saved.count)
  var available = Set(live.indices)
  // Stable tie-break by array index, including for duplicate titles and order values.
  let savedOrder = saved.indices.sorted { (saved[$0].order, $0) < (saved[$1].order, $1) }
  let liveOrder = live.indices.sorted { (live[$0].order, $0) < (live[$1].order, $1) }
  // Reserve ALL exact titles before fallback can consume another saved window's partner.
  for s in savedOrder where !saved[s].title.isEmpty {
    if let l = liveOrder.first(where: {
      available.contains($0) && live[$0].appIdentifier == saved[s].appIdentifier
        && live[$0].title == saved[s].title
    }) {
      matches[s] = l
      available.remove(l)
    }
  }
  for s in savedOrder where matches[s] == nil {
    if let l = liveOrder.first(where: {
      available.contains($0) && live[$0].appIdentifier == saved[s].appIdentifier
    }) {
      matches[s] = l
      available.remove(l)
    }
  }
  return matches
}

func translatedNamedWindows(_ layout: NamedLayout, to signature: DisplaySig) -> [NamedWindow]? {
  guard validNamedSignature(layout.signature), validNamedSignature(signature) else { return nil }
  if layout.signature == signature { return layout.windows }
  guard let mapping = mapDisplays(sigDisplays(layout.signature), sigDisplays(signature)) else {
    return nil
  }
  return layout.windows.map {
    var window = $0
    window.frame = translateFrame(window.frame, mapping)
    return window
  }
}

private func validNamedSignature(_ signature: DisplaySig) -> Bool {
  let displays = sigDisplays(signature)
  return !displays.isEmpty && displays.count == signature.split(separator: "\n").count
    && Set(displays.map { $0.uuid }).count == displays.count
    && displays.allSatisfy {
      !$0.uuid.isEmpty && $0.bounds.origin.x.isFinite && $0.bounds.origin.y.isFinite
        && $0.bounds.width.isFinite && $0.bounds.height.isFinite
        && $0.bounds.width > 0 && $0.bounds.height > 0
    }
}

final class NamedLayoutStore {
  let url: URL
  let log: (String) -> Void
  private var writesBlocked = true  // must load (or preserve a bad file) before the first write

  enum StoreError: Error { case invalidContents, unpreservedFile }

  init(url: URL, log: @escaping (String) -> Void) {
    self.url = url
    self.log = log
  }

  func load() -> [NamedLayout] {
    writesBlocked = true
    do {
      let layouts = try JSONDecoder().decode([NamedLayout].self, from: Data(contentsOf: url))
      try validate(layouts)
      writesBlocked = false
      return layouts
    } catch {
      let error = error as NSError
      if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
        writesBlocked = false
        return []
      }
      log("Named layouts load failed: \(url.path): \(error)")
      let date = DateFormatter()
      date.locale = Locale(identifier: "en_US_POSIX")
      date.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS"
      let backup = url.appendingPathExtension(
        "unreadable-\(date.string(from: Date()))-\(UUID().uuidString)")
      do {
        try FileManager.default.moveItem(at: url, to: backup)
        writesBlocked = false
        log("Named layouts preserved unreadable file at \(backup.path)")
      } catch {
        // Keep the original in place and refuse writes if preserving it failed.
        log("Named layouts writes disabled: cannot preserve \(url.path): \(error)")
      }
      return []
    }
  }

  private func validate(_ layouts: [NamedLayout]) throws {
    guard Set(layouts.map { $0.name }).count == layouts.count,
      layouts.allSatisfy({ layout in
        !layout.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          && layout.savedAt.timeIntervalSince1970.isFinite && validNamedSignature(layout.signature)
          && layout.windows.allSatisfy {
            !$0.appIdentifier.isEmpty && $0.order >= 0
              && $0.frame.origin.x.isFinite && $0.frame.origin.y.isFinite
              && $0.frame.width.isFinite && $0.frame.height.isFinite
              && $0.frame.width > 0 && $0.frame.height > 0
          }
      })
    else { throw StoreError.invalidContents }
  }

  func write(_ layouts: [NamedLayout]) throws {
    guard !writesBlocked else { throw StoreError.unpreservedFile }
    try validate(layouts)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted]
    let data = try encoder.encode(layouts)
    let folder = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let temporary = folder.appendingPathComponent(".named-layouts-\(UUID().uuidString).tmp")
    defer { try? FileManager.default.removeItem(at: temporary) }
    try data.write(to: temporary, options: .withoutOverwriting)
    // POSIX rename atomically replaces an existing file on this same filesystem.
    guard rename(temporary.path, url.path) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
  }
}

// The window number (CGWindowID) behind an AX window element. Private, but long-stable HIServices API.
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>)
  -> AXError

/// Pair saved window frames with the live windows of the same app, by window number.
/// List position is never used: both lists are in z-order, which changes with every click.
/// Returns the frames to apply, plus the saved window numbers that have no live window.
func pairSavedFrames<W>(_ saved: [WinPos], _ live: [(WinNum, W)]) -> (
  matched: [(W, CGRect)], unmatched: [WinNum]
) {
  var matched: [(W, CGRect)] = []
  var unmatched: [WinNum] = []
  for (winNum, rect) in saved {
    if rect.isEmpty { continue }  // filter dummy elements
    if let win = live.first(where: { $0.0 == winNum }) {
      matched.append((win.1, rect))
    } else {
      unmatched.append(winNum)
    }
  }
  return (matched, unmatched)
}

// MARK: - Screen lock
// While the screensaver or lock screen is up, the Accessibility API exposes no windows and frames set
// then do not stick (2026-10-11: a lid reopen restored 2 s after wake, against the lock screen, and the
// deferred save then stored the unrestored positions). Restores and the deferred save wait for the unlock.

enum RestoreGate { case proceed, waitForUnlock }
enum UnlockAction { case restore, save, none }

/// Whether an automatic restore may run now. A manual restore comes from the menu, so the screen is unlocked.
func restoreGate(screenLocked: Bool, manual: Bool) -> RestoreGate {
  return (screenLocked && !manual) ? .waitForUnlock : .proceed
}

/// What to run once the screen unlocks: a restore (which schedules its own save after settle) if one is
/// still owed, else a save that was postponed by the lock, else nothing.
func unlockFollowUp(layoutDirty: Bool, savePending: Bool) -> UnlockAction {
  if layoutDirty { return .restore }
  if savePending { return .save }
  return .none
}

func axErrorName(_ err: AXError) -> String {
  switch err {
  case .success: return "success"
  case .failure: return "failure"
  case .illegalArgument: return "illegalArgument"
  case .invalidUIElement: return "invalidUIElement"
  case .invalidUIElementObserver: return "invalidUIElementObserver"
  case .cannotComplete: return "cannotComplete"
  case .attributeUnsupported: return "attributeUnsupported"
  case .actionUnsupported: return "actionUnsupported"
  case .notificationUnsupported: return "notificationUnsupported"
  case .notImplemented: return "notImplemented"
  case .notificationAlreadyRegistered: return "notificationAlreadyRegistered"
  case .notificationNotRegistered: return "notificationNotRegistered"
  case .apiDisabled: return "apiDisabled"
  case .noValue: return "noValue"
  case .parameterizedAttributeUnsupported: return "parameterizedAttributeUnsupported"
  case .notEnoughPrecision: return "notEnoughPrecision"
  @unknown default: return "AXError(\(err.rawValue))"
  }
}

func fmt(_ r: CGRect) -> String {
  return "(\(Int(r.origin.x)),\(Int(r.origin.y)) \(Int(r.width))x\(Int(r.height)))"
}

// MARK: - Layouts across display configurations
// Window frames are saved in global coordinates, so a layout only fits the display arrangement it was
// saved under. macOS keeps a separate arrangement for every set of connected displays, so the same
// monitor sits at a different origin depending on what else is plugged in.

typealias DisplayFrame = (uuid: String, bounds: CGRect)

/// The displays of a signature (one "UUID:x,y-WxH" line per display).
func sigDisplays(_ sig: DisplaySig) -> [DisplayFrame] {
  var out: [DisplayFrame] = []
  for line in sig.split(separator: "\n") {
    guard let colon = line.firstIndex(of: ":"), let dash = line.lastIndex(of: "-") else { continue }
    let origin = line[line.index(after: colon)..<dash].split(separator: ",").compactMap {
      Double($0)
    }
    let size = line[line.index(after: dash)...].split(separator: "x").compactMap { Double($0) }
    guard origin.count == 2, size.count == 2 else { continue }
    out.append(
      (String(line[..<colon]), CGRect(x: origin[0], y: origin[1], width: size[0], height: size[1])))
  }
  return out
}

/// Windows of a snapshot whose frame touches no display of the signature it was taken under. macOS keeps every
/// window at least partly on a display, so such frames mean the snapshot caught a display change in progress:
/// the window server had already moved some windows to the next arrangement's coordinates (2026-10-11: four
/// Terminal windows, shifted by the left monitor's origin change) before NSScreen reported the new displays.
/// A window that was already off every display in the baseline (the last accepted snapshot of the same signature)
/// is not evidence: some apps park a helper window far off-screen for good, and counting it would reject every
/// snapshot from then on. With no baseline every off-screen window counts.
func windowsOffDisplays(_ snap: WinConf, _ displays: [DisplayFrame], baseline: WinConf? = nil)
  -> [WinNum]
{
  func onDisplay(_ rect: CGRect) -> Bool {
    displays.contains(where: { $0.bounds.intersects(rect) })
  }
  var wasOn: Set<WinNum>? = nil
  if let baseline {
    wasOn = Set(baseline.values.joined().filter { !$0.1.isEmpty && onDisplay($0.1) }.map { $0.0 })
  }
  var off: [WinNum] = []
  for (_, wins) in snap {
    for (winNum, rect) in wins {
      if rect.isEmpty { continue }  // placeholder
      if onDisplay(rect) { continue }
      if let wasOn, !wasOn.contains(winNum) { continue }
      off.append(winNum)
    }
  }
  return off
}

// MARK: - Collapsed captures
// When displays go away, or before macOS has put windows back on displays that have just arrived, every window
// sits on one display. A capture taken then passes windowsOffDisplays (that display belongs to the signature),
// so on its own it would replace a good layout (2026-11-26: a 3 -> 2 flap during reconnect stored the
// all-on-the-laptop snapshot as the 3-display layout).

enum LayoutWrite: Equatable {
  case write
  /// Windows the stored layout has on another display than the one the capture put everything on.
  case refuse(windows: [WinNum])
}

/// Whether a capture taken automatically may replace the stored layout of its signature. Refused when the
/// signature has several displays, every window of the capture is on one of them, and some window open in both
/// was stored on another. Windows stored but no longer open are not evidence (layouts keep closed windows).
/// A manual save is never gated: the user may really want everything on one display.
func layoutWriteGate(capture: WinConf, stored: WinConf?, displays: [DisplayFrame]) -> LayoutWrite {
  guard displays.count > 1, let stored else { return .write }
  // The display holding most of a frame; nil for placeholders and frames off every display.
  func home(_ rect: CGRect) -> Int? {
    if rect.isEmpty { return nil }
    var best: (idx: Int, area: CGFloat)?
    for (idx, d) in displays.enumerated() {
      let i = d.bounds.intersection(rect)
      if i.isNull || i.isEmpty { continue }
      let area = i.width * i.height
      if best == nil || area > best!.area { best = (idx, area) }
    }
    return best?.idx
  }
  let captured = capture.values.joined().compactMap { w in home(w.1).map { (w.0, $0) } }
  let homes = Set(captured.map { $0.1 })
  guard homes.count == 1, let only = homes.first else { return .write }
  var storedHome: [WinNum: Int] = [:]
  for (winNum, rect) in stored.values.joined() {
    if let h = home(rect) { storedHome[winNum] = h }
  }
  let moved = captured.compactMap { w in
    storedHome[w.0].flatMap { $0 != only ? w.0 : nil }
  }
  return moved.isEmpty ? .write : .refuse(windows: moved.sorted())
}

/// Pair every display of a saved configuration with a display of the current one.
/// nil unless each display finds a partner of its own size.
func mapDisplays(_ saved: [DisplayFrame], _ current: [DisplayFrame]) -> [(
  from: DisplayFrame, to: DisplayFrame
)]? {
  guard saved.count == current.count else { return nil }
  var pairs: [(from: DisplayFrame, to: DisplayFrame)] = []
  var free = current
  var unpaired: [DisplayFrame] = []
  // The same physical display, where it is still connected ...
  for s in saved {
    if let i = free.firstIndex(where: { $0.uuid == s.uuid && $0.bounds.size == s.bounds.size }) {
      pairs.append((from: s, to: free.remove(at: i)))
    } else {
      unpaired.append(s)
    }
  }
  // ... otherwise a display of the same size, taking both sides left to right.
  let leftToRight: (DisplayFrame, DisplayFrame) -> Bool = {
    $0.bounds.minX != $1.bounds.minX
      ? $0.bounds.minX < $1.bounds.minX : $0.bounds.minY < $1.bounds.minY
  }
  free.sort(by: leftToRight)
  for s in unpaired.sorted(by: leftToRight) {
    guard let i = free.firstIndex(where: { $0.bounds.size == s.bounds.size }) else { return nil }
    pairs.append((from: s, to: free.remove(at: i)))
  }
  return pairs
}

/// Move a frame saved under one display arrangement to the same place on its display in another.
func translateFrame(_ frame: CGRect, _ displays: [(from: DisplayFrame, to: DisplayFrame)]) -> CGRect
{
  if frame.isEmpty { return frame }  // dummy elements stay dummies
  // The window belongs to the display holding most of it, or failing that the nearest one.
  func overlap(_ d: CGRect) -> CGFloat {
    let i = d.intersection(frame)
    return i.isNull ? 0 : i.width * i.height
  }
  func distance(_ d: CGRect) -> CGFloat {
    let dx = max(d.minX - frame.midX, 0, frame.midX - d.maxX)
    let dy = max(d.minY - frame.midY, 0, frame.midY - d.maxY)
    return dx * dx + dy * dy
  }
  var home = displays.max { overlap($0.from.bounds) < overlap($1.from.bounds) }
  if let h = home, overlap(h.from.bounds) == 0 {
    home = displays.min { distance($0.from.bounds) < distance($1.from.bounds) }
  }
  guard let h = home else { return frame }
  return frame.offsetBy(
    dx: h.to.bounds.minX - h.from.bounds.minX, dy: h.to.bounds.minY - h.from.bounds.minY)
}

/// A layout saved under one signature, expressed in the coordinates of another. nil if the displays do not correspond.
func translateLayout(_ layout: WinConf, from: DisplaySig, to: DisplaySig) -> WinConf? {
  guard let displays = mapDisplays(sigDisplays(from), sigDisplays(to)) else { return nil }
  var out: WinConf = [:]
  for (pid, wins) in layout {
    out[pid] = wins.map { ($0.0, translateFrame($0.1, displays)) }
  }
  return out
}

/// Which saved layout to borrow for a signature that has none of its own: one whose displays correspond
/// to the current ones, preferring the most displays in common, then the most recently saved.
func bestLayoutSource(for sig: DisplaySig, among saved: [(sig: DisplaySig, savedAt: Date)])
  -> DisplaySig?
{
  let target = sigDisplays(sig)
  var best: (sig: DisplaySig, shared: Int, savedAt: Date)?
  for s in saved {
    guard let pairs = mapDisplays(sigDisplays(s.sig), target) else { continue }
    let shared = pairs.filter { $0.from.uuid == $0.to.uuid }.count
    if let b = best, (b.shared, b.savedAt) >= (shared, s.savedAt) { continue }
    best = (s.sig, shared, s.savedAt)
  }
  return best?.sig
}

// MARK: - Self Test (make test)
func runSelfTest() -> Bool {
  var failures = 0
  func check(
    _ name: String, _ got: (matched: [(String, CGRect)], unmatched: [WinNum]),
    _ want: [String: CGRect], _ wantUnmatched: [WinNum]
  ) {
    var gotMap: [String: CGRect] = [:]
    for (w, r) in got.matched { gotMap[w] = r }
    let ok = gotMap == want && got.matched.count == want.count && got.unmatched == wantUnmatched
    if !ok { failures += 1 }
    print(
      "\(ok ? "ok  " : "FAIL") \(name)"
        + (ok ? "" : ": matched=\(got.matched) unmatched=\(got.unmatched)"))
  }
  let small = CGRect(x: -967, y: -2159, width: 727, height: 152)
  let big = CGRect(x: 206, y: 39, width: 1557, height: 1204)
  let mid = CGRect(x: 110, y: 411, width: 1150, height: 832)
  let saved: [WinPos] = [(168, small), (170, big), (174, mid)]

  check(
    "same order", pairSavedFrames(saved, [(168, "a"), (170, "b"), (174, "c")]),
    ["a": small, "b": big, "c": mid], [])
  // A window was clicked since the save, so the live list is in a different z-order.
  check(
    "live windows reordered", pairSavedFrames(saved, [(174, "c"), (168, "a"), (170, "b")]),
    ["a": small, "b": big, "c": mid], [])
  check(
    "new live window is left alone",
    pairSavedFrames(saved, [(900, "new"), (168, "a"), (170, "b"), (174, "c")]),
    ["a": small, "b": big, "c": mid], [])
  check(
    "closed window is reported, others keep their own frame",
    pairSavedFrames(saved, [(174, "c"), (170, "b")]),
    ["b": big, "c": mid], [168])
  check(
    "dummy frames are skipped",
    pairSavedFrames([(168, CGRect.zero), (170, big)], [(170, "b"), (168, "a")]),
    ["b": big], [])
  check(
    "live window listed twice is set once",
    pairSavedFrames(saved, [(168, "a"), (168, "a2"), (170, "b"), (174, "c")]),
    ["a": small, "b": big, "c": mid], [])
  check("no live windows", pairSavedFrames(saved, [(WinNum, String)]()), [:], [168, 170, 174])

  func expect<T: Equatable>(_ name: String, _ got: T, _ want: T) {
    let ok = got == want
    if !ok { failures += 1 }
    print("\(ok ? "ok  " : "FAIL") \(name)" + (ok ? "" : ": got=\(got) want=\(want)"))
  }
  // L = laptop, A and B = two identical 4K monitors. Each set of displays has its own arrangement.
  let l = "37D8832A:0,0-1920x1243"
  let la = l + "\n4989187D:-887,-2160-3840x2160"
  let lb = l + "\n94593581:1920,-2160-3840x2160"
  let lab = l + "\n4989187D:-975,-2160-3840x2160\n94593581:2865,-2160-3840x2160"
  let labOld = l + "\n4989187D:-1277,-2160-3840x2160\n94593581:2563,-2160-3840x2160"
  let labSwapped = l + "\n4989187D:2735,-2160-3840x2160\n94593581:-1105,-2160-3840x2160"
  let laLowRes = l + "\n4989187D:-887,-1080-1920x1080"
  func moved(_ frame: CGRect, _ from: DisplaySig, _ to: DisplaySig) -> CGRect? {
    return translateLayout([1: [(7, frame)]], from: from, to: to)?[1]?.first?.1
  }

  expect(
    "signature parses, including negative origins",
    sigDisplays(la).map { "\($0.uuid) \($0.bounds)" },
    [
      "37D8832A \(CGRect(x: 0, y: 0, width: 1920, height: 1243))",
      "4989187D \(CGRect(x: -887, y: -2160, width: 3840, height: 2160))",
    ])
  expect(
    "signature parses with full display UUIDs",
    sigDisplays(
      "37D8832A-2D66-02CA-B9F7-8F30A301B230:0,0-1920x1243\n4989187D-7DEA-4874-A1A3-DDDC1E3A5AC5:-975,-2160-3840x2160"
    ).map { "\($0.uuid) \($0.bounds)" },
    [
      "37D8832A-2D66-02CA-B9F7-8F30A301B230 \(CGRect(x: 0, y: 0, width: 1920, height: 1243))",
      "4989187D-7DEA-4874-A1A3-DDDC1E3A5AC5 \(CGRect(x: -975, y: -2160, width: 3840, height: 2160))",
    ])
  expect(
    "window on the only external follows it to the other external's position",
    moved(CGRect(x: -800, y: -2000, width: 700, height: 150), la, lb),
    CGRect(x: 2007, y: -2000, width: 700, height: 150))
  expect(
    "window on the laptop screen stays put",
    moved(CGRect(x: 100, y: 100, width: 700, height: 150), la, lb),
    CGRect(x: 100, y: 100, width: 700, height: 150))
  expect(
    "same displays at shifted origins: window on A shifts with A",
    moved(CGRect(x: -1277, y: -2160, width: 1000, height: 800), labOld, lab),
    CGRect(x: -975, y: -2160, width: 1000, height: 800))
  expect(
    "same displays at shifted origins: window on B shifts with B",
    moved(CGRect(x: 3000, y: -1000, width: 1000, height: 800), labOld, lab),
    CGRect(x: 3302, y: -1000, width: 1000, height: 800))
  expect(
    "monitors swapped left/right: window follows its own monitor",
    moved(CGRect(x: -900, y: -2100, width: 1000, height: 800), lab, labSwapped),
    CGRect(x: 2810, y: -2100, width: 1000, height: 800))
  expect(
    "window straddling two displays goes with the one holding most of it",
    moved(CGRect(x: 2565, y: -2000, width: 1000, height: 800), lab, labOld),
    CGRect(x: 2263, y: -2000, width: 1000, height: 800))
  expect(
    "window off every display goes with the nearest one",
    moved(CGRect(x: 7000, y: -2000, width: 500, height: 500), lab, labOld),
    CGRect(x: 6698, y: -2000, width: 500, height: 500))
  expect("dummy frame stays a dummy", moved(CGRect.zero, la, lb), CGRect.zero)
  expect(
    "no translation when a display has no partner of its own size",
    moved(small, laLowRes, la) == nil, true)
  expect("no translation between different numbers of displays", moved(small, lab, la) == nil, true)

  let t0 = Date(timeIntervalSince1970: 0)
  let t1 = Date(timeIntervalSince1970: 100)
  expect(
    "borrow from the other single-external layout",
    bestLayoutSource(for: lb, among: [(lab, t1), (laLowRes, t1), (la, t0)]), la)
  expect(
    "prefer a layout saved with the same monitors over a newer one with others",
    bestLayoutSource(
      for: lab,
      among: [(l + "\nXXXX:-975,-2160-3840x2160\nYYYY:2865,-2160-3840x2160", t1), (labOld, t0)]),
    labOld)
  expect(
    "among equals, borrow the most recently saved",
    bestLayoutSource(for: lab, among: [(labOld, t0), (labSwapped, t1)]), labSwapped)
  expect("nothing to borrow", bestLayoutSource(for: lab, among: [(la, t1), (l, t1)]), nil)

  // Screen lock gate: nothing is restored or saved while the screensaver or lock screen is up.
  expect(
    "locked: restore waits", restoreGate(screenLocked: true, manual: false),
    RestoreGate.waitForUnlock)
  expect(
    "unlocked: restore runs", restoreGate(screenLocked: false, manual: false), RestoreGate.proceed)
  expect(
    "manual restore is never gated", restoreGate(screenLocked: true, manual: true),
    RestoreGate.proceed)
  expect(
    "unlock with a pending restore restores (and saves after settle)",
    unlockFollowUp(layoutDirty: true, savePending: true), UnlockAction.restore)
  expect(
    "unlock with a pending restore but no save still restores",
    unlockFollowUp(layoutDirty: true, savePending: false), UnlockAction.restore)
  expect(
    "unlock with only a pending save saves", unlockFollowUp(layoutDirty: false, savePending: true),
    UnlockAction.save)
  expect(
    "unlock with nothing pending does nothing",
    unlockFollowUp(layoutDirty: false, savePending: false), UnlockAction.none)
  expect("AX error names", axErrorName(.cannotComplete), "cannotComplete")
  expect("AX success name", axErrorName(.success), "success")

  // A snapshot taken while macOS is moving windows for a display change must not become a layout.
  let threeDisplays = sigDisplays(lab)
  let onLeft: WinConf = [1: [(71, CGRect(x: 2948, y: -2078, width: 1941, height: 1969))]]
  let shifted: WinConf = [
    1: [
      (71, CGRect(x: 3923, y: 82, width: 1941, height: 1969)),
      (69, CGRect(x: 5916, y: 307, width: 1701, height: 1561)),
    ],
    2: [(132, CGRect(x: 3482, y: -1460, width: 1250, height: 850))],
  ]
  let hangingOff: WinConf = [1: [(8006, CGRect(x: 1567, y: 201, width: 1765, height: 1920))]]
  expect("snapshot on the displays fits", windowsOffDisplays(onLeft, threeDisplays), [])
  expect(
    "mid-transition frames are off every display",
    windowsOffDisplays(shifted, threeDisplays).sorted(), [69, 71])
  expect(
    "a window hanging off the edge still fits", windowsOffDisplays(hangingOff, threeDisplays), [])
  expect(
    "empty placeholder frames are ignored",
    windowsOffDisplays([1: [(5, CGRect.zero)]], threeDisplays), [])
  let parked: WinConf = [3: [(900, CGRect(x: -20000, y: -20000, width: 300, height: 200))]]
  expect(
    "a window parked off-screen in the baseline too is not transition evidence",
    windowsOffDisplays(parked, threeDisplays, baseline: parked), [])
  expect(
    "only a window that was on a display in the baseline counts; one absent from it does not",
    windowsOffDisplays(shifted, threeDisplays, baseline: onLeft), [71])
  expect(
    "with no baseline every off-screen window counts",
    windowsOffDisplays(parked, threeDisplays, baseline: nil), [900])

  // A capture with every window collapsed onto one display must not replace a layout that used the others.
  // Frames from the 2026-11-26 log: 08:03 restore (good) and 16:56:49 two-display restore (collapsed).
  let lab26 = l + "\n4989187D:-1049,-2160-3840x2160\n94593581:2791,-2160-3840x2160"
  let la26 = l + "\n94593581:-925,-2160-3840x2160"
  let good26: WinConf = [
    1: [
      (127, CGRect(x: 3881, y: -2160, width: 1206, height: 1792)),
      (126, CGRect(x: -135, y: -2160, width: 1220, height: 1796)),
    ],
    2: [(3440, CGRect(x: -407, y: -1511, width: 1840, height: 1202))],
    3: [(19507, CGRect(x: 382, y: 39, width: 1400, height: 1053))],
    4: [(14540, CGRect(x: 4128, y: -2160, width: 1416, height: 2129))],
  ]
  let collapsed26: WinConf = [
    1: [
      (127, CGRect(x: 586, y: 39, width: 1206, height: 1200)),
      (126, CGRect(x: 700, y: 39, width: 1220, height: 1200)),
    ],
    2: [(3440, CGRect(x: 465, y: 291, width: 1330, height: 952))],
    3: [(19507, CGRect(x: 382, y: 39, width: 1400, height: 1053))],
    4: [(14540, CGRect(x: 117, y: 39, width: 1477, height: 1204))],
  ]
  func frames(_ c: WinConf?) -> [String] {
    return (c ?? [:]).flatMap { pid, wins in wins.map { "\(pid) \($0.0) \(fmt($0.1))" } }.sorted()
  }
  let d26 = sigDisplays(lab26)
  expect(
    "collapsed capture passes the mid-transition check (why it was stored)",
    windowsOffDisplays(collapsed26, d26), [])
  expect(
    "collapsed capture may not replace a layout that used the externals",
    layoutWriteGate(capture: collapsed26, stored: good26, displays: d26),
    LayoutWrite.refuse(windows: [126, 127, 3440, 14540]))
  expect(
    "capture on several displays replaces the layout",
    layoutWriteGate(capture: good26, stored: collapsed26, displays: d26), LayoutWrite.write)
  expect(
    "settle save after a good restore writes",
    layoutWriteGate(capture: good26, stored: good26, displays: d26), LayoutWrite.write)
  expect(
    "collapsed capture over a collapsed layout writes (nothing to lose)",
    layoutWriteGate(capture: collapsed26, stored: collapsed26, displays: d26), LayoutWrite.write)
  expect(
    "no stored layout: write",
    layoutWriteGate(capture: collapsed26, stored: nil, displays: d26), LayoutWrite.write)
  expect(
    "empty capture: write", layoutWriteGate(capture: [:], stored: good26, displays: d26),
    LayoutWrite.write)
  expect(
    "single-display signature: write",
    layoutWriteGate(capture: collapsed26, stored: good26, displays: sigDisplays(l)),
    LayoutWrite.write)
  expect(
    "a stored window that is no longer open does not block the write",
    layoutWriteGate(
      capture: [3: [(19507, CGRect(x: 382, y: 39, width: 1400, height: 1053))]],
      stored: [
        3: [(19507, CGRect(x: 382, y: 39, width: 1400, height: 1053))],
        9: [(555, CGRect(x: 3000, y: -2000, width: 800, height: 600))],
      ], displays: d26), LayoutWrite.write)
  expect(
    "collapse onto one external is refused too",
    layoutWriteGate(
      capture: [1: [(127, CGRect(x: 3000, y: -2000, width: 1206, height: 1200))]],
      stored: [1: [(127, CGRect(x: 100, y: 39, width: 1206, height: 1200))]], displays: d26),
    LayoutWrite.refuse(windows: [127]))

  // Replay of the 2026-11-26 16:56 reconnect, using the same calls as the app's preserve on display removal.
  var replay: [DisplaySig: WinConf] = [lab26: good26]
  var lastStable: (sig: DisplaySig, snap: WinConf) = ("", [:])
  func snapshotTick(_ sig: DisplaySig, _ snap: WinConf) {  // the 2 s timer
    let baseline = lastStable.sig == sig ? lastStable.snap : nil
    if windowsOffDisplays(snap, sigDisplays(sig), baseline: baseline).isEmpty {
      lastStable = (sig, snap)
    }
  }
  // applicationDidChangeScreenParameters with newCount < oldCount
  func displaysRemoved(_ oldSig: DisplaySig) {
    guard lastStable.sig == oldSig, !lastStable.snap.isEmpty else { return }
    let gate = layoutWriteGate(
      capture: lastStable.snap, stored: replay[oldSig], displays: sigDisplays(oldSig))
    if gate == .write {
      replay[oldSig] = lastStable.snap
    }
  }
  snapshotTick(la26, collapsed26)  // 16:56:49 two-display restore has put the windows on the laptop
  snapshotTick(lab26, collapsed26)  // 16:56:50.5 third display arrives; windows not yet placed
  displaysRemoved(lab26)  // 16:56:52.196 3 -> 2 flap
  expect(
    "reconnect flap (2026-11-26 16:56): the 3-display layout survives", frames(replay[lab26]),
    frames(good26))
  // 2026-11-25 20:57: same flap with no two-display restore; macOS had left the windows on the laptop.
  let good25: WinConf = [5: [(1650, CGRect(x: 2830, y: -2160, width: 1038, height: 1840))]]
  let collapsed25: WinConf = [5: [(1650, CGRect(x: 138, y: 59, width: 1038, height: 1184))]]
  replay = [lab26: good25]
  lastStable = ("", [:])
  snapshotTick(lab26, collapsed25)
  displaysRemoved(lab26)
  expect(
    "reconnect flap (2026-11-25 20:57): the 3-display layout survives", frames(replay[lab26]),
    frames(good25))

  func named(_ title: String, _ order: Int, app: String = "com.example.editor") -> NamedWindow {
    NamedWindow(appIdentifier: app, title: title, order: order, frame: small)
  }
  expect(
    "named: exact titles win before any order fallback",
    matchNamedWindows(
      [named("changed", 0), named("keep", 1)],
      [named("keep", 0), named("other", 1), named("extra", 2)]), [1, 0])
  expect(
    "named: fallback pairs remaining windows in app order",
    matchNamedWindows(
      [named("old second", 1), named("old first", 0)],
      [named("new second", 1), named("new first", 0)]), [0, 1])
  expect(
    "named: duplicate titles use order and never reuse a live window",
    matchNamedWindows(
      [named("same", 1), named("same", 0), named("same", 2)],
      [named("same", 1), named("same", 0)]), [0, 1, nil])
  expect(
    "named: fewer live windows skips unmatched saved windows",
    matchNamedWindows(
      [named("one", 0), named("two", 1), named("three", 2)],
      [named("three", 0)]), [nil, nil, 0])
  expect(
    "named: app not running cannot match another app's title",
    matchNamedWindows([named("one", 0)], [named("one", 0, app: "other.app")]), [nil])
  expect(
    "named: app name fallback and empty titles match by order",
    matchNamedWindows(
      [named("", 0, app: "Editor")],
      [named("new", 0, app: "Editor")]), [0])
  let namedLayout = NamedLayout(
    name: "Desk", savedAt: Date(timeIntervalSince1970: 1),
    signature: lab, windows: [named("one", 0)])
  expect(
    "named: same arrangement keeps frames",
    translatedNamedWindows(namedLayout, to: lab)?.first?.frame, small)
  expect(
    "named: another arrangement uses borrowed-layout translation",
    translatedNamedWindows(namedLayout, to: labOld)?.first?.frame, moved(small, lab, labOld))
  expect(
    "named: incompatible arrangement restores nothing",
    translatedNamedWindows(namedLayout, to: la), nil)
  expect(
    "named: malformed signature restores nothing",
    translatedNamedWindows(namedLayout, to: "bad signature"), nil)

  // Isolated persistence fixtures: never read or write the user's Application Support file.
  let fixture = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(
    "memmon-named-tests-\(UUID().uuidString)", isDirectory: true)
  do {
    try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: fixture) }
    let file = fixture.appendingPathComponent("Memmon/named_layouts.json")
    var messages: [String] = []
    let store = NamedLayoutStore(url: file, log: { messages.append($0) })
    expect("named store: missing file loads empty", store.load(), [])
    try store.write([namedLayout])
    expect(
      "named store: JSON survives restart",
      NamedLayoutStore(url: file, log: { messages.append($0) }).load(), [namedLayout])
    let second = NamedLayout(
      name: "Travel", savedAt: Date(timeIntervalSince1970: 2),
      signature: l, windows: [named("two", 0, app: "Editor")])
    try store.write([namedLayout, second])
    expect("named store: multiple saves survive replacement", store.load(), [namedLayout, second])
    try store.write([second])
    expect("named store: deletion survives restart", store.load(), [second])
    try store.write([])
    expect("named store: deleting last save persists empty list", store.load(), [])
    let broken = Data("invalid JSON".utf8)
    try broken.write(to: file)
    expect("named store: corrupt file loads empty", store.load(), [])
    let backups = try FileManager.default.contentsOfDirectory(
      at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
    let backup = backups.first { $0.lastPathComponent.hasPrefix("named_layouts.json.unreadable-") }
    expect(
      "named store: corrupt bytes preserved in dated backup",
      backup.flatMap { try? Data(contentsOf: $0) }, broken)
    expect(
      "named store: corrupt file logged", messages.contains { $0.contains("load failed") }, true)
    try store.write([namedLayout])
    expect("named store: usable after corrupt file preserved", store.load(), [namedLayout])
    // A directory at the file path is unreadable as JSON and must be preserved too.
    let unreadable = fixture.appendingPathComponent("unreadable.json")
    try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
    let blocked = NamedLayoutStore(url: unreadable, log: { messages.append($0) })
    expect("named store: unreadable file handled", blocked.load(), [])
    let preserved = try FileManager.default.contentsOfDirectory(
      at: fixture, includingPropertiesForKeys: nil)
    expect(
      "named store: unreadable path preserved",
      preserved.contains { $0.lastPathComponent.hasPrefix("unreadable.json.unreadable-") }, true)
  } catch {
    failures += 1
    print("FAIL named store: \(error)")
  }

  print(failures == 0 ? "self-test passed" : "self-test FAILED (\(failures))")
  return failures == 0
}

@available(macOS 10.12, *)
class AppDelegate: NSObject, NSApplicationDelegate {
  private var statusItem: NSStatusItem!
  private var namedLayouts: [NamedLayout] = []
  private let restoreNamedMenu = NSMenu(title: "Restore Named Layout")
  private let deleteNamedMenu = NSMenu(title: "Delete Named Layout")
  private lazy var namedStore = NamedLayoutStore(
    url: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Application Support/Memmon/named_layouts.json"),
    log: { [weak self] in self?.log($0) })
  private var numScreens: Int = NSScreen.screens.count
  private var currentSig: DisplaySig = ""
  private var state: [DisplaySig: WinConf] = [:]  // [display-signature: [pid: [windows]]]
  // When each layout was last saved from real window positions.
  private var stateSavedAt: [DisplaySig: Date] = [:]
  private var spacesAll: [SpaceId] = []  // keep forever (and keep order)
  private var spacesVisited: Set<WinNum> = []  // fill-up on space-switch
  private var spacesNeedRestore: Set<SpaceId> = []  // dropped after restore

  // Dirty flag: only restore if display configuration actually changed
  private var layoutDirty: Bool = false

  // Screen lock (see restoreGate). screenLocked mirrors the com.apple.screenIsLocked/Unlocked notifications;
  // deferredSavePending records a settle save that the lock postponed.
  private var screenLocked: Bool = false
  private var deferredSavePending: Bool = false

  // Debounced restore
  private var restoreDebounce: DispatchWorkItem?
  private let restoreDelay: TimeInterval = 1.6
  // Screen-change sequencing and settle handling
  private var screenChangeSeq: Int = 0
  private var lastScreenChangeAt: Date = Date.distantPast
  private let settleRestoreDelays: [TimeInterval] = [1.6, 8.0, 20.0, 40.0, 70.0]
  private let settleDeferredSaveDelay: TimeInterval = 75.0

  // Display settle / wallpaper readiness probing (for diagnosing how long externals take to fully come back)
  private var externalsDetectedAt: Date? = nil
  private var wallpaperProbeSeq: Int = 0
  private var lastWallpaperWindowCount: Int = -1
  private let wallpaperProbeInterval: TimeInterval = 2.0
  private let wallpaperProbeTimeout: TimeInterval = 120.0
  // Last stable snapshot (captured periodically) to prevent overwriting good layouts on unplug.
  private var lastStableSig: DisplaySig = ""
  private var lastStableState: WinConf = [:]
  private var snapshotRejects: Int = 0  // consecutive snapshots rejected as mid-transition
  private var lastStableAt: Date = Date.distantPast
  private var snapshotTimer: Timer?

  // Diagnostics
  // Always-on file logging (so logs exist even when launched as a Login Item / from Finder)
  private var logFileURL: URL?
  private var logFH: FileHandle?
  private let logQueue = DispatchQueue(label: "de.relikd.Memmon.log", qos: .utility)
  private let maxLogBytes: Int64 = 5 * 1024 * 1024  // 5 MiB

  private let logDF: DateFormatter = {
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return df
  }()
  private func log(_ msg: String) {
    let ts = logDF.string(from: Date())
    let line = "[Memmon] \(ts) \(msg)"
    // Keep stdout for interactive debugging
    print(line)
    // And always append to our known log file
    appendLogLine(line)
  }

  /// Initialize logging to a stable per-user location.
  /// Location: ~/Library/Logs/Memmon/memmon.log
  private func setupLogging() {
    let fm = FileManager.default
    guard let lib = fm.urls(for: .libraryDirectory, in: .userDomainMask).first else {
      // If we cannot resolve the Library directory, we still have stdout logging.
      return
    }
    let dir = lib.appendingPathComponent("Logs", isDirectory: true)
      .appendingPathComponent("Memmon", isDirectory: true)
    let file = dir.appendingPathComponent("memmon.log", isDirectory: false)
    do {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      if !fm.fileExists(atPath: file.path) {
        fm.createFile(atPath: file.path, contents: nil)
      }
      self.logFileURL = file
      self.logFH = try FileHandle(forWritingTo: file)
      // Use legacy API so we compile with -target macos10.10
      self.logFH?.seekToEndOfFile()
      // Write a startup marker without calling log() (avoid recursion while setting up)
      let ts = logDF.string(from: Date())
      let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
      let b = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
      let pid = getpid()
      let ax = AXIsProcessTrusted()
      let sig = self.displaySignature()
      self.appendLogLine(
        "[Memmon] \(ts) Logging started at \(file.path) v=\(v)\(b.isEmpty ? "" : "(\(b))") pid=\(pid) axTrusted=\(ax) screens=\(NSScreen.screens.count) separateSpaces=\(self.separateSpaces) sig=\(sig)"
      )
    } catch {
      // Fall back silently to stdout.
      self.logFileURL = nil
      self.logFH = nil
    }
  }

  private func rotateIfNeeded() {
    guard let url = self.logFileURL else { return }
    let fm = FileManager.default
    guard let attrs = try? fm.attributesOfItem(atPath: url.path),
      let size = attrs[.size] as? NSNumber
    else { return }
    let bytes = size.int64Value
    guard bytes > self.maxLogBytes else { return }
    // Close existing handle before rotating
    if let fh = self.logFH {
      fh.closeFile()
    }
    self.logFH = nil
    let rotated = url.deletingLastPathComponent().appendingPathComponent("memmon.log.1")
    _ = try? fm.removeItem(at: rotated)
    _ = try? fm.moveItem(at: url, to: rotated)
    fm.createFile(atPath: url.path, contents: nil)
    self.logFH = try? FileHandle(forWritingTo: url)
    // Use legacy API so we compile with -target macos10.10
    self.logFH?.seekToEndOfFile()
  }

  private func appendLogLine(_ line: String) {
    guard let data = (line + "\n").data(using: .utf8) else { return }
    logQueue.async { [weak self] in
      guard let self else { return }
      self.rotateIfNeeded()
      guard let fh = self.logFH else { return }
      fh.write(data)
    }
  }

  private var separateSpaces: Bool { NSScreen.screensHaveSeparateSpaces }

  func applicationDidFinishLaunching(_ aNotification: Notification) {
    // Ensure file logging exists even when launched from Finder / at login.
    self.setupLogging()
    self.namedLayouts = self.namedStore.load()
    self.currentSig = self.displaySignature()
    self.lastStableSig = self.currentSig
    log(
      "Launch. screens=\(NSScreen.screens.count) sig=\(self.currentSig) separateSpaces=\(self.separateSpaces)"
    )

    // show Accessibility Permissions popup
    AXIsProcessTrustedWithOptions(
      [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)

    // Track sleep / wake
    let wsnc = NSWorkspace.shared.notificationCenter
    wsnc.addObserver(
      self, selector: #selector(self.willSleep(_:)), name: NSWorkspace.willSleepNotification,
      object: nil)
    wsnc.addObserver(
      self, selector: #selector(self.didWake(_:)), name: NSWorkspace.didWakeNotification,
      object: nil)
    wsnc.addObserver(
      self, selector: #selector(self.screensDidWake(_:)),
      name: NSWorkspace.screensDidWakeNotification, object: nil)

    // Track screen lock / unlock. deliverImmediately: a background-only app is never active, and the default
    // suspension behaviour can hold distributed notifications back from an inactive app.
    let dnc = DistributedNotificationCenter.default()
    dnc.addObserver(
      self, selector: #selector(self.screenDidLock(_:)),
      name: Notification.Name("com.apple.screenIsLocked"), object: nil,
      suspensionBehavior: .deliverImmediately)
    dnc.addObserver(
      self, selector: #selector(self.screenDidUnlock(_:)),
      name: Notification.Name("com.apple.screenIsUnlocked"), object: nil,
      suspensionBehavior: .deliverImmediately)
    self.screenLocked = self.sessionScreenLocked()
    log("Screen lock state at launch: locked=\(self.screenLocked)")

    _ = self.currentSpace()  // create space-id win for current space
    self.spacesVisited = Set(self.getWinIds())

    // Periodically capture a stable snapshot (helps preserve layout when displays are unplugged).
    self.snapshotTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) {
      [weak self] _ in
      guard let self else { return }
      let sig = self.displaySignature()
      let snap = self.getState()
      guard !snap.isEmpty else { return }
      let baseline = self.lastStableSig == sig ? self.lastStableState : nil
      let off = windowsOffDisplays(snap, sigDisplays(sig), baseline: baseline)
      if off.isEmpty {
        self.lastStableSig = sig
        self.lastStableState = snap
        self.lastStableAt = Date()
        self.snapshotRejects = 0
      } else {
        // Display change in progress: keep the previous good snapshot. Log the first rejection of a run only.
        self.snapshotRejects += 1
        if self.snapshotRejects == 1 || self.snapshotRejects % 10 == 0 {
          self.log(
            "Snapshot rejected (\(self.snapshotRejects) in a row): windows off every display of the current signature winNums=\(off) (keeping snapshot from \(self.logDF.string(from: self.lastStableAt)))"
          )
        }
      }
    }
    if let t = self.snapshotTimer {
      RunLoop.main.add(t, forMode: .common)
    }

    // create status menu icon
    UserDefaults.standard.register(defaults: ["icon": 2])
    let icon = UserDefaults.standard.integer(forKey: "icon")
    if icon == 0 { return }
    self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = self.statusItem.button {
      switch icon {
      case 1: button.image = NSImage.statusIconDots
      case 2: button.image = NSImage.statusIconMonitor
      default: button.image = NSImage.statusIconMonitor
      }
    }
    let menu = NSMenu(title: "")
    let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
    let b = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
    let title = "Memmon v\(v)" + (b == "?" || b.isEmpty ? "" : " (\(b))")
    menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
    let saveItem = menu.addItem(
      withTitle: "Save Current Layout", action: #selector(self.menuSaveLayout), keyEquivalent: "s")
    saveItem.target = self
    let restoreItem = menu.addItem(
      withTitle: "Restore Saved Layout", action: #selector(self.menuRestoreLayout),
      keyEquivalent: "r")
    restoreItem.target = self
    let saveAsItem = menu.addItem(
      withTitle: "Save Layout As...", action: #selector(self.menuSaveLayoutAs), keyEquivalent: "")
    saveAsItem.target = self
    let restoreNamedItem = menu.addItem(
      withTitle: "Restore Named Layout", action: nil, keyEquivalent: "")
    restoreNamedItem.submenu = self.restoreNamedMenu
    let deleteNamedItem = menu.addItem(
      withTitle: "Delete Named Layout", action: nil, keyEquivalent: "")
    deleteNamedItem.submenu = self.deleteNamedMenu
    self.refreshNamedMenus()
    menu.addItem(NSMenuItem.separator())
    let hideItem = menu.addItem(
      withTitle: "Hide Status Icon", action: #selector(self.enableInvisbleMode), keyEquivalent: "")
    hideItem.target = self
    menu.addItem(withTitle: "Quit", action: #selector(NSApp.terminate), keyEquivalent: "q")
    self.statusItem.menu = menu
  }

  @objc func enableInvisbleMode() {
    self.statusItem = nil
  }

  // MARK: - Menu Actions
  private func refreshNamedMenus() {
    self.restoreNamedMenu.removeAllItems()
    self.deleteNamedMenu.removeAllItems()
    let newest = self.namedLayouts.sorted {
      $0.savedAt == $1.savedAt ? $0.name < $1.name : $0.savedAt > $1.savedAt
    }
    for layout in newest {
      let restore = self.restoreNamedMenu.addItem(
        withTitle: layout.name, action: #selector(self.menuRestoreNamedLayout(_:)),
        keyEquivalent: "")
      restore.target = self
      restore.representedObject = layout.name
      let delete = self.deleteNamedMenu.addItem(
        withTitle: layout.name, action: #selector(self.menuDeleteNamedLayout(_:)), keyEquivalent: ""
      )
      delete.target = self
      delete.representedObject = layout.name
    }
    if newest.isEmpty {
      self.restoreNamedMenu.addItem(withTitle: "No Named Layouts", action: nil, keyEquivalent: "")
      self.deleteNamedMenu.addItem(withTitle: "No Named Layouts", action: nil, keyEquivalent: "")
    }
  }

  /// Capture the same normal windows and per-app activity order used by automatic saves.
  /// PIDs and window numbers are transient restore targets only; neither is persisted.
  private func namedWindowSnapshot(requireAccessible: Bool = false) -> [(
    window: NamedWindow, pid: AppPID, number: WinNum
  )] {
    let snapshot = self.getState()
    let info = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
    var titles: [WinNum: String] = [:]
    for entry in info {
      if let number = entry[kCGWindowNumber as String] as? WinNum,
        let title = entry[kCGWindowName as String] as? String, !title.isEmpty
      {
        titles[number] = title
      }
    }
    var result: [(window: NamedWindow, pid: AppPID, number: WinNum)] = []
    var appOrders: [String: Int] = [:]
    for pid in snapshot.keys.sorted() {
      guard let app = NSRunningApplication(processIdentifier: pid),
        let identifier = app.bundleIdentifier ?? app.localizedName, !identifier.isEmpty
      else {
        log("Named capture skipped pid=\(pid): no bundle identifier or app name")
        continue
      }
      let accessible = self.axWinList(pid)
      for (number, frame) in snapshot[pid] ?? [] where !frame.isEmpty {
        let element = accessible.first { $0.0 == number }?.1
        if requireAccessible && element == nil { continue }
        var title = titles[number] ?? ""
        if title.isEmpty, let element {
          var value: CFTypeRef?
          if AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value)
            == .success
          {
            title = value as? String ?? ""
          }
        }
        let order = appOrders[identifier, default: 0]
        appOrders[identifier] = order + 1
        result.append(
          (
            NamedWindow(appIdentifier: identifier, title: title, order: order, frame: frame),
            pid, number
          ))
      }
    }
    return result
  }

  private func writeNamedLayouts(_ layouts: [NamedLayout]) -> Bool {
    do {
      try self.namedStore.write(layouts)
      self.namedLayouts = layouts
      self.refreshNamedMenus()
      return true
    } catch {
      log("Named layouts write failed: \(error)")
      let alert = NSAlert()
      alert.messageText = "Could not update named layouts"
      alert.informativeText =
        "Your named layouts have not been changed. \(error.localizedDescription)"
      alert.runModal()
      return false
    }
  }

  @objc private func menuSaveLayoutAs() {
    // Capture before the naming dialog changes focus and therefore activity order.
    let signature = self.displaySignature()
    let windows = self.namedWindowSnapshot().map { $0.window }
    let alert = NSAlert()
    alert.messageText = "Save Layout As..."
    alert.informativeText = "Enter a name for this window layout."
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    alert.accessoryView = field
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else {
      let warning = NSAlert()
      warning.messageText = "A layout name is required"
      warning.runModal()
      return
    }
    if self.namedLayouts.contains(where: { $0.name == name }) {
      let replace = NSAlert()
      replace.messageText = "Replace “\(name)”?"
      replace.informativeText = "The existing named layout will be replaced with these windows."
      replace.addButton(withTitle: "Replace")
      replace.addButton(withTitle: "Cancel")
      guard replace.runModal() == .alertFirstButtonReturn else { return }
    }
    let layout = NamedLayout(name: name, savedAt: Date(), signature: signature, windows: windows)
    let updated = self.namedLayouts.filter { $0.name != name } + [layout]
    if self.writeNamedLayouts(updated) {
      log("Named save: name=\(name) windows=\(windows.count) sig=\(signature)")
    }
  }

  @objc private func menuRestoreNamedLayout(_ sender: NSMenuItem) {
    guard let name = sender.representedObject as? String,
      let layout = self.namedLayouts.first(where: { $0.name == name })
    else { return }
    let signature = self.displaySignature()
    guard let windows = translatedNamedWindows(layout, to: signature) else {
      log(
        "Named restore: name=\(name) matched=0 skipped=\(layout.windows.count): displays cannot map one-to-one by size; savedSig=\(layout.signature) currentSig=\(signature)"
      )
      return
    }
    guard AXIsProcessTrusted(), !self.screenLocked else {
      log(
        "Named restore: name=\(name) matched=0 skipped=\(windows.count): Accessibility unavailable or screen locked"
      )
      return
    }
    let live = self.namedWindowSnapshot(requireAccessible: true)
    let matches = matchNamedWindows(windows, live.map { $0.window })
    var targets: WinConf = [:]
    var skipped = 0
    for (index, match) in matches.enumerated() {
      guard let match else {
        skipped += 1
        log(
          "Named restore skipped: name=\(name) app=\(windows[index].appIdentifier) title=\(windows[index].title) order=\(windows[index].order): no live window"
        )
        continue
      }
      let target = live[match]
      targets[target.pid, default: []].append((target.number, windows[index].frame))
    }
    var total = AXSetResult()
    for (pid, frames) in targets { total.add(self.setWindowSizes(pid, frames)) }
    log(
      "Named restore: name=\(name) matched=\(windows.count - skipped - total.skipped) skipped=\(skipped + total.skipped) moved=\(total.moved) differs=\(total.differs) failed=\(total.failed)"
    )
  }

  @objc private func menuDeleteNamedLayout(_ sender: NSMenuItem) {
    guard let name = sender.representedObject as? String,
      self.namedLayouts.contains(where: { $0.name == name })
    else { return }
    if self.writeNamedLayouts(self.namedLayouts.filter { $0.name != name }) {
      log("Named delete: name=\(name)")
    }
  }

  @objc private func menuSaveLayout() {
    let sig = self.displaySignature()
    let snap = self.getState()
    self.state[sig] = snap
    self.stateSavedAt[sig] = Date()
    self.currentSig = sig
    self.numScreens = NSScreen.screens.count
    log("Manual save: screens=\(self.numScreens) sig=\(sig) apps=\(snap.count)")
  }

  @objc private func menuRestoreLayout() {
    let sig = self.displaySignature()
    self.currentSig = sig
    self.numScreens = NSScreen.screens.count
    log(
      "Manual restore requested: screens=\(self.numScreens) sig=\(sig) hasLayout=\(self.state[sig] != nil)"
    )
    self.restoreLayoutNow(reason: "manual")
    // Second pass to beat late WindowServer rearrangements.
    DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
      self?.restoreLayoutNow(reason: "manual-second-pass")
    }
  }

  // MARK: - Screen / Sleep Lifecycle
  func applicationDidChangeScreenParameters(_ notification: Notification) {
    let oldCount = self.numScreens
    let oldSig = self.currentSig
    let newCount = NSScreen.screens.count
    let newSig = self.displaySignature()
    // Diagnostics: if displays were added, record when externals were detected and probe for wallpaper readiness
    if newCount > oldCount {
      self.externalsDetectedAt = Date()
      log("Externals detected: oldCount=\(oldCount) newCount=\(newCount)")
      self.startWallpaperProbe(reason: "screen-added")
    }

    log(
      "Screen parameters changed: oldCount=\(oldCount) newCount=\(newCount) oldSig=\(oldSig) newSig=\(newSig)"
    )

    // If the computed signature does not reflect the observed screen count, emit diagnostic details.
    let sigDisplayCount = newSig.split(separator: "\n".first!).count
    if sigDisplayCount != newCount {
      log(
        "Warning: signature display count mismatch: screens=\(newCount) sigDisplays=\(sigDisplayCount) \(self.displayDebugSummary())"
      )
    }

    // If displays were removed, macOS may already have collapsed windows; keep last stable snapshot for oldSig.
    if newCount < oldCount {
      if self.lastStableSig == oldSig && !self.lastStableState.isEmpty,
        case .refuse(let moved) = layoutWriteGate(
          capture: self.lastStableState, stored: self.state[oldSig], displays: sigDisplays(oldSig))
      {
        log(
          "Preserve refused for removed config sig=\(oldSig): last snapshot (\(self.logDF.string(from: self.lastStableAt))) has every window on one display; keeping stored layout, which has winNums=\(moved) on other displays"
        )
      } else if self.lastStableSig == oldSig && !self.lastStableState.isEmpty {
        self.state[oldSig] = self.lastStableState
        self.stateSavedAt[oldSig] = Date()
        log(
          "Preserved last stable snapshot for removed config sig=\(oldSig) apps=\(self.lastStableState.count)"
        )
      } else {
        log(
          "Warning: no last stable snapshot available for oldSig=\(oldSig); not overwriting saved layout"
        )
      }
    } else {
      // During attach/rearrange (especially after wake), WindowServer may shuffle windows and screen UUIDs.
      // Avoid overwriting a good multi-monitor layout with a transient 'all windows on laptop' state.
      log(
        "Skipping immediate auto save during display transition (will do deferred save after settle)"
      )
    }

    self.numScreens = newCount
    self.currentSig = newSig
    self.spacesVisited.removeAll(keepingCapacity: true)
    // Mark layout as dirty since display configuration changed
    self.layoutDirty = true
    self.scheduleRestoreDebounced(reason: "screen-change")
  }

  @objc private func willSleep(_ note: Notification) {
    log("Will sleep: saving current layout")
    self.saveState(for: self.currentSig)
  }

  @objc private func didWake(_ note: Notification) {
    // Check if display configuration changed during sleep
    let wakeSig = self.displaySignature()
    let wakeCount = NSScreen.screens.count
    if wakeSig != self.currentSig || wakeCount != self.numScreens {
      log(
        "Did wake: display config changed (old=\(self.numScreens) new=\(wakeCount)) locked=\(self.screenLocked), scheduling restore"
      )
      self.layoutDirty = true
      self.scheduleRestoreDebounced(reason: "didWake")
    } else {
      log("Did wake: display config unchanged, skipping restore")
    }
  }

  @objc private func screensDidWake(_ note: Notification) {
    // Check if display configuration changed
    let wakeSig = self.displaySignature()
    let wakeCount = NSScreen.screens.count
    if wakeSig != self.currentSig || wakeCount != self.numScreens {
      log(
        "Screens did wake: display config changed (old=\(self.numScreens) new=\(wakeCount)) locked=\(self.screenLocked), scheduling restore"
      )
      // Diagnostics: wallpaper may take a while to appear after wake; probe readiness.
      if wakeCount > 1 {
        self.externalsDetectedAt = Date()
        self.startWallpaperProbe(reason: "screensDidWake")
      }
      self.layoutDirty = true
      self.scheduleRestoreDebounced(reason: "screensDidWake")
    } else {
      log("Screens did wake: display config unchanged, skipping restore")
    }
  }

  /// The session's lock state as the window server reports it (used once, at launch; after that the notifications keep screenLocked current).
  private func sessionScreenLocked() -> Bool {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
  }

  @objc private func screenDidLock(_ note: Notification) {
    self.screenLocked = true
    log("Screen locked: layoutDirty=\(self.layoutDirty) savePending=\(self.deferredSavePending)")
  }

  @objc private func screenDidUnlock(_ note: Notification) {
    self.screenLocked = false
    let action = unlockFollowUp(
      layoutDirty: self.layoutDirty, savePending: self.deferredSavePending)
    log(
      "Screen unlocked: layoutDirty=\(self.layoutDirty) savePending=\(self.deferredSavePending) action=\(action)"
    )
    switch action {
    case .restore:
      self.scheduleRestoreDebounced(reason: "screen-unlocked")
    case .save:
      self.deferredSavePending = false
      let sig = self.displaySignature()
      if self.saveState(for: sig) {
        log("Postponed auto save done after unlock: sig=\(sig)")
      }
    case .none:
      break
    }
  }

  private func scheduleRestoreDebounced(reason: String) {
    // Each screen-change increments a sequence so stale retries do nothing.
    self.restoreDebounce?.cancel()
    self.screenChangeSeq += 1
    let seq = self.screenChangeSeq
    self.lastScreenChangeAt = Date()
    for (idx, delay) in self.settleRestoreDelays.enumerated() {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self else { return }
        guard self.screenChangeSeq == seq else { return }
        self.restoreLayoutNow(reason: idx == 0 ? reason : "\(reason)-retry\(idx)")
      }
    }
    // After displays settle, do a deferred save so the new signature gains a layout,
    // but only if no newer screen change occurred.
    DispatchQueue.main.asyncAfter(deadline: .now() + self.settleDeferredSaveDelay) { [weak self] in
      guard let self else { return }
      guard self.screenChangeSeq == seq else { return }
      if self.screenLocked {
        // Windows may still be where macOS dumped them; saving now would make that the layout.
        self.deferredSavePending = true
        self.log("Deferred auto save postponed: screen locked (layoutDirty=\(self.layoutDirty))")
        return
      }
      self.deferredSavePending = false
      let sig = self.displaySignature()
      if self.saveState(for: sig) {
        self.log("Deferred auto save after settle: sig=\(sig) layoutDirty=\(self.layoutDirty)")
      }
    }
  }

  // MARK: - Helpers

  private func cgActiveDisplays() -> [(id: CGDirectDisplayID, uuid: String, bounds: CGRect)] {
    let max: UInt32 = 16
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(max))
    var count: UInt32 = 0
    let err = CGGetActiveDisplayList(max, &ids, &count)
    guard err == .success else { return [] }
    let active = ids.prefix(Int(count))
    var out: [(id: CGDirectDisplayID, uuid: String, bounds: CGRect)] = []
    out.reserveCapacity(active.count)
    for id in active {
      var key = String(format: "%08X", id)
      if let cfUUID = CGDisplayCreateUUIDFromDisplayID(id) {
        key = (CFUUIDCreateString(nil, cfUUID.takeRetainedValue()) as String)
      }
      let b = CGDisplayBounds(id)  // global pixel coordinates
      out.append((id: id, uuid: key, bounds: b))
    }
    // Deterministic ordering across re-enumerations.
    out.sort {
      if $0.uuid != $1.uuid { return $0.uuid < $1.uuid }
      if $0.bounds.origin.x != $1.bounds.origin.x { return $0.bounds.origin.x < $1.bounds.origin.x }
      if $0.bounds.origin.y != $1.bounds.origin.y { return $0.bounds.origin.y < $1.bounds.origin.y }
      if $0.bounds.size.width != $1.bounds.size.width {
        return $0.bounds.size.width < $1.bounds.size.width
      }
      return $0.bounds.size.height < $1.bounds.size.height
    }
    return out
  }

  private func screenDisplays() -> [(id: CGDirectDisplayID, uuid: String, bounds: CGRect)] {
    var out: [(id: CGDirectDisplayID, uuid: String, bounds: CGRect)] = []
    out.reserveCapacity(NSScreen.screens.count)
    for s in NSScreen.screens {
      guard let idNum = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
      else { continue }
      let id = CGDirectDisplayID(idNum.uint32Value)
      var key = String(format: "%08X", id)
      if let cfUUID = CGDisplayCreateUUIDFromDisplayID(id) {
        key = (CFUUIDCreateString(nil, cfUUID.takeRetainedValue()) as String)
      }
      let b = CGDisplayBounds(id)  // global pixel coordinates
      out.append((id: id, uuid: key, bounds: b))
    }
    out.sort {
      if $0.uuid != $1.uuid { return $0.uuid < $1.uuid }
      if $0.bounds.origin.x != $1.bounds.origin.x { return $0.bounds.origin.x < $1.bounds.origin.x }
      if $0.bounds.origin.y != $1.bounds.origin.y { return $0.bounds.origin.y < $1.bounds.origin.y }
      if $0.bounds.size.width != $1.bounds.size.width {
        return $0.bounds.size.width < $1.bounds.size.width
      }
      return $0.bounds.size.height < $1.bounds.size.height
    }
    return out
  }

  private func displayDebugSummary() -> String {
    let nsParts: [String] = NSScreen.screens.enumerated().map { (idx, s) in
      let idNum = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
      let id = idNum?.uint32Value ?? 0
      let f = s.frame
      let scale = s.backingScaleFactor
      return String(
        format: "ns[%d] id=%08X frame=%.0f,%.0f-%.0fx%.0f scale=%.2f", idx, id, f.origin.x,
        f.origin.y, f.size.width, f.size.height, scale)
    }
    let cg = self.cgActiveDisplays()
    let cgParts: [String] = cg.map { d in
      let b = d.bounds
      return String(
        format: "cg id=%08X uuid=%@ bounds=%.0f,%.0f-%.0fx%.0f", d.id, d.uuid, b.origin.x,
        b.origin.y, b.size.width, b.size.height)
    }
    return
      "nsCount=\(NSScreen.screens.count) cgCount=\(cg.count) ns={\(nsParts.joined(separator: " | "))} cg={\(cgParts.joined(separator: " | "))}"
  }

  private func displaySignature() -> DisplaySig {
    // Prefer NSScreen-derived display IDs (usually matches Spaces/display arrangement), using CG bounds.
    let sd = self.screenDisplays()
    if !sd.isEmpty {
      let parts: [String] = sd.map { d in
        let b = d.bounds
        return String(
          format: "%@:%.0f,%.0f-%.0fx%.0f", d.uuid, b.origin.x, b.origin.y, b.size.width,
          b.size.height)
      }
      return parts.joined(separator: "\n")
    }
    // If NSScreen-derived IDs are temporarily unavailable, fall back to CoreGraphics active list.
    let cg = self.cgActiveDisplays()
    if !cg.isEmpty {
      let parts: [String] = cg.map { d in
        let b = d.bounds
        return String(
          format: "%@:%.0f,%.0f-%.0fx%.0f", d.uuid, b.origin.x, b.origin.y, b.size.width,
          b.size.height)
      }
      return parts.joined(separator: "\n")
    }
    // Fallback (should be rare): derive from NSScreen.
    let parts: [String] = NSScreen.screens.compactMap { s in
      let idNum = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
      let id = idNum?.uint32Value ?? 0
      var key = String(format: "%08X", id)
      if let cfUUID = CGDisplayCreateUUIDFromDisplayID(id) {
        key = (CFUUIDCreateString(nil, cfUUID.takeRetainedValue()) as String)
      }
      let f = s.frame
      return String(
        format: "%@:%.0f,%.0f-%.0fx%.0f", key, f.origin.x, f.origin.y, f.size.width, f.size.height)
    }
    return parts.joined(separator: "\n")
  }

  private func getWinIds(allSpaces: Bool = false) -> [WinNum] {
    NSWindow.windowNumbers(options: allSpaces ? [.allApplications, .allSpaces] : .allApplications)?
      .map { $0.intValue } ?? []
  }

  // Try to find a previously saved layout even if the display IDs/signature changed (e.g., unplug/replug).
  // The displays must correspond one-to-one by size; the caller translates the frames (translateLayout).
  private func bestMatchingSignature(for sig: DisplaySig) -> DisplaySig? {
    return bestLayoutSource(
      for: sig, among: self.state.keys.map { ($0, self.stateSavedAt[$0] ?? Date.distantPast) })
  }

  // MARK: - Wallpaper/desktop readiness diagnostics
  // Heuristic: count visible "Desktop Picture" windows owned by Dock (and/or WallpaperAgent).
  // This helps estimate when the desktop background has been restored on external displays.
  private func desktopPictureWindowCount() -> Int {
    let windowList =
      CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as NSArray?
      as? [[String: AnyObject]]
    guard let windowList else { return 0 }
    var count = 0
    for entry in windowList {
      let owner = (entry[kCGWindowOwnerName as String] as? String) ?? ""
      let name = (entry[kCGWindowName as String] as? String) ?? ""
      // On most macOS versions, the desktop wallpaper windows are named "Desktop Picture" and owned by Dock.
      if owner == "Dock" && name == "Desktop Picture" {
        count += 1
        continue
      }
      // Fallback for variants (some systems report WallpaperAgent-owned entries).
      if owner.contains("Wallpaper") && name.contains("Desktop") {
        count += 1
      }
    }
    return count
  }

  private func startWallpaperProbe(reason: String) {
    self.wallpaperProbeSeq += 1
    let seq = self.wallpaperProbeSeq
    let screens = NSScreen.screens.count
    self.lastWallpaperWindowCount = -1
    let start = Date()
    let startMsg =
      self.externalsDetectedAt != nil
      ? "externalsDetectedAt=\(self.logDF.string(from: self.externalsDetectedAt!))"
      : "externalsDetectedAt=nil"
    log("Wallpaper probe started (\(reason)): screens=\(screens) \(startMsg)")
    func tick(_ elapsed: TimeInterval) {
      guard self.wallpaperProbeSeq == seq else { return }
      let c = self.desktopPictureWindowCount()
      if c != self.lastWallpaperWindowCount {
        self.lastWallpaperWindowCount = c
        log(
          "Wallpaper probe: elapsed=\(String(format: "%.1f", elapsed))s desktopPictureWindows=\(c) screens=\(NSScreen.screens.count)"
        )
      }
      if c >= NSScreen.screens.count {
        let doneAt = Date()
        let dt = doneAt.timeIntervalSince(start)
        if let extAt = self.externalsDetectedAt {
          let extDt = doneAt.timeIntervalSince(extAt)
          log(
            "Wallpaper ready: dtSinceProbeStart=\(String(format: "%.1f", dt))s dtSinceExternalsDetected=\(String(format: "%.1f", extDt))s"
          )
        } else {
          log(
            "Wallpaper ready: dtSinceProbeStart=\(String(format: "%.1f", dt))s (externalsDetectedAt unknown)"
          )
        }
        return
      }
      if elapsed >= self.wallpaperProbeTimeout {
        log(
          "Wallpaper probe timeout after \(String(format: "%.1f", elapsed))s; desktopPictureWindows=\(c) screens=\(NSScreen.screens.count)"
        )
        return
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + self.wallpaperProbeInterval) { [weak self] in
        guard self != nil else { return }
        tick(Date().timeIntervalSince(start))
      }
    }
    tick(0)
  }

  // MARK: - Save State (CGWindow)
  /// Returns false if the capture was refused (see layoutWriteGate) and the stored layout kept.
  @discardableResult
  private func saveState(for sig: DisplaySig) -> Bool {
    // Only update the layout for the specific signature (do NOT update other configs).
    let newState = self.getState()
    if case .refuse(let moved) = layoutWriteGate(
      capture: newState, stored: self.state[sig], displays: sigDisplays(sig))
    {
      log(
        "Auto save refused: sig=\(sig) apps=\(newState.count): every window is on one display; keeping stored layout, which has winNums=\(moved) on other displays"
      )
      return false
    }
    self.mergeState(for: sig, newState: newState)
    log("Auto save: sig=\(sig) apps=\(newState.count)")
    return true
  }

  private func mergeState(for sig: DisplaySig, newState: WinConf) {
    self.spacesNeedRestore = Set(self.spacesAll)
    if self.state[sig] == nil { self.state[sig] = [:] }
    var tmpState: WinConf = self.state[sig] ?? [:]
    let dummy: WinPos = (0, CGRect.zero)

    for (n_app, n_windows) in newState {
      if let oldWindows = tmpState[n_app] {
        var winArr: [WinPos] = []
        for n_win in n_windows {
          // If a space was visited, use the current position, else keep old position if available.
          if self.spacesVisited.contains(n_win.0) {
            winArr.append(n_win)
          } else {
            let oldWin = oldWindows.first { $0.0 == n_win.0 }
            winArr.append(oldWin ?? dummy)
          }
        }
        tmpState[n_app] = winArr
      } else {
        tmpState[n_app] = n_windows
      }
    }
    self.state[sig] = tmpState
    self.stateSavedAt[sig] = Date()
  }

  private func getState() -> WinConf {
    let allWinNums = self.getWinIds(allSpaces: true).filter { !self.spacesAll.contains($0) }
    var state: WinConf = [:]
    let windowList =
      CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as NSArray? as? [[String: AnyObject]]
    guard let windowList else { return [:] }

    for entry in windowList {
      if entry[kCGWindowLayer as String] as? CGWindowLevel != kCGNormalWindowLevel {
        continue
      }
      guard let winNum = entry[kCGWindowNumber as String] as? WinNum else { continue }
      guard let insIdx = allWinNums.firstIndex(of: winNum) else {
        continue
      }
      guard let pid = entry[kCGWindowOwnerPID as String] as? AppPID else { continue }
      guard let b = entry[kCGWindowBounds as String] as? [String: Int] else { continue }
      let bounds = CGRect(
        x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)

      if state[pid] == nil {
        state[pid] = [(winNum, bounds)]
      } else {
        // allWinNums is sorted by recent activity, windowList is not. Keep order while appending.
        if let idx = state[pid]!.firstIndex(where: { insIdx < allWinNums.firstIndex(of: $0.0)! }) {
          state[pid]!.insert((winNum, bounds), at: idx)
        } else {
          state[pid]!.append((winNum, bounds))
        }
      }
    }
    return state
  }

  // MARK: - Restore State (AXUIElement)
  private func restoreLayoutNow(reason: String) {
    // Only restore if layout was explicitly marked dirty (display config changed)
    if !self.layoutDirty && !reason.starts(with: "manual") {
      log("Restore skipped (\(reason)): layout not dirty, no display change detected")
      return
    }
    if restoreGate(screenLocked: self.screenLocked, manual: reason.starts(with: "manual"))
      == .waitForUnlock
    {
      // Keep layoutDirty so the unlock handler runs the restore.
      log("Restore deferred (\(reason)): screen locked; will restore on unlock")
      return
    }

    let sig = self.displaySignature()
    self.currentSig = sig

    let sigDisplays = sig.split(separator: "\n".first!).count
    let screenCount = NSScreen.screens.count
    if sigDisplays != screenCount {
      log(
        "Warning: signature display count mismatch at restore: screens=\(screenCount) sigDisplays=\(sigDisplays) \(self.displayDebugSummary())"
      )
      return
    }

    let axTrusted = AXIsProcessTrusted()
    var layout = self.state[sig]
    var usedSig = sig
    if layout == nil, let match = self.bestMatchingSignature(for: sig), let l = self.state[match],
      let moved = translateLayout(l, from: match, to: sig)
    {
      layout = moved
      usedSig = match
      self.state[sig] = moved
      log(
        "No exact layout for sig; using best-match layout from sig=\(match), moved to the current display positions"
      )
    }
    log(
      "Restore attempt (\(reason)): screens=\(NSScreen.screens.count) sig=\(sig) hasLayout=\(layout != nil) axTrusted=\(axTrusted) locked=\(self.screenLocked) separateSpaces=\(self.separateSpaces)"
        + (usedSig == sig ? "" : " matchSig=\(usedSig)"))
    guard let layout else {
      // No layout to restore, clear dirty flag
      self.layoutDirty = false
      return
    }
    if !axTrusted {
      log(
        "Warning: Accessibility not trusted; window moves will fail. Re-enable Memmon in System Settings > Privacy & Security > Accessibility."
      )
      // Still clear dirty flag even if we can't restore, to avoid repeated attempts
      self.layoutDirty = false
      return
    }
    // Clear dirty flag before attempting restore
    self.layoutDirty = false
    if !self.separateSpaces {
      self.restoreLayoutAllAtOnce(layout)
    } else {
      self.restoreState(layout)
    }
  }

  private func restoreLayoutAllAtOnce(_ layout: WinConf) {
    let visibleWinNums = self.getWinIds()
    self.spacesVisited.formUnion(visibleWinNums)
    var total = AXSetResult()
    for (pid, bounds) in layout {
      total.add(self.setWindowSizes(pid, bounds.filter { visibleWinNums.contains($0.0) }))
    }
    log("Restore done: apps=\(layout.count) \(total)")
  }

  /// Outcome of applying saved frames: moved = both set calls succeeded and the frame read back as asked;
  /// differs = set calls succeeded but the frame read back more than a point off (apps that snap to a grid or
  /// apply moves asynchronously, or macOS keeping the window on screen); failed = a set call returned an error;
  /// skipped = saved frames with no AX window.
  struct AXSetResult: CustomStringConvertible {
    var moved = 0, differs = 0, failed = 0, skipped = 0
    mutating func add(_ o: AXSetResult) {
      moved += o.moved
      differs += o.differs
      failed += o.failed
      skipped += o.skipped
    }
    var description: String {
      "moved=\(moved) differs=\(differs) failed=\(failed) skipped=\(skipped)"
    }
  }

  private func appName(_ pid: pid_t) -> String {
    return NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid\(pid)"
  }

  private func restoreState(_ layout: WinConf) {
    // Restore only when entering the space after a display change (original behavior).
    if let space = currentSpace(), self.spacesNeedRestore.contains(space) {
      self.spacesNeedRestore.remove(space)
      let spaceWinNums = self.getWinIds()
      self.spacesVisited.formUnion(spaceWinNums)
      for (pid, bounds) in layout {
        self.setWindowSizes(pid, bounds.filter { spaceWinNums.contains($0.0) })
      }
    } else if currentSpace() == nil {
      // Fallback: if space identification is temporarily unavailable, do a best-effort restore.
      log("Space id unavailable; fallback restoreAllAtOnce")
      self.restoreLayoutAllAtOnce(layout)
    }
  }

  @discardableResult
  private func setWindowSizes(_ pid: pid_t, _ sizes: [WinPos]) -> AXSetResult {
    var result = AXSetResult()
    guard sizes.count > 0 else { return result }
    let win = self.axWinList(pid)
    let name = self.appName(pid)

    if win.count == 0 {
      // AX reports no windows (may be minimized, not yet visible, or the screen is locked)
      log(
        "AX window mismatch for pid=\(pid) (\(name)): ax=0 saved=\(sizes.count) (windows not accessible, skipping)"
      )
      result.skipped = sizes.count
      return result
    }

    // Each saved frame goes to the window it was saved from; windows without a saved frame are left alone.
    let (matched, unmatched) = pairSavedFrames(sizes, win.map { ($0.0, $0) })
    if !unmatched.isEmpty {
      log(
        "AX window mismatch for pid=\(pid) (\(name)): ax=\(win.count) saved=\(sizes.count) matched=\(matched.count) (no AX window for saved winNums=\(unmatched), skipping those)"
      )
      result.skipped = unmatched.count
    }
    for ((winNum, el), frame) in matched {
      var rect = frame
      let origin = AXValueCreate(AXValueType(rawValue: kAXValueCGPointType)!, &rect.origin)!
      let size = AXValueCreate(AXValueType(rawValue: kAXValueCGSizeType)!, &rect.size)!
      let posErr = AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, origin)
      let sizeErr = AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, size)
      let got = self.axFrame(el)
      let stuck =
        got.map {
          abs($0.origin.x - frame.origin.x) <= 1 && abs($0.origin.y - frame.origin.y) <= 1
            && abs($0.width - frame.width) <= 1 && abs($0.height - frame.height) <= 1
        } ?? false
      let readback = got.map(fmt) ?? "none"
      if posErr != .success || sizeErr != .success {
        result.failed += 1
        log(
          "  \(name) win=\(winNum) -> \(fmt(frame)) FAILED position=\(axErrorName(posErr)) size=\(axErrorName(sizeErr)) readback=\(readback)"
        )
      } else if stuck {
        result.moved += 1
        log("  \(name) win=\(winNum) -> \(fmt(frame)) ok")
      } else {
        result.differs += 1
        log("  \(name) win=\(winNum) -> \(fmt(frame)) set ok but readback=\(readback)")
      }
    }
    return result
  }

  /// The window's frame as the Accessibility API reports it now (nil if it cannot be read).
  private func axFrame(_ el: AXUIElement) -> CGRect? {
    var posRef: CFTypeRef?
    var sizeRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
      AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
      let posRef, let sizeRef,
      CFGetTypeID(posRef) == AXValueGetTypeID(), CFGetTypeID(sizeRef) == AXValueGetTypeID()
    else { return nil }
    var p = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(posRef as! AXValue, AXValueType(rawValue: kAXValueCGPointType)!, &p),
      AXValueGetValue(sizeRef as! AXValue, AXValueType(rawValue: kAXValueCGSizeType)!, &sz)
    else { return nil }
    return CGRect(origin: p, size: sz)
  }

  private func axWinList(_ pid: pid_t) -> [(WinNum, AXUIElement)] {
    let appRef = AXUIElementCreateApplication(pid)
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(appRef, kAXWindowsAttribute as CFString, &value)
    guard let windowList = value as? [AXUIElement] else { return [] }
    var tmp: [(WinNum, AXUIElement)] = []
    // Some apps (notably Finder) can expose non-window elements (e.g., AXScrollArea) in the windows list.
    // If we encounter a scroll area, resolve its containing AXWindow via kAXWindowAttribute.
    // Elements whose window number cannot be resolved are dropped: without it they cannot be matched.
    func appendUnique(_ el: AXUIElement) {
      var wid: CGWindowID = 0
      guard _AXUIElementGetWindow(el, &wid) == .success, wid != 0 else { return }
      if !tmp.contains(where: { $0.0 == WinNum(wid) }) {
        tmp.append((WinNum(wid), el))
      }
    }
    for el in windowList {
      var roleRef: CFTypeRef?
      AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
      let role = roleRef as? String
      if role == kAXWindowRole {
        appendUnique(el)
        continue
      }
      if role == kAXScrollAreaRole {
        var winRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &winRef)
        if let winRef = winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() {
          let winEl = winRef as! AXUIElement
          appendUnique(winEl)
        }
      }
    }
    return tmp
  }

  // MARK: - Space Management

  private func currentSpace() -> SpaceId? {
    let thisSpace = self.getWinIds()
    var candidates = self.spacesAll.filter { thisSpace.contains($0) }
    if candidates.count > 0 {
      let best = candidates.removeFirst()
      if candidates.count > 0 {
        // if a full-screen app is closed, win moves to current active space -> remove duplicates
        self.spacesAll.removeAll { candidates.contains($0) }
        for oldNum in candidates {
          NSApp.window(withWindowNumber: oldNum)?.close()
        }
      }
      return best
    }
    // create new space-id window (space was not visited yet)
    let win = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
    win.isReleasedWhenClosed = false  // win is released either way. But crashes if true.
    guard win.isOnActiveSpace else {
      // dashboard or other full-screen app that prohibits display
      return nil
    }
    win.collectionBehavior = [.ignoresCycle, .stationary]
    win.setIsVisible(true)
    self.spacesAll.append(win.windowNumber)
    return win.windowNumber
  }
  func applicationWillTerminate(_ notification: Notification) {
    // Close file handle cleanly.
    logQueue.sync {
      if let fh = self.logFH {
        fh.closeFile()
      }
      self.logFH = nil
    }
  }

}

// MARK: - Status Bar Icon
extension NSImage {
  static var statusIconDots: NSImage {
    let img = NSImage.init(size: .init(width: 20, height: 20), flipped: true) {
      let ctx = NSGraphicsContext.current!.cgContext
      let w = $0.width
      let h = $0.height
      let sw = 0.025 * w  // stroke width
      ctx.stroke(
        CGRect(x: 0.0 * w, y: 0.15 * h, width: 1.0 * w, height: 0.7 * h).insetBy(
          dx: sw / 2, dy: sw / 2), width: sw)
      ctx.fill(CGRect(x: 0, y: 0.55 * h, width: w, height: sw))
      let circle = CGRect(x: 0, y: 0.25 * h, width: 0.2 * w, height: 0.2 * w)
      ctx.fillEllipse(in: circle.offsetBy(dx: 0.12 * w, dy: 0))
      ctx.fillEllipse(in: circle.offsetBy(dx: 0.4 * w, dy: 0))
      ctx.fillEllipse(in: circle.offsetBy(dx: 0.68 * w, dy: 0))
      return true
    }
    img.isTemplate = true
    return img
  }
  static var statusIconMonitor: NSImage {
    let img = NSImage.init(size: .init(width: 21, height: 14), flipped: true) {
      let ctx = NSGraphicsContext.current!.cgContext
      let w = $0.width
      let h = $0.height
      let ssw = 0.025 * w  // small stroke width
      let lsw = 0.05 * w  // large stroke width
      // main screen
      ctx.stroke(
        CGRect(x: 0.1 * w, y: 0.0 * h, width: 0.8 * w, height: 0.8 * h).insetBy(
          dx: lsw / 2, dy: lsw / 2), width: lsw)
      ctx.clear(CGRect(x: 0.0 * w, y: 0.2 * h, width: 1.0 * w, height: 0.4 * h))
      ctx.fill(CGRect(x: 0.41 * w, y: 0.8 * h, width: 0.18 * w, height: 0.12 * h))
      ctx.fill(CGRect(x: 0.27 * w, y: 0.92 * h, width: 0.46 * w, height: 0.08 * h))
      // three windows
      ctx.stroke(
        CGRect(x: 0.0 * w, y: 0.28 * h, width: 0.27 * w, height: 0.24 * h).insetBy(
          dx: ssw / 2, dy: ssw / 2), width: ssw)
      ctx.stroke(
        CGRect(x: 0.34 * w, y: 0.2 * h, width: 0.32 * w, height: 0.4 * h).insetBy(
          dx: ssw / 2, dy: ssw / 2), width: ssw)
      ctx.stroke(
        CGRect(x: 0.73 * w, y: 0.28 * h, width: 0.27 * w, height: 0.24 * h).insetBy(
          dx: ssw / 2, dy: ssw / 2), width: ssw)
      return true
    }
    img.isTemplate = true
    return img
  }
}

// MARK: - Main Entry
if CommandLine.arguments.contains("--self-test") {
  exit(runSelfTest() ? 0 : 1)
}
if #available(macOS 10.12, *) {
  let delegate = AppDelegate()
  NSApplication.shared.delegate = delegate
  NSApplication.shared.run()
} else {
  // Fallback for macOS versions earlier than 10.12
  print("AppDelegate is not available on macOS versions earlier than 10.12")
  // Implement alternative entry point or fatal error
  fatalError("Unsupported macOS version")
}
// _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
