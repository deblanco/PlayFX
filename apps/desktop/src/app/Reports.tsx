import { Option } from "effect"
import { Send } from "lucide-react"
import { useEffect, useId, useMemo, useRef, useState } from "react"
import { toast } from "sonner"
import {
  AlertDialog,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog"
import { Button } from "@/components/ui/button"
import { Textarea } from "@/components/ui/textarea"
import * as reporting from "./reporting"
import { useFork, useRun } from "./runtime"

// Anonymous reports: "Send report…" in Settings › Diagnostics, and at launch, the crashes since PlayFX last ran.

const sentMessage = "Report sent. Thank you."
const anonymous = "It's anonymous: no account, no consoles, no addresses."

/** Wider than a question: the report is shown in full. */
const reportDialog = "data-[size=default]:max-w-lg data-[size=default]:sm:max-w-lg"

/** The report exactly as it would be sent, in full. */
const WhatsSent = ({ payload }: { readonly payload: string | undefined }) => {
  const id = useId()
  return (
    <div className="flex min-w-0 flex-col gap-1.5">
      <span id={id} className="text-xs font-medium text-muted-foreground">What's sent</span>
      <pre
        aria-labelledby={id}
        tabIndex={0}
        className="max-h-64 overflow-auto rounded-lg border border-white/10 bg-black/30 p-2.5 font-mono text-[11px] leading-snug break-all whitespace-pre-wrap text-foreground/90 select-text"
      >
        {payload ?? "Preparing the report…"}
      </pre>
    </div>
  )
}

/** The dialog's inside: a description, the preview (built again once the description stays put), Cancel / Send.
 * Send sends the preview shown, and only once it shows the description as it is. */
const ManualReport = ({ onSent }: { readonly onSent: () => void }) => {
  const run = useRun()
  const id = useId()
  const [description, setDescription] = useState("")
  const [shown, setShown] = useState<{ readonly description: string; readonly payload: string } | undefined>(undefined)
  const [sending, setSending] = useState(false)
  useFork(
    useMemo(() => reporting.previewManualReport(description, (payload) => { setShown({ description, payload }) }), [description]),
  )
  const current = shown?.description.trim() === description.trim() ? shown : undefined
  const send = () => {
    if (current === undefined) return
    setSending(true)
    run(reporting.sendManualReport(current.description, current.payload), {
      onSuccess: () => {
        toast.success(sentMessage)
        onSent()
      },
      onFailure: () => { setSending(false) },
    })
  }
  return (
    <>
      <AlertDialogHeader>
        <AlertDialogTitle>Send a report</AlertDialogTitle>
        <AlertDialogDescription>
          {anonymous} It goes with the end of the log, and is kept for 30 days.
        </AlertDialogDescription>
      </AlertDialogHeader>
      <div className="flex min-w-0 flex-col gap-1.5">
        <label htmlFor={id} className="text-xs font-medium text-muted-foreground">What happened? (optional)</label>
        <Textarea
          id={id}
          value={description}
          maxLength={4000}
          placeholder="What you did, and what went wrong"
          className="max-h-40"
          onChange={(event) => { setDescription(event.target.value) }}
        />
      </div>
      <WhatsSent payload={shown?.payload} />
      <AlertDialogFooter>
        <AlertDialogCancel disabled={sending}>Cancel</AlertDialogCancel>
        <Button onClick={send} disabled={sending || current === undefined}>Send</Button>
      </AlertDialogFooter>
    </>
  )
}

/** Settings › Diagnostics: "Send report…", and its dialog. */
export const SendReportButton = () => {
  const [open, setOpen] = useState(false)
  return (
    <>
      <Button variant="secondary" size="sm" onClick={() => { setOpen(true) }}>
        <Send /> Send report…
      </Button>
      <AlertDialog open={open} onOpenChange={setOpen}>
        <AlertDialogContent className={reportDialog}>
          <ManualReport onSent={() => { setOpen(false) }} />
        </AlertDialogContent>
      </AlertDialog>
    </>
  )
}

/**
 * At launch, once reports are set up with the saved settings (`ready`): the crashes since PlayFX last ran, if any,
 * every report shown, with "Don't send" and "Send". Not with reports sent automatically (the native side sends them), and never over a stream (it
 * waits until the stream ends). Closed any other way, it asks again at the next launch.
 */
export const CrashReportPrompt = ({ ready, auto, streaming }: {
  readonly ready: boolean
  readonly auto: boolean
  readonly streaming: boolean
}) => {
  const run = useRun()
  const [prompt, setPrompt] = useState<reporting.CrashPrompt | undefined>(undefined)
  const [sending, setSending] = useState(false)
  const asked = useRef(false)
  useEffect(() => {
    if (!ready || asked.current) return
    asked.current = true
    if (!auto) run(reporting.crashPrompt, { onSuccess: (found) => { setPrompt(Option.getOrUndefined(found)) } })
  }, [ready, auto, run])
  if (prompt === undefined) return null
  const close = () => { setPrompt(undefined) }
  const send = () => {
    setSending(true)
    run(reporting.sendCrashes(prompt.crashes), {
      onSuccess: () => {
        toast.success(sentMessage)
        close()
      },
      onFailure: close,
    })
  }
  const dismiss = () => {
    close()
    run(reporting.dismissCrashes(prompt.crashes.map((c) => c.crash)))
  }
  const many = prompt.crashes.length > 1
  return (
    <AlertDialog open={!auto && !streaming} onOpenChange={(open) => { if (!open) close() }}>
      <AlertDialogContent className={reportDialog}>
        <AlertDialogHeader>
          <AlertDialogTitle>PlayFX quit unexpectedly</AlertDialogTitle>
          <AlertDialogDescription>
            {reporting.crashLine(prompt)} {many ? `Send the ${String(prompt.crashes.length)} reports` : "Send a report"} so it
            can be fixed? {anonymous}
          </AlertDialogDescription>
        </AlertDialogHeader>
        <WhatsSent payload={reporting.promptPayloads(prompt)} />
        <AlertDialogFooter>
          <Button variant="outline" disabled={sending} onClick={dismiss}>Don't send</Button>
          <Button disabled={sending} onClick={send}>Send</Button>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  )
}
