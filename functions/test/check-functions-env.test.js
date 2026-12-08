"use strict";

// Runs scripts/check-functions-env.sh (the functions predeploy guard) against
// fixture directories it creates in the OS temp directory. It never points
// the script at the real functions/ directory.

const assert = require("node:assert/strict");
const {spawnSync} = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const test = require("node:test");

const SCRIPT = path.join(__dirname, "..", "..", "scripts", "check-functions-env.sh");
// Values the script must never print.
const SECRET_VALUE = "value-that-must-not-print-7f3a";

function fixture(t, files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "functions-env-"));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  for (const [name, content] of Object.entries(files)) fs.writeFileSync(path.join(dir, name), content);
  return dir;
}

// GCLOUD_PROJECT is cleared unless a test sets it, because the emulator run
// (firebase emulators:exec) sets it for this process.
function run(dir, {project, env = {}} = {}) {
  const args = project === undefined ? [SCRIPT, dir] : [SCRIPT, dir, project];
  const childEnv = {...process.env, ...env};
  if (!("GCLOUD_PROJECT" in env)) delete childEnv.GCLOUD_PROJECT;
  const result = spawnSync("bash", args, {encoding: "utf8", env: childEnv});
  return {status: result.status, output: result.stdout + result.stderr};
}

const MODE = "CALLER_CHECK_MODE=enforce\n";

test("clean deploy env files pass silently", t => {
  const dir = fixture(t, {
    ".env": `TMDB_LANGUAGE=en-US\nAPP_CHECK_APP_ID=${SECRET_VALUE}\n`,
    ".env.demo-project": "CALLER_CHECK_MODE=monitor\n# CALLER_CHECK_MODE=off\nBUDGET_THRESHOLD_USD=25\n",
    ".env.prod": "CALLER_CHECK_MODE=enforce\nNOT_FUNCTIONS_EMULATOR=true\nMY_CALLER_CHECK_MODE=off\n",
  });
  assert.deepEqual(run(dir, {project: "demo-project"}), {status: 0, output: ""});
  // firebase deploy passes the project to predeploy hooks as GCLOUD_PROJECT.
  assert.deepEqual(run(dir, {env: {GCLOUD_PROJECT: "demo-project"}}), {status: 0, output: ""});
});

test("an empty directory fails: the check mode must be an explicit choice", t => {
  const {status, output} = run(fixture(t, {}), {project: "demo-project"});
  assert.equal(status, 1);
  assert.match(output, /CALLER_CHECK_MODE is not set to monitor or enforce in \.env or \.env\.demo-project/);
  assert.match(output, /deploy stopped\.$/m);
});

