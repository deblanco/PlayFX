import { describe, expect, it, vi } from "@effect/vitest"
import { Effect, Fiber, Layer, Logger, Option } from "effect"
import { TestClock } from "effect/testing"
import { CoreError, StorageError } from "@/core/errors"
import { makeLogger } from "@/core/logging"
import { KeyValueStore, PreferencesLive } from "@/core/preferences"
import { defaultSettings, type PendingCrash } from "@/core/schema"
import * as reporting from "./reporting"
import { fakeCore, pairedPs5, prefsLayer, type StoredPrefs } from "./testing"

const setup = (core = fakeCore(), prefs: StoredPrefs = {}) => {
  const lines: string[] = []
  const logged = Logger.layer([makeLogger((level, line) => lines.push(`${level} ${line}`))])
  return { core, lines, layer: Layer.mergeAll(core.layer, prefsLayer(prefs), logged) }
}

const crash = (id: string, at: string): PendingCrash => ({ id, at, signature: "EXC_BAD_ACCESS SIGSEGV · psrp-desktop+0x1a2b3c" })

const psnPaired = {
  hostId: "f8461ca1b2c3",
  name: "Bedroom",
  credentials: { ...pairedPs5.credentials, nickname: "PS5-454", mac: "f8:46:1c:a1:b2:c3" },
  psnDuid: "0123abcd",
}

describe("what reports scrub", () => {
  it("lists the paired consoles' names and IDs, once each, leaving out empty ones", () => {
    expect(reporting.reportRedactions({})).toEqual([])
    const blank = { ...pairedPs5, hostId: "HOST2", credentials: { ...pairedPs5.credentials, nickname: " ", mac: "" } }
    expect(reporting.reportRedactions({ HOST1: pairedPs5, HOST2: blank, [psnPaired.hostId]: psnPaired })).toEqual([
      "0123abcd",
      "Bedroom",
      "HOST1",
      "HOST2",
      "Living Room",
      "PS5-454",
      "a1b2c3d4e5f6",
      "f8461ca1b2c3",
      "f8:46:1c:a1:b2:c3",
    ])
  })
})

describe("configuring reports", () => {
  it.effect("sends the saved switch and the paired consoles to scrub", () => {
    const { core, layer } = setup(fakeCore(), { paired: [pairedPs5], settings: { ...defaultSettings, autoReports: true } })
    return Effect.gen(function* () {
      yield* reporting.configureReports
      expect(core.service.reportsConfigure).toHaveBeenLastCalledWith({ auto: true, redact: ["HOST1", "Living Room", "a1b2c3d4e5f6"] })
    }).pipe(Effect.provide(layer))
  })

  it.effect("only logs a failure: reports never fail what the user did", () => {
    const failing = fakeCore({ reportsConfigure: () => Effect.fail(new CoreError({ command: "reports_configure", message: "no IPC" })) })
    const { lines, layer } = setup(failing)
    return Effect.gen(function* () {
      yield* reporting.configureReports
      expect(lines).toEqual(["Warn Couldn't set up reports: no IPC"])
    }).pipe(Effect.provide(layer))
  })

  it.effect("only logs settings it can't read", () => {
    const core = fakeCore()
    const lines: string[] = []
    const broken = Layer.succeed(KeyValueStore, {
      get: (key) => Effect.fail(new StorageError({ key, message: "unavailable" })),
      set: () => Effect.void,
      remove: () => Effect.void,
    })
    return Effect.gen(function* () {
      yield* reporting.configureReports
      expect(lines).toEqual(["Warn Couldn't set up reports: unavailable"])
      expect(core.service.reportsConfigure).not.toHaveBeenCalled()
    }).pipe(
      Effect.provide(
        Layer.mergeAll(
          core.layer,
          PreferencesLive.pipe(Layer.provide(broken)),
          Logger.layer([makeLogger((level, line) => lines.push(`${level} ${line}`))]),
        ),
      ),
    )
  })
})

describe("a report sent by hand", () => {
  it("leaves out a description of only spaces, and trims one", () => {
    expect(reporting.manualReport("  ")).toEqual({ kind: "manual" })
    expect(reporting.manualReport(" No sound after a reconnect \n")).toEqual({ kind: "manual", description: "No sound after a reconnect" })
  })

  it.effect("previews at once without a description, and once a description stays put", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const previews: string[] = []
      yield* reporting.previewManualReport("", (payload) => previews.push(payload))
      expect(previews).toHaveLength(1)
      const fiber = yield* Effect.forkChild(reporting.previewManualReport("No sound", (payload) => previews.push(payload)))
      yield* TestClock.adjust("100 millis")
      expect(previews).toHaveLength(1) // still typing, maybe
      yield* TestClock.adjust(reporting.previewSettle)
      yield* Fiber.join(fiber)
      expect(core.service.reportPreview).toHaveBeenLastCalledWith({ kind: "manual", description: "No sound" })
      expect(previews[1]).toContain('"description": "No sound"')
    }).pipe(Effect.provide(layer))
  })

  it.effect("sends it as it was shown and logs the server's ID", () => {
    const { core, lines, layer } = setup()
    return Effect.gen(function* () {
      expect(yield* reporting.sendManualReport("Stutters", "shown")).toBe("report-1")
      expect(core.service.reportSend).toHaveBeenCalledWith({ kind: "manual", description: "Stutters" }, "shown")
      expect(lines).toEqual(["Info Report sent (report-1)"])
    }).pipe(Effect.provide(layer))
  })
})

