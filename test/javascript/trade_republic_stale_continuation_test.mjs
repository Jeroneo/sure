import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import test from "node:test";

const hooks = registerHooks({
  resolve(name, context, next) {
    return next(name === "@hotwired/stimulus" ? "data:text/javascript,export class Controller {}" : name, context);
  },
});
const { default: LoginController } = await import("../../app/javascript/controllers/trade_republic_login_controller.js");
const { default: QrController } = await import("../../app/javascript/controllers/trade_republic_qr_controller.js");
hooks.deregister();

function pushFixture(t, fetch) {
  const controller = Object.assign(new LoginController(), {
    urlValue: "/poll_login?challenge_ref=push-A",
    intervalValue: 1000,
    maxRetryDelayValue: 8000,
    timeoutValue: 125000,
  });
  const timers = [];
  const streams = [];
  const previous = Object.fromEntries(["fetch", "document", "Turbo", "setTimeout", "clearTimeout"].map((key) => [key, globalThis[key]]));
  Object.assign(globalThis, {
    fetch,
    document: { querySelector: () => ({ content: "csrf" }) },
    Turbo: { renderStreamMessage: (stream) => streams.push(stream) },
    setTimeout: (callback, delay) => timers.push({ callback, delay }),
    clearTimeout: () => {},
  });
  t.mock.method(console, "warn", () => {});
  t.after(() => Object.assign(globalThis, previous));
  controller.connect();
  return { controller, timers, streams };
}

test("the push poller sends its rendered reference and stops on supersession", async (t) => {
  const requests = [];
  const { timers, streams } = pushFixture(t, async (url, options) => {
    requests.push([url, options.method, options.body.get("authenticity_token")]);
    return new Response(null, { status: 409 });
  });
  await timers[0].callback();
  assert.deepEqual(requests, [["/poll_login?challenge_ref=push-A", "POST", "csrf"]]);
  assert.equal(timers.length, 1);
  assert.deepEqual(streams, []);
});

test("the push poller ignores a late stream after disconnect", async (t) => {
  let resolveBody;
  const body = new Promise((resolve) => { resolveBody = resolve; });
  const { controller, timers, streams } = pushFixture(t, async () => ({ ok: true, status: 200, text: () => body }));
  const outstanding = timers[0].callback();
  await Promise.resolve();
  controller.disconnect();
  resolveBody("<turbo-stream>old login</turbo-stream>");
  await outstanding;
  assert.deepEqual(streams, []);
  assert.equal(timers.length, 1);
});

test("a stale QR cancel from a rendered control sends only its original reference", async (t) => {
  const previous = Object.fromEntries(["fetch", "document", "Turbo"].map((key) => [key, globalThis[key]]));
  const requests = [];
  const streams = [];
  Object.assign(globalThis, {
    document: { querySelector: () => ({ content: "csrf" }) },
    fetch: async (url, options) => {
      requests.push([url, options.body.get("challenge_ref")]);
      return new Response(null, { status: 409 });
    },
    Turbo: { renderStreamMessage: (stream) => streams.push(stream) },
  });
  t.after(() => Object.assign(globalThis, previous));
  const controller = Object.assign(new QrController(), {
    cancelUrlValue: "/cancel_qr_login",
    challengeRefValue: "qr-A",
    panelTarget: {},
    codeTarget: { replaceChildren() {} },
    hasLabelTarget: true,
    labelTarget: {},
    buttonTarget: {},
  });
  controller.connect();
  controller.challengeRefValue = "qr-B";
  await controller.hideQr();
  assert.deepEqual(requests, [["/cancel_qr_login", "qr-A"]]);
  assert.deepEqual(streams, []);
});
