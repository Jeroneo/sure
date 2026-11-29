import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import test from "node:test";

// Use the vendored D3 and its Rails importmap aliases. Only Stimulus lifecycle
// and the mounted DOM are outside this native controller fixture.
const root = new URL("../../", import.meta.url);
const pins = readFileSync(new URL("config/importmap.rb", root), "utf8");
const imports = new Map();
for (const [, name, path = `${name}.js`] of pins.matchAll(
  /^pin "([^"/]+)"(?:, to: "([^"]+)")?/gm,
)) {
  imports.set(name, new URL(`${path.startsWith("shims/") ? "app" : "vendor"}/javascript/${path}`, root).href);
}
imports.set("@hotwired/stimulus", "data:text/javascript,export class Controller {}");
imports.set("utils/chart_tooltip", new URL("app/javascript/utils/chart_tooltip.js", root).href);
const hooks = registerHooks({
  resolve(name, context, next) {
    return next(imports.get(name) ?? name, context);
  },
});
const { default: Chart } = await import("../../app/javascript/controllers/time_series_chart_controller.js");
hooks.deregister();

const zero = { amount: "0.0", formatted: "€0.00" };
const gain = { amount: "30.0", formatted: "€30.00" };
const change = { current: gain, previous: zero, value: gain, percent: null, color: "var(--color-success)" };

test("account chart retains the upstream containing block for page-coordinate tooltips", () => {
  const template = readFileSync(new URL("app/components/UI/account/chart.html.erb", root), "utf8");
  assert.match(template, /<div class="h-64 pb-4">/);
  assert.doesNotMatch(template, /class="relative h-64 pb-4"/);
});

function chart(values, trend = null) {
  const controller = new Chart();
  controller.dataValue = { trend, values: values.map(([value, pointTrend], i) => ({
    date: `2026-11-${20 + i}`,
    date_formatted: `day ${i}`,
    value,
    trend: pointTrend,
  })) };
  controller._d3InitialContainerWidth = 400;
  controller._d3InitialContainerHeight = 200;
  controller._normalizeDataPoints();
  return controller;
}

test("D3 keeps dates and snaps at the gap, but draws no line to or through it", () => {
  const controller = chart([[zero], [gain, change], [null], [zero], [gain, change]]);
  const points = controller._normalDataPoints;
  assert.equal(controller._nearestDataPointForPixel(200), points[2]);
  assert.match(controller._d3Line(points), /^M0,[\d.]+L100,[\d.]+M300,[\d.]+L400,[\d.]+$/);
});

test("known values can hover without a comparison; unavailable hover or brush clears it", () => {
  const controller = chart([[zero], [gain, change], [null]]);
  const [knownZero, knownGain, unknown] = controller._normalDataPoints;
  let hidden = 0;
  controller._hideTooltip = () => { hidden++; };
  // A gap must clear the last hovered value before trying to draw geometry.
  const previousDocument = globalThis.document;
  globalThis.document = { body: { clientWidth: 1000 } };
  controller._setTrendlineSplitAt = () => assert.fail("unavailable point must not draw a marker");
  try {
    controller._renderTooltipAt(unknown, 200, 100);
  } finally {
    globalThis.document = previousDocument;
  }
  assert.equal(hidden, 1);
  const zeroTooltip = controller._tooltipTemplate(knownZero);
  assert.match(zeroTooltip, /day 0[\s\S]*€0\.00/);
  assert.doesNotMatch(zeroTooltip, /lucide|class="tabular-nums"/);
  assert.match(controller._tooltipTemplate(knownGain), /lucide-arrow-up-right[\s\S]*€30\.00/);
});

test("all unavailable data draws neither a trendline nor the singleton dot", () => {
  const controller = chart([[null], [null]]);
  const calls = [];
  controller._drawChart = () => calls.push("chart");
  controller._drawEmpty = () => calls.push("dot");
  controller._draw();
  assert.deepEqual(calls, []);
});

test("legacy numeric charts (including zero) keep geometry and supplied color", () => {
  const controller = chart([[0], [30]], change);
  assert.match(controller._d3Line(controller._normalDataPoints), /^M0,[\d.]+L400,[\d.]+$/);
  assert.equal(controller._trendColor, change.color);
  assert.equal(controller._tooltipTemplate({ date_formatted: "day 1", value: 30, trend: { ...change, current: 30, previous: 0, value: 30 } }).includes("30"), true);
});
