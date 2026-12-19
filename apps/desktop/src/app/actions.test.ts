import { describe, expect, it, vi } from "@effect/vitest"
import { Deferred, Effect, Fiber, Layer, Logger, Option } from "effect"
import { TestClock } from "effect/testing"
import { CoreError, StorageError } from "@/core/errors"
import { KeyValueStore, Preferences, PreferencesLive } from "@/core/preferences"
import { defaultSettings, type PacingStats } from "@/core/schema"
import { makeLogger } from "@/core/logging"
import * as actions from "./actions"
import { profileSettings } from "./profiles"
import { accountId, credentials, fakeCore, pairedPs5, picture, prefsLayer, ps5, psnCredentials, psnPs5, status, storedPrefs, type StoredPrefs } from "./testing"

const setup = (core = fakeCore(), prefs: StoredPrefs = {}) => ({ core, layer: Layer.mergeAll(core.layer, prefsLayer(prefs)) })

describe("account", () => {
  it.effect("saves a valid pasted account ID and loads it back", () => {
    const { layer } = setup()
    return Effect.gen(function* () {
      expect(yield* actions.saveAccountId(`  ${accountId} `)).toBe(accountId)
      expect(yield* actions.loadAccount).toEqual(Option.some(accountId))
      yield* actions.signOut
      expect(yield* actions.loadAccount).toEqual(Option.none())
    }).pipe(Effect.provide(layer))
  })

  it.effect("signing out also forgets the PSN sign-in kept for internet play", () => {
    const { core, layer } = setup()
    core.state.psnSignedIn = true
    return Effect.gen(function* () {
      expect(yield* actions.internetReady).toBe(true)
      yield* actions.signOut
      expect(yield* actions.internetReady).toBe(false)
    }).pipe(Effect.provide(layer))
  })

  it.effect("keeps the account when the native sign-out fails", () => {
    const { layer } = setup(fakeCore({ psnSignOut: Effect.fail(new CoreError({ command: "psn_sign_out", message: "keychain" })) }), { accountId })
    return Effect.gen(function* () {
      const error = yield* Effect.flip(actions.signOut)
      expect(error.message).toBe("keychain")
      expect(yield* actions.loadAccount).toEqual(Option.some(accountId)) // still signed in, as the UI says
    }).pipe(Effect.provide(layer))
  })

  it.effect("rejects an invalid account ID", () => {
    const { layer } = setup()
    return Effect.gen(function* () {
      const error = yield* Effect.flip(actions.saveAccountId("nope"))
      expect(error._tag).toBe("ValidationError")
      expect(error.message).toMatch(/8 bytes/)
    }).pipe(Effect.provide(layer))
  })

  it.effect("opens PSN sign-in and handles its result", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      yield* actions.signIn
      expect(core.counts.psnLogin).toBe(1)
      expect(yield* actions.receivePsnAccount({ accountId })).toBe(accountId)
      const error = yield* Effect.flip(actions.receivePsnAccount({ error: "denied" }))
      expect(error).toEqual(
        new actions.SignInFailed({
          message: "PSN sign-in failed: denied. Sign in with PlayStation again, and check that this Mac is online.",
        }),
      )
      // Sony's reason may end with a period of its own.
      const ended = yield* Effect.flip(actions.receivePsnAccount({ error: "Bad code." }))
      expect(ended.message).toBe("PSN sign-in failed: Bad code. Sign in with PlayStation again, and check that this Mac is online.")
    }).pipe(Effect.provide(layer))
  })

  it.effect("subscribes to PSN events until interrupted", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const seen: unknown[] = []
      const fiber = yield* Effect.forkChild(actions.onPsnAccount((event) => seen.push(event)))
      yield* Effect.yieldNow
      expect(core.psnListeners()).toBe(1)
      core.emitPsn({ accountId })
      expect(seen).toEqual([{ accountId }])
      yield* Fiber.interrupt(fiber)
      expect(core.psnListeners()).toBe(0)
    }).pipe(Effect.provide(layer))
  })
})

