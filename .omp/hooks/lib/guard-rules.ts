// Hard-block rules for agent tool calls in this repo. Source of each rule:
// AGENTS.md (Debugging wins, adb keys, Shared processes, Never destructive)
// and the omp prompt (no git sweeps, no shared-process kills, no secret reads).
// Pure functions only; the hook in ../pre/repo-guard.ts wires them in.

const ADB_KEY = /\.android\/(adbkey|adb_keys)/;

const SEPARATORS = /\|\||&&|;|\||&|\n|\$\(|`|\(|\)/;

// Wrappers that run their arguments as a command.
const WRAPPERS: Record<string, true> = {"sudo": true, "command": true, "exec": true, "nohup": true, "time": true, "env": true, "xargs": true, "nice": true, "caffeinate": true};

const ADB_FORBIDDEN: Record<string, true> = {"kill-server": true, "usb": true, "tcpip": true, "root": true, "unroot": true, "remount": true, "reboot": true, "reconnect": true, "disconnect": true, "disable-verity": true, "enable-verity": true, "sideload": true, "keygen": true};
// adb global options that take a value.
const ADB_VALUE_OPTS: Record<string, true> = {"-s": true, "-t": true, "-H": true, "-P": true, "-L": true};
// git global options that take a value.
const GIT_VALUE_OPTS: Record<string, true> = {"-C": true, "-c": true, "--git-dir": true, "--work-tree": true, "--namespace": true};

/** Split into words, honouring single/double quotes and backslash escapes. */
export function tokenize(segment: string): string[] {
	const out: string[] = [];
	let cur = "";
	let inWord = false;
	let quote: "'" | '"' | null = null;
	for (let i = 0; i < segment.length; i++) {
		const ch = segment[i];
		if (quote) {
			if (ch === quote) quote = null;
			else if (ch === "\\" && quote === '"' && i + 1 < segment.length) cur += segment[++i];
			else cur += ch;
			continue;
		}
		if (ch === "'" || ch === '"') {
			quote = ch;
			inWord = true;
		} else if (ch === "\\" && i + 1 < segment.length) {
			cur += segment[++i];
			inWord = true;
		} else if (/\s/.test(ch)) {
			if (inWord) out.push(cur);
			cur = "";
			inWord = false;
		} else {
			cur += ch;
			inWord = true;
		}
	}
	if (inWord) out.push(cur);
	return out;
}

const basename = (word: string) => word.slice(word.lastIndexOf("/") + 1);

/** Drop env assignments and wrapper commands so words[0] is the real program. */
function unwrap(words: string[]): string[] {
	let i = 0;
	while (i < words.length) {
		const w = words[i];
		const name = basename(w);
		if (/^[A-Za-z_][A-Za-z0-9_]*=/.test(w)) i++;
		else if (WRAPPERS[name] === true) {
			i++;
			while (i < words.length && words[i].startsWith("-")) i++;
		} else if (name === "timeout") {
			i++;
			while (i < words.length && words[i].startsWith("-")) i++;
			i++; // duration
		} else break;
	}
	return words.slice(i);
}

function checkAdb(args: string[]): string | null {
	let i = 0;
	while (i < args.length && args[i].startsWith("-")) i += ADB_VALUE_OPTS[args[i]] === true ? 2 : 1;
	const sub = args[i];
	if (sub && ADB_FORBIDDEN[sub] === true) {
		return `adb ${sub} changes global device/server state; the driver is a guest of the user's adb (AGENTS.md: Debugging wins). Ask the user to run it.`;
	}
	return null;
}

