"use strict";

// Runs every test file as its own `node <file>` process and adds up the
// results. `npm test` uses this instead of `node --test`, because that command
// can loop forever on Node 22: https://github.com/nodejs/node/issues/62693.
// Node 24.18 and 26.2 fixed it; no Node 22 release has yet (checked up to
// 22.24.0).
//
//   node test/run.cjs                      every test file
//   node test/run.cjs test/a.test.js ...   only these

const {spawn} = require("node:child_process");
const {readdirSync} = require("node:fs");
const {availableParallelism} = require("node:os");
const {join} = require("node:path");

const LIMIT_MS = Number(process.env.TEST_FILE_LIMIT_MS) || 5 * 60 * 1000;
const COUNTS = ["tests", "pass", "fail", "cancelled", "skipped", "todo"];
const root = join(__dirname, "..");
const running = new Set();

const allFiles = () => [...readdirSync(__dirname).filter(name => name.endsWith(".test.js")).sort()
  .map(name => join("test", name)), "source.test.js"];

// The totals Node prints last, such as "# pass 12". Null when there are none.
function countsIn(output) {
  const counts = {};
  for (const name of COUNTS) {
    const found = [...output.matchAll(new RegExp(`^# ${name} (\\d+)$`, "gm"))].at(-1);
    if (!found) return null;
    counts[name] = Number(found[1]);
  }
  return counts;
}

function runFile(file, cwd) {
  const {NODE_TEST_CONTEXT: _, ...env} = process.env;
  return new Promise(resolve => {
    const startedAt = Date.now();
    const output = [];
    const results = [];
    const child = spawn(process.execPath, ["--test-reporter=tap", file], {cwd, env, stdio: ["ignore", "pipe", "pipe"]});
    running.add(child);
    const done = problem => {
      clearTimeout(timer);
      running.delete(child);
      const text = Buffer.concat(output).toString();
      const counts = countsIn(Buffer.concat(results).toString());
      // Exit code 0 isn't enough: a file can stop early or change its exit code.
      const missed = counts ? counts.fail + counts.cancelled : 0;
      resolve({file, text, counts, seconds: (Date.now() - startedAt) / 1000,
        problem: problem ?? (!counts ? "ended without a result" : missed ? `${missed} failed` : null)});
    };
    const timer = setTimeout(() => {
      child.kill("SIGKILL");
      // A program the file started may still hold these open.
      child.stdout.destroy();
      child.stderr.destroy();
      done(`stopped after ${LIMIT_MS / 1000} s`);
    }, LIMIT_MS);
    child.stdout.on("data", chunk => { output.push(chunk); results.push(chunk); });
    child.stderr.on("data", chunk => output.push(chunk));
    child.on("error", error => done(error.message));
    child.on("close", (code, signal) => done(code === 0 ? null : signal ? `ended by ${signal}` : `exit code ${code}`));
  });
}

async function main(files, cwd) {
  const startedAt = Date.now();
  const queue = [...files];
  const totals = Object.fromEntries(COUNTS.map(name => [name, 0]));
  const failed = [];
  const worker = async () => {
    while (queue.length) {
      const {file, text, counts, seconds, problem} = await runFile(queue.shift(), cwd);
      for (const name of COUNTS) totals[name] += counts?.[name] ?? 0;
      if (problem) {
        failed.push(`${file}: ${problem}`);
        console.log(`\n---- ${file} ----\n${text}`);
      }
      console.log(`${problem ? "FAILED" : "ok"} ${file} (${counts?.pass ?? 0} passed` +
        `${counts?.skipped ? `, ${counts.skipped} skipped` : ""}, ${seconds.toFixed(1)} s)`);
    }
  };
  await Promise.all(Array.from({length: Math.max(1, availableParallelism() - 1)}, worker));
  console.log(["", ...COUNTS.map(name => `# ${name} ${totals[name]}`), `# files ${files.length}`,
    `# seconds ${((Date.now() - startedAt) / 1000).toFixed(1)}`].join("\n"));
  if (failed.length) console.log(`\nFailed files:\n${failed.join("\n")}`);
  process.exitCode = failed.length || !files.length ? 1 : 0;
}

// Never leave a test file running after this process is stopped.
process.on("exit", () => { for (const child of running) child.kill("SIGKILL"); });
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => process.exit(1));

const chosen = process.argv.slice(2);
main(chosen.length ? chosen : allFiles(), chosen.length ? process.cwd() : root);