describe("crashes at launch", () => {
  it.effect("asks about nothing without pending crashes", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      expect(yield* reporting.crashPrompt).toEqual(Option.none())
      expect(core.service.reportPreview).not.toHaveBeenCalled()
    }).pipe(Effect.provide(layer))
  })

  it.effect("asks about every pending crash, latest first, with each one's report as it would be sent", () => {
    const { core, layer } = setup()
    const older = crash("PlayFX-2026-12-17-090000", "2026-12-17T09:00:00Z")
    const latest = crash("PlayFX-2026-12-18-102233", "2026-12-18T10:22:33Z")
    core.state.pending = { crashes: [older, latest], errors: 2 }
    return Effect.gen(function* () {
      const prompt = Option.getOrThrow(yield* reporting.crashPrompt)
      expect(prompt.latest).toEqual(latest)
      expect(prompt.crashes.map((c) => c.crash)).toEqual([latest, older])
      expect(vi.mocked(core.service.reportPreview).mock.calls).toEqual([
        [{ kind: "crash", crashId: latest.id }],
        [{ kind: "crash", crashId: older.id }],
      ])
      expect(prompt.crashes[1]?.payload).toContain(older.id)
      // Every report that Send sends is shown.
      const shown = reporting.promptPayloads(prompt)
      expect(shown).toContain(latest.id)
      expect(shown).toContain(older.id)
    }).pipe(Effect.provide(layer))
  })

  it.effect("asks about nothing when the crashes can't be read, only logging it", () => {
    const { lines, layer } = setup(fakeCore({ reportsPending: Effect.fail(new CoreError({ command: "reports_pending", message: "unreadable" })) }))
    return Effect.gen(function* () {
      expect(yield* reporting.crashPrompt).toEqual(Option.none())
      expect(lines).toEqual(["Warn Couldn't read the crash reports: unreadable"])
    }).pipe(Effect.provide(layer))
  })

  it.effect("sends each crash as it was shown, stopping at the first that fails", () => {
    const a = { crash: crash("a", "2026-12-18T10:00:00Z"), payload: "report a" }
    const b = { crash: crash("b", "2026-12-17T10:00:00Z"), payload: "report b" }
    const { core, lines, layer } = setup()
    return Effect.gen(function* () {
      yield* reporting.sendCrashes([a, b])
      expect(core.service.reportSend).toHaveBeenNthCalledWith(1, { kind: "crash", crashId: "a" }, "report a")
      expect(core.service.reportSend).toHaveBeenNthCalledWith(2, { kind: "crash", crashId: "b" }, "report b")
      expect(lines).toEqual(["Info Crash report sent (report-1)", "Info Crash report sent (report-1)"])
      vi.mocked(core.service.reportSend).mockClear()
      vi.mocked(core.service.reportSend).mockReturnValueOnce(Effect.fail(new CoreError({ command: "report_send", message: "Couldn't send the report: offline" })))
      const error = yield* Effect.flip(reporting.sendCrashes([a, b]))
      expect(error.message).toBe("Couldn't send the report: offline")
      expect(core.service.reportSend).toHaveBeenCalledTimes(1)
    }).pipe(Effect.provide(layer))
  })

  it.effect("dismisses every crash", () => {
    const a = crash("a", "2026-12-18T10:00:00Z")
    const b = crash("b", "2026-12-17T10:00:00Z")
    const { core, lines, layer } = setup()
    core.state.pending = { crashes: [a, b], errors: 0 }
    return Effect.gen(function* () {
      yield* reporting.dismissCrashes([a, b])
      expect(vi.mocked(core.service.reportDismiss).mock.calls).toEqual([["a"], ["b"]])
      expect(core.state.pending.crashes).toEqual([])
      expect(lines).toEqual(["Info Crash reports not sent (2)"])
    }).pipe(Effect.provide(layer))
  })

  it("says when it crashed, and how many times", () => {
    expect(reporting.crashTime("2026-12-18T10:22:33Z", "en-GB", "UTC")).toBe("18 Dec 2026, 10:22")
    expect(reporting.crashTime("yesterday")).toBe("yesterday")
    const latest = crash("b", "2026-12-18T10:22:33Z")
    const shown = (c: PendingCrash) => ({ crash: c, payload: "" })
    const one = { latest, crashes: [shown(latest)] }
    expect(reporting.crashLine(one, "en-GB", "UTC")).toBe("It quit on 18 Dec 2026, 10:22.")
    expect(reporting.crashLine({ ...one, crashes: [shown(latest), shown(crash("a", "2026-12-17T10:00:00Z"))] }, "en-GB", "UTC")).toBe(
      "It quit on 18 Dec 2026, 10:22, and 1 more time before.",
    )
    expect(reporting.crashLine({ ...one, crashes: [shown(latest), shown(latest), shown(latest)] }, "en-GB", "UTC")).toBe(
      "It quit on 18 Dec 2026, 10:22, and 2 more times before.",
    )
  })
})