describe("consoles", () => {
  it.effect("scans and refreshes saved addresses", () => {
    const { layer } = setup(fakeCore(), {
      paired: [{ ...pairedPs5, credentials: { ...credentials, address: "10.0.0.9" } }],
    })
    return Effect.gen(function* () {
      const result = yield* actions.scan
      expect(result.discovered).toEqual([ps5])
      expect(result.paired["HOST1"]?.credentials.address).toBe("192.168.0.40")
      expect(yield* actions.loadPaired).toEqual(result.paired)
    }).pipe(Effect.provide(layer))
  })

  it.effect("asks a saved console IP directly in every Connect mode", () =>
    Effect.forEach(["auto", "local", "internet"] as const, (connection) => {
      const core = fakeCore({
        discover: Effect.succeed([]),
        discoverAt: vi.fn(() => Effect.succeed([{ ...ps5, address: "10.0.1.5" }])),
      })
      const { layer } = setup(core, { settings: { ...defaultSettings, connection, consoleAddress: " 10.0.1.5 " } })
      return Effect.gen(function* () {
        const result = yield* actions.scan
        expect(core.service.discoverAt).toHaveBeenCalledWith("10.0.1.5")
        expect(result.discovered).toEqual([{ ...ps5, address: "10.0.1.5" }])
      }).pipe(Effect.provide(layer))
    }))

  it.effect("asks no address directly when none is saved", () => {
    const core = fakeCore()
    const { layer } = setup(core)
    return Effect.gen(function* () {
      yield* actions.scan
      expect(core.service.discoverAt).not.toHaveBeenCalled()
    }).pipe(Effect.provide(layer))
  })

  it.effect("polls discovery every 5 s and reports failures", () => {
    let fail = false
    const core = fakeCore({
      discover: Effect.suspend(() =>
        fail ? Effect.fail(new CoreError({ command: "discover", message: "no network" })) : Effect.succeed([ps5]),
      ),
    })
    const { layer } = setup(core)
    return Effect.gen(function* () {
      const outcomes: actions.ScanOutcome[] = []
      const fiber = yield* Effect.forkChild(actions.pollDiscovery((outcome) => outcomes.push(outcome)))
      yield* Effect.yieldNow
      expect(outcomes).toHaveLength(1)
      expect(outcomes[0]).toMatchObject({ ok: true, discovered: [ps5] })
      fail = true
      yield* TestClock.adjust("5 seconds")
      expect(outcomes).toHaveLength(2)
      expect(outcomes[1]).toEqual({ ok: false, message: "Discovery failed: no network" })
      yield* Fiber.interrupt(fiber)
    }).pipe(Effect.provide(layer))
  })

  it.effect("pairs with the stored account and saves the console", () => {
    const { core, layer } = setup(fakeCore(), { accountId })
    return Effect.gen(function* () {
      const paired = yield* actions.pair(ps5, "12345678")
      expect(core.service.pair).toHaveBeenCalledWith({ console: ps5, accountId, pin: "12345678" })
      expect(paired["HOST1"]).toEqual(pairedPs5)
      // Reports now scrub its name and IDs too.
      expect(core.service.reportsConfigure).toHaveBeenLastCalledWith({ auto: false, redact: ["HOST1", "Living Room", "a1b2c3d4e5f6"] })
    }).pipe(Effect.provide(layer))
  })

  it.effect("names a paired console after the discovered name when it has no nickname", () => {
    const core = fakeCore({ pair: () => Effect.succeed({ ...credentials, nickname: "" }) })
    const { layer } = setup(core)
    return Effect.gen(function* () {
      const paired = yield* actions.pair(ps5, "12345678")
      expect(paired["HOST1"]?.name).toBe("Living Room")
    }).pipe(Effect.provide(layer))
  })

  it.effect("pairs through PSN and keeps the console under its MAC until it's found at home", () => {
    const { core, layer } = setup(fakeCore(), { accountId })
    return Effect.gen(function* () {
      const stages: string[] = []
      const paired = yield* actions.pairThroughPsn(psnPs5, undefined, (stage) => stages.push(stage))
      expect(core.service.pairPsn).toHaveBeenCalledWith({ duid: "aa", accountId }, expect.any(Function))
      expect(stages).toEqual(["linking", "registering"])
      // Discovery's host ID is the MAC in hex: the console merges with this pairing once it's found.
      expect(paired["F8461CA1B2C3"]).toEqual({ hostId: "F8461CA1B2C3", name: "Living Room", credentials: psnCredentials, psnDuid: "aa" })
      expect(core.service.reportsConfigure).toHaveBeenLastCalledWith({
        auto: false,
        redact: ["F8461CA1B2C3", "Living Room", "aa", "f8:46:1c:a1:b2:c3"],
      })
      // Found on the home network later: the scan fills in its address.
      core.state.discovered = [{ ...ps5, hostId: "F8461CA1B2C3" }]
      const { paired: after } = yield* actions.scan
      expect(after["F8461CA1B2C3"]?.credentials.address).toBe("192.168.0.40")
    }).pipe(Effect.provide(layer))
  })

  it.effect("pairs through PSN a console found at home under its host ID and address", () => {
    const core = fakeCore({ pairPsn: () => Effect.succeed({ ...psnCredentials, nickname: "" }) })
    const { layer } = setup(core, { accountId })
    return Effect.gen(function* () {
      const paired = yield* actions.pairThroughPsn(psnPs5, ps5, () => undefined)
      expect(paired["HOST1"]).toEqual({ ...pairedPs5, credentials: { ...psnCredentials, nickname: "", address: "192.168.0.40" }, psnDuid: "aa" })
    }).pipe(Effect.provide(layer))
  })

  it.effect("saves nothing when pairing through PSN fails", () => {
    const failure = new CoreError({ command: "pair_psn", message: "The PS5 didn't accept pairing through PSN." })
    const { layer } = setup(fakeCore({ pairPsn: () => Effect.fail(failure) }), { accountId })
    return Effect.gen(function* () {
      expect(yield* Effect.flip(actions.pairThroughPsn(psnPs5, undefined, () => undefined))).toBe(failure)
      expect(yield* actions.loadPaired).toEqual({})
    }).pipe(Effect.provide(layer))
  })

  it.effect("passes an empty account when signed out", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      yield* actions.pair(ps5, "12345678")
      expect(core.service.pair).toHaveBeenCalledWith({ console: ps5, accountId: "", pin: "12345678" })
    }).pipe(Effect.provide(layer))
  })

  it.effect("wakes a console and fails when the wake-up isn't sent", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      yield* actions.wake(pairedPs5)
      expect(core.service.wakeup).toHaveBeenCalledWith(credentials)
      vi.mocked(core.service.wakeup).mockReturnValueOnce(Effect.succeed(false))
      const error = yield* Effect.flip(actions.wake(pairedPs5))
      expect(error.message).toBe("Wake-up failed")
    }).pipe(Effect.provide(layer))
  })

  it.effect("forgets a console, telling reports the consoles left (the native side still scrubs it: it remembers every name)", () => {
    const { core, layer } = setup(fakeCore(), { paired: [pairedPs5], settings: { ...defaultSettings, autoReports: true } })
    return Effect.gen(function* () {
      expect(yield* actions.forget("HOST1")).toEqual({})
      expect(core.service.reportsConfigure).toHaveBeenLastCalledWith({ auto: true, redact: [] })
    }).pipe(Effect.provide(layer))
  })
})

