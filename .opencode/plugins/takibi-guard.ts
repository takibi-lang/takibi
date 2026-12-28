// The two policies that .claude/settings.json and .codex/hooks.json run before
// a shell command, for OpenCode. The rules themselves are in scripts/hooks/.
import { Plugin } from "@opencode/plugin"
import { spawnSync } from "node:child_process"
import { fileURLToPath } from "node:url"

const root = fileURLToPath(new URL("../..", import.meta.url))

export function refusal(command: string, cwd: string): string | undefined {
  const policies: Array<[string, string[]]> = [
    ["scripts/hooks/gh-issue-ascii-policy.sh", [command]],
    ["scripts/hooks/found-by-policy.sh", ["--command", command]],
  ]
  for (const [script, args] of policies) {
    const run = spawnSync("bash", [root + script, ...args], { cwd, encoding: "utf8" })
    if (run.status === 0) continue
    // Any other status refuses, so a policy that cannot run does not pass.
    return (run.stdout ?? "").trim() || (run.stderr ?? "").trim() || `${script} did not run`
  }
  return undefined
}

export default Plugin.define({
  id: "takibi.guard",
  async setup(ctx) {
    await ctx.tool.hook("execute.before", (event) => {
      if (event.tool !== "shell") return
      const input = event.input as { command?: unknown; workdir?: unknown }
      if (typeof input?.command !== "string") {
        throw new Error("takibi guard: the shell tool gave no command string to check")
      }
      const cwd = typeof input.workdir === "string" && input.workdir ? input.workdir : root
      const reason = refusal(input.command, cwd)
      if (reason) throw new Error(reason)
    })
  },
})
