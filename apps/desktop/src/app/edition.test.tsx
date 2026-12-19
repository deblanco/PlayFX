import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { Effect } from "effect"
import { TestClock } from "effect/testing"
import { toast } from "sonner"
import { afterEach, describe, expect, it, vi } from "vitest"
import { CoreError } from "@/core/errors"
import type { Edition } from "@/core/schema"
import { useEdition } from "./edition"
import { accountId, fakeCore, fakeUpdater, pairedPs5, renderApp, type FakeCore } from "./testing"

// The two editions side by side: the GitHub one updates itself and has Steady Wi-Fi; the App Store one has neither
// (no updater call, no AirDrop reading), and while the edition isn't known yet, neither shows.

afterEach(() => {
  toast.dismiss()
})

/** A fake core of `edition` that counts its AirDrop readings. */
const coreOf = (edition: Edition) => {
  const readings = { count: 0 }
  const core = fakeCore({ peerWifiStatus: Effect.sync(() => { readings.count++; return "active" as const }) })
  core.state.edition = edition
  return { core, readings }
}

/** Opens the app on a paired PS5 and lets the launch update check run (5 s in). */
const launch = async (core: FakeCore) => {
  const updater = fakeUpdater()
  updater.state.check = { status: "available", version: "0.4.0", currentVersion: "0.3.0" }
  const app = renderApp(core, { accountId, paired: [pairedPs5] }, { testClock: true, updater })
  await screen.findByRole("region", { name: "Consoles" })
  await act(() => app.runtime.runPromise(TestClock.adjust(5000)))
  return { ...app, updater }
}

const openSettings = async (tab: "Stream" | "Diagnostics") => {
  await userEvent.click(screen.getByRole("button", { name: /Settings/ }))
  const sheet = within(await screen.findByRole("dialog", { name: "Settings" }))
  await userEvent.click(sheet.getByRole("tab", { name: tab }))
  return sheet
}

const play = async (core: FakeCore) => {
  const consoles = within(await screen.findByRole("region", { name: "Consoles" }))
  await userEvent.click(await consoles.findByRole("button", { name: "Play" }))
  await screen.findByRole("button", { name: "Stop" })
  act(() => { core.emitStream({ type: "connected" }) })
}

describe("the GitHub edition", () => {
  it("checks for updates and shows Steady Wi-Fi on Home, in Settings, at Play and while streaming", async () => {
    const { core, readings } = coreOf("github")
    const { updater } = await launch(core)
    expect(await screen.findByRole("region", { name: "PlayFX update" })).toBeInTheDocument()
    expect(updater.calls.checks).toEqual([true])
    expect(screen.getByText("Wi-Fi hiccups every second")).toBeInTheDocument()
    expect(readings.count).toBeGreaterThan(0)
    const stream = await openSettings("Stream")
    expect(stream.getByText("Wi-Fi hiccups every second")).toBeInTheDocument()
    await userEvent.click(stream.getByRole("tab", { name: "Diagnostics" }))
    expect(await stream.findByLabelText("Version")).toHaveTextContent("PlayFX 0.1.0 (abc1234) on macOS 27.2")
    expect(stream.getByRole("button", { name: "Check for updates" })).toBeInTheDocument()
    await userEvent.keyboard("{Escape}")
    await play(core)
    expect(await screen.findByText("Smoother play on Wi-Fi")).toBeInTheDocument()
    expect(screen.getByText("AirDrop is stalling the Wi-Fi")).toBeInTheDocument()
  })
})

