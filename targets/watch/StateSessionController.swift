import Combine
import Foundation
import SwiftUI
import WatchKit

/* ─────────────────────────────────────────────────────────────────────────
   VIBEZCORE — State Control-ritme op de Apple Watch (6 okt 2026).

   docs/WATCH_PROTOCOL.md is bindend; de formule hieronder is een letterlijke
   vertaling van bpmAt/beatAt/buildWaveform in src/services/bracelet-
   haptics.ts:

     bpmAt(t)  = t < hold ? start : start + (target − start) · min(1, (t − hold)/ramp)
                 start = rusthartslag van de gebruiker (startBpm, anders 75)
                 (ramp 0 → meteen het eindtempo)
     cycleMs   = round(60000 / bpmAt(t))
     dubAt     = round(min(cycleMs · 0.3, 350))
     t schuift per slag op met cycleMs/1000 s.
     Einde: zodra de volgende slag op of na remainingSec zou vallen —
     600 ms stilte, dan drie oplopende tikken (0 · +190 · +400 ms).

   Geen drift: elke tik wordt gepland op een absolute datum
   (`anchor + (t − offset)`), niet "x ms na de vorige". Liep de app achter
   (scherm aan/uit, systeem druk), dan springt hij stil naar de slag van NU
   in plaats van de gemiste tikken als salvo af te spelen — zelfde gedrag
   als scheduleVisual() op de telefoon.

   watchOS-beperking: geen amplitude- of duursturing, enkel de vaste
   WKHapticType-set. lubAmp/dubAmp/lubMsNoAmp/dubMsNoAmp worden daarom
   genegeerd; lub en dub zijn allebei `.click`, het zachtste type.

   Lub-dub-keuze: twee `.click`s dichter dan ~200 ms bij elkaar worden op
   watchOS niet betrouwbaar als twee tikken gevoeld (de Taptic Engine
   versmelt of laat de tweede vallen). dubAt ligt tussen 164 ms (Boost,
   110 bpm) en 350 ms (de trage modi). Per SESSIE wordt beslist: als dubAt
   ergens in de curve onder MIN_DUB_GAP_MS zakt, speelt de hele sessie enkel
   de lub (nooit halverwege wisselen). In de praktijk: Boost = enkel lub,
   Sharp Focus (dubAt 200 ms) en de trage modi = lub-dub. Op een echt
   horloge na te voelen; de drempel is één constante. */

private enum Rhythm {
  /** Begintempo als de telefoon geen startBpm meestuurt (oudere versies). */
  static let defaultStartBpm = 75.0
  static let lubDubFraction = 0.3
  static let lubDubMaxMs = 350.0
  /** Onder deze afstand speelt de sessie enkel de lub (zie boven). */
  /* 2 nov 2026 (operator: "Boost kan de haptic niet goed volgen — doe wat zeker werkt"): terug naar 200 ms. Apple laat een nieuwe tik pas
     toe na 100 ms en een stevige tik duurt zelf ook even; bij Boost (dub na ±164 ms) viel de tweede klop weg of smolt samen. Daar dus één
     stevige klop per slag op het exacte tempo; lub-dub vanaf Sharp Focus en trager. */
  static let minDubGapMs = 200.0
  static let endSilenceMs = 600.0
  /** Protocol: 70 ms tik · 120 ms stilte · 90 ms tik · 120 ms stilte · 160 ms tik. */
  static let endTapOffsetsMs: [Double] = [0, 190, 400]
  /* 19 okt 2026: geen .directionUp/.success meer — die spelen een toon
     (operator: "pling-geluid"). Drie gewone tikken. */
  static let endTapTypes: [WKHapticType] = [.click, .click, .click]
  /** Na de laatste eind-tik even laten uitklinken voor het opruimen. */
  static let endTailMs = 700.0
  /** Lokaal hervatten (telefoon onbereikbaar): binnen 2 min loopt de curve
   *  door, daarna opnieuw vanaf de basislijn — zelfde regel als de telefoon. */
  static let resumeWindowSec = 120.0
}

private struct StateParams {
  let title: String
  let colorHex: String
  /** Rusthartslag van de gebruiker = begintempo ("Match your rhythm"). */
  let startBpm: Double
  let targetBpm: Double
  let holdSec: Double
  let rampSec: Double

