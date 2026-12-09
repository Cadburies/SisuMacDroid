// Run: node --test .omp/hooks/lib/guard-rules.test.ts
import assert from "node:assert/strict";
import { test } from "node:test";
import { checkCommand, checkToolCall } from "./guard-rules.ts";

const blocked = [
	"adb kill-server",
	"/opt/platform-tools/adb -s emulator-5554 tcpip 5555",
	"ANDROID_SERIAL=x adb -H 127.0.0.1 -P 5037 usb",
	"adb root",
	"adb remount",
	"adb disconnect 192.168.1.5:5555",
	"adb reconnect offline",
	"fastboot devices",
	"pkill adb",
	"sudo killall java",
	"launchctl bootout gui/501/com.example",
	"cat ~/.android/adbkey.pub",
	"cp $HOME/.android/adb_keys /tmp",
	"git add -A",
	"git add --all",
	"git add -u",
	"git add .",
	"git -C sub add .",
	"git commit -am wip",
	"git commit --all -m wip",
	"git reset --hard HEAD~1",
	"git push --force origin main",
	"git push -f",
	"git push origin +main",
	"git push origin :main",
	"git clean -fdx",
	"git checkout -- .",
	"git restore .",
	"git stash",
	"git stash pop",
	"git reflog expire --all",
	"git gc --prune=now",
	"echo ok && git add -A",
	"ls | xargs pkill",
	"bash -c 'adb kill-server'",
	"timeout 5 adb usb",
	"(cd x; git add .)",
	"echo $(adb root)",
];

const allowed = [
	"adb devices -l",
	"adb -s ABC shell ls /sdcard",
	"adb forward --list",
	"git add Sources/Foo.swift scripts/gate.sh",
	"git commit -m 'adds -a flag docs'",
	"git push origin main",
	"git reset HEAD Sources/Foo.swift",
	"git checkout -b feature",
	"git restore --source=HEAD Sources/Foo.swift",
	"git stash list",
	"git log --oneline",
	"kill 12345",
	"echo 'pkill is forbidden'",
	"grep -rn 'git add -A' docs",
	"./scripts/gate.sh",
	"launchctl list",
];

test("blocks forbidden commands", () => {
	for (const cmd of blocked) assert.ok(checkCommand(cmd), `should block: ${cmd}`);
});

test("allows routine commands", () => {
	for (const cmd of allowed) assert.equal(checkCommand(cmd), null, `should allow: ${cmd}`);
});

test("tool calls: paths, eval literals, unrelated tools", () => {
	assert.ok(checkToolCall("read", { path: "/Users/x/.android/adbkey" }));
	assert.ok(checkToolCall("grep", { pattern: "x", path: "~/.android/adb_keys" }));
	assert.ok(checkToolCall("eval", { code: 'await sh("git add -A")' }));
	assert.ok(checkToolCall("eval", { code: "import subprocess\nsubprocess.run('adb kill-server', shell=True)" }));
	assert.ok(checkToolCall("bash", { command: "pkill -f emulator" }));
	assert.equal(checkToolCall("eval", { code: 'print("hello")' }), null);
	assert.equal(checkToolCall("read", { path: "AGENTS.md" }), null);
	// Docs may mention forbidden commands; edit/write bodies are not commands.
	assert.equal(checkToolCall("write", { path: "notes.md", content: "never run adb kill-server" }), null);
});
