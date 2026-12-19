import { render } from "@testing-library/react"
import { Effect, Layer, Option } from "effect"
import { vi } from "vitest"
import { Core } from "@/core/core"
import { memoryStore, PreferencesLive } from "@/core/preferences"
import { TestClock } from "effect/testing"
import { makeAppRuntime, type AppRuntime } from "@/core/runtime"
import { Updater, UpdaterError, type UpdateCheck } from "@/core/updater"
import type {
  Credentials,
  DiscoveredConsole,
  PairedConsole,
  PsnAccountEvent,
  DevCommand,
  Edition,
  PeerWifiState,
  Profile,
  PsnConsole,
  RendererStatus,
  ReportsPending,
  RenderParams,
  Settings,
  StreamEvent,
} from "@/core/schema"
import { defaultSettings } from "@/core/schema"
import { App } from "./App"
import { renderParams } from "./format"
import { RuntimeProvider } from "./runtime"

// Test doubles shared by the app's tests: a scriptable Core and in-memory Preferences.

export const accountId = "AAAAAAAAAAA="

export const ps5: DiscoveredConsole = {
  address: "192.168.0.40",
  name: "Living Room",
  hostId: "HOST1",
  systemVersion: "09060008",
  runningApp: "Astro Bot",
  ps5: true,
  state: "ready",
}

export const credentials: Credentials = {
  address: "192.168.0.40",
  ps5: true,
  nickname: "Living Room",
  mac: "a1b2c3d4e5f6",
  registKey: "regist",
  rpKey: "rp",
  accountId,
}

export const pairedPs5: PairedConsole = { hostId: "HOST1", name: "Living Room", credentials }

/** A PS5 on the PSN account (Remote Play on). */
export const psnPs5: PsnConsole = { name: "Living Room", duid: "aa", remotePlay: true }

/** What pairing through PSN gives: the keys and the console's MAC, no address until it's found at home. */
export const psnCredentials: Credentials = { ...credentials, address: "", mac: "f8:46:1c:a1:b2:c3" }

/** Default picture settings with some overridden, as the renderer receives them. */
export const picture = (overrides: Partial<RenderParams> = {}): RenderParams => ({
  ...renderParams(defaultSettings),
  ...overrides,
})

export const status = (stream: Partial<RendererStatus["stream"]> = {}, metalfxSupported = true): RendererStatus => ({
  metalfxSupported,
  activeMode: "metalfx",
  gpuMs: 0,
  mlSupported: false,
  mlActive: false,
  interpolationSupported: false,
  interpolationActive: false,
  hdrActive: false,
  displayMs: 0,
  shownFps: 0,
  pacing: null,
  stream: { active: true, ...stream },
})

type CoreService = Core["Service"]

