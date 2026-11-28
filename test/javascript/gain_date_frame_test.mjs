import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import test from "node:test";

// Use the real controller and D3 date scale/bisector, replacing only DOM work.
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
const hooks = registerHooks({ resolve: (name, context, next) => next(imports.get(name) ?? name, context) });
const { default: Chart } = await import("../../app/javascript/controllers/time_series_chart_controller.js");
hooks.deregister();

function chart(dates) {
  const controller = new Chart();
  controller.dataValue = { trend: null, values: dates.map((date) => ({ date, value: null })) };
  controller.useLabelsValue = true;
  controller.useTooltipValue = true;
  controller.selectableValue = true;
  controller._d3InitialContainerWidth = 400;
  controller._d3InitialContainerHeight = 200;
  controller._normalizeDataPoints();
  return controller;
}

test("all-null gains draw only a date axis and brush and snap to their original dates", () => {
  const controller = chart(["2026-11-24", "2026-11-25", "2026-11-27"]);
  const calls = [];
  controller._drawXAxisLabels = () => calls.push("dates");
  controller._drawDragSelectOverlay = () => calls.push("brush");
  for (const draw of ["_drawTrendline", "_drawGradientBelowTrendline", "_drawTooltip", "_drawHoverOverlay", "_drawEmpty"]) {
    controller[draw] = () => assert.fail(`${draw} would imply there is a value`);
  }
  controller._draw();
  assert.deepEqual(calls, ["dates", "brush"]);
  controller._hideTooltip = () => {};
  controller._navigateToDateRange = (...dates) => {
    calls.push(dates);
  };
  controller._handleDragSelectEnd({ selection: [130, 390] });
  assert.deepEqual(calls[2], [new Date(2026, 10, 25), new Date(2026, 10, 27)]);
});

test("empty dates keep the ordinary empty state; one unavailable point draws no singleton dot", () => {
  const calls = [];
  for (const dates of [[], ["2026-11-25"]]) {
    const controller = chart(dates);
    controller._drawXAxisLabels = () => assert.fail("no date range");
    controller._drawDragSelectOverlay = () => assert.fail("no date range");
    controller._drawEmpty = () => calls.push("empty");
    controller._draw();
  }
  assert.deepEqual(calls, ["empty"]);
});
