'use strict';

const fs = require('fs');
const path = require('path');
const assert = require('assert');
const vm = require('vm');

const ROOT = path.resolve(__dirname, '..');

function readEts(relPath) {
  return fs.readFileSync(path.join(ROOT, relPath), 'utf8');
}

function loadLayoutExports() {
  const src = readEts('entry/src/main/ets/ui/Layout.ets');
  const js = src
    .replace(/export interface\s+\w+\s*\{[\s\S]*?\}/g, '')
    .replace(/export const\s+(\w+)\s*:\s*[^=]+=/g, 'const $1 =')
    .replace(/const\s+(\w+)\s*:\s*[^=]+=/g, 'const $1 =')
    .replace(/export function\s+(\w+)\s*\(([^)]*)\)\s*:\s*[^{]+\{/g, (_, name, params) => {
      const cleanParams = params
        .split(',')
        .map((p) => p.trim().split(':')[0].trim())
        .filter(Boolean)
        .join(', ');
      return `function ${name}(${cleanParams}) {`;
    })
    .replace(/function\s+(\w+)\s*\(([^)]*)\)\s*:\s*[^{]+\{/g, (_, name, params) => {
      const cleanParams = params
        .split(',')
        .map((p) => p.trim().split(':')[0].trim())
        .filter(Boolean)
        .join(', ');
      return `function ${name}(${cleanParams}) {`;
    })
    .replace(/:\s*(number|string|boolean|BarMetrics|MiniBarWidthTiers)\b/g, '');

  const sandbox = { module: { exports: {} } };
  vm.runInNewContext(
    `${js}\nmodule.exports = { K_WINDOW_HEIGHT, BP_WIDE_PHONE, isWidePhoneWindow, isShortWindow, isCompactSquareWindow };`,
    sandbox
  );
  return sandbox.module.exports;
}

const layout = loadLayoutExports();

assert.strictEqual(layout.K_WINDOW_HEIGHT, 'layout_window_height');
assert.strictEqual(layout.BP_WIDE_PHONE, 420);

// 阔折叠 Pura X 内屏 (440x707)、阔直板 Pura X View (440x744)
assert.strictEqual(layout.isWidePhoneWindow(440), true);
assert.strictEqual(layout.isShortWindow(440, 707), true);
assert.strictEqual(layout.isShortWindow(440, 744), true);
assert.strictEqual(layout.isCompactSquareWindow(440, 707), false);

// 阔折叠 Pura X 外屏 (326x326)
assert.strictEqual(layout.isWidePhoneWindow(326), false);
assert.strictEqual(layout.isShortWindow(326, 326), true);
assert.strictEqual(layout.isCompactSquareWindow(326, 326), true);

// 常规直板机 (390x844) 与平板 (840x1100)
assert.strictEqual(layout.isWidePhoneWindow(390), false);
assert.strictEqual(layout.isShortWindow(390, 844), false);
assert.strictEqual(layout.isCompactSquareWindow(390, 844), false);
assert.strictEqual(layout.isWidePhoneWindow(840), false);

// 全局图标与按钮防压缩契约
const iconsSrc = readEts('entry/src/main/ets/ui/Icons.ets');
assert.ok(iconsSrc.includes('.constraintSize({ minWidth: this.iconSize, minHeight: this.iconSize })'));
assert.ok(iconsSrc.includes('.flexShrink(0)'));

const widgetsSrc = readEts('entry/src/main/ets/ui/Widgets.ets');
assert.ok(widgetsSrc.includes('.padding(0)'));
assert.ok(widgetsSrc.includes('.flexShrink(0)'));

const gridSrc = readEts('entry/src/main/ets/ui/PlaylistGrid.ets');
assert.ok(gridSrc.includes('fill: true'));

const indexSrc = readEts('entry/src/main/ets/pages/Index.ets');
assert.ok(indexSrc.includes('K_WINDOW_HEIGHT'));
assert.ok(indexSrc.includes('.flexShrink(0)'));

const miniBarSrc = readEts('entry/src/main/ets/views/MiniBar.ets');
assert.ok(miniBarSrc.includes('controlGap()'));
assert.ok(miniBarSrc.includes('.flexShrink(0)'));

const playerSrc = readEts('entry/src/main/ets/views/PlayerView.ets');
assert.ok(playerSrc.includes('K_WINDOW_HEIGHT'));
assert.ok(playerSrc.includes('isCompactSquare'));
assert.ok(playerSrc.includes('playBtnSize'));

const exploreSrc = readEts('entry/src/main/ets/views/ExploreView.ets');
assert.ok(exploreSrc.includes('K_WINDOW_HEIGHT'));
assert.ok(exploreSrc.includes('coverSize()'));
assert.ok(exploreSrc.includes('.flexShrink(0)'));

console.log('wide-phone-layout.cjs: all assertions passed');