/** A Core whose replies are mutable state, recording calls and letting tests fire events. */
export const fakeCore = (overrides: Partial<CoreService> = {}) => {
  const state = {
    discovered: [ps5] as readonly DiscoveredConsole[],
    status: status(),
    fullscreen: false,
    psnSignedIn: false,
    psnConsoles: [] as readonly PsnConsole[],
    peerWifi: "active" as PeerWifiState,
    /** The edition app_info names. */
    edition: "github" as Edition,
    /** Crashes and queued errors waiting to be reported. */
    pending: { crashes: [], errors: 0 } as ReportsPending,
  }
  const counts = { discover: 0, psnLogin: 0, stopStream: 0, sleepConsole: 0, openLogsFolder: 0, openHelp: 0, openCommunity: 0, openLocalNetworkSettings: 0 }
  const streamHandlers = new Set<(event: StreamEvent) => void>()
  const psnHandlers = new Set<(event: PsnAccountEvent) => void>()
  const devHandlers = new Set<(command: DevCommand) => void>()
  const handled = (crashId: string | undefined) => {
    state.pending = { ...state.pending, crashes: state.pending.crashes.filter((c) => c.id !== crashId) }
  }
  const service: CoreService = {
    discover: Effect.sync(() => {
      counts.discover++
      return state.discovered
    }),
    pair: vi.fn<CoreService["pair"]>(() => Effect.succeed(credentials)),
    pairPsn: vi.fn<CoreService["pairPsn"]>((_request, onProgress) =>
      Effect.sync(() => {
        onProgress("linking")
        onProgress("registering")
        return psnCredentials
      }),
    ),
    wakeup: vi.fn<CoreService["wakeup"]>(() => Effect.succeed(true)),
    psnLogin: Effect.sync(() => {
      counts.psnLogin++
    }),
    psnSignedIn: Effect.sync(() => state.psnSignedIn),
    psnConsoles: Effect.sync(() => state.psnConsoles),
    psnSignOut: Effect.sync(() => {
      state.psnSignedIn = false
    }),
    startStream: vi.fn<CoreService["startStream"]>(() => Effect.void),
    discoverAt: vi.fn<CoreService["discoverAt"]>(() => Effect.succeed([])),
    stopStream: Effect.sync(() => {
      counts.stopStream++
    }),
    sleepConsole: Effect.sync(() => {
      counts.sleepConsole++
    }),
    requestKeyframe: Effect.void,
    setLoginPin: vi.fn<CoreService["setLoginPin"]>(() => Effect.void),
    setController: vi.fn<CoreService["setController"]>(() => Effect.void),
    setPointerTouch: vi.fn<CoreService["setPointerTouch"]>(() => Effect.void),
    setTouchpadTouches: vi.fn<CoreService["setTouchpadTouches"]>(() => Effect.void),
    keyboardSetText: vi.fn<CoreService["keyboardSetText"]>(() => Effect.void),
    keyboardDone: vi.fn<CoreService["keyboardDone"]>(() => Effect.void),
    setMicrophone: vi.fn<CoreService["setMicrophone"]>(() => Effect.void),
    peerWifiStatus: Effect.sync(() => state.peerWifi),
    // Pausing as if the password were given.
    setPeerWifiPaused: vi.fn<CoreService["setPeerWifiPaused"]>((paused) =>
      Effect.sync(() => {
        state.peerWifi = paused ? "paused" : "active"
        return { state: state.peerWifi, outcome: "done" as const }
      }),
    ),
    audioDevices: Effect.succeed([
      { uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers" },
      { uid: "AirPods", name: "AirPods Pro" },
    ]),
    setAudioOutput: vi.fn<CoreService["setAudioOutput"]>(() => Effect.void),
    secretGet: () => Effect.succeed(Option.none()),
    secretSet: () => Effect.void,
    secretRemove: () => Effect.void,
    setRenderParams: vi.fn<CoreService["setRenderParams"]>(() => Effect.void),
    setDetailedLogs: vi.fn<CoreService["setDetailedLogs"]>(() => Effect.void),
    openLogsFolder: Effect.sync(() => {
      counts.openLogsFolder++
    }),
    openHelp: Effect.sync(() => {
      counts.openHelp++
    }),
    openCommunity: Effect.sync(() => {
      counts.openCommunity++
    }),
    openLocalNetworkSettings: Effect.sync(() => {
      counts.openLocalNetworkSettings++
    }),
    appInfo: Effect.sync(() => ({
      appVersion: "0.1.0",
      commit: state.edition === "appStore" ? "abc1234, App Store" : "abc1234",
      os: "macOS 27.2",
      edition: state.edition,
    })),
    setPlaying: vi.fn<CoreService["setPlaying"]>(() => Effect.void),
    diagnostics: Effect.sync(() => ({
      appVersion: "0.1.0",
      commit: "abc1234",
      os: "macOS 27.2",
      logFolder: "/Users/me/Library/Logs/dev.deblanco.playfx",
      recentLog: "[INFO] Stream connected",
    })),
    fullscreenState: Effect.sync(() => state.fullscreen),
    toggleFullscreen: Effect.sync(() => {
      state.fullscreen = !state.fullscreen
      return state.fullscreen
    }),
    rendererStatus: Effect.sync(() => state.status),
    reportsConfigure: vi.fn<CoreService["reportsConfigure"]>(() => Effect.void),
    reportsPending: Effect.sync(() => state.pending),
    // The preview says what it's of, so tests can tell which one shows.
    reportPreview: vi.fn<CoreService["reportPreview"]>((request) =>
      Effect.succeed(JSON.stringify({ schema: 1, ...request }, null, 2)),
    ),
    // A crash sent or dismissed is no longer pending.
    reportSend: vi.fn<CoreService["reportSend"]>((request, _payload) =>
      Effect.sync(() => {
        handled(request.crashId)
        return "report-1"
      }),
    ),
    reportDismiss: vi.fn<CoreService["reportDismiss"]>((crashId) => Effect.sync(() => { handled(crashId) })),
    onStreamEvent: (handler) =>
      Effect.sync(() => {
        streamHandlers.add(handler)
        return () => streamHandlers.delete(handler)
      }),
    onPsnAccount: (handler) =>
      Effect.sync(() => {
        psnHandlers.add(handler)
        return () => psnHandlers.delete(handler)
      }),
    onDevControl: (handler) =>
      Effect.sync(() => {
        devHandlers.add(handler)
        return () => devHandlers.delete(handler)
      }),
    ...overrides,
  }
  return {
    service,
    state,
    counts,
    layer: Layer.succeed(Core, service),
    streamListeners: () => streamHandlers.size,
    psnListeners: () => psnHandlers.size,
    // Like Tauri, a listener added while an event is being delivered doesn't receive that event.
    emitStream: (event: StreamEvent) => {
      for (const handler of [...streamHandlers]) handler(event)
    },
    emitPsn: (event: PsnAccountEvent) => {
      for (const handler of psnHandlers) handler(event)
    },
    emitDev: (command: DevCommand) => {
      for (const handler of [...devHandlers]) handler(command)
    },
  }
}

export type FakeCore = ReturnType<typeof fakeCore>

type UpdaterService = Updater["Service"]

/** An Updater whose check answers from mutable state, recording calls. By default PlayFX is up to date;
 * `install` reports 42% and succeeds. */
export const fakeUpdater = (overrides: Partial<UpdaterService> = {}) => {
  const state = {
    check: { status: "upToDate", currentVersion: "0.1.0" } as UpdateCheck,
    checkError: undefined as string | undefined,
  }
  const calls = { checks: [] as boolean[], installs: 0, restarts: 0, opened: [] as string[] }
  const service: UpdaterService = {
    check: (automatic) =>
      Effect.suspend(() => {
        calls.checks.push(automatic)
        return state.checkError === undefined ? Effect.succeed(state.check) : Effect.fail(new UpdaterError({ message: state.checkError }))
      }),
    install: (onProgress) =>
      Effect.sync(() => {
        calls.installs++
        onProgress(42)
      }),
    restart: Effect.sync(() => {
      calls.restarts++
    }),
    openReleasePage: (version) =>
      Effect.sync(() => {
        calls.opened.push(version)
      }),
    ...overrides,
  }
  return { service, state, calls, layer: Layer.succeed(Updater, service) }
}

export type FakeUpdater = ReturnType<typeof fakeUpdater>

export interface StoredPrefs {
  readonly accountId?: string
  readonly paired?: readonly PairedConsole[]
  readonly settings?: Settings
  /** Steady Wi-Fi left on last time. */
  readonly steadyWifi?: boolean
  /** Saved settings profiles. */
  readonly profiles?: readonly Profile[]
  /** The release put off with "Later". */
  readonly dismissedUpdate?: string
}

/** localStorage contents for `memoryStore`. */
export const storedPrefs = ({ accountId: id, paired, settings, steadyWifi, profiles, dismissedUpdate }: StoredPrefs = {}): Record<string, string> => ({
  ...(id === undefined ? {} : { "psrp.accountId": id }),
  ...(paired === undefined ? {} : { "psrp.consoles": JSON.stringify(Object.fromEntries(paired.map((p) => [p.hostId, p]))) }),
  ...(settings === undefined ? {} : { "psrp.settings": JSON.stringify(settings) }),
  ...(steadyWifi === undefined ? {} : { "psrp.steadyWifi": JSON.stringify(steadyWifi) }),
  ...(profiles === undefined ? {} : { "psrp.profiles": JSON.stringify(profiles) }),
  ...(dismissedUpdate === undefined ? {} : { "psrp.dismissedUpdate": JSON.stringify(dismissedUpdate) }),
})

export const prefsLayer = (prefs: StoredPrefs = {}) => PreferencesLive.pipe(Layer.provide(memoryStore(storedPrefs(prefs))))

export interface TestOptions {
  /** The app's time only moves with `TestClock.adjust` (for timeouts measured in seconds). */
  readonly testClock?: boolean
  readonly updater?: FakeUpdater
}

export const testRuntime = (core: FakeCore, prefs: StoredPrefs = {}, { testClock = false, updater = fakeUpdater() }: TestOptions = {}): AppRuntime =>
  makeAppRuntime(
    testClock
      ? Layer.mergeAll(core.layer, prefsLayer(prefs), updater.layer, TestClock.layer())
      : Layer.mergeAll(core.layer, prefsLayer(prefs), updater.layer),
  )

export const renderApp = (core: FakeCore, prefs: StoredPrefs = {}, options: TestOptions = {}) => {
  const runtime = testRuntime(core, prefs, options)
  return {
    runtime,
    ...render(
      <RuntimeProvider runtime={runtime}>
        <App />
      </RuntimeProvider>,
    ),
  }
}
