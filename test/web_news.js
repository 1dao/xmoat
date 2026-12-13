// Focused DOM tests for news rendering; no browser or third-party dependency.
// Run: node test/web_news.js
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const app = fs.readFileSync('web/app.js', 'utf8');
const dom = app.slice(app.indexOf('  function h('), app.indexOf('  function storage('));
const render = app.slice(app.indexOf('  function newsEvidence('), app.indexOf('  function renderInsight('));
function element(tag) {
  return { tag, attrs: {}, children: [],
    setAttribute(k, v) { this.attrs[k] = v; },
    appendChild(child) { this.children.push(child); },
    append(...children) { this.children.push(...children); },
    addEventListener() {},
  };
}
const context = vm.createContext({ URL, document: {
  createElement: element,
  createTextNode: text => ({ textContent: text }),
}, fmtTime: value => value || '未知' });
vm.runInContext(dom + render, context);
const newsEvidence = context.newsEvidence;
assert.equal(newsEvidence(null), null);
assert.equal(newsEvidence({ status: 'disabled' }), null);
assert.doesNotThrow(() => newsEvidence({ status: 'empty', items: {} }));
const evidence = newsEvidence({ status: 'ok', fetched_at: '2026-10-27T00:00:00Z', cached: true,
  items: [
    { id: 'N1', title: '<img src=x onerror=alert(1)>', snippet: '<script>attack()</script>',
      url: 'https://example.com/news', source: 'example.com', kind: '未核实' },
    { id: 'N2', title: 'unsafe', url: 'javascript:alert(1)' },
    { id: 'N3', title: 'credentials', url: 'https://user:secret@example.com/' },
    { id: 'N4', title: 'invalid', url: 'not a url' },
  ],
});
function flatten(node) { return [node, ...(node.children || []).flatMap(flatten)]; }
const nodes = flatten(evidence);
const anchors = nodes.filter(n => n.tag === 'a');
assert.equal(anchors.length, 1);
assert.equal(anchors[0].attrs.href, 'https://example.com/news');
assert.equal(anchors[0].attrs.rel, 'noopener noreferrer');
assert.equal(anchors[0].textContent, '[N1] <img src=x onerror=alert(1)>');
assert.equal(nodes.some(n => n.tag === 'script' || n.tag === 'img'), false);
assert.ok(nodes.some(n => n.textContent === '<script>attack()</script>'));
assert.ok(nodes.some(n => (n.textContent || '').includes('使用缓存')));
const failed = flatten(newsEvidence({ status: 'error', items: [], warning: '降级分析' }));
assert.ok(failed.some(n => n.textContent === '降级分析'));
console.log('News UI tests passed (safe links, plain text, disabled state, cache and failure hints).');
