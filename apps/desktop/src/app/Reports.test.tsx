import { act, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { Deferred, Effect } from "effect"
import { toast } from "sonner"
import { afterEach, describe, expect, it, vi } from "vitest"
import { CoreError } from "@/core/errors"
import { Preferences } from "@/core/preferences"
import { defaultSettings, type PendingCrash } from "@/core/schema"
import { accountId, fakeCore, pairedPs5, renderApp, type FakeCore } from "./testing"

const openDiagnostics = async () => {
  await userEvent.click(screen.getByRole("button", { name: /Settings/ }))
  const sheet = await screen.findByRole("dialog", { name: "Settings" })
  await userEvent.click(within(sheet).getByRole("tab", { name: "Diagnostics" }))
  return within(sheet)
}

const savedSettings = (runtime: ReturnType<typeof renderApp>["runtime"]) =>
  runtime.runPromise(Effect.flatMap(Preferences, (prefs) => prefs.settings))

const crash = (id: string, at: string): PendingCrash => ({ id, at, signature: "EXC_BAD_ACCESS SIGSEGV · psrp-desktop+0x1a2b3c" })
const latest = crash("PlayFX-2026-12-18-102233", "2026-12-18T10:22:33Z")
const older = crash("PlayFX-2026-12-17-090000", "2026-12-17T09:00:00Z")

/** A Core with two crashes pending. */
const crashed = (): FakeCore => {
  const core = fakeCore()
  core.state.pending = { crashes: [older, latest], errors: 1 }
  return core
}

afterEach(() => {
  toast.dismiss()
})

describe("Settings › Diagnostics: reports", () => {
  it("turns automatic reports on and off, telling the native side", async () => {
    const core = fakeCore()
    const { runtime } = renderApp(core, { paired: [pairedPs5] })
    const sheet = await openDiagnostics()
    const toggle = sheet.getByRole("switch", { name: /Send reports automatically/ })
    expect(sheet.getByText(/anonymous: no account, no consoles, no addresses/)).toBeInTheDocument()
    expect(toggle).not.toBeChecked()
    await userEvent.click(toggle)
    await waitFor(() => {
      expect(core.service.reportsConfigure).toHaveBeenLastCalledWith({ auto: true, redact: ["HOST1", "Living Room", "a1b2c3d4e5f6"] })
    })
    expect((await savedSettings(runtime)).autoReports).toBe(true)
    await userEvent.click(toggle)
    await waitFor(() => {
      expect(core.service.reportsConfigure).toHaveBeenLastCalledWith({ auto: false, redact: ["HOST1", "Living Room", "a1b2c3d4e5f6"] })
    })
  })

  it("sends a report written by hand, showing what's sent first", async () => {
    const core = fakeCore()
    renderApp(core)
    const sheet = await openDiagnostics()
    await userEvent.click(sheet.getByRole("button", { name: "Send report…" }))
    const dialog = within(await screen.findByRole("alertdialog", { name: "Send a report" }))
    const preview = dialog.getByLabelText("What's sent")
    await waitFor(() => {
      expect(preview).toHaveTextContent('"kind": "manual"')
    })
    await userEvent.type(dialog.getByLabelText("What happened? (optional)"), "No sound")
    // Not before what's shown has the description in it.
    expect(dialog.getByRole("button", { name: "Send" })).toBeDisabled()
    // Built again once the description stays put.
    await waitFor(() => {
      expect(preview).toHaveTextContent('"description": "No sound"')
    }, { timeout: 2000 })
    await userEvent.click(dialog.getByRole("button", { name: "Send" }))
    expect(await screen.findByText("Report sent. Thank you.")).toBeInTheDocument()
    // What was shown, byte for byte.
    expect(core.service.reportSend).toHaveBeenCalledWith({ kind: "manual", description: "No sound" }, preview.textContent)
    await waitFor(() => {
      expect(screen.queryByRole("alertdialog")).not.toBeInTheDocument()
    })
  })

  it("keeps the report when it couldn't be sent, saying why", async () => {
    const core = fakeCore({
      reportSend: vi.fn(() => Effect.fail(new CoreError({ command: "report_send", message: "Couldn't send the report: offline" }))),
    })
    renderApp(core)
    const sheet = await openDiagnostics()
    await userEvent.click(sheet.getByRole("button", { name: "Send report…" }))
    const dialog = within(await screen.findByRole("alertdialog", { name: "Send a report" }))
    await userEvent.type(dialog.getByLabelText("What happened? (optional)"), "Stutters")
    await waitFor(() => {
      expect(dialog.getByRole("button", { name: "Send" })).toBeEnabled()
    }, { timeout: 2000 })
    await userEvent.click(dialog.getByRole("button", { name: "Send" }))
    expect(await screen.findByText("Couldn't send the report: offline")).toBeInTheDocument()
    expect(dialog.getByLabelText("What happened? (optional)")).toHaveValue("Stutters")
    await waitFor(() => {
      expect(dialog.getByRole("button", { name: "Send" })).toBeEnabled()
    })
    await userEvent.click(dialog.getByRole("button", { name: "Cancel" }))
    await waitFor(() => {
      expect(screen.queryByRole("alertdialog")).not.toBeInTheDocument()
    })
  })

  it("never sends a report it couldn't show", async () => {
    const core = fakeCore({
      reportPreview: vi.fn(() => Effect.fail(new CoreError({ command: "report_preview", message: "Couldn't read the log" }))),
    })
    renderApp(core)
    const sheet = await openDiagnostics()
    await userEvent.click(sheet.getByRole("button", { name: "Send report…" }))
    const dialog = within(await screen.findByRole("alertdialog", { name: "Send a report" }))
    expect(await screen.findByText("Couldn't read the log")).toBeInTheDocument()
    expect(dialog.getByLabelText("What's sent")).toHaveTextContent("Preparing the report…")
    expect(dialog.getByRole("button", { name: "Send" })).toBeDisabled()
  })
})

describe("crashes at launch", () => {
  it("asks about them with reports not automatic, showing when and every report sent; Send sends each as shown", async () => {
    const core = crashed()
    renderApp(core)
    const dialog = within(await screen.findByRole("alertdialog", { name: "PlayFX quit unexpectedly" }))
    expect(dialog.getByText(/It quit on .*2026.*, and 1 more time before\. Send the 2 reports/)).toBeInTheDocument()
    expect(dialog.getByLabelText("What's sent")).toHaveTextContent(latest.id)
    expect(dialog.getByLabelText("What's sent")).toHaveTextContent(older.id)
    await userEvent.click(dialog.getByRole("button", { name: "Send" }))
    expect(await screen.findByText("Report sent. Thank you.")).toBeInTheDocument()
    const preview = (id: string) => JSON.stringify({ schema: 1, kind: "crash", crashId: id }, null, 2)
    expect(vi.mocked(core.service.reportSend).mock.calls).toEqual([
      [{ kind: "crash", crashId: latest.id }, preview(latest.id)],
      [{ kind: "crash", crashId: older.id }, preview(older.id)],
    ])
    expect(screen.queryByRole("alertdialog")).not.toBeInTheDocument()
    expect(core.state.pending.crashes).toEqual([])
  })

  it("dismisses them all with Don't send", async () => {
    const core = crashed()
    renderApp(core)
    const dialog = within(await screen.findByRole("alertdialog", { name: "PlayFX quit unexpectedly" }))
    await userEvent.click(dialog.getByRole("button", { name: "Don't send" }))
    await waitFor(() => {
      expect(core.state.pending.crashes).toEqual([])
    })
    expect(core.service.reportSend).not.toHaveBeenCalled()
    expect(screen.queryByRole("alertdialog")).not.toBeInTheDocument()
  })

  it("closed with Esc, leaves them pending for the next launch", async () => {
    const core = crashed()
    renderApp(core)
    await screen.findByRole("alertdialog", { name: "PlayFX quit unexpectedly" })
    await userEvent.keyboard("{Escape}")
    await waitFor(() => {
      expect(screen.queryByRole("alertdialog")).not.toBeInTheDocument()
    })
    expect(core.service.reportDismiss).not.toHaveBeenCalled()
    expect(core.state.pending.crashes).toHaveLength(2)
  })

  it("closes when a send fails, saying why (they're asked about again next time)", async () => {
    const core = crashed()
    vi.mocked(core.service.reportSend).mockReturnValue(
      Effect.fail(new CoreError({ command: "report_send", message: "Couldn't send the report: offline" })),
    )
    renderApp(core)
    const dialog = within(await screen.findByRole("alertdialog", { name: "PlayFX quit unexpectedly" }))
    await userEvent.click(dialog.getByRole("button", { name: "Send" }))
    expect(await screen.findByText("Couldn't send the report: offline")).toBeInTheDocument()
    expect(screen.queryByRole("alertdialog")).not.toBeInTheDocument()
    expect(core.state.pending.crashes).toHaveLength(2)
  })

  it("shows a crash's report only once reports are set up, so it's scrubbed as it's sent", async () => {
    const configured = Effect.runSync(Deferred.make<boolean>())
    // A failure applying the other saved settings doesn't keep reports from being set up.
    const core = fakeCore({ rendererStatus: Effect.fail(new CoreError({ command: "renderer_status", message: "no renderer" })) })
    core.state.pending = { crashes: [older, latest], errors: 1 }
    vi.mocked(core.service.reportsConfigure).mockReturnValue(Effect.asVoid(Deferred.await(configured)))
    renderApp(core, { paired: [pairedPs5] })
    await waitFor(() => {
      expect(core.service.reportsConfigure).toHaveBeenCalledWith({ auto: false, redact: ["HOST1", "Living Room", "a1b2c3d4e5f6"] })
    })
    expect(core.service.reportPreview).not.toHaveBeenCalled()
    act(() => {
      Effect.runSync(Deferred.succeed(configured, true))
    })
    expect(await screen.findByRole("alertdialog", { name: "PlayFX quit unexpectedly" })).toBeInTheDocument()
  })

  it("doesn't ask with reports sent automatically: the native side sends them", async () => {
    let asked = 0
    const core = fakeCore({ reportsPending: Effect.sync(() => { asked++; return { crashes: [latest], errors: 0 } }) })
    renderApp(core, { settings: { ...defaultSettings, autoReports: true } })
    await waitFor(() => {
      expect(core.service.reportsConfigure).toHaveBeenCalledWith({ auto: true, redact: [] })
    })
    expect(screen.queryByRole("alertdialog")).not.toBeInTheDocument()
    expect(asked).toBe(0)
  })

  it("never asks over a stream: it waits until the stream ends", async () => {
    const answer = Effect.runSync(Deferred.make<boolean>())
    const core = crashed()
    const pending = core.state.pending
    const gated = fakeCore({ reportsPending: Effect.as(Deferred.await(answer), pending) })
    gated.state.pending = pending
    renderApp(gated, { accountId, paired: [pairedPs5] })
    const consoles = await screen.findByRole("region", { name: "Consoles" })
    const item = within((await within(consoles).findByText("Living Room")).closest("li") ?? consoles)
    await userEvent.click(item.getByRole("button", { name: "Play" }))
    await screen.findByRole("button", { name: "Stop" })
    act(() => {
      gated.emitStream({ type: "connected" })
      Effect.runSync(Deferred.succeed(answer, true))
    })
    await waitFor(() => {
      expect(gated.service.reportPreview).toHaveBeenCalled()
    })
    expect(screen.queryByRole("alertdialog", { name: "PlayFX quit unexpectedly" })).not.toBeInTheDocument()
    await userEvent.click(screen.getByRole("button", { name: "Stop" }))
    await userEvent.click(within(await screen.findByRole("alertdialog", { name: /rest mode/ })).getByRole("button", { name: "Leave it on" }))
    expect(await screen.findByRole("alertdialog", { name: "PlayFX quit unexpectedly" })).toBeInTheDocument()
  })
})
