import { Effect } from "effect"
import { StrictMode } from "react"
import { createRoot } from "react-dom/client"
import { App } from "./app/App"
import { seedDevStorage } from "./app/devSeed"
import { RuntimeProvider } from "./app/runtime"
import { watchWindowErrors } from "./app/windowErrors"
import { LocalStorageLive } from "./core/preferences"
import { makeAppRuntime } from "./core/runtime"
import "./index.css"

const runtime = makeAppRuntime()

// Uncaught errors and unhandled rejections go to the log at error level (and so into error reports).
runtime.runFork(watchWindowErrors(window))

const mount = (): void => {
  const root = document.getElementById("root")
  if (!root) return
  createRoot(root).render(
    <StrictMode>
      <RuntimeProvider runtime={runtime}>
        <App />
      </RuntimeProvider>
    </StrictMode>,
  )
}

// Dev E2E seeding (no-op in production); then mount, whatever happened.
Effect.runFork(seedDevStorage.pipe(Effect.provide(LocalStorageLive), Effect.ensuring(Effect.sync(mount))))
