// Reproducible, resource-free examples. No external downloads and no automatic installation.
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const root = path.join(__dirname, '..', 'entry/src/main/resources/rawfile');
const examples = [
  {
    file: 'plugin-example-lyrics.json', id: 'listen.example.lyrics', name: '离线歌词示例',
    description: '仅对名为“聆听插件演示”的歌曲返回演示歌词，其余歌曲返回空结果。无网络权限。',
    action: 'lyrics.fetch',
    script: `self.listenPlugin = { invoke: async function(action, input, api) {
  if (action !== 'lyrics.fetch' || input.name !== '聆听插件演示') return { lyric: '', tlyric: '' };
  return { lyric: '[00:00.00]聆听插件演示\\n[00:03.00]这段歌词来自独立插件', tlyric: '' };
} };`,
  },
  {
    file: 'plugin-example-metadata.json', id: 'listen.example.metadata', name: '歌曲名称整理示例',
    description: '试运行时合并歌名和歌手中的多余空格，返回建议，不改动曲库。无网络权限。',
    action: 'metadata.enrich',
    script: `self.listenPlugin = { invoke: async function(action, input, api) {
  const clean = value => String(value || '').trim().replace(/\\s+/g, ' ');
  return { name: clean(input.name), singer: clean(input.singer) };
} };`,
  },
];
for (const e of examples) {
  const manifest = { id: e.id, name: e.name, description: e.description, author: '聆听', version: '1.0.0',
    manifestVersion: 1, apiVersion: 1, minHostVersion: '1.0.13', entry: 'main.js',
    capabilities: [e.action], networkDomains: [], packageDigest: crypto.createHash('sha256').update(e.script).digest('hex') };
  fs.writeFileSync(path.join(root, e.file), JSON.stringify({ manifest, script: e.script }, null, 2) + '\n');
}
console.log('Built two local plugin examples');