describe("settings", () => {
  it.effect("loads settings and applies the picture settings at startup", () => {
    const core = fakeCore()
    core.state.status = status({}, false)
    const saved = { ...defaultSettings, upscaler: "bilinear" as const }
    const { layer } = setup(core, { settings: saved })
    return Effect.gen(function* () {
      expect(yield* actions.startup).toEqual({ settings: saved, capabilities: { metalfx: false, ml: false, interpolation: false, rife: false } })
      expect(core.service.setRenderParams).toHaveBeenCalledWith(picture({ upscaler: "bilinear", sharpness: 0.3, compare: false }))
      expect(core.service.setTouchpadTouches).toHaveBeenCalledWith(true)
    }).pipe(Effect.provide(layer))
  })

  it.effect("sets up reports at startup, then only when their switch changes", () => {
    const { core, layer } = setup(fakeCore(), { paired: [pairedPs5], settings: { ...defaultSettings, autoReports: true } })
    return Effect.gen(function* () {
      const { settings } = yield* actions.startup
      expect(core.service.reportsConfigure).toHaveBeenCalledWith({ auto: true, redact: ["HOST1", "Living Room", "a1b2c3d4e5f6"] })
      yield* actions.changeSettings({ ...settings, sharpness: 1 })
      expect(core.service.reportsConfigure).toHaveBeenCalledTimes(1)
      yield* actions.changeSettings({ ...settings, sharpness: 1, autoReports: false })
      expect(core.service.reportsConfigure).toHaveBeenCalledTimes(2)
      expect(core.service.reportsConfigure).toHaveBeenLastCalledWith({ auto: false, redact: ["HOST1", "Living Room", "a1b2c3d4e5f6"] })
    }).pipe(Effect.provide(layer))
  })

  it.effect("turned on then off quickly, reports end off even when the first read of the paired consoles is slow", () =>
    Effect.gen(function* () {
      // The paired consoles come from the Keychain over IPC: here the first read is slow to come back.
      const firstRead = yield* Deferred.make<boolean>()
      const data = new Map(Object.entries(storedPrefs({ paired: [pairedPs5] })))
      let consoleReads = 0
      const store = Layer.succeed(KeyValueStore, {
        get: (key) =>
          Effect.suspend(() => {
            if (key === "psrp.consoles") consoleReads += 1
            const slow = key === "psrp.consoles" && consoleReads === 1
            return Effect.andThen(slow ? Deferred.await(firstRead) : Effect.void, Effect.sync(() => Option.fromNullishOr(data.get(key))))
          }),
        set: (key, value) => Effect.sync(() => void data.set(key, value)),
        remove: (key) => Effect.sync(() => void data.delete(key)),
      })
      const core = fakeCore()
      yield* Effect.gen(function* () {
        const on = yield* Effect.forkChild(actions.changeSettings({ ...defaultSettings, autoReports: true }))
        yield* Effect.yieldNow
        const off = yield* Effect.forkChild(actions.changeSettings({ ...defaultSettings, autoReports: false }))
        yield* Effect.yieldNow
        yield* Deferred.succeed(firstRead, true)
        yield* Fiber.join(on)
        yield* Fiber.join(off)
        expect(core.service.reportsConfigure).toHaveBeenCalledTimes(2)
        expect(core.service.reportsConfigure).toHaveBeenLastCalledWith({ auto: false, redact: ["HOST1", "Living Room", "a1b2c3d4e5f6"] })
      }).pipe(Effect.provide(Layer.mergeAll(core.layer, PreferencesLive.pipe(Layer.provide(store)))))
    }),
  )

  it.effect("starts up even when reports can't be set up", () => {
    const failing = fakeCore({ reportsConfigure: () => Effect.fail(new CoreError({ command: "reports_configure", message: "no IPC" })) })
    const { layer } = setup(failing)
    return Effect.gen(function* () {
      expect((yield* actions.startup).settings).toEqual(defaultSettings)
    }).pipe(Effect.provide(layer))
  })

  it.effect("offers RIFE at startup where the renderer says it can run", () => {
    const core = fakeCore()
    const base = status({}, false)
    const pacing: PacingStats = {
      generatedFps: 0, skippedFrames: 0, missedInterpolations: 0, delayMs: 0, interpolation: "off", upscale: "metalfx", ml: "off",
      displayHz: 0, streamFps: 0, gameFps: 0, repeatedFrames: 0, wifiStalls: false,
      engine: "videoToolbox", rifeSupported: true, rifeFallback: "", rifeFallbackMs: 0,
    }
    core.state.status = { ...base, interpolationSupported: true, pacing }
    const { layer } = setup(core)
    return Effect.gen(function* () {
      expect((yield* actions.startup).capabilities).toMatchObject({ interpolation: true, rife: true })
    }).pipe(Effect.provide(layer))
  })

  it.effect("persists changes and applies the picture part to the renderer every time", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const fps30 = { ...defaultSettings, fps: 30 as const }
      yield* actions.changeSettings(fps30)
      const prefs = yield* Preferences
      expect(yield* prefs.settings).toEqual(fps30)
      expect(core.service.setRenderParams).toHaveBeenLastCalledWith(picture())
      yield* actions.changeSettings({ ...fps30, sharpness: 1 })
      expect(core.service.setRenderParams).toHaveBeenLastCalledWith(picture({ sharpness: 1 }))
      yield* actions.changeSettings({ ...fps30, touchpadTouches: false })
      expect(core.service.setTouchpadTouches).toHaveBeenLastCalledWith(false)
    }).pipe(Effect.provide(layer))
  })
})

describe("profiles", () => {
  const stored = (name: string, sharpness: number) => ({ name, settings: profileSettings({ ...defaultSettings, sharpness }) })

  it.effect("refuses to save under a built-in profile's name", () => {
    const { layer } = setup()
    return Effect.gen(function* () {
      for (const name of ["Recommended", " GTA VI "]) {
        const error = yield* Effect.flip(actions.saveProfile(name, defaultSettings))
        expect(error.message).toBe(`"${name.trim()}" is built in. Choose another name.`)
      }
      expect(yield* actions.loadProfiles).toEqual([])
    }).pipe(Effect.provide(layer))
  })

  it.effect("shows a profile saved as GTA VI before it was built in as GTA VI (saved), to pick, replace or delete", () => {
    const { layer } = setup(fakeCore(), { profiles: [stored("Desk", 0.1), stored("GTA VI", 0.6)] })
    return Effect.gen(function* () {
      const prefs = yield* Preferences
      expect((yield* actions.loadProfiles).map((p) => [p.name, p.settings.sharpness])).toEqual([["Desk", 0.1], ["GTA VI (saved)", 0.6]])
      expect((yield* prefs.profiles).map((p) => p.name)).toEqual(["Desk", "GTA VI"]) // kept as stored until a change
      // Replaced by its new name, where it was; stored under that name from then on.
      const replaced = yield* actions.saveProfile("GTA VI (saved)", { ...defaultSettings, sharpness: 0.8 })
      expect(replaced.map((p) => [p.name, p.settings.sharpness])).toEqual([["Desk", 0.1], ["GTA VI (saved)", 0.8]])
      expect(yield* prefs.profiles).toEqual(replaced)
      expect(yield* actions.deleteProfile("GTA VI (saved)")).toEqual([stored("Desk", 0.1)])
      expect(yield* prefs.profiles).toEqual([stored("Desk", 0.1)])
    }).pipe(Effect.provide(layer))
  })

  it.effect("deletes a renamed profile by its new name", () => {
    const { layer } = setup(fakeCore(), { profiles: [stored("GTA VI", 0.6)] })
    return Effect.gen(function* () {
      expect(yield* actions.deleteProfile("GTA VI (saved)")).toEqual([])
      expect(yield* actions.loadProfiles).toEqual([])
    }).pipe(Effect.provide(layer))
  })
})