function checkGit(args: string[]): string | null {
	let i = 0;
	while (i < args.length && args[i].startsWith("-")) i += GIT_VALUE_OPTS[args[i]] === true ? 2 : 1;
	const sub = args[i];
	const rest = args.slice(i + 1);
	const has = (...flags: string[]) => rest.some((a) => flags.includes(a));
	const sweep = "sweeps other agents' work; stage named paths or use the eval commit helper";
	switch (sub) {
		case "add":
			if (has("-A", "--all", "-u", "--update", ".", ":/", "*") || rest.some((a) => /^-[a-zA-Z]*[Au]/.test(a)))
				return `git add ${rest.join(" ")} ${sweep}.`;
			return null;
		case "commit":
			if (has("-a", "--all") || rest.some((a) => /^-[a-zA-Z]*a/.test(a) && !a.startsWith("--")))
				return `git commit -a ${sweep}.`;
			return null;
		case "reset":
			return has("--hard", "--merge", "--keep") ? "git reset --hard discards uncommitted work." : null;
		case "push":
			return has("-f", "--force", "--force-with-lease", "--force-if-includes", "--mirror", "--delete", "-d") ||
				rest.some((a) => a.startsWith("+") || a.startsWith("--force") || a.startsWith(":"))
				? "Force or deleting push is not allowed."
				: null;
		case "clean":
			return rest.some((a) => /^-[a-zA-Z]*f/.test(a) || a === "--force") ? "git clean -f deletes untracked files." : null;
		case "checkout":
		case "restore":
			return has(".", ":/", "*") ? `git ${sub} . discards other agents' changes; name the paths.` : null;
		case "stash":
			return ["list", "show"].includes(rest[0] ?? "") ? null : "git stash sweeps other agents' work.";
		case "reflog":
			return rest[0] === "expire" ? "git reflog expire removes recovery history." : null;
		case "gc":
			return rest.some((a) => a.startsWith("--prune")) ? "git gc --prune removes recovery history." : null;
		default:
			return null;
	}
}

function checkSegment(words: string[], depth: number): string | null {
	const cmd = unwrap(words);
	if (cmd.length === 0) return null;
	const name = basename(cmd[0]);
	const args = cmd.slice(1);
	if (name === "adb") return checkAdb(args);
	if (name === "fastboot") return "fastboot is never allowed (AGENTS.md: Never destructive outside the root).";
	if (name === "git") return checkGit(args);
	if (name === "pkill" || name === "killall")
		return `${name} kills shared processes by name; kill only processes you started, by pid (AGENTS.md: Shared processes).`;
	if (name === "launchctl" && /^(stop|kill|unload|bootout|remove|disable)$/.test(args[0] ?? ""))
		return `launchctl ${args[0]} touches launchd services (AGENTS.md: Shared processes).`;
	if (/^(ba|z|da|k)?sh$/.test(name) && depth < 4) {
		const c = args.indexOf("-c");
		if (c >= 0 && args[c + 1]) return checkCommand(args[c + 1], depth + 1);
	}
	return null;
}

/** Returns a block reason for a shell command, or null when allowed. */
export function checkCommand(command: string, depth = 0): string | null {
	if (ADB_KEY.test(command)) return "adb key material is never read or touched (AGENTS.md: adb keys).";
	for (const segment of command.split(SEPARATORS)) {
		const reason = checkSegment(tokenize(segment), depth);
		if (reason) return reason;
	}
	return null;
}

/** String literals in eval code; each one may be a shell command (sh, subprocess). */
export function stringLiterals(code: string): string[] {
	const out: string[] = [];
	const re = /"""([\s\S]*?)"""|'''([\s\S]*?)'''|"((?:[^"\\\n]|\\.)*)"|'((?:[^'\\\n]|\\.)*)'|`((?:[^`\\]|\\.)*)`/g;
	for (const m of code.matchAll(re)) out.push(m[1] ?? m[2] ?? m[3] ?? m[4] ?? m[5] ?? "");
	return out;
}

/** Returns a block reason for a tool call, or null when allowed. */
export function checkToolCall(toolName: string, input: Record<string, unknown>): string | null {
	if (toolName === "bash") return checkCommand(String(input.command ?? ""));
	if (toolName === "eval") {
		const code = String(input.code ?? "");
		if (ADB_KEY.test(code)) return "adb key material is never read or touched (AGENTS.md: adb keys).";
		for (const lit of stringLiterals(code)) {
			const reason = checkCommand(lit);
			if (reason) return reason;
		}
		return null;
	}
	for (const key of ["path", "paths"]) {
		const v = input[key];
		const values = Array.isArray(v) ? v : [v];
		if (values.some((p) => typeof p === "string" && ADB_KEY.test(p)))
			return "adb key material is never read or touched (AGENTS.md: adb keys).";
	}
	return null;
}
