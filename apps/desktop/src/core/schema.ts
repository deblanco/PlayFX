import { Effect, Schema } from "effect"

// Everything that crosses the native boundary or localStorage is described here once;
// TypeScript types are derived from these schemas.

export const ConsoleState = Schema.Literals(["ready", "standby", "unknown"])
export type ConsoleState = typeof ConsoleState.Type

export const DiscoveredConsole = Schema.Struct({
  address: Schema.String,
  name: Schema.String,
  hostId: Schema.String,
  systemVersion: Schema.String,
  runningApp: Schema.optionalKey(Schema.String),
  ps5: Schema.Boolean,
  state: ConsoleState,
})
export type DiscoveredConsole = typeof DiscoveredConsole.Type

export const DiscoveredConsoles = Schema.Array(DiscoveredConsole)

/** Pairing result: everything needed to stream later. Stays on this machine. */
export const Credentials = Schema.Struct({
  address: Schema.String,
  ps5: Schema.Boolean,
  nickname: Schema.String,
  mac: Schema.String,
  registKey: Schema.String,
  rpKey: Schema.String,
  accountId: Schema.String,
})
export type Credentials = typeof Credentials.Type

export const PairedConsole = Schema.Struct({
  hostId: Schema.String,
  name: Schema.String,
  credentials: Credentials,
  /** The console's PSN device ID, kept when it was paired through PSN (else matched by name). */
  psnDuid: Schema.optionalKey(Schema.String),
})
export type PairedConsole = typeof PairedConsole.Type

export const PairedConsoles = Schema.Record(Schema.String, PairedConsole)
export type PairedConsoles = typeof PairedConsoles.Type

export const Resolution = Schema.Literals([540, 720, 1080])
export const Fps = Schema.Literals([30, 60])
export const Upscaler = Schema.Literals(["metalfx", "bilinear"])
export type Upscaler = typeof Upscaler.Type

/** Video bitrates offered, in kbps; 0 lets the console pick its default for the resolution. */
export const bitrates = [0, 10000, 15000, 20000, 30000, 40000, 50000] as const
export const Bitrate = Schema.Literals(bitrates)
export type Bitrate = typeof Bitrate.Type

/** A setting added after the first release: settings saved before it existed decode with `value`. */
const since = <S extends Schema.Top>(schema: S, value: S["Encoded"]) =>
  schema.pipe(Schema.withDecodingDefaultKey(Effect.succeed(value)))

/** A filter strength: 0 = off … 1 = strongest. */
export const Strength = Schema.Number.check(Schema.isBetween({ minimum: 0, maximum: 1 }))

/** YCbCr → RGB matrix; "auto" uses what the stream signals (the PS5 sends BT.709). */
export const ColorMatrix = Schema.Literals(["auto", "bt601", "bt709", "bt2020"])
/** How YCbCr values are scaled; "auto" uses the decoded frame's format. */
export const ColorRange = Schema.Literals(["auto", "limited", "full"])
/** How half-resolution color is brought up to full resolution. */
export const ChromaFilter = Schema.Literals(["bicubic", "bilinear"])
/** How Play reaches a console: the home network first then the internet, or only one of them. */
/** What the video shows: the stream as it arrives, both halves side by side, or the picture settings. */
export const PictureView = Schema.Literals(["original", "split", "enhanced"])
export const ConnectionRoute = Schema.Literals(["auto", "local", "internet"])
/** How much room the pacing keeps for late frames: balanced, the lowest delay (in full screen without frame
 * interpolation, frames also skip the wait for the screen's refresh), or the smoothest. */
export const LatencyProfile = Schema.Literals(["balanced", "lowest", "smoothest"])
/** The engine that makes SDR streams' in-between images: Apple's VideoToolbox, or RIFE (a neural network, ×2 only). */
export const InterpolationEngine = Schema.Literals(["videoToolbox", "rife"])