describe("streaming", () => {
  it.effect("starts and stops a stream", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      yield* actions.play(pairedPs5, defaultSettings)
      expect(core.service.startStream).toHaveBeenCalledWith(credentials, {
        height: 1080,
        fps: 60,
        hevc: true,
        bitrate: 20000,
        audio: true,
        autoDowngrade: true,
        hdr: false,
      }, undefined)
      yield* actions.stop
      expect(core.counts.stopStream).toBe(1)
    }).pipe(Effect.provide(layer))
  })

  it.effect("validates and sends the login PIN", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const error = yield* Effect.flip(actions.submitLoginPin("12"))
      expect(error.message).toBe("The passcode has 4 digits")
      yield* actions.submitLoginPin(" 1234 ")
      expect(core.service.setLoginPin).toHaveBeenCalledWith("1234")
    }).pipe(Effect.provide(layer))
  })

  it.effect("subscribes to stream events until interrupted", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const seen: unknown[] = []
      const fiber = yield* Effect.forkChild(actions.onStreamEvent((event) => seen.push(event)))
      yield* Effect.yieldNow
      core.emitStream({ type: "connected" })
      expect(seen).toEqual([{ type: "connected" }])
      yield* Fiber.interrupt(fiber)
      expect(core.streamListeners()).toBe(0)
    }).pipe(Effect.provide(layer))
  })

  it.effect("notices when the picture stops while the stream goes on", () => {
    let broken = false
    let keyframes = 0
    const core = fakeCore()
    const service = core.service
    const { layer } = setup(
      fakeCore({
        rendererStatus: Effect.suspend(() =>
          broken ? Effect.fail(new CoreError({ command: "renderer_status", message: "gone" })) : service.rendererStatus,
        ),
        requestKeyframe: Effect.suspend(() => {
          keyframes++
          // A failed request doesn't stop the watch.
          return keyframes === 1 ? Effect.fail(new CoreError({ command: "request_keyframe", message: "gone" })) : Effect.void
        }),
      }),
    )
    return Effect.gen(function* () {
      let frames = 0
      core.state.status = status({ framesDecoded: frames })
      const fiber = yield* Effect.forkChild(actions.watchForStall)
      // Frames keep coming (even with a poll failing now and then): no stall.
      for (let second = 0; second < 8; second++) {
        frames += 60
        core.state.status = status({ framesDecoded: frames })
        broken = second === 3
        yield* TestClock.adjust("1 second")
      }
      broken = false
      expect(fiber.pollUnsafe()).toBeUndefined()
      expect(keyframes).toBe(0)
      // A frame stops for a moment: a keyframe is asked for once, and the count starts over with new frames.
      yield* TestClock.adjust("1 second")
      yield* TestClock.adjust("1 second")
      expect(keyframes).toBe(1)
      frames += 60
      core.state.status = status({ framesDecoded: frames })
      yield* TestClock.adjust("1 second")
      // Then none for 5 s: keyframes asked for at 1 s and 3 s, the stop reported once, and the watch ends.
      yield* TestClock.adjust("1 second")
      expect(keyframes).toBe(2)
      yield* TestClock.adjust("2 seconds")
      expect(keyframes).toBe(3)
      yield* TestClock.adjust("1 second")
      expect(fiber.pollUnsafe()).toBeUndefined()
      yield* TestClock.adjust("2 seconds")
      expect(fiber.pollUnsafe()).toBeDefined()
      expect(keyframes).toBe(3)
    }).pipe(Effect.provide(layer))
  })

  it.effect("polls stats every second, computing fps and skipping failed polls", () => {
    let broken = false
    const core = fakeCore()
    const service = core.service
    const { layer } = setup(
      fakeCore({
        rendererStatus: Effect.suspend(() =>
          broken
            ? Effect.fail(new CoreError({ command: "renderer_status", message: "gone" }))
            : service.rendererStatus,
        ),
      }),
    )
    return Effect.gen(function* () {
      const reports: string[] = []
      core.state.status = status({ framesDecoded: 0, bytesReceived: 0, width: 1920, height: 1080 })
      const rows: (readonly { readonly label: string; readonly value: string }[])[] = []
      const fiber = yield* Effect.forkChild(
        actions.pollStats((stats) => {
          reports.push(stats.line)
          rows.push(stats.rows)
        }),
      )
      yield* Effect.yieldNow
      expect(reports).toEqual(["1920×1080 · 0 fps · 0.0 Mbps · MetalFX"])
      core.state.status = status({ framesDecoded: 60, bytesReceived: 2_500_000, width: 1920, height: 1080 })
      yield* TestClock.adjust("1 second")
      expect(reports[1]).toBe("1920×1080 · 60 fps · 20.0 Mbps · MetalFX")
      expect(rows[1]?.find((row) => row.label === "Bitrate")?.value).toBe("20.0 Mbps")
      broken = true
      yield* TestClock.adjust("1 second")
      expect(reports).toHaveLength(2)
      broken = false
      yield* TestClock.adjust("1 second")
      expect(reports).toHaveLength(3)
      yield* Fiber.interrupt(fiber)
    }).pipe(Effect.provide(layer))
  })

  it.effect("shows missed pairs and skipped frames per second, not the stream's totals", () => {
    const core = fakeCore()
    const { layer } = setup(core)
    const pacing = {
      generatedFps: 45, skippedFrames: 0, missedInterpolations: 0, delayMs: 0, interpolation: "on" as const,
      upscale: "metalfx" as const, ml: "off" as const, displayHz: 120, streamFps: 60, gameFps: 30, repeatedFrames: 0, wifiStalls: false,
      engine: "videoToolbox" as const, rifeSupported: false, rifeFallback: "" as const, rifeFallbackMs: 0,
    }
    /** The totals the renderer reports now, after a long session's worth of drops. */
    const totals = (missed: number, skipped: number, active = true) => {
      core.state.status = { ...status({ width: 1920, height: 1080, active }), pacing: { ...pacing, missedInterpolations: missed, skippedFrames: skipped } }
    }
    return Effect.gen(function* () {
      const lines: string[][] = []
      totals(5000, 2000)
      const fiber = yield* Effect.forkChild(actions.pollStats((stats) => { lines.push(stats.rows.map((row) => row.inline)) }))
      yield* Effect.yieldNow
      const last = () => lines.at(-1) ?? []
      // The first reading has nothing to compare with: no rate, whatever the totals.
      expect(last()).toContain("+45 generated")
      expect(last().some((part) => part.includes("skipped"))).toBe(false)
      totals(5003, 2002)
      yield* TestClock.adjust("1 second")
      expect(last()).toContain("+45 generated (3/s missed)")
      expect(last()).toContain("2/s skipped")
      // Quiet for longer than the window: the rates go away.
      yield* TestClock.adjust("6 seconds")
      expect(last()).toContain("+45 generated")
      expect(last().some((part) => part.includes("skipped"))).toBe(false)
      // A reconnect: no stream for a poll, then the new stream's totals start low.
      totals(0, 0, false)
      yield* TestClock.adjust("1 second")
      totals(1, 0)
      yield* TestClock.adjust("1 second")
      totals(2, 0)
      yield* TestClock.adjust("1 second")
      expect(last()).toContain("+45 generated (1/s missed)")
      yield* Fiber.interrupt(fiber)
    }).pipe(Effect.provide(layer))
  })

  it.effect("passes on the Wi-Fi's stall pattern while a stream is up", () => {
    const core = fakeCore()
    const { layer } = setup(core)
    const pacing = {
      generatedFps: 0, skippedFrames: 0, missedInterpolations: 0, delayMs: 0, interpolation: "off" as const,
      upscale: "metalfx" as const, ml: "off" as const, displayHz: 60, streamFps: 60, gameFps: 0, repeatedFrames: 0,
      engine: "videoToolbox" as const, rifeSupported: false, rifeFallback: "" as const, rifeFallbackMs: 0,
    }
    return Effect.gen(function* () {
      const seen: boolean[] = []
      core.state.status = status({ width: 1920, height: 1080 })
      const fiber = yield* Effect.forkChild(actions.pollStats((stats) => { seen.push(stats.wifiStalls) }))
      yield* Effect.yieldNow
      core.state.status = { ...status({ width: 1920, height: 1080 }), pacing: { ...pacing, wifiStalls: true } }
      yield* TestClock.adjust("1 second")
      // Between two streams the renderer still holds the last one's reading: not passed on.
      core.state.status = { ...status({ active: false }), pacing: { ...pacing, wifiStalls: true } }
      yield* TestClock.adjust("1 second")
      core.state.status = { ...status({ width: 1920, height: 1080 }), pacing: { ...pacing, wifiStalls: false } }
      yield* TestClock.adjust("1 second")
      expect(seen).toEqual([false, true, false, false])
      yield* Fiber.interrupt(fiber)
    }).pipe(Effect.provide(layer))
  })
})

