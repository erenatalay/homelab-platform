import test from "node:test";
import assert from "node:assert/strict";
import { server } from "../server.mjs";

test("probes and root answer", async (t) => {
  await new Promise((resolve) => server.listen(0, resolve));
  t.after(() => server.close());
  const base = `http://127.0.0.1:${server.address().port}`;

  for (const [path, status] of [["/healthz", 200], ["/readyz", 200], ["/", 200], ["/nope", 404]]) {
    const res = await fetch(base + path);
    assert.equal(res.status, status, path);
    assert.match(res.headers.get("content-type"), /application\/json/);
  }
  const body = await (await fetch(base + "/")).json();
  assert.ok(body.message);
});
