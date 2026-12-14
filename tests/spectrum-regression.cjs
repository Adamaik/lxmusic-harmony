const fs = require('fs'), assert = require('assert');

const eqCpp = fs.readFileSync('entry/src/main/cpp/eq_pipeline.cpp', 'utf8');
assert(!eqCpp.includes('SpectrumEmitter::instance().feed(f)'), 'must not lock/feed per sample in hot loop');
assert(eqCpp.includes('feedInterleaved('), 'must feed interleaved block once per chunk');
assert(eqCpp.includes('std::atomic<bool> active_'), 'must have lock-free active_ guard');

const napiCpp = fs.readFileSync('entry/src/main/cpp/napi_init.cpp', 'utf8');
assert(napiCpp.includes('4, 1, nullptr, cleanup, nullptr, callJs, &tsfn'), 'tsfn queue must be bounded');
assert(napiCpp.includes('if (env == nullptr || cb == nullptr) {\n        delete data;') ||
  napiCpp.includes('if (env == nullptr || cb == nullptr) {\r\n        delete data;'),
  'callJs must free data when env or cb is null');

const stage = fs.readFileSync('entry/src/main/ets/ui/PlayerStage.ets', 'utf8');
assert(!stage.includes('diag_player') && !stage.includes('diag_color'), 'must remove temporary spectrum diag logs');
assert(stage.includes("@Watch('onPaletteChanged') tint:"), 'SpectrumBar tint must trigger color recompute');
assert(stage.includes('(5 - bi) * 6 < this.heightVp'), 'block matrix must light from bottom up');
assert(stage.includes('clearStaleTimer()') && stage.includes('aboutToDisappear()'), 'PlayerSpectrum must manage stale timer');

console.log('PASS spectrum regression: lock-free block FFT, bounded NAPI queue, tint watch, bottom-up blocks, stale fallback');