/** Picture settings, applied to every frame without reconnecting (StreamCore's RenderParams). */
export const RenderParams = Schema.Struct({
  upscaler: Upscaler,
  /** Sharpening after the upscale. */
  sharpness: Strength,
  /** Smooths compression blocking before the upscale. */
  deblock: Strength,
  /** Smooths banding in gradients before the upscale. */
  deband: Strength,
  /** Apple's ML super-resolution on the decoded frame first (1080p and lower, macOS 26+). */
  mlUpscale: Schema.Boolean,
  /** An interpolated frame between stream frames when the screen is fast enough (macOS 26+). */
  frameInterpolation: Schema.Boolean,
  /** Split screen: left half is the unprocessed baseline, right half these settings. */
  compare: Schema.Boolean,
  colorMatrix: ColorMatrix,
  colorRange: ColorRange,
  chroma: ChromaFilter,
  /** Color-manage the output as sRGB; off shows the display's native, more saturated colors. */
  accurateColor: Schema.Boolean,
  latencyProfile: LatencyProfile,
  interpolationEngine: InterpolationEngine,
})
export type RenderParams = typeof RenderParams.Type

export const Settings = Schema.Struct({
  height: Resolution,
  fps: Fps,
  hevc: Schema.Boolean,
  bitrate: since(Bitrate, 0),
  autoDowngrade: since(Schema.Boolean, true),
  audio: since(Schema.Boolean, true),
  upscaler: Upscaler,
  sharpness: since(Strength, 0.3),
  deblock: since(Strength, 0),
  deband: since(Strength, 0),
  mlUpscale: since(Schema.Boolean, true),
  frameInterpolation: since(Schema.Boolean, false),
  interpolationEngine: since(InterpolationEngine, "videoToolbox"),
  latencyProfile: since(LatencyProfile, "balanced"),
  view: since(PictureView, "enhanced"),
  colorMatrix: since(ColorMatrix, "auto"),
  colorRange: since(ColorRange, "auto"),
  chroma: since(ChromaFilter, "bicubic"),
  accurateColor: since(Schema.Boolean, true),
  /** Debug entries in the log file (native and web UI), for tracking down problems. */
  detailedLogs: since(Schema.Boolean, false),
  connection: since(ConnectionRoute, "auto"),
  /** The console's IP on the home network, asked directly when broadcast discovery can't find it ("" = none). */
  consoleAddress: since(Schema.String, ""),
  /** Keeps the stream's numbers (frame rate, bitrate, ping, GPU time…) on screen while playing. */
  showStats: since(Schema.Boolean, false),
  hdr: since(Schema.Boolean, false),
  /** Sound volume, 0–1. */
  volume: since(Strength, 1),
  /** Output device's UID; "" = the system default. */
  audioDevice: since(Schema.String, ""),
  /** Sends where fingers are on a pad's touchpad; off, only its click (games that act on a resting thumb).
   * Applied at once; the Mac's pointer as a touchpad isn't affected. */
  touchpadTouches: since(Schema.Boolean, true),
  /** Sends crash and error reports without asking (anonymous; Settings › Diagnostics). */
  autoReports: since(Schema.Boolean, false),
})
export type Settings = typeof Settings.Type

/** What a settings profile holds: how the stream is asked for, how the picture is processed, and whether the
 * touchpad's touches are sent (a game's quirk). App preferences (stats, sound, connection route, logs) stay as
 * they are when a profile is applied. */
export const ProfileSettings = Schema.Struct({
  height: Settings.fields.height,
  fps: Settings.fields.fps,
  hevc: Settings.fields.hevc,
  bitrate: Settings.fields.bitrate,
  hdr: Settings.fields.hdr,
  view: Settings.fields.view,
  upscaler: Settings.fields.upscaler,
  sharpness: Settings.fields.sharpness,
  deblock: Settings.fields.deblock,
  deband: Settings.fields.deband,
  mlUpscale: Settings.fields.mlUpscale,
  frameInterpolation: Settings.fields.frameInterpolation,
  interpolationEngine: Settings.fields.interpolationEngine,
  latencyProfile: Settings.fields.latencyProfile,
  colorMatrix: Settings.fields.colorMatrix,
  colorRange: Settings.fields.colorRange,
  chroma: Settings.fields.chroma,
  accurateColor: Settings.fields.accurateColor,
  touchpadTouches: Settings.fields.touchpadTouches,
})
export type ProfileSettings = typeof ProfileSettings.Type
export const sameProfileSettings = Schema.toEquivalence(ProfileSettings)

