import { Effect, Fiber } from "effect"
import { createContext, use, useEffect, useState, type ReactNode } from "react"
import type { Edition } from "@/core/schema"
import * as actions from "./actions"
import { useRuntime } from "./runtime"

// Which PlayFX this is (see src-tauri/src/edition.rs): the GitHub edition updates itself and has Steady Wi-Fi; the
// Mac App Store edition has neither. Read once from the native side; unknown (undefined) until it answers, and while
// it's unknown neither edition's own parts show.

/** null: no provider above (a bug); undefined: not known yet. */
const EditionContext = createContext<Edition | undefined | null>(null)

export const EditionProvider = ({ children }: { readonly children: ReactNode }) => {
  const runtime = useRuntime()
  const [edition, setEdition] = useState<Edition | undefined>(undefined)
  useEffect(() => {
    const fiber = runtime.runFork(
      Effect.match(Effect.tapError(actions.appInfo, (error) => Effect.logWarning(`Couldn't tell the edition: ${error.message}`)), {
        onSuccess: (info) => { setEdition(info.edition) },
        onFailure: () => undefined,
      }),
    )
    return () => { runtime.runFork(Fiber.interrupt(fiber)) }
  }, [runtime])
  return <EditionContext value={edition}>{children}</EditionContext>
}

/** This build's edition, or undefined while it isn't known yet. */
export const useEdition = (): Edition | undefined => {
  const edition = use(EditionContext)
  if (edition === null) throw new Error("The edition needs an <EditionProvider> above it")
  return edition
}
