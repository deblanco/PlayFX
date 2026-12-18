import { render, screen, waitFor } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { Effect, Layer, Logger } from "effect"
import { useMemo } from "react"
import { toast } from "sonner"
import { afterEach, describe, expect, it } from "vitest"
import { Toaster } from "@/components/ui/sonner"
import { ValidationError } from "@/core/errors"
import { makeLogger } from "@/core/logging"
import { makeAppRuntime } from "@/core/runtime"
import { RuntimeProvider, useFork, useRun } from "./runtime"
import { fakeCore, fakeUpdater, prefsLayer } from "./testing"

/** The app's runtime with its log lines kept. */
const loggedRuntime = () => {
  const lines: string[] = []
  const runtime = makeAppRuntime(
    Layer.mergeAll(fakeCore().layer, prefsLayer(), fakeUpdater().layer, Logger.layer([makeLogger((level, line) => lines.push(`${level} ${line}`))])),
  )
  return { runtime, lines }
}

const Runner = ({ effect }: { readonly effect: Effect.Effect<void, ValidationError> }) => {
  const run = useRun()
  return <button onClick={() => { run(effect) }}>Run</button>
}

const Forker = ({ effect }: { readonly effect: Effect.Effect<void, ValidationError> }) => {
  useFork(useMemo(() => effect, [effect]))
  return <p>Still here</p>
}

afterEach(() => {
  toast.dismiss()
})

describe("running effects from components", () => {
  it("logs a defect at error level with its trace, and the UI goes on", async () => {
    const { runtime, lines } = loggedRuntime()
    render(
      <RuntimeProvider runtime={runtime}>
        <Runner effect={Effect.die(new Error("state that can't happen"))} />
        <Forker effect={Effect.sync((): void => { throw new Error("thrown in a fork") })} />
      </RuntimeProvider>,
    )
    await userEvent.click(screen.getByRole("button", { name: "Run" }))
    await waitFor(() => {
      expect(lines).toHaveLength(2)
    })
    expect(lines.every((line) => line.startsWith("Error Unexpected error\n"))).toBe(true)
    expect(lines.join("\n")).toContain("state that can't happen")
    expect(lines.join("\n")).toContain("thrown in a fork")
    expect(screen.getByText("Still here")).toBeInTheDocument()
  })

  it("shows a typed failure as a toast and logs it as a warning, not an error", async () => {
    const { runtime, lines } = loggedRuntime()
    const failure = Effect.fail(new ValidationError({ message: "The passcode has 4 digits" }))
    render(
      <RuntimeProvider runtime={runtime}>
        <Runner effect={failure} />
        <Forker effect={failure} />
        <Toaster />
      </RuntimeProvider>,
    )
    await userEvent.click(screen.getByRole("button", { name: "Run" }))
    await waitFor(() => {
      expect(lines).toEqual(["Warn The passcode has 4 digits", "Warn The passcode has 4 digits"])
    })
    expect(await screen.findAllByText("The passcode has 4 digits")).not.toHaveLength(0)
  })
})