  func bpmAt(_ t: Double) -> Double {
    if t < holdSec { return startBpm }
    let progress = rampSec <= 0 ? 1 : min(1, (t - holdSec) / rampSec)
    return startBpm + (targetBpm - startBpm) * progress
  }

  /** (cycleMs, dubAtMs) — afgerond zoals Math.round in JS (positieve
   *  getallen: .toNearestOrAwayFromZero = half naar boven). */
  func beatAt(_ t: Double) -> (cycleMs: Double, dubAt: Double) {
    let cycleMs = (60000 / bpmAt(t)).rounded()
    let dubAt = min(cycleMs * Rhythm.lubDubFraction, Rhythm.lubDubMaxMs).rounded()
    return (cycleMs, dubAt)
  }

  /** Kleinste dubAt over de hele curve: het snelste tempo (het hoogste van
   *  begin- en eindtempo) geeft de kortste cyclus. */
  var minDubAtMs: Double {
    let fastest = max(startBpm, targetBpm)
    let cycleMs = (60000 / fastest).rounded()
    return min(cycleMs * Rhythm.lubDubFraction, Rhythm.lubDubMaxMs).rounded()
  }
}

final class StateSessionController: ObservableObject {
  static let shared = StateSessionController()

  /// Elke echte tik op de pols, voor het scherm (true = lub, false = dub).
  let beats = PassthroughSubject<Bool, Never>()
  /// Totale duur van deze sessie (langste resterende tijd), voor het waterpeil.
  @Published private(set) var totalSec: Double = 0

  /** Een State Control-sessie is bekend (spelend of gepauzeerd). */
  @Published private(set) var active = false
  @Published private(set) var paused = false
  @Published private(set) var title = ""
  @Published private(set) var color = Color(red: 0, green: 0.64, blue: 0.64)
  /** Natuurlijk einde (enkel geldig als spelend). */
  @Published private(set) var endDate: Date?
  /** Resterende tijd, bevroren tijdens pauze. */
  @Published private(set) var pausedRemainingSec: Double = 0
  /** Gepland moment van de laatste lub + duur van die slag: het scherm
   *  rekent de kloppende cirkel en de ring hiervan uit, beeld per beeld
   *  (zoals de telefoon en de Galaxy Watch, 15 okt 2026). */
  private(set) var lastLubDate: Date?
  private(set) var lastCycleMs: Double = 800

  private var params: StateParams?
  /** Wandklok-moment waarop de curve op `offsetSec` stond. */
  private var anchor = Date()
  private var offsetSec: Double = 0
  /** Curve-tijd van de volgende lub. */
  private var nextBeatT: Double = 0
  private var remainingSec: Double = 0
  private var playDub = true
  private var pausedAt: Date?
  private var pausedCurveSec: Double = 0

  private var beatTimer: Timer?
  private var dubTimer: Timer?
  /** Herhaalde bevestiging aan de iPhone (elke 10 s, zie startAckLoop). */
  private var ackTimer: Timer?
  private var endTimers: [Timer] = []
  private var generation = 0
  /* 29 okt 2026 (operator: "een systeem dat op elk toestel klopt") — ZELFCORRECTIE tijdens de sessie, zoals op Wear OS: 3 s na de start
     en daarna elke 20 s meet het horloge het klokverschil met de iPhone opnieuw. Wijkt het meer dan 40 ms af van het verschil waarmee de
     sessie startte, dan start het opnieuw op exact de plek waar de iPhone nu is. Enkel voor een sessie die de iPhone speelt. */
  private var syncMessage: [String: Any]?
  private var syncStamp: Double = 0
  private var syncAheadUsed: Double = 0
  /* 12 dec 2026 (operator: "eerste keer niet goed, tweede keer wel"): was er bij de start nog geen verse klokmeting, dan telt de eerste
     meting die later lukt even streng als de controle na 3 s. Anders bleef een verschil tot 300 ms de hele sessie staan. */
  private var syncCalibrated = false
  private static let resyncFirstSec: Double = 3
  private static let resyncEverySec: Double = 20
  /* 2 nov 2026: 40 → 100 ms (build 74 had 250: een echt klokverschil onder die drempel werd nooit gecorrigeerd). Met 10 pings is de meetruis klein. */
  private static let resyncToleranceMs: Double = 100
  /** Laatst toegepaste `sentAtMs` van de telefoon (volgorde-bewaking). */
  private var lastAppliedStamp: Double = 0
  /** Ack al verstuurd voor de huidige start? */
  private var ackedCurrentStart = false

