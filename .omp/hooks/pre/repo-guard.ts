// Hard-blocks tool calls that AGENTS.md forbids (adb global state, adb keys,
// shared-process kills, git sweeps). Rules: ../lib/guard-rules.ts.
// The user can still run a blocked command with `!` in the composer.
import { checkToolCall } from "../lib/guard-rules.ts";

type ToolCallEvent = { toolName: string; input: Record<string, unknown> };
type HookAPI = {
	on(event: "tool_call", handler: (event: ToolCallEvent) => Promise<{ block: true; reason: string } | undefined>): void;
};

export default function repoGuard(pi: HookAPI): void {
	pi.on("tool_call", async (event) => {
		const reason = checkToolCall(event.toolName, event.input ?? {});
		return reason ? { block: true, reason: `repo-guard: ${reason}` } : undefined;
	});
}
