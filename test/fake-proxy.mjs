// A fake BacAlt team proxy for test/test.sh and test/test.ps1. It serves Fair
// Share's usage page and the model list, the two things the installer asks
// the proxy for.
//
//   node test/fake-proxy.mjs <folder>
//
// It writes the port it listens on to <folder>/port. The usage page names the
// scripts URL in <folder>/scripts, read on every request so a test can change
// it. The model list accepts only the keys in names below.
// An address that starts with /when/<name> works only once <folder>/<name>
// exists, like a proxy that a computer reaches after it joins the network.
import fs from "node:fs";
import http from "node:http";
import path from "node:path";

const dir = process.argv[2];
const names = { "sk-team-good": "test", "sk-team-other-0002": "Other Person" };
const server = http.createServer((req, res) => {
  const [, gate, rest] = /^\/when\/(\w+)(\/.*)$/.exec(req.url) ?? [];
  if (gate) {
    req.url = rest;
    if (!fs.existsSync(path.join(dir, gate))) {
      res.statusCode = 503;
      res.end();
      return;
    }
  }
  if (req.url === "/v0/resource/plugins/fairshare/usage") {
    const scripts = fs.readFileSync(path.join(dir, "scripts"), "utf8").trim();
    res.setHeader("Content-Type", "text/html");
    res.end(`<!doctype html>\n<script>\nconst SCRIPTS = "${scripts}";\n</script>\n`);
    return;
  }
  if (req.url === "/v1/models") {
    const name = names[(req.headers.authorization ?? "").replace("Bearer ", "")];
    if (!name) {
      res.statusCode = 401;
      res.end('{"error":"invalid key"}');
      return;
    }
    const usage = req.headers["x-fairshare-usage"] === "1";
    const setup = { public_url: `http://127.0.0.1:${server.address().port}/`, agy_model: "Gemini 4 Hydrogen (High)", agy_models: ["claude-opus-5-5", "gpt-6.1-sol"] };
    res.setHeader("Content-Type", "application/json");
    if (usage) res.setHeader("X-Fairshare-Usage", "1");
    res.end(JSON.stringify({ object: "list", data: [{ id: "claude-opus-5-5" }], ...(usage ? { name, setup } : {}) }));
    return;
  }
  res.statusCode = 404;
  res.end();
});
server.listen(0, "127.0.0.1", () => fs.writeFileSync(path.join(dir, "port"), String(server.address().port)));
