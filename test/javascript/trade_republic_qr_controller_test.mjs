import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import test from "node:test";

// Execute the production consumer. Supply only the Stimulus host and browser
// boundaries that Node doesn't provide.
const hooks = registerHooks({
  resolve(name, context, next) {
    return next(name === "@hotwired/stimulus" ? "data:text/javascript,export class Controller {}" : name, context);
  },
});
const { default: QrController } = await import("../../app/javascript/controllers/trade_republic_qr_controller.js");
hooks.deregister();

function fixture(t, responses) {
  const controller = Object.assign(new QrController(), {
    pollUrlValue: "/poll_qr_login",
    cancelUrlValue: "/cancel_qr_login",
    challengeRefValue: "qr-ref",
    returnUrlValue: "/accounts#trade-republic",
    successTextValue: "Connected",
    errorTextValue: "Login failed",
    instructionTextValue: "Scan the QR code",
    loginTextValue: "Log in",
    intervalValue: 1000,
    timeoutValue: 120000,
    maxRetryDelayValue: 8000,
    labelTarget: {},
    statusTarget: {},
    buttonTarget: { disabled: false },
    codeTarget: { replaceChildren() {} },
    panelTarget: { hidden: false },
    hasLabelTarget: true,
  });
  const requests = [];
  const visits = [];
  const timers = [];
  const previous = Object.fromEntries(["fetch", "window", "document", "setTimeout", "clearTimeout"].map((key) => [key, globalThis[key]]));
  globalThis.document = { querySelector: () => ({ content: "fixture-csrf" }) };
  globalThis.window = { Turbo: { visit: (...args) => visits.push(args) } };
  globalThis.fetch = async (url, options) => {
    requests.push({ url, ...options });
    assert.ok(responses.length, "unexpected request");
    const response = responses.shift();
    return typeof response === "function" ? response() : response;
  };
  globalThis.setTimeout = (callback, delay) => timers.push({ callback, delay });
  globalThis.clearTimeout = () => {};
  t.mock.method(console, "warn", () => {});
  t.after(() => Object.assign(globalThis, previous));
  controller.connect();
  controller.polling = true;
  controller.startedAt = Date.now();
  return { controller, requests, visits, timers };
}

function json(data, status = 200) {
  return new Response(JSON.stringify(data), { status });
}

for (const [name, payload, message] of [
  ["duplicate HTTP 200", { status: "duplicate_connection", error: "Already connected" }, "Already connected"],
  ["unknown status", { status: "unexpected" }, "Login failed"],
  ["missing status", {}, "Login failed"],
]) {
  test(`${name} is terminal and never signals QR login success`, async (t) => {
    const { controller, visits, timers } = fixture(t, [json(payload)]);
    await controller.poll();
    assert.deepEqual(visits, []);
    assert.deepEqual(timers, []);
    assert.equal(controller.statusTarget.textContent, message);
    assert.equal(controller.labelTarget.textContent, "Log in");
    assert.equal(controller.buttonTarget.disabled, false);
    assert.equal(controller.polling, false);
  });
}

test("pending QR rotation and retryable failure poll again; accepted status alone succeeds", async (t) => {
  const { controller, requests, visits, timers } = fixture(t, [
    json({ status: "pending", qr_code_svg: "<svg>next</svg>" }),
    json({ error: "Retry later", retryable: true }, 503),
    json({ status: "ok" }),
  ]);
  await controller.poll();
  assert.equal(controller.codeTarget.innerHTML, "<svg>next</svg>");
  assert.equal(controller.statusTarget.textContent, "Scan the QR code");
  assert.deepEqual(visits, []);
  assert.equal(timers[0].delay, 1000);
  await timers[0].callback();
  assert.deepEqual(visits, []);
  assert.equal(timers[1].delay, 1000);
  await timers[1].callback();
  assert.equal(controller.statusTarget.textContent, "Connected");
  assert.deepEqual(visits, [["/accounts#trade-republic", { action: "replace" }]]);
  assert.equal(timers.length, 2);
  assert.equal(requests.length, 3);
  assert.ok(requests.every(({ url, method, body }) => url === "/poll_qr_login" && method === "POST" && body.get("challenge_ref") === "qr-ref"));
});

test("expired or disconnected QR polls cannot signal login success", async (t) => {
  let resolvePoll;
  const { controller, visits, timers, requests } = fixture(t, [
    json({ error: "Expired" }, 422),
    () => new Promise((resolve) => { resolvePoll = resolve; }),
  ]);
  await controller.poll();
  assert.equal(controller.statusTarget.textContent, "Login failed");
  const stale = controller.poll();
  controller.disconnect();
  assert.equal(requests[1].signal.aborted, true);
  resolvePoll(json({ status: "ok" }));
  await stale;
  assert.equal(controller.statusTarget.textContent, "Login failed");
  assert.deepEqual(visits, []);
  assert.deepEqual(timers, []);
});