/** A profile name: 1–40 characters, not just spaces. */
export const ProfileName = Schema.String.check(Schema.makeFilter((name: string) => name.trim().length > 0 && name.length <= 40))

/** A named set of stream and picture settings the user saved. */
export const Profile = Schema.Struct({ name: ProfileName, settings: ProfileSettings })
export type Profile = typeof Profile.Type
export const Profiles = Schema.Array(Profile)

export const defaultSettings: Settings = {
  height: 1080,
  fps: 60,
  hevc: true,
  bitrate: 20000,
  autoDowngrade: true,
  audio: true,
  upscaler: "metalfx",
  sharpness: 0.3,
  deblock: 0,
  deband: 0,
  mlUpscale: true,
  frameInterpolation: true,
  interpolationEngine: "videoToolbox",
  latencyProfile: "balanced",
  view: "enhanced",
  colorMatrix: "auto",
  colorRange: "auto",
  chroma: "bicubic",
  accurateColor: true,
  detailedLogs: false,
  connection: "auto",
  consoleAddress: "",
  showStats: false,
  hdr: false,
  volume: 1,
  audioDevice: "",
  touchpadTouches: true,
  autoReports: false,
}

/** Controller state sent to the console (keyboard-as-controller, on-screen pad, …).
 * Button bits and ranges match StreamCore's `sc_session_set_controller`. */
export const ControllerState = Schema.Struct({
  buttons: Schema.Number,
  l2: Schema.Number,
  r2: Schema.Number,
  leftX: Schema.Number,
  leftY: Schema.Number,
  rightX: Schema.Number,
  rightY: Schema.Number,
})
export type ControllerState = typeof ControllerState.Type

/** The Mac's pointer as a touchpad finger: `down` = touching at (x, y), 0–1 from the video's top-left;
 * `pressed` = the touchpad is clicked. */
export interface PointerTouch {
  readonly down: boolean
  readonly x: number
  readonly y: number
  readonly pressed: boolean
}

export const idleController: ControllerState = { buttons: 0, l2: 0, r2: 0, leftX: 0, leftY: 0, rightX: 0, rightY: 0 }

/** Which PlayFX this is: the free GitHub edition (it updates itself, and has Steady Wi-Fi) or the Mac App Store one
 * (sandboxed, updated by the App Store). */
export const Edition = Schema.Literals(["github", "appStore"])
export type Edition = typeof Edition.Type

/** The app's version, the commit it was built from ("e038cd8", "+changes" if the tree differed; ", App Store" after
 * it in that edition), macOS and the edition. */
export const AppInfo = Schema.Struct({
  appVersion: Schema.String,
  commit: Schema.String,
  os: Schema.String,
  edition: Edition,
})
export type AppInfo = typeof AppInfo.Type

/** For bug reports: versions and the end of the log file (already scrubbed). */
export const Diagnostics = Schema.Struct({
  appVersion: Schema.String,
  commit: Schema.String,
  os: Schema.String,
  logFolder: Schema.String,
  recentLog: Schema.String,
})
export type Diagnostics = typeof Diagnostics.Type

/** How reports work: whether the native side sends them by itself, and the strings it scrubs from them besides
 * what it finds on its own (the paired consoles' names and IDs). */
export const ReportsSettings = Schema.Struct({ auto: Schema.Boolean, redact: Schema.Array(Schema.String) })
export type ReportsSettings = typeof ReportsSettings.Type

/** A crash macOS recorded that wasn't sent or dismissed yet: its report file's name, when (ISO-8601) and where. */
export const PendingCrash = Schema.Struct({ id: Schema.String, at: Schema.String, signature: Schema.String })
export type PendingCrash = typeof PendingCrash.Type

/** What's waiting to be reported: crashes, and how many error entries are queued. */
export const ReportsPending = Schema.Struct({ crashes: Schema.Array(PendingCrash), errors: Schema.Number })
export type ReportsPending = typeof ReportsPending.Type

