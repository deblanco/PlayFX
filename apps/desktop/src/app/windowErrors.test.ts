import { describe, expect, it } from "@effect/vitest"
import { Effect, Fiber, Logger } from "effect"
import { makeLogger } from "@/core/logging"
import { describeRejection, describeWindowError, watchWindowErrors } from "./windowErrors"

const thrown = new Error("cannot read properties of undefined")
thrown.stack = "TypeError: cannot read properties of undefined\n    at onClick (App.tsx:12:3)"

describe("window errors", () => {
  it("describes an uncaught error with where it was thrown and its stack", () => {
    expect(describeWindowError({ message: "Uncaught TypeError: boom", filename: "tauri://localhost/assets/index.js", lineno: 3, colno: 14, error: thrown }))
      .toBe(`Uncaught error: Uncaught TypeError: boom (tauri://localhost/assets/index.js:3:14)\n${thrown.stack ?? ""}`)
    expect(describeWindowError({ message: "Script error.", filename: "", lineno: 0, colno: 0, error: null })).toBe("Uncaught error: Script error.")
  })

  it("describes an unhandled rejection by its reason", () => {
    expect(describeRejection({ reason: thrown })).toBe(`Unhandled rejection: ${thrown.stack ?? ""}`)
    const bare = new Error("no stack")
    Object.defineProperty(bare, "stack", { value: undefined })
    expect(describeRejection({ reason: bare })).toBe("Unhandled rejection: Error: no stack")
    expect(describeRejection({ reason: "timed out" })).toBe("Unhandled rejection: timed out")
    expect(describeRejection({ reason: 42 })).toBe("Unhandled rejection: 42")
  })

  it.effect("logs them at error level until interrupted", () => {
    const lines: string[] = []
    const target = new EventTarget()
    return Effect.gen(function* () {
      const fiber = yield* Effect.forkChild(watchWindowErrors(target))
      yield* Effect.yieldNow
      target.dispatchEvent(new ErrorEvent("error", { message: "boom", filename: "index.js", lineno: 1, colno: 2, error: thrown }))
      target.dispatchEvent(Object.assign(new Event("unhandledrejection"), { reason: "timed out" }))
      target.dispatchEvent(new Event("error")) // not an error event (a resource that didn't load)
      target.dispatchEvent(new Event("unhandledrejection")) // without a reason: not a rejection
      yield* Effect.yieldNow
      expect(lines).toEqual([`Error Uncaught error: boom (index.js:1:2)\n${thrown.stack ?? ""}`, "Error Unhandled rejection: timed out"])
      yield* Fiber.interrupt(fiber)
      target.dispatchEvent(new ErrorEvent("error", { message: "after", filename: "", lineno: 0, colno: 0 }))
      yield* Effect.yieldNow
      expect(lines).toHaveLength(2)
    }).pipe(Effect.provide(Logger.layer([makeLogger((level, line) => lines.push(`${level} ${line}`))])))
  })
})
