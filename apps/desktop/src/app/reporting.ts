import { Effect, Option, Semaphore } from "effect"
import { Core } from "@/core/core"
import type { CoreError } from "@/core/errors"
import { Preferences } from "@/core/preferences"
import type { PairedConsoles, PendingCrash, ReportRequest } from "@/core/schema"

// Anonymous crash and error reports. The native side finds crashes, queues error entries, scrubs and sends;
// the web UI tells it whether to send without asking, previews and sends reports, and asks about crashes.

/** What the native side scrubs from reports besides what it finds itself: the paired consoles' names and IDs
 * (their addresses go as addresses). */
export const reportRedactions = (paired: PairedConsoles): readonly string[] =>
  [
    ...new Set(
      Object.values(paired).flatMap((p) => [
        p.name,
        p.credentials.nickname,
        p.hostId,
        p.credentials.mac,
        ...(p.psnDuid === undefined ? [] : [p.psnDuid]),
      ]),
    ),
  ]
    .filter((text) => text.trim() !== "")
    .sort()

// One set-up at a time, from reading the saved switch to the native call: turned on then off quickly, the
// paired consoles' read (a Keychain IPC) can return in either order, so each set-up reads the switch as saved
// once it's its turn, and the last one made sends the latest.
const reportsInOrder = Semaphore.makeUnsafe(1)

/** Tells the native side whether to send reports without asking (the saved switch), and what to scrub from
 * them. Run after the switch or the paired consoles changed. A failure is only logged: reports never fail
 * what the user did. */
export const configureReports: Effect.Effect<void, never, Core | Preferences> = Semaphore.withPermit(
  reportsInOrder,
  Effect.gen(function* () {
    const prefs = yield* Preferences
    const core = yield* Core
    const { autoReports } = yield* prefs.settings
    yield* core.reportsConfigure({ auto: autoReports, redact: reportRedactions(yield* prefs.paired) })
  }),
).pipe(Effect.catch((error) => Effect.logWarning(`Couldn't set up reports: ${error.message}`)))

/** A report the user sends from Settings › Diagnostics; a description of only spaces is left out. */
export const manualReport = (description: string): ReportRequest => {
  const text = description.trim()
  return text === "" ? { kind: "manual" } : { kind: "manual", description: text }
}

/** How long the description must stay put before the preview is built again (typing passes values). */
export const previewSettle = "400 millis"

/** The manual report as it would be sent, once `description` has stayed put (at once while it's empty). */
export const previewManualReport = (description: string, report: (payload: string) => void): Effect.Effect<void, CoreError, Core> =>
  Effect.gen(function* () {
    if (description.trim() !== "") yield* Effect.sleep(previewSettle)
    const core = yield* Core
    const payload = yield* core.reportPreview(manualReport(description))
    report(payload)
  })

/** Sends the manual report as it was shown (`payload`, the preview of `description`); succeeds with the server's
 * ID for it. */
export const sendManualReport = (description: string, payload: string): Effect.Effect<string, CoreError, Core> =>
  Effect.gen(function* () {
    const core = yield* Core
    const id = yield* core.reportSend(manualReport(description), payload)
    yield* Effect.logInfo(`Report sent (${id})`)
    return id
  })

/** A crash and its report as it would be sent. */
export interface CrashPreview {
  readonly crash: PendingCrash
  readonly payload: string
}

/** The crashes to ask about at launch: the latest, and all of them (latest first), each with its report as it
 * would be sent (every one is shown: Send sends them all). */
export interface CrashPrompt {
  readonly latest: PendingCrash
  readonly crashes: readonly CrashPreview[]
}

/** What to ask about at launch: nothing without pending crashes, or when they can't be read (only logged: the
 * next launch asks again). */
export const crashPrompt: Effect.Effect<Option.Option<CrashPrompt>, never, Core> = Effect.gen(function* () {
  const core = yield* Core
  const { crashes } = yield* core.reportsPending
  // ISO-8601 times in UTC sort as text.
  const latestFirst = [...crashes].sort((a, b) => b.at.localeCompare(a.at))
  const latest = latestFirst[0]
  if (latest === undefined) return Option.none()
  const previews = yield* Effect.forEach(latestFirst, (crash) =>
    Effect.map(core.reportPreview({ kind: "crash", crashId: crash.id }), (payload) => ({ crash, payload })),
  )
  return Option.some({ latest, crashes: previews })
}).pipe(
  Effect.catch((error) => Effect.as(Effect.logWarning(`Couldn't read the crash reports: ${error.message}`), Option.none())),
)

/** All the reports in a prompt, one after the other, as they're shown. */
export const promptPayloads = (prompt: CrashPrompt): string => prompt.crashes.map((c) => c.payload).join("\n\n")

/** Sends each crash as it was shown, stopping at the first that fails: those left stay pending, asked about at
 * the next launch. */
export const sendCrashes = (crashes: readonly CrashPreview[]): Effect.Effect<void, CoreError, Core> =>
  Effect.gen(function* () {
    const core = yield* Core
    for (const { crash, payload } of crashes) {
      const id = yield* core.reportSend({ kind: "crash", crashId: crash.id }, payload)
      yield* Effect.logInfo(`Crash report sent (${id})`)
    }
  })

/** Marks each crash handled without sending it. */
export const dismissCrashes = (crashes: readonly PendingCrash[]): Effect.Effect<void, CoreError, Core> =>
  Effect.gen(function* () {
    const core = yield* Core
    yield* Effect.forEach(crashes, (crash) => core.reportDismiss(crash.id), { discard: true })
    yield* Effect.logInfo(`Crash reports not sent (${String(crashes.length)})`)
  })

/** "18 Dec 2026, 10:22" in the Mac's language and time zone; the text as it is when it isn't a time. */
export const crashTime = (at: string, locale?: string, timeZone?: string): string => {
  const time = new Date(at)
  return Number.isNaN(time.getTime())
    ? at
    : time.toLocaleString(locale, { dateStyle: "medium", timeStyle: "short", ...(timeZone === undefined ? {} : { timeZone }) })
}

/** "It quit on 18 Dec 2026, 10:22, and 2 more times before." */
export const crashLine = (prompt: CrashPrompt, locale?: string, timeZone?: string): string => {
  const more = prompt.crashes.length - 1
  const before = more === 0 ? "" : `, and ${String(more)} more ${more === 1 ? "time" : "times"} before`
  return `It quit on ${crashTime(prompt.latest.at, locale, timeZone)}${before}.`
}