/** A report to preview or send: a crash (by its ID), or one the user writes (a description, optional). */
export const ReportRequest = Schema.Struct({
  kind: Schema.Literals(["crash", "manual"]),
  crashId: Schema.optionalKey(Schema.String),
  description: Schema.optionalKey(Schema.String),
})
export type ReportRequest = typeof ReportRequest.Type

/** A report exactly as it would be sent (pretty JSON). */
export const ReportPreview = Schema.Struct({ payload: Schema.String })

/** The server's ID for a report it took. */
export const ReportSent = Schema.Struct({ id: Schema.String })

/** AirDrop and Handoff's peer-to-peer Wi-Fi (AWDL), which takes the Mac's radio off the network's channel
 * about once a second: none on this Mac, on, off (not by PlayFX), or kept off by PlayFX while it's open. */
export const PeerWifiState = Schema.Literals(["absent", "active", "off", "paused"])
export type PeerWifiState = typeof PeerWifiState.Type

export const PeerWifiStatus = Schema.Struct({ state: PeerWifiState })

/** After asking to pause or resume: the state now, and whether the password prompt was dismissed. */
export const PeerWifiReply = Schema.Struct({ state: PeerWifiState, outcome: Schema.Literals(["done", "cancelled"]) })
export type PeerWifiReply = typeof PeerWifiReply.Type

/** A sound output on the Mac. */
export const AudioDevice = Schema.Struct({ uid: Schema.String, name: Schema.String })
export type AudioDevice = typeof AudioDevice.Type

/** A console on the PSN account (internet play; PS5 only). */
export const PsnConsole = Schema.Struct({
  name: Schema.String,
  /** The console's PSN device ID (hex). */
  duid: Schema.String,
  remotePlay: Schema.Boolean,
})
export type PsnConsole = typeof PsnConsole.Type

/** Pairing through PSN: reaching the console (PSN, up to ~30 s per step), then registering with it. */
export const PsnPairStage = Schema.Literals(["linking", "registering"])
export type PsnPairStage = typeof PsnPairStage.Type

/** A pairing through PSN's progress, on the "stream-event" channel (StreamEvent leaves it out). */
export const PsnPairProgress = Schema.Struct({ type: Schema.Literal("psnPairProgress"), stage: PsnPairStage })

export const StreamOptions = Schema.Struct({
  height: Schema.Number,
  fps: Schema.Number,
  hevc: Schema.Boolean,
  bitrate: Schema.Number,
  audio: Schema.Boolean,
  autoDowngrade: Schema.Boolean,
  /** HDR10 (HEVC only): needs an HDR game and HDR on in the PS5's settings. */
  hdr: Schema.Boolean,
})
export type StreamOptions = typeof StreamOptions.Type
export const sameStreamOptions = Schema.toEquivalence(StreamOptions)

/** Requests from the dev-only control port (`PLAYFX_DEV_CONTROL`, debug builds; docs/dev-control.md),
 * carried out by the UI as its own controls would. */
export const DevCommand = Schema.Union([
  /** Settings to change; anything left out stays as it is. */
  Schema.Struct({ type: Schema.Literal("settings"), patch: Schema.Record(Schema.String, Schema.Unknown) }),
  /** Play the first paired console, as its Play button does. */
  Schema.Struct({ type: Schema.Literal("play") }),
  /** Restart the stream, applying changed stream settings. */
  Schema.Struct({ type: Schema.Literal("reconnect") }),
])
export type DevCommand = typeof DevCommand.Type