test("the mode counts only from .env or .env.<project ID>", t => {
  const dir = fixture(t, {
    ".env": "TMDB_LANGUAGE=en-US\n",
    ".env.demo-project": "CALLER_CHECK_MODE=monitor\n",
    // Loaded only when the deploy names this alias, which the hook can't see.
    ".env.default": "CALLER_CHECK_MODE=enforce\n",
    // Emulator only.
    ".env.local": "CALLER_CHECK_MODE=enforce\n",
  });
  assert.equal(run(dir, {project: "demo-project"}).status, 0);
  const other = run(dir, {project: "other-project"});
  assert.equal(other.status, 1);
  assert.match(other.output, /not set to monitor or enforce in \.env or \.env\.other-project/);
  const unknown = run(dir);
  assert.equal(unknown.status, 1);
  assert.match(unknown.output, /not set to monitor or enforce in \.env \(no project ID given/);
  // .env alone is enough for any project.
  assert.equal(run(fixture(t, {".env": MODE}), {project: "any-project"}).status, 0);
  assert.equal(run(fixture(t, {".env": MODE})).status, 0);
});

test("an explicit project ID argument wins over GCLOUD_PROJECT", t => {
  const dir = fixture(t, {".env.demo-project": "CALLER_CHECK_MODE=monitor\n"});
  assert.equal(run(dir, {project: "demo-project", env: {GCLOUD_PROJECT: "other-project"}}).status, 0);
  assert.equal(run(dir, {project: "other-project", env: {GCLOUD_PROJECT: "demo-project"}}).status, 1);
});

test("a project ID that is not a plain ID is an error", t => {
  for (const project of ["../x", "a/b", "Demo", "-x", ".env"]) {
    assert.equal(run(fixture(t, {".env": MODE}), {project}).status, 2, project);
  }
});

test("monitor and enforce count in any case, quoted or not", t => {
  for (const line of ["CALLER_CHECK_MODE=monitor", "CALLER_CHECK_MODE=enforce", "CALLER_CHECK_MODE=MONITOR",
    'CALLER_CHECK_MODE="Enforce"', "CALLER_CHECK_MODE='monitor'", 'export CALLER_CHECK_MODE = " enforce " # note',
    "CALLER_CHECK_MODE=monitor\r", "  CALLER_CHECK_MODE=enforce#note"]) {
    assert.deepEqual(run(fixture(t, {".env": line + "\n"})), {status: 0, output: ""}, JSON.stringify(line));
  }
});

test("any other CALLER_CHECK_MODE value fails in any deploy env file, without printing it", t => {
  for (const line of ["CALLER_CHECK_MODE=offline", "CALLER_CHECK_MODE=", 'CALLER_CHECK_MODE=""', "CALLER_CHECK_MODE=monitorx",
    "CALLER_CHECK_MODE=monitor enforce", `CALLER_CHECK_MODE=${SECRET_VALUE}`, "caller_check_mode=monitor",
    "CALLER_CHECK_MODE=\"monitor'"]) {
    // .env sets a valid mode; the bad value is in another file, so the
    // failure is that file's, not a missing mode.
    const {status, output} = run(fixture(t, {".env": MODE, ".env.example": line + "\n"}));
    assert.equal(status, 1, JSON.stringify(line));
    assert.match(output, /\.env\.example sets CALLER_CHECK_MODE to something other than monitor or enforce/);
    assert.doesNotMatch(output, /is not set to monitor or enforce/);
    assert.equal(output.includes(SECRET_VALUE), false);
  }
  // A valid line does not excuse a bad one in the same file.
  const twice = run(fixture(t, {".env": "CALLER_CHECK_MODE=enforce\nCALLER_CHECK_MODE=offline\n"}));
  assert.equal(twice.status, 1);
  assert.match(twice.output, /\.env sets CALLER_CHECK_MODE to something other than monitor or enforce/);
});

test("FUNCTIONS_EMULATOR in any deploy env file fails, naming the file and key but no value", t => {
  for (const line of [`FUNCTIONS_EMULATOR=${SECRET_VALUE}`, `  export FUNCTIONS_EMULATOR = "${SECRET_VALUE}"`,
    `functions_emulator=${SECRET_VALUE}`]) {
    const dir = fixture(t, {".env": MODE, ".env.dev-project": `TMDB_LANGUAGE=en-US\n${line}\n`});
    const {status, output} = run(dir);
    assert.equal(status, 1, line);
    assert.match(output, /\.env\.dev-project sets FUNCTIONS_EMULATOR/);
    assert.match(output, /Move emulator settings to functions\/\.env\.local/);
    assert.equal(output.includes(SECRET_VALUE), false);
    assert.equal(output.includes("TMDB_LANGUAGE"), false);
  }
});

test("FIREBASE_AUTH_EMULATOR_HOST fails", t => {
  const {status, output} = run(fixture(t, {".env": `${MODE}FIREBASE_AUTH_EMULATOR_HOST=${SECRET_VALUE}:9099\n`}));
  assert.equal(status, 1);
  assert.match(output, /\.env sets FIREBASE_AUTH_EMULATOR_HOST/);
  assert.equal(output.includes(SECRET_VALUE), false);
});

test("CALLER_CHECK_MODE=off fails in every spelling; a commented-out line is ignored", t => {
  for (const line of ["CALLER_CHECK_MODE=off", "CALLER_CHECK_MODE=OFF", 'CALLER_CHECK_MODE="off"', "CALLER_CHECK_MODE='off'",
    "export CALLER_CHECK_MODE=off", "CALLER_CHECK_MODE = off # for testing", "CALLER_CHECK_MODE=off\r"]) {
    const {status, output} = run(fixture(t, {".env": MODE, ".env.dev": line + "\n"}));
    assert.equal(status, 1, JSON.stringify(line));
    assert.match(output, /\.env\.dev sets CALLER_CHECK_MODE to off/);
    assert.doesNotMatch(output, /something other than/);
  }
  assert.equal(run(fixture(t, {".env": MODE, ".env.dev": "#CALLER_CHECK_MODE=off\n"})).status, 0);
});

test(".env.local is emulator-only and not checked", t => {
  const dir = fixture(t, {
    ".env": MODE,
    ".env.local": "FUNCTIONS_EMULATOR=true\nCALLER_CHECK_MODE=off\nFIREBASE_AUTH_EMULATOR_HOST=127.0.0.1:9099\n",
  });
  assert.deepEqual(run(dir), {status: 0, output: ""});
});

test("every problem in every file is reported, and the deploy stops", t => {
  const dir = fixture(t, {
    ".env": "FUNCTIONS_EMULATOR=true\n",
    ".env.a": "CALLER_CHECK_MODE=off\nFIREBASE_AUTH_EMULATOR_HOST=x\n",
    ".env.b": "CALLER_CHECK_MODE=sometimes\n",
  });
  const {status, output} = run(dir, {project: "a"});
  assert.equal(status, 1);
  for (const expected of [".env sets FUNCTIONS_EMULATOR", ".env.a sets FIREBASE_AUTH_EMULATOR_HOST",
    ".env.a sets CALLER_CHECK_MODE to off", ".env.b sets CALLER_CHECK_MODE to something other than monitor or enforce",
    "CALLER_CHECK_MODE is not set to monitor or enforce in .env or .env.a", "deploy stopped"]) {
    assert.ok(output.includes(expected), expected);
  }
});

test("an unreadable env file fails instead of passing unchecked", {skip: process.getuid?.() === 0 ? "root reads anything" : false},
  t => {
    const dir = fixture(t, {".env": MODE, ".env.locked": "CALLER_CHECK_MODE=off\n"});
    // Removing the fixture directory afterwards needs only the directory's permissions.
    fs.chmodSync(path.join(dir, ".env.locked"), 0o000);
    const {status, output} = run(dir);
    assert.equal(status, 1);
    assert.match(output, /\.env\.locked is not readable/);
  });

test("a missing directory is an error", () => {
  assert.equal(run(path.join(os.tmpdir(), "does-not-exist-" + process.pid)).status, 2);
});

test("firebase.json runs the guard before every functions deploy", () => {
  const config = JSON.parse(fs.readFileSync(path.join(__dirname, "..", "..", "firebase.json"), "utf8"));
  assert.deepEqual(config.functions.predeploy, ['bash "$PROJECT_DIR/scripts/check-functions-env.sh" "$RESOURCE_DIR"']);
});