describe("reconnect", () => {
  it.effect("waits a stable minute before forgiving drops", () =>
    Effect.gen(function* () {
      const fiber = yield* Effect.forkChild(actions.waitUntilStable)
      yield* TestClock.adjust("59 seconds")
      expect(fiber.pollUnsafe()).toBeUndefined()
      yield* TestClock.adjust("1 second")
      yield* Fiber.join(fiber)
    }),
  )

  const settings = { ...defaultSettings, height: 720 as const }

  /** Starts a reconnect in the background and lets it reach its first start_stream. */
  const begin = Effect.gen(function* () {
    const fiber = yield* Effect.forkChild(Effect.exit(actions.reconnect(pairedPs5, settings)))
    yield* Effect.yieldNow
    return fiber
  })

  it.effect("over the internet, stops the old session and lets the console release it first", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const fiber = yield* Effect.forkChild(Effect.exit(actions.reconnect(pairedPs5, settings, "aa")))
      yield* Effect.yieldNow
      expect(core.counts.stopStream).toBe(1)
      expect(core.service.startStream).not.toHaveBeenCalled()
      yield* TestClock.adjust(actions.internetReconnectSettle)
      expect(core.service.startStream).toHaveBeenCalledWith(credentials, expect.objectContaining({ height: 720 }), "aa")
      core.emitStream({ type: "connected" })
      expect((yield* Fiber.join(fiber))._tag).toBe("Success")
    }).pipe(Effect.provide(layer))
  })

  it.effect("starts with the new settings (replacing the session) and finishes when connected", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const fiber = yield* begin
      expect(core.counts.stopStream).toBe(0) // start replaces it, keeping the last frame up
      expect(core.service.startStream).toHaveBeenCalledWith(credentials, expect.objectContaining({ height: 720 }), undefined)
      core.emitStream({ type: "quit", reason: "Stopped", error: false, kind: "stopped" }) // the replaced session: ignored
      core.emitStream({ type: "connected" })
      expect((yield* Fiber.join(fiber))._tag).toBe("Success")
      expect(core.streamListeners()).toBe(0) // unsubscribed
    }).pipe(Effect.provide(layer))
  })

  it.effect("retries while the console is busy", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const fiber = yield* begin
      core.emitStream({ type: "quit", reason: "Remote Play on Console is already in use", error: true, kind: "busy" })
      yield* Effect.yieldNow
      expect(core.service.startStream).toHaveBeenCalledTimes(1)
      yield* TestClock.adjust(actions.reconnectRetryDelay)
      expect(core.service.startStream).toHaveBeenCalledTimes(2)
      core.emitStream({ type: "connected" })
      expect((yield* Fiber.join(fiber))._tag).toBe("Success")
    }).pipe(Effect.provide(layer))
  })

  it.effect("gives up when the console stays busy", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const fiber = yield* begin
      for (let i = 0; i < 30; i++) {
        core.emitStream({ type: "quit", reason: "in use", error: true, kind: "busy" })
        yield* TestClock.adjust(actions.reconnectRetryDelay)
      }
      const exit = yield* Fiber.join(fiber)
      expect(exit).toMatchObject({ _tag: "Failure" })
      expect(String(exit)).toContain("The console is still busy")
    }).pipe(Effect.provide(layer))
  })

  it.effect("retries a console that refuses the session until it takes it (just woken)", () => {
    const { core, layer } = setup()
    const refused = "The PS5 didn't answer. Check that it's on and on the same network as this Mac."
    return Effect.gen(function* () {
      const fiber = yield* begin
      core.emitStream({ type: "quit", reason: refused, error: true, kind: "busy" })
      yield* TestClock.adjust(actions.reconnectRetryDelay)
      expect(core.service.startStream).toHaveBeenCalledTimes(2)
      core.emitStream({ type: "connected" })
      expect((yield* Fiber.join(fiber))._tag).toBe("Success")
    }).pipe(Effect.provide(layer))
  })

  it.effect("gives up on a console that keeps refusing with its own reason", () => {
    const { core, layer } = setup()
    const refused = "The PS5 didn't answer. Check that it's on and on the same network as this Mac."
    return Effect.gen(function* () {
      const fiber = yield* begin
      // Still waiting where a busy console would have been given up on (the PS5 took 31 s after PSN pairing).
      for (let i = 0; i < 25; i++) {
        core.emitStream({ type: "quit", reason: refused, error: true, kind: "busy" })
        yield* TestClock.adjust(actions.reconnectRetryDelay)
      }
      expect(core.service.startStream).toHaveBeenCalledTimes(26)
      for (let i = 0; i < 20; i++) {
        core.emitStream({ type: "quit", reason: refused, error: true, kind: "busy" })
        yield* TestClock.adjust(actions.reconnectRetryDelay)
      }
      const exit = yield* Fiber.join(fiber)
      expect(String(exit)).toContain(refused)
      expect(String(exit)).not.toContain("still busy")
    }).pipe(Effect.provide(layer))
  })

  it.effect("fails with the console's reason on an error quit", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const fiber = yield* begin
      core.emitStream({ type: "quit", reason: "Version mismatch", error: true })
      const exit = yield* Fiber.join(fiber)
      expect(String(exit)).toContain("Reconnect failed: Version mismatch")
    }).pipe(Effect.provide(layer))
  })

  it.effect("counts a login PIN request as connected", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const fiber = yield* begin
      core.emitStream({ type: "loginPin", incorrect: false })
      expect((yield* Fiber.join(fiber))._tag).toBe("Success")
    }).pipe(Effect.provide(layer))
  })

  it.effect("fails fast when the console goes to rest instead", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const fiber = yield* begin
      core.emitStream({ type: "quit", reason: "Server shutting down", error: false, kind: "final" })
      expect(String(yield* Fiber.join(fiber))).toContain("Reconnect failed: Server shutting down")
    }).pipe(Effect.provide(layer))
  })

  it.effect("fails when the console doesn't answer", () => {
    const { layer } = setup()
    return Effect.gen(function* () {
      const fiber = yield* begin
      yield* TestClock.adjust(actions.reconnectAnswerTimeout)
      expect(String(yield* Fiber.join(fiber))).toContain("The console didn't answer")
    }).pipe(Effect.provide(layer))
  })

  it.effect("fails when the stream can't be started", () => {
    const { layer } = setup(fakeCore({ startStream: () => Effect.fail(new CoreError({ command: "start_stream", message: "busy" })) }))
    return Effect.gen(function* () {
      const fiber = yield* begin
      expect(String(yield* Fiber.join(fiber))).toContain("busy")
    }).pipe(Effect.provide(layer))
  })
})

