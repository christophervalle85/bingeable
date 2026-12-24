"use strict";

const assert = require("node:assert/strict");
const {spawn, spawnSync} = require("node:child_process");
const {once} = require("node:events");
const {mkdtempSync, readFileSync, rmSync, writeFileSync} = require("node:fs");
const {tmpdir} = require("node:os");
const {join} = require("node:path");
const test = require("node:test");
const {setTimeout: sleep} = require("node:timers/promises");

// Never ends by itself in time, but doesn't outlive a broken launcher for long.
const BUSY = "for (const end = Date.now() + 60000; Date.now() < end;);\n";
const PASSES = 'require("node:test")("fine", () => {});\n';

function folderWith(t, contents) {
  const folder = mkdtempSync(join(tmpdir(), "run-test-"));
  t.after(() => rmSync(folder, {recursive: true, force: true}));
  for (const [name, content] of Object.entries(contents)) writeFileSync(join(folder, name), content);
  return folder;
}

// Runs the launcher on files with this content and returns its result.
function launch(t, contents, env = {}) {
  const folder = folderWith(t, contents);
  const {status, stdout} = spawnSync(process.execPath, [join(__dirname, "run.cjs"), ...Object.keys(contents)],
    {cwd: folder, env: {...process.env, ...env}, encoding: "utf8", timeout: 30000, killSignal: "SIGKILL"});
  return {status, stdout};
}

test("passing files exit with 0 and their results are added up", t => {
  const {status, stdout} = launch(t, {"a.js": PASSES,
    "b.js": PASSES + 'require("node:test")("later", {skip: true}, () => {});\n'});
  assert.equal(status, 0, stdout);
  assert.match(stdout, /^# tests 3\n# pass 2\n# fail 0\n# cancelled 0\n# skipped 1\n# todo 0\n# files 2$/m);
});

for (const [name, content, reason] of [
  ["a failing test", 'require("node:test")("broken", () => { throw new Error("the reason"); });\n', /the reason/],
  ["a file that can't load", 'require("./missing");\n', /Cannot find module/],
  ["a failing test in a file that exits with 0",
    'require("node:test")("broken", () => { throw new Error("the reason"); });\n' +
    'process.on("exit", () => { process.exitCode = 0; });\n', /b\.js: 1 failed/],
  ["a file that stops early with exit code 0", PASSES + "process.exit(0);\n", /b\.js: ended without a result/],
]) {
  test(`${name} fails the run and says why`, t => {
    const {status, stdout} = launch(t, {"a.js": PASSES, "b.js": content});
    assert.equal(status, 1, stdout);
    assert.match(stdout, /^ok a\.js/m);
    assert.match(stdout, /^FAILED b\.js/m);
    assert.match(stdout, reason);
  });
}

test("a program left running by a stopped file doesn't hold up the run", t => {
  const {status, stdout} = launch(t, {"b.js":
    'require("node:child_process").spawn("sleep", ["20"], {stdio: "inherit"});\n' + BUSY}, {TEST_FILE_LIMIT_MS: "2000"});
  assert.equal(status, 1, stdout);
  assert.ok(Number(/^# seconds ([\d.]+)$/m.exec(stdout)[1]) < 15, stdout);
});

test("stopping the run stops its test files", {timeout: 30000}, async t => {
  const folder = folderWith(t, {"b.js": 'require("node:fs").writeFileSync("pid", String(process.pid));\n' + BUSY});
  const run = spawn(process.execPath, [join(__dirname, "run.cjs"), "b.js"], {cwd: folder, stdio: "ignore"});
  t.after(() => run.kill("SIGKILL"));
  const pid = () => { try { return Number(readFileSync(join(folder, "pid"), "utf8")); } catch { return 0; } };
  const alive = () => { try { return process.kill(pid(), 0); } catch { return false; } };
  while (!pid()) await sleep(50);
  assert.ok(alive());
  run.kill("SIGTERM");
  assert.deepEqual(await once(run, "exit"), [1, null]);
  while (alive()) await sleep(50);
});

test("a file that never ends is stopped and named", t => {
  const {status, stdout} = launch(t, {"a.js": PASSES, "b.js": BUSY}, {TEST_FILE_LIMIT_MS: "2000"});
  assert.equal(status, 1, stdout);
  assert.match(stdout, /^b\.js: stopped after 2 s$/m);
});

// `node --test` loops forever on these bytes: they look like the start of one
// of its own messages, and the rest never comes.
test("output that freezes `node --test` on Node 22 is only output here", t => {
  const {status, stdout} = launch(t, {"a.js": PASSES +
    'require("node:fs").writeSync(1, Buffer.from([0xff, 0x0f, 0x7f, 0xff, 0xff, 0xff]));\n'});
  assert.equal(status, 0, stdout);
});