describe("the App Store edition", () => {
  it("never calls the updater or reads AirDrop, and shows neither updates nor Steady Wi-Fi anywhere", async () => {
    const { core, readings } = coreOf("appStore")
    const { updater } = await launch(core)
    // Home: no banner, no Steady Wi-Fi row; nothing asked.
    await screen.findByRole("button", { name: "Play" })
    expect(screen.queryByRole("region", { name: "PlayFX update" })).not.toBeInTheDocument()
    expect(screen.queryByText("Wi-Fi hiccups every second")).not.toBeInTheDocument()
    expect(updater.calls).toEqual({ checks: [], installs: 0, restarts: 0, opened: [] })
    expect(readings.count).toBe(0)
    // Settings: no Steady Wi-Fi section; Diagnostics has the build, labelled, and no update check.
    const stream = await openSettings("Stream")
    expect(stream.queryByText(/Steady Wi-Fi|Wi-Fi hiccups/)).not.toBeInTheDocument()
    await userEvent.click(stream.getByRole("tab", { name: "Diagnostics" }))
    expect(await stream.findByLabelText("Version")).toHaveTextContent("PlayFX 0.1.0 (abc1234, App Store) on macOS 27.2")
    expect(stream.queryByRole("button", { name: "Check for updates" })).not.toBeInTheDocument()
    await userEvent.keyboard("{Escape}")
    // Play: no Steady Wi-Fi toast, no stall warning in the HUD.
    await play(core)
    expect(screen.getByRole("button", { name: "Stop" })).toBeInTheDocument()
    expect(screen.queryByText("Smoother play on Wi-Fi")).not.toBeInTheDocument()
    expect(screen.queryByText("AirDrop is stalling the Wi-Fi")).not.toBeInTheDocument()
    expect(core.service.setPeerWifiPaused).not.toHaveBeenCalled()
    expect(readings.count).toBe(0)
    expect(updater.calls.checks).toEqual([])
  })
})

describe("while the edition isn't known", () => {
  it.each([
    ["not answered yet", Effect.never],
    ["unreadable", Effect.fail(new CoreError({ command: "app_info", message: "Unexpected reply" }))],
  ])("shows neither edition's parts and asks nothing of either (%s)", async (_, appInfo) => {
    const readings = { count: 0 }
    const core = fakeCore({ appInfo, peerWifiStatus: Effect.sync(() => { readings.count++; return "active" as const }) })
    const { updater } = await launch(core)
    expect(await screen.findByRole("button", { name: "Play" })).toBeInTheDocument()
    expect(screen.queryByText("Wi-Fi hiccups every second")).not.toBeInTheDocument()
    expect(screen.queryByRole("region", { name: "PlayFX update" })).not.toBeInTheDocument()
    expect(updater.calls.checks).toEqual([])
    expect(readings.count).toBe(0)
    // Nothing to tell the user: no toast.
    expect(screen.queryByText("Unexpected reply")).not.toBeInTheDocument()
  })
})

describe("playing, in both editions", () => {
  it.each(["github", "appStore"] as const)("tells the native side from Play until back home (%s)", async (edition) => {
    const { core } = coreOf(edition)
    renderApp(core, { accountId, paired: [pairedPs5] })
    const consoles = within(await screen.findByRole("region", { name: "Consoles" }))
    await waitFor(() => { expect(core.service.setPlaying).toHaveBeenCalledOnce() })
    expect(core.service.setPlaying).toHaveBeenLastCalledWith(false)
    await userEvent.click(await consoles.findByRole("button", { name: "Play" }))
    await waitFor(() => { expect(core.service.setPlaying).toHaveBeenLastCalledWith(true) })
    act(() => { core.emitStream({ type: "quit", reason: "stopped", error: false, kind: "stopped" }) })
    await screen.findByRole("region", { name: "Consoles" })
    await waitFor(() => { expect(core.service.setPlaying).toHaveBeenLastCalledWith(false) })
    expect(vi.mocked(core.service.setPlaying).mock.calls.map(([playing]) => playing)).toEqual([false, true, false])
  })

  it("logs a failure to tell it, and plays on", async () => {
    const core = fakeCore({ setPlaying: vi.fn(() => Effect.fail(new CoreError({ command: "set_playing", message: "gone" }))) })
    renderApp(core, { accountId, paired: [pairedPs5] })
    const consoles = within(await screen.findByRole("region", { name: "Consoles" }))
    fireEvent.click(await consoles.findByRole("button", { name: "Play" }))
    expect(await screen.findByRole("button", { name: "Stop" })).toBeInTheDocument()
    expect(screen.queryByText("gone")).not.toBeInTheDocument()
  })
})

describe("useEdition", () => {
  it("needs an EditionProvider", () => {
    const Probe = () => {
      useEdition()
      return null
    }
    vi.spyOn(console, "error").mockImplementation(() => undefined)
    expect(() => render(<Probe />)).toThrow(/EditionProvider/)
  })
})