describe("wakeUntilReady", () => {
  const asleep = [{ ...ps5, state: "standby" as const }]

  it.effect("returns at once when the console is already up", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      yield* actions.wakeUntilReady(pairedPs5)
      expect(core.service.wakeup).toHaveBeenCalledTimes(1)
    }).pipe(Effect.provide(layer))
  })

  it.effect("waits until discovery sees it ready, re-sending the wake-up every few checks", () => {
    const { core, layer } = setup()
    core.state.discovered = asleep
    return Effect.gen(function* () {
      const fiber = yield* Effect.forkChild(actions.wakeUntilReady(pairedPs5))
      for (let i = 0; i < 6; i++) yield* TestClock.adjust(actions.wakePollInterval)
      expect(fiber.pollUnsafe()).toBeUndefined()
      expect(core.service.wakeup).toHaveBeenCalledTimes(2) // the first one, and again after 5 checks
      core.state.discovered = [ps5]
      yield* TestClock.adjust(actions.wakePollInterval)
      yield* Fiber.join(fiber)
    }).pipe(Effect.provide(layer))
  })

  it.effect("treats failed scans as not ready yet", () => {
    let calls = 0
    const core = fakeCore({
      discover: Effect.suspend(() =>
        ++calls === 1 ? Effect.fail(new CoreError({ command: "discover", message: "socket busy" })) : Effect.succeed([ps5]),
      ),
    })
    const { layer } = setup(core)
    return Effect.gen(function* () {
      const fiber = yield* Effect.forkChild(actions.wakeUntilReady(pairedPs5))
      yield* TestClock.adjust(actions.wakePollInterval)
      yield* Fiber.join(fiber)
      expect(calls).toBe(2)
    }).pipe(Effect.provide(layer))
  })

  it.effect("gives up with advice when the console doesn't wake", () => {
    const { core, layer } = setup()
    core.state.discovered = asleep
    return Effect.gen(function* () {
      const fiber = yield* Effect.forkChild(Effect.flip(actions.wakeUntilReady(pairedPs5)))
      yield* TestClock.adjust(actions.wakeTimeout)
      const error = yield* Fiber.join(fiber)
      expect(error.message).toBe(
          'Living Room didn\'t wake up. Check that "Stay connected to the internet" is on in its rest mode settings.',
      )
    }).pipe(Effect.provide(layer))
  })

  it.effect("fails when the wake-up can't be sent", () => {
    const { core, layer } = setup()
    vi.mocked(core.service.wakeup).mockReturnValueOnce(Effect.succeed(false))
    return Effect.gen(function* () {
      expect((yield* Effect.flip(actions.wakeUntilReady(pairedPs5))).message).toBe("Wake-up failed")
    }).pipe(Effect.provide(layer))
  })

  it.effect("plays locally when the console wakes, even with PSN available", () => {
    const { layer } = setup()
    return Effect.gen(function* () {
      expect(yield* actions.wakeUntilReady(pairedPs5, "aa")).toEqual({ via: "local" })
    }).pipe(Effect.provide(layer))
  })

  it.effect("goes through PSN at once when the wake-up can't be sent on this network", () => {
    const { core, layer } = setup()
    vi.mocked(core.service.wakeup).mockReturnValueOnce(Effect.succeed(false))
    return Effect.gen(function* () {
      expect(yield* actions.wakeUntilReady(pairedPs5, "aa")).toEqual({ via: "internet", psnDuid: "aa" })
    }).pipe(Effect.provide(layer))
  })

  it.effect("goes through PSN when the console doesn't answer the local wake-up in time", () => {
    const { core, layer } = setup()
    core.state.discovered = asleep
    vi.mocked(core.service.wakeup).mockReturnValue(Effect.succeed(true))
    return Effect.gen(function* () {
      const fiber = yield* Effect.forkChild(actions.wakeUntilReady(pairedPs5, "aa"))
      for (let i = 0; i < 4; i++) yield* TestClock.adjust(actions.wakePollInterval)
      vi.mocked(core.service.wakeup).mockReturnValue(Effect.succeed(false)) // a failed resend keeps waiting
      yield* TestClock.adjust(actions.wakeFallbackAfter)
      expect(yield* Fiber.join(fiber)).toEqual({ via: "internet", psnDuid: "aa" })
      vi.mocked(core.service.wakeup).mockReturnValue(Effect.succeed(true))
    }).pipe(Effect.provide(layer))
  })
})

