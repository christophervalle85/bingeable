"use strict";

// An in-memory Firestore for tests without the emulator: only what search-store.js
// and show-detail-store.js use. Transactions run one at a time and apply
// their writes at commit. `db.transactions` counts runTransaction calls;
// `db.inject(fn)` queues a hook for the next transaction: it gets
// {stage: "before"|"after"} and may throw, before the body runs or after the
// commit (an ambiguous error such as DEADLINE_EXCEEDED).
function fakeFirestore() {
  const docs = new Map();
  const hooks = [];
  let queue = Promise.resolve();
  const snapshot = path => ({exists: docs.has(path), data: () => (docs.has(path) ? structuredClone(docs.get(path)) : undefined)});
  const ref = path => ({path, id: path.split("/").pop(), get: async () => { db.reads++; return snapshot(path); }});
  const db = {
    docs, transactions: 0, reads: 0,
    inject: hook => hooks.push(hook),
    collection: name => ({doc: id => ref(name + "/" + id)}),
    doc: path => ref(path),
    getAll: async (...refs) => refs.map(r => { db.reads++; return snapshot(r.path); }),
    runTransaction(fn) {
      db.transactions++;
      const hook = hooks.shift();
      const run = queue.then(async () => {
        hook?.({stage: "before"});
        const writes = [];
        const tx = {
          get: async r => { db.reads++; return snapshot(r.path); },
          getAll: async (...refs) => refs.map(r => { db.reads++; return snapshot(r.path); }),
          set: (r, data) => writes.push([r.path, data]),
          create: (r, data) => writes.push([r.path, data]),
          update: (r, data) => writes.push([r.path, {...docs.get(r.path), ...data}]),
        };
        const result = await fn(tx);
        for (const [path, data] of writes) docs.set(path, structuredClone(data));
        hook?.({stage: "after"});
        return result;
      });
      queue = run.catch(() => {});
      return run;
    },
  };
  return db;
}

module.exports = {fakeFirestore};