  /* ── Op het horloge zelf gestart (18 okt 2026) ─────────────────────────
     Dan is het HORLOGE de bron van waarheid: pauze/stop gebeuren hier, de
     iPhone krijgt geen acks (er loopt daar geen sessie) en na afloop een
     `watch_log` voor de geschiedenis. Berichten van de iPhone die geen
     nieuwe start zijn, raken zo'n sessie niet. */
  private var localMode: Int?
  private var localStartedAt: Date?
  private var localPlannedSec: Double = 0
  private var localActiveSec: Double = 0
  private var localSegmentStart: Date?
  private var localCompleted = false
  /// Voorproef van 30 s (19 okt 2026): telt niet mee in de geschiedenis.
  private var localIsPreview = false
  var isLocal: Bool { localMode != nil }

  init() {
    RuntimeSessionManager.shared.onRunningChanged = { [weak self] running in
      self?.runtimeChanged(running)
    }
  }

  // MARK: Berichten van de telefoon (altijd op main)

  func apply(type: String, message: [String: Any]) {
    /* Volgorde: sendMessage en een later afgeleverde userInfo kunnen elkaar
       inhalen. Een ouder (of dubbel) bericht dan het laatst toegepaste
       wordt genegeerd. */
    let stamp = number(message["sentAtMs"])
    if let stamp = stamp {
      if stamp <= lastAppliedStamp { return }
      lastAppliedStamp = stamp
    }
    switch type {
    case "state_start":
      if let st = message["strength"] as? String { WatchSettings.shared.adoptFromPhone(st) }
      if isLocal { finishLocal(completed: false) }
      start(message, sentAtMs: stamp)
    case "state_pause":
      if !isLocal { pause() }
      return
    case "state_stop":
      if !isLocal { stop() }
      return
    default:
      break
    }
  }

  private func start(_ message: [String: Any], sentAtMs: Double?) {
    guard
      let targetBpm = number(message["targetBpm"]), targetBpm > 0,
      let remaining = number(message["remainingSec"])
    else { return }
    let holdSec = max(0, number(message["holdSec"]) ?? 10)
    let rampSec = max(0, number(message["rampSec"]) ?? 0)
    var startBpm = number(message["startBpm"]) ?? Rhythm.defaultStartBpm
    if startBpm < 35 || startBpm > 110 { startBpm = Rhythm.defaultStartBpm }
    var curveOffset = max(0, number(message["curveOffsetSec"]) ?? 0)
    var remainingSec = remaining
    /* 12 dec 2026 — HET ROOSTER. De iPhone stuurt zijn anker mee: "slag op `anchorCurveSec` valt op `anchorMs`". Het horloge zet zijn slagen
       op dat rooster, nooit op het moment dat het bericht aankomt (dat verschoof het ritme bij elke late of herhaalde start). */
    let anchorMs = number(message["anchorMs"])
    var beatCurve: Double? = nil

    /* Laat afgeleverd (userInfo-wachtrij): de sessie liep op de telefoon
       intussen door. Negatieve vertraging = klokverschil → negeren. */
    if let sentAtMs = sentAtMs {
      syncMessage = message
      syncStamp = sentAtMs
      syncAheadUsed = PhoneConnector.shared.clockAheadMs()
      syncCalibrated = Date().timeIntervalSince1970 - PhoneConnector.shared.clockMeasuredAt() < 120
    } else {
      syncMessage = nil
    }
    if let anchorMs = anchorMs, let anchorCurve = number(message["anchorCurveSec"]),
      let anchorRemaining = number(message["anchorRemainingSec"]) {
      /* Positief = het anker ligt voorbij; negatief = de eerste slag moet nog komen. */
      let sinceAnchor = Date().timeIntervalSince1970 - (anchorMs + PhoneConnector.shared.clockAheadMs()) / 1000
      beatCurve = anchorCurve
      curveOffset = anchorCurve + sinceAnchor
      remainingSec = anchorRemaining - sinceAnchor
    } else if let sentAtMs = sentAtMs {
      /* sentAtMs is iPhone-klok → eerst naar de Watch-klok (20 okt 2026) */
      let rawDelaySec = Date().timeIntervalSince1970
        - (sentAtMs + PhoneConnector.shared.clockAheadMs()) / 1000
      let delaySec = max(0, rawDelaySec)
      curveOffset += delaySec
      /* 19 okt 2026 (operator, build 38: "telefoon ~1 s voor op het
         horloge"): remainingSec geldt op `sentAtMs` (de telefoon stuurt
         sinds vandaag de rest OP dat moment, niet afgerond). `sentAtMs`
         ligt vaak 0,12–0,16 s in de toekomst (eerste voelbare slag); komt
         het bericht vroeger aan, dan eindigt de sessie toch op sentAt +
         rest — een kleine negatieve vertraging (tot 1 s) telt dus mee voor
         de eindtijd, niet voor de curve. Groter negatief = klokverschil →
         negeren, zoals voorheen. */
      remainingSec -= rawDelaySec >= -1.0 ? rawDelaySec : 0
    }
    guard remainingSec > 0.5 else {
      /* Al voorbij tegen de tijd dat het hier aankwam. */
      stop()
      return
    }

    let p = StateParams(
      title: message["title"] as? String ?? "State Control",
      colorHex: message["colorHex"] as? String ?? "#00A3A3",
      startBpm: startBpm,
      targetBpm: targetBpm,
      holdSec: holdSec,
      rampSec: rampSec
    )
    play(p, curveOffsetSec: curveOffset, remainingSec: remainingSec, beatCurveSec: beatCurve)
  }