describe("psnReachable", () => {
  it.effect("finds paired consoles on the PSN account when signed in for internet play", () => {
    const { core, layer } = setup()
    core.state.psnConsoles = [{ name: "Living Room", duid: "aa", remotePlay: true }]
    return Effect.gen(function* () {
      expect(yield* actions.psnReachable({ HOST1: pairedPs5 })).toEqual({}) // not signed in: not even asked
      core.state.psnSignedIn = true
      expect(yield* actions.psnReachable({ HOST1: pairedPs5 })).toEqual({ HOST1: "aa" })
    }).pipe(Effect.provide(layer))
  })

  it.effect("reports nothing from PSN when not signed in for internet play", () => {
    const { core, layer } = setup()
    core.state.psnConsoles = [psnPs5]
    return Effect.gen(function* () {
      const reports: actions.PsnView[] = []
      const fiber = yield* Effect.forkChild(actions.pollPsn({}, (r) => reports.push(r)))
      yield* Effect.yieldNow
      expect(reports).toEqual([{ signedIn: false, reachable: {}, consoles: [] }])
      yield* Fiber.interrupt(fiber)
    }).pipe(Effect.provide(layer))
  })

  it.effect("is empty when PSN can't be reached", () => {
    const core = fakeCore({ psnConsoles: Effect.fail(new CoreError({ command: "psn_consoles", message: "offline" })) })
    core.state.psnSignedIn = true
    const { layer } = setup(core)
    return Effect.gen(function* () {
      expect(yield* actions.psnReachable({ HOST1: pairedPs5 })).toEqual({})
    }).pipe(Effect.provide(layer))
  })
})

describe("internet play", () => {
  it.effect("plays over the internet with the console's PSN device ID", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      yield* actions.play(pairedPs5, defaultSettings, "aa")
      expect(core.service.startStream).toHaveBeenCalledWith(credentials, expect.anything(), "aa")
    }).pipe(Effect.provide(layer))
  })

  it.effect("polls which consoles PSN can reach every minute", () => {
    const { core, layer } = setup()
    core.state.psnSignedIn = true
    core.state.psnConsoles = [{ name: "Living Room", duid: "aa", remotePlay: true }]
    return Effect.gen(function* () {
      const reports: actions.PsnView[] = []
      const fiber = yield* Effect.forkChild(actions.pollPsn({ HOST1: pairedPs5 }, (r) => reports.push(r)))
      yield* Effect.yieldNow
      expect(reports).toEqual([{ signedIn: true, reachable: { HOST1: "aa" }, consoles: [{ name: "Living Room", duid: "aa", remotePlay: true }] }])
      yield* TestClock.adjust(actions.psnPollInterval)
      expect(reports).toHaveLength(2)
      yield* Fiber.interrupt(fiber)
    }).pipe(Effect.provide(layer))
  })

  it.effect("keeps the last PSN answer when a round fails", () => {
    let fail = false
    const core = fakeCore({
      psnConsoles: Effect.suspend(() =>
        fail ? Effect.fail(new CoreError({ command: "psn_consoles", message: "blip" })) : Effect.succeed([{ name: "Living Room", duid: "aa", remotePlay: true }]),
      ),
    })
    core.state.psnSignedIn = true
    const { layer } = setup(core)
    return Effect.gen(function* () {
      const reports: actions.PsnView[] = []
      const fiber = yield* Effect.forkChild(actions.pollPsn({ HOST1: pairedPs5 }, (r) => reports.push(r)))
      yield* Effect.yieldNow
      fail = true
      yield* TestClock.adjust(actions.psnPollInterval)
      expect(reports.map((r) => r.reachable)).toEqual([{ HOST1: "aa" }]) // the blip reported nothing: still reachable
      fail = false
      yield* TestClock.adjust(actions.psnPollInterval)
      expect(reports).toHaveLength(2)
      yield* Fiber.interrupt(fiber)
    }).pipe(Effect.provide(layer))
  })

  it.effect("reconnects over the internet with a longer wait for the answer", () => {
    const { core, layer } = setup()
    return Effect.gen(function* () {
      const fiber = yield* Effect.forkChild(Effect.exit(actions.reconnect(pairedPs5, defaultSettings, "aa")))
      yield* Effect.yieldNow
      yield* TestClock.adjust(actions.internetReconnectSettle)
      expect(core.service.startStream).toHaveBeenCalledWith(credentials, expect.anything(), "aa")
      yield* TestClock.adjust(actions.reconnectAnswerTimeout) // the LAN wait has passed: still waiting
      expect(fiber.pollUnsafe()).toBeUndefined()
      core.emitStream({ type: "connected" })
      expect((yield* Fiber.join(fiber))._tag).toBe("Success")
    }).pipe(Effect.provide(layer))
  })
})