export const StreamEvent = Schema.Union([
  Schema.Struct({ type: Schema.Literal("connected") }),
  Schema.Struct({
    type: Schema.Literal("quit"),
    reason: Schema.String,
    error: Schema.Boolean,
    /** final: don't retry · busy: Remote Play still in use (~9 s after a session ends), retry soon ·
     * dropped: the connection was lost mid-stream, worth reconnecting · stopped: this client stopped it. */
    kind: Schema.optionalKey(Schema.Literals(["final", "busy", "dropped", "stopped"])),
  }),
  Schema.Struct({ type: Schema.Literal("loginPin"), incorrect: Schema.Boolean }),
  Schema.Struct({ type: Schema.Literal("nickname"), name: Schema.String }),
  /** The console's text keyboard: a field was focused (open, with its text), the console changed the
   * text, or it closed the keyboard itself. */
  Schema.Struct({ type: Schema.Literal("keyboard"), change: Schema.Literals(["open", "change", "close"]), text: Schema.String }),
  /** The console started (true) or stopped withholding its picture: it shows something it won't stream (a video
   * app, a protected screen). The session goes on meanwhile. */
  Schema.Struct({ type: Schema.Literal("pictureWithheld"), withheld: Schema.Boolean }),
  /** Voice chat: the microphone's state after a request (denied = no permission; unavailable = no input,
   * or this build can't ask). */
  Schema.Struct({ type: Schema.Literal("microphone"), state: Schema.Literals(["on", "off", "denied", "unavailable"]) }),
  /** The Mac's network changed mid-stream: `online` = on a (different) network again, reconnect now. */
  Schema.Struct({ type: Schema.Literal("network"), online: Schema.Boolean }),
  /** Connecting over the internet: linking (PSN, up to ~30 s per step) → data → connected. */
  Schema.Struct({ type: Schema.Literal("remoteProgress"), stage: Schema.Literals(["linking", "data", "connected"]) }),
])
export type StreamEvent = typeof StreamEvent.Type

export const PsnAccountEvent = Schema.Union([
  Schema.Struct({ accountId: Schema.String }),
  Schema.Struct({ error: Schema.String }),
])
export type PsnAccountEvent = typeof PsnAccountEvent.Type

export const StreamStats = Schema.Struct({
  active: Schema.Boolean,
  framesDecoded: Schema.optionalKey(Schema.Number),
  decodeErrors: Schema.optionalKey(Schema.Number),
  framesLost: Schema.optionalKey(Schema.Number),
  width: Schema.optionalKey(Schema.Number),
  height: Schema.optionalKey(Schema.Number),
  bytesReceived: Schema.optionalKey(Schema.Number),
  /** Round trip to the console, measured while connecting (0 until then). */
  rttMs: Schema.optionalKey(Schema.Number),
  /** VideoToolbox decode time per frame, smoothed (ms). */
  decodeMs: Schema.optionalKey(Schema.Number),
  /** The bitrate the console's encoder aims for now (kbps; 0 until it reports one). */
  targetBitrateKbps: Schema.optionalKey(Schema.Number),
  /** How long a missing video packet is waited for before it's skipped, measured from the link (ms; 0 until
   * the stream connects). Older builds don't send it, nor the counts below. */
  reorderWaitMs: Schema.optionalKey(Schema.Number),
  /** What the wait was learned from, totals for the stream: holes that filled while waiting, packets that came
   * after their hole was skipped, skipped holes nothing came for, holes skipped because the queue was full. */
  reorderHolesFilled: Schema.optionalKey(Schema.Number),
  reorderLatePackets: Schema.optionalKey(Schema.Number),
  reorderHolesLost: Schema.optionalKey(Schema.Number),
  reorderQueueFull: Schema.optionalKey(Schema.Number),
})
export type StreamStats = typeof StreamStats.Type

/** How the renderer paces frames: in-between images shown per second, stream frames never shown (a later one
 * was due first), and how far behind the stream clock images are shown (ms). Counts are totals for the stream. */