  /** `beatCurveSec`: een plek in de curve waarop zeker een slag valt (het anker van de iPhone); nil = de eerste slag valt nu. */
  private func play(_ p: StateParams, curveOffsetSec: Double, remainingSec: Double, beatCurveSec: Double? = nil) {
    cancelTimers()
    generation += 1
    if !active || title != p.title { totalSec = 0 }
    totalSec = max(totalSec, remainingSec)
    params = p
    title = p.title
    color = Color(hex: p.colorHex) ?? color
    playDub = p.minDubAtMs >= Rhythm.minDubGapMs
    anchor = Date()
    offsetSec = curveOffsetSec
    nextBeatT = beatCurveSec ?? curveOffsetSec
    /* Zelfde doorrekening als de iPhone (resetIteration): van het anker slag voor slag tot de eerste die nog moet komen. */
    while nextBeatT < curveOffsetSec - 0.03 { nextBeatT += p.beatAt(nextBeatT).cycleMs / 1000 }
    self.remainingSec = remainingSec
    endDate = anchor.addingTimeInterval(remainingSec)
    pausedAt = nil
    paused = false
    active = true
    ackedCurrentStart = false

    pauseReleaseWork?.cancel()
    RuntimeSessionManager.shared.acquire(.state)
    scheduleNextBeat(gen: generation)
    ackIfRuntimeRunning()
    startAckLoop()
    if syncMessage != nil { scheduleResync(gen: generation, after: Self.resyncFirstSec) }
  }