describe("logging", () => {
  it.effect("logs what the app does, including stream events from their callback", () => {
    const lines: string[] = []
    const { core, layer } = setup()
    const logged = Logger.layer([makeLogger((level, line) => lines.push(`${level} ${line}`))])
    return Effect.gen(function* () {
      yield* actions.play(pairedPs5, { ...defaultSettings, bitrate: 0 }, "aa")
      const fiber = yield* Effect.forkChild(actions.onStreamEvent(() => undefined))
      yield* Effect.yieldNow
      core.emitStream({ type: "quit", reason: "The connection to the PS5 was lost.", error: true, kind: "dropped" })
      yield* Effect.yieldNow
      yield* Fiber.interrupt(fiber)
      expect(lines).toContain("Info Play Living Room over the internet: 1080p60 HEVC, auto bitrate")
      expect(lines).toContain("Warn Stream ended: The connection to the PS5 was lost. (dropped)")
    }).pipe(Effect.provide(Layer.merge(layer, logged)))
  })
})

describe("diagnostics", () => {
  it.effect("applies saved detailed logs at startup, then only when the setting changes", () => {
    const { core, layer } = setup(fakeCore(), { settings: { ...defaultSettings, detailedLogs: true } })
    return Effect.gen(function* () {
      yield* actions.startup
      expect(core.service.setDetailedLogs).toHaveBeenCalledWith(true)
      yield* actions.changeSettings({ ...defaultSettings, detailedLogs: true, sharpness: 0.5 })
      expect(core.service.setDetailedLogs).toHaveBeenCalledTimes(1) // unchanged: no call
      yield* actions.changeSettings({ ...defaultSettings, detailedLogs: false })
      expect(core.service.setDetailedLogs).toHaveBeenLastCalledWith(false)
    }).pipe(Effect.provide(layer))
  })

  it("builds a report with versions, renderer, settings and the recent log", () => {
    const report = actions.diagnosticsReport(
      { appVersion: "0.1.0", commit: "abc1234", os: "macOS 27.2", logFolder: "/logs", recentLog: "[INFO] hello" },
      { ...status(), mlSupported: true },
      defaultSettings,
    )
    expect(report.startsWith("PlayFX 0.1.0 (abc1234) on macOS 27.2\n")).toBe(true)
    expect(report).toContain("Renderer: MetalFX yes, ML super-resolution yes")
    expect(report).toContain('"upscaler":"metalfx"')
    expect(report.endsWith("Recent log:\n[INFO] hello")).toBe(true)
    expect(report).not.toContain("Reorder wait") // no stream connected
    const streaming = actions.diagnosticsReport(
      { appVersion: "0.1.0", commit: "abc1234", os: "macOS 27.2", logFolder: "/logs", recentLog: "" },
      status({ reorderWaitMs: 7.5, reorderHolesLost: 2 }),
      defaultSettings,
    )
    expect(streaming).toContain("\nReorder wait 8 ms · 0 holes filled while waiting · 0 late packets · 2 holes lost · 0 holes skipped for a full queue\n")
  })

  it.effect("reads the reorder wait every second while a stream runs", () => {
    const core = fakeCore()
    return Effect.gen(function* () {
      const lines: (string | undefined)[] = []
      const fiber = yield* Effect.forkChild(actions.pollReorderWait((line) => { lines.push(line) }))
      yield* TestClock.adjust("0 millis")
      core.state.status = status({ reorderWaitMs: 12 })
      yield* TestClock.adjust(actions.statsInterval)
      core.state.status = status()
      yield* TestClock.adjust(actions.statsInterval)
      yield* Fiber.interrupt(fiber)
      expect(lines).toEqual([undefined, "Reorder wait 12 ms · 0 holes filled while waiting · 0 late packets · 0 holes lost · 0 holes skipped for a full queue", undefined])
    }).pipe(Effect.provide(core.layer))
  })

  it.effect("copies the report to the clipboard, or says it couldn't", () => {
    const { layer } = setup()
    const writeText = vi.fn((_text: string) => Promise.resolve())
    Object.defineProperty(navigator, "clipboard", { value: { writeText }, configurable: true })
    return Effect.gen(function* () {
      yield* actions.copyDiagnostics(defaultSettings)
      expect(writeText.mock.calls[0]?.[0]).toContain("PlayFX 0.1.0")
      writeText.mockImplementationOnce(() => Promise.reject(new Error("denied")))
      const error = yield* Effect.flip(actions.copyDiagnostics(defaultSettings))
      expect(error).toMatchObject({ _tag: "ClipboardFailed" })
    }).pipe(Effect.provide(layer))
  })
})

describe("Steady Wi-Fi", () => {
  it.effect("still reports the pause when the choice can't be remembered", () => {
    const core = fakeCore()
    const full = Layer.succeed(KeyValueStore, {
      get: () => Effect.succeed(Option.none()),
      set: (key) => Effect.fail(new StorageError({ key, message: "full" })),
      remove: () => Effect.void,
    })
    return Effect.gen(function* () {
      expect(yield* actions.setPeerWifiPaused(true)).toEqual({ state: "paused", outcome: "done" })
      expect(yield* actions.loadSteadyWifi).toBe(false)
    }).pipe(Effect.provide(Layer.merge(core.layer, PreferencesLive.pipe(Layer.provide(full)))))
  })
})