export const PacingStats = Schema.Struct({
  generatedFps: Schema.Number,
  skippedFrames: Schema.Number,
  /** Pairs of pictures that got no in-between images: the lane was still busy, or the size gave nothing. Not
   * the images the screen skipped because it refreshes less often than they come (quarters on a 75 Hz screen). */
  missedInterpolations: since(Schema.Number, 0),
  delayMs: Schema.Number,
  /** Frame interpolation: off, making images, not available here (for an SDR stream), the screen is too slow for
   * the game, on while the game holds its picture (a pause: nothing to make), off until the app restarts because its
   * video processor kept failing (MetalFX's when `hdrActive`), an SDR game with HDR on (10-bit SDR frames no engine
   * takes), or not available here for an HDR stream (MetalFX's frame interpolator). */
  interpolation: since(
    Schema.Literals(["off", "on", "unsupported", "screen", "still", "failed", "sdrInHdr", "hdrUnsupported"]),
    "off",
  ),
  /** The upscale step: MetalFX ran, bilinear was chosen, or why MetalFX was skipped. */
  upscale: since(Schema.Literals(["metalfx", "bilinear", "notLarger", "unsupported", "failed"]), "bilinear"),
  /** ML upscaling: off, ran, or why it was skipped (`failed`: its video processor kept failing; `stalled`: a frame
   * has been in the model too long, such as a slow first model build, and frames go around it meanwhile). */
  ml: since(Schema.Literals(["off", "on", "unsupported", "streamTooLarge", "notLarger", "hdr", "failed", "stalled"]), "off"),
  /** The screen's measured refresh rate, and the rate interpolation works from: the game's when measured,
   * else the stream's (0 until known). */
  displayHz: since(Schema.Number, 0),
  streamFps: since(Schema.Number, 0),
  /** The game's own frame rate, from its new pictures (repeats left out; 0 until measured). */
  gameFps: since(Schema.Number, 0),
  /** Stream frames that repeated the picture before (a game slower than the stream). */
  repeatedFrames: since(Schema.Number, 0),
  /** Frames keep stopping and coming in a burst at a steady period, none lost: the Wi-Fi's periodic stall, as
   * AirDrop and Handoff's radio makes it (see docs/NETWORK.md). */
  wifiStalls: since(Schema.Boolean, false),
  /** The engine making the SDR stream's in-between images (HDR streams: MetalFX's, said as "videoToolbox"). */
  engine: since(InterpolationEngine, "videoToolbox"),
  /** RIFE can run on this Mac (its models, macOS 15, where frame interpolation can). */
  rifeSupported: since(Schema.Boolean, false),
  /** RIFE is picked but VideoToolbox makes the images: it can't run here, it kept failing (until the app restarts),
   * or it can't keep up with this game (`rifeFallbackMs`: what an image cost it then). Empty otherwise. */
  rifeFallback: since(Schema.Literals(["", "unsupported", "failed", "tooSlow"]), ""),
  rifeFallbackMs: since(Schema.Number, 0),
})
export type PacingStats = typeof PacingStats.Type

export const RendererStatus = Schema.Struct({
  metalfxSupported: Schema.Boolean,
  activeMode: Schema.Literals(["bilinear", "metalfx", "none"]),
  /** Smoothed GPU time per rendered frame; 0 until something was rendered. */
  gpuMs: Schema.Number,
  /** Apple ML super-resolution can run on this Mac (macOS 26+). */
  mlSupported: Schema.Boolean,
  /** The last frame went through ML super-resolution. */
  mlActive: Schema.Boolean,
  /** Frame interpolation ("Frame interpolation") can run on this Mac (macOS 26+). */
  interpolationSupported: Schema.Boolean,
  /** The last stream frame was preceded by an interpolated one. */
  interpolationActive: Schema.Boolean,
  /** HDR10 frames are on screen (EDR). */
  hdrActive: Schema.Boolean,
  /** From a decoded frame arriving to it being on screen, smoothed (ms; 0 until measured). */
  displayMs: Schema.Number,
  /** New images put on screen per second; with Frame interpolation, more than the stream sends (0 when idle). */
  shownFps: since(Schema.Number, 0),
  /** Frame pacing (null before the renderer reports it). */
  pacing: since(Schema.NullOr(PacingStats), null),
  stream: StreamStats,
})
export type RendererStatus = typeof RendererStatus.Type

export const StartReply = Schema.Struct({ ok: Schema.Literal(true) })

/** A PSN account ID is 8 bytes, base64-encoded. */
export const isAccountId = (value: string): boolean => {
  if (!/^[A-Za-z0-9+/]{11}=$/.test(value)) return false
  return atob(value).length === 8
}

/** Pairing PINs are exactly 8 digits. */
export const isPin = (value: string): boolean => /^\d{8}$/.test(value)