  private func scheduleResync(gen: Int, after: Double) {
    DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
      guard let self = self, gen == self.generation, self.active, !self.paused, self.syncMessage != nil else { return }
      PhoneConnector.shared.measureClock()
      /* measureClock verzamelt ~3 s antwoorden; daarna het nieuwe verschil vergelijken. */
      DispatchQueue.main.asyncAfter(deadline: .now() + 3.3) { [weak self] in
        guard let self = self, gen == self.generation, self.active, !self.paused, let msg = self.syncMessage else { return }
        let drift = PhoneConnector.shared.clockAheadMs() - self.syncAheadUsed
        /* 2 nov 2026 (operator op build 75: "begint goed maar wijkt later af"): de eerste meting na de start (na 3 s) corrigeert al vanaf 60 ms;
           daarna enkel nog bij een GROTE afwijking (> 300 ms, bv. na een onderbreking). Een Apple Watch-klok verschuift tijdens een sessie niet
           echt — herhaald herijken op Bluetooth-meetruis deed het ritme telkens een stukje verspringen. */
        let first = after == Self.resyncFirstSec
        let fresh = Date().timeIntervalSince1970 - PhoneConnector.shared.clockMeasuredAt() < 30
        let strict = first || (!self.syncCalibrated && fresh)
        if fresh { self.syncCalibrated = true }
        if abs(drift) > (strict ? 60 : 300) {
          self.start(msg, sentAtMs: self.syncStamp)
        } else {
          self.scheduleResync(gen: gen, after: Self.resyncEverySec)
        }
      }
    }
  }

  /** Telefoon zegt pauze (of lokale terugval): tikken stoppen, sessie
   *  vasthouden. De runtime-sessie BLIJFT lopen, zodat de app wakker blijft
   *  en een hervat-bericht (nieuwe state_start) live kan binnenkomen. */
  func pause() {
    guard active, !paused else { return }
    syncMessage = nil
    let now = Date()
    pausedCurveSec = offsetSec + now.timeIntervalSince(anchor)
    pausedRemainingSec = max(0, endDate?.timeIntervalSince(now) ?? 0)
    cancelTimers()
    generation += 1
    endDate = nil
    pausedAt = now
    paused = true
    /* Audit 2 nov 2026: zoals Breathwork — een vergeten pauze houdt de workout (en de batterij) niet eindeloos vast. */
    pauseReleaseWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self = self, self.paused else { return }
      RuntimeSessionManager.shared.release(.state)
    }
    pauseReleaseWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 600, execute: work)
  }
  private var pauseReleaseWork: DispatchWorkItem?

  /** Start een State Control-sessie op het horloge zelf (catalogus). */
  func startLocal(_ entry: CatalogState, minutes: Int, previewSec: Int = 0) {
    if isLocal { finishLocal(completed: false) }
    /* Een echte (geen voorproef) sessie telt als de ene gratis State Control-sessie op dit horloge. */
    if previewSec == 0 { WatchCatalog.shared.markStateFreeUsed() }
    var message = entry.params
    message["title"] = entry.name
    message["colorHex"] = entry.colorHex
    message["curveOffsetSec"] = 0
    /* Voorproef: 30 s, het glijden ingekort tot 12 s zoals op de telefoon
       (bracelet-haptics.ts previewTiming), zodat je het eindritme voelt. */
    let total = previewSec > 0 ? Double(previewSec) : Double(max(1, minutes) * 60)
    if previewSec > 0, let ramp = message["rampSec"] as? Double { message["rampSec"] = min(ramp, 12) }
    if previewSec > 0, let ramp = message["rampSec"] as? Int { message["rampSec"] = min(ramp, 12) }
    message["remainingSec"] = total
    localIsPreview = previewSec > 0
    localMode = entry.mode
    localStartedAt = Date()
    localPlannedSec = total
    localActiveSec = 0
    localSegmentStart = Date()
    localCompleted = false
    start(message, sentAtMs: nil)
    if !active {
      /* Ongeldige parameters (oude catalogus): niets loggen. */
      localMode = nil
    }
  }

  private func closeSegment() {
    if let seg = localSegmentStart {
      localActiveSec += Date().timeIntervalSince(seg)
      localSegmentStart = nil
    }
  }

  /** Logt en vergeet de lokale sessie (stopt het ritme NIET zelf). */
  private func finishLocal(completed: Bool) {
    guard let mode = localMode, let startedAt = localStartedAt else { return }
    closeSegment()
    localMode = nil
    if localIsPreview {
      localIsPreview = false
      return
    }
    WatchSessionLog.send([
      "kind": "state",
      "mode": mode,
      "startedAt": startedAt.timeIntervalSince1970 * 1000,
      "endedAt": Date().timeIntervalSince1970 * 1000,
      "activeSec": localActiveSec.rounded(),
      "plannedSec": localPlannedSec,
      "completed": completed,
    ])
  }

  func stop() {
    WatchTiming.shared.commit()
    if isLocal { finishLocal(completed: localCompleted) }
    localCompleted = false
    cancelTimers()
    generation += 1
    params = nil
    active = false
    paused = false
    endDate = nil
    pausedAt = nil
    pausedRemainingSec = 0
    title = ""
    ackedCurrentStart = false
    RuntimeSessionManager.shared.release(.state)
  }

  // MARK: Knoppen op het horloge — telefoon is de bron van waarheid

  func requestPauseOrResume() {
    if isLocal {
      if paused {
        localSegmentStart = Date()
        resumeLocally()
      } else {
        closeSegment()
        pause()
      }
      return
    }
    let action = paused ? "resume" : "pause"
    PhoneConnector.shared.send(
      ["type": "watch_action", "action": action, "kind": "bracelet"],
      onUndeliverable: { [weak self] in
        /* Telefoon nu niet bereikbaar: lokaal toepassen, zodat de pols
           niet blijft tikken (of stil blijft) tot de wachtrij aankomt. De
           telefoon stuurt daarna zelf de juiste state-berichten. */
        guard let self = self else { return }
        if action == "pause" { self.pause() } else { self.resumeLocally() }
      }
    )
  }

  func requestStop() {
    if isLocal {
      stop()
      return
    }
    PhoneConnector.shared.send(
      ["type": "watch_action", "action": "stop", "kind": "bracelet"],
      onUndeliverable: { [weak self] in self?.stop() }
    )
  }

  private func resumeLocally() {
    guard active, paused, let p = params, let pausedAt = pausedAt else { return }
    let pausedFor = Date().timeIntervalSince(pausedAt)
    let curve = pausedFor > Rhythm.resumeWindowSec ? 0 : pausedCurveSec
    play(p, curveOffsetSec: curve, remainingSec: pausedRemainingSec)
  }

  // MARK: Ritme

  private func wallDate(forCurve t: Double) -> Date {
    anchor.addingTimeInterval(t - offsetSec)
  }

  /* 1 nov 2026 (operator, iOS build 69: "seconden lopen gelijk, maar de haptic lijkt een fractie van een seconde later te komen dan op de
     telefoon"): het horloge riep de tik aan OP het slagmoment, en de Taptic Engine heeft daarna nog tijd nodig voor je hem voelt. De telefoon
     houdt wel rekening met zijn eigen opstarttijd (IOS_FIRST_BEAT_MS / SOUND_LEAD_MS in bracelet-haptics.ts), het horloge niet. Zoals op de
     Galaxy Watch (WearStateSessionService, motor ~190 ms na de aanroep → voelbare tik ≈ +60 ms na het ritmemoment, waar ook de puls op het
     telefoonscherm piekt) wordt de tik nu zoveel VÓÓR het slagmoment aangeroepen. Startwaarde, op gevoel bij te stellen: hoger = pols vroeger. */
  /* 2 nov 2026 (operator op build 75: "bij Sleep loopt de pulse iets vooruit"): 0,10 → 0,05 s. */
  static let hapticLeadSec: Double = 0.05
  /* 2 nov 2026: op build 83 voelde de operator de tikken weer gelijk met de telefoon (de achterstand kwam van het verkeerde tijdstempel,
     opgelost in WatchBreathModule.sendStateStart). Daarom dezelfde voorsprong als Breathwork; apart gehouden om later bij te stellen. */
  static let stateHapticLeadSec: Double = 0.05

  private func scheduleNextBeat(gen: Int) {
    guard gen == generation, let p = params else { return }
    /* Valt de volgende slag op of na het einde → eind-signaal. */
    if nextBeatT - offsetSec >= remainingSec {
      scheduleEndSignal(at: wallDate(forCurve: nextBeatT), gen: gen)
      return
    }
    beatTimer = schedule(at: wallDate(forCurve: nextBeatT).addingTimeInterval(-Self.stateHapticLeadSec)) { [weak self] in
      self?.fireBeat(gen: gen, params: p)
    }
  }

  private func fireBeat(gen: Int, params p: StateParams) {
    guard gen == generation else { return }
    let now = Date()
    /* Zo ver achter dat de sessie intussen voorbij is: geen verloren slag
       meer, meteen het eind-signaal. */
    if now >= anchor.addingTimeInterval(remainingSec) {
      scheduleEndSignal(at: now, gen: gen)
      return
    }
    /* Achterstand (app was even niet aan de beurt): stil doorspringen naar
       de slag van nu i.p.v. een salvo. */
    var beat = p.beatAt(nextBeatT)
    while wallDate(forCurve: nextBeatT + beat.cycleMs / 1000) < now,
      nextBeatT + beat.cycleMs / 1000 - offsetSec < remainingSec {
      nextBeatT += beat.cycleMs / 1000
      beat = p.beatAt(nextBeatT)
    }
    let beatDate = wallDate(forCurve: nextBeatT)
    WatchTiming.shared.record(planned: beatDate.addingTimeInterval(-Self.stateHapticLeadSec))
    /* Trilsterkte van het horloge (19 okt 2026, WatchSettings). */
    WatchSettings.shared.play(.beat)
    lastLubDate = beatDate
    lastCycleMs = beat.cycleMs
    beats.send(true)
    if playDub && WatchSettings.shared.playsDub {
      dubTimer = schedule(at: beatDate.addingTimeInterval(beat.dubAt / 1000 - Self.stateHapticLeadSec)) { [weak self] in
        guard let self = self, gen == self.generation else { return }
        /* 2 nov 2026: dub = het lichte .click, exact zoals build 75 (de operator: in de sessie klopt het zo). */
        WKInterfaceDevice.current().play(WatchSettings.shared.dubTap)
        self.beats.send(false)
      }
    }
    nextBeatT += beat.cycleMs / 1000
    scheduleNextBeat(gen: gen)
  }

  private func scheduleEndSignal(at lastBeatEnd: Date, gen: Int) {
    /* Nooit in het verleden: anders vuren de drie tikken (na een
       achterstand) tegelijk als één klont. */
    let start = max(lastBeatEnd.addingTimeInterval(Rhythm.endSilenceMs / 1000), Date())
    for (i, offsetMs) in Rhythm.endTapOffsetsMs.enumerated() {
      let type = Rhythm.endTapTypes[i]
      endTimers.append(schedule(at: start.addingTimeInterval(offsetMs / 1000)) { [weak self] in
        guard let self = self, gen == self.generation else { return }
        WKInterfaceDevice.current().play(type)
      })
    }
    let doneAt = start.addingTimeInterval(((Rhythm.endTapOffsetsMs.last ?? 0) + Rhythm.endTailMs) / 1000)
    endTimers.append(schedule(at: doneAt) { [weak self] in
      guard let self = self, gen == self.generation else { return }
      /* Natuurlijk einde: de telefoon stuurt geen stop (protocol). */
      self.localCompleted = true
      self.stop()
    })
  }

  /** Eenmalige Timer op een absolute datum, in de main run loop (ook
   *  tijdens scrollen/tracking: .common). */
  private func schedule(at date: Date, _ block: @escaping () -> Void) -> Timer {
    let timer = Timer(fire: max(date, Date()), interval: 0, repeats: false) { _ in block() }
    timer.tolerance = 0.005
    RunLoop.main.add(timer, forMode: .common)
    return timer
  }

  private func cancelTimers() {
    ackTimer?.invalidate()
    ackTimer = nil
    beatTimer?.invalidate()
    beatTimer = nil
    dubTimer?.invalidate()
    dubTimer = nil
    endTimers.forEach { $0.invalidate() }
    endTimers.removeAll()
  }

  // MARK: Ack naar de telefoon

  /** Enkel ack'en als de runtime-sessie ECHT loopt: anders zou de telefoon
   *  zijn eigen trilling stilleggen terwijl het horloge bij de eerste
   *  pols-omlaag geschorst wordt — en dan voelt niemand nog iets. */
  private func ackIfRuntimeRunning() {
    guard !isLocal, active, !paused, !ackedCurrentStart, RuntimeSessionManager.shared.isRunning else { return }
    ackedCurrentStart = true
    PhoneConnector.shared.sendLive(["type": "state_ack", "playing": true])
  }

  /** 15 okt 2026 (zoals de Galaxy Watch): elke 10 s bevestigen dat het
   *  horloge nog speelt. Blijft dat 25 s uit (app geschorst, batterij leeg,
   *  runtime kwijt), dan neemt de iPhone het ritme weer zelf over. */
  private func startAckLoop() {
    ackTimer?.invalidate()
    let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
      guard let self = self, !self.isLocal, self.active, !self.paused, self.ackedCurrentStart,
        RuntimeSessionManager.shared.isRunning else { return }
      PhoneConnector.shared.sendLive(["type": "state_ack", "playing": true])
    }
    timer.tolerance = 0.5
    RunLoop.main.add(timer, forMode: .common)
    ackTimer = timer
  }

  private func runtimeChanged(_ running: Bool) {
    if running {
      ackIfRuntimeRunning()
    } else if active && ackedCurrentStart {
      /* Runtime kwijt (bv. na een uur): het protocol heeft nog geen
         telefoon-reactie hierop; de brug negeert `false`. Wel al melden,
         zodat de telefoon dit later kan oppakken. */
      ackedCurrentStart = false
      PhoneConnector.shared.sendLive(["type": "state_ack", "playing": false])
    }
  }

  private func number(_ value: Any?) -> Double? {
    (value as? NSNumber)?.doubleValue
  }
}

extension Color {
  /** "#RRGGBB" of "RRGGBB". */
  init?(hex: String) {
    var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
    self.init(
      red: Double((v >> 16) & 0xFF) / 255,
      green: Double((v >> 8) & 0xFF) / 255,
      blue: Double(v & 0xFF) / 255
    )
  }
}
