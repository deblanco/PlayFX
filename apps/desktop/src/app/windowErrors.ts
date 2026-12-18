import { Effect } from "effect"

// Errors nothing in the web UI caught (a throw in a handler, a promise rejected with no one waiting) are bugs:
// logged at error level, they reach the log file and the error reports.

/** The thrown value's message and stack, or the value as text. */
const describeThrown = (thrown: unknown): string => {
  if (thrown instanceof Error) return thrown.stack ?? `${thrown.name}: ${thrown.message}`
  return typeof thrown === "string" ? thrown : String(thrown)
}

/** An uncaught error: its message and where it was thrown, then its stack when there is one. */
export const describeWindowError = (event: Pick<ErrorEvent, "message" | "filename" | "lineno" | "colno" | "error">): string => {
  const where = event.filename === "" ? "" : ` (${event.filename}:${String(event.lineno)}:${String(event.colno)})`
  const stack = event.error instanceof Error && event.error.stack !== undefined ? `\n${event.error.stack}` : ""
  return `Uncaught error: ${event.message}${where}${stack}`
}

/** A promise rejected with no handler: why. */
export const describeRejection = (event: Pick<PromiseRejectionEvent, "reason">): string =>
  `Unhandled rejection: ${describeThrown(event.reason)}`

const isErrorEvent = (event: Event): event is ErrorEvent => "message" in event && "filename" in event
const isRejection = (event: Event): event is PromiseRejectionEvent => "reason" in event

/** Logs uncaught errors and unhandled rejections on `target` (the window) at error level, until interrupted. */
export const watchWindowErrors = (target: EventTarget): Effect.Effect<never> =>
  Effect.gen(function* () {
    // The events arrive in plain callbacks: logging runs with this fiber's services (the app's logger).
    const run = Effect.runForkWith(yield* Effect.context())
    const onError = (event: Event) => {
      if (isErrorEvent(event)) run(Effect.logError(describeWindowError(event)))
    }
    const onRejection = (event: Event) => {
      if (isRejection(event)) run(Effect.logError(describeRejection(event)))
    }
    yield* Effect.acquireRelease(
      Effect.sync(() => {
        target.addEventListener("error", onError)
        target.addEventListener("unhandledrejection", onRejection)
      }),
      () =>
        Effect.sync(() => {
          target.removeEventListener("error", onError)
          target.removeEventListener("unhandledrejection", onRejection)
        }),
    )
    return yield* Effect.never
  }).pipe(Effect.scoped)
