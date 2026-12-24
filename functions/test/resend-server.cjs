"use strict";

// A pretend Resend on this machine. Each request is kept in `requests` and
// answered by the next function in `answers`, or accepted when there is none.

const {createServer} = require("node:http");

const KEY = "re_test_key_0123456789";

const reply = (status, body, headers = {}) => (_req, res) => {
  res.writeHead(status, {"Content-Type": "application/json", ...headers});
  res.end(typeof body === "string" ? body : JSON.stringify(body));
};
const accepted = reply(200, {id: "49a3999c-0ce1-4ea6-ab68-afcd6dc2e794"});
/** An error as Resend words it. */
const refusal = (status, name, message = "A message about someone@example.test") => reply(status, {statusCode: status, name, message});

async function resendServer(t) {
  const requests = [];
  const answers = [];
  const server = createServer((req, res) => {
    let raw = "";
    req.on("data", chunk => { raw += chunk; }).on("end", () => {
      requests.push({method: req.method, path: req.url, headers: req.headers, raw, body: JSON.parse(raw), at: performance.now()});
      (answers.shift() ?? accepted)(req, res);
    });
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise(resolve => {
    server.close(resolve);
    server.closeAllConnections();
  }));
  return {requests, answers, url: `http://127.0.0.1:${server.address().port}/emails`};
}

module.exports = {resendServer, reply, refusal, KEY};
