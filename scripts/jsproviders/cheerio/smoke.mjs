// Only bundled code, an optional local runtime preamble and fixed synthetic fixtures are evaluated.
import { readFileSync } from 'node:fs';
import { createContext, runInContext } from 'node:vm';
import assert from 'node:assert/strict';

const read = file => readFileSync(file, 'utf8');
const code = read('dist/cheerio.bundle.js');
const ctx = createContext(Object.create(null));
function evaluate(source) {
  return runInContext(source, ctx, { timeout: 3000, displayErrors: false });
}
// Match the native bridge. There are no browser or Node globals at capture time.
const wrapper = '(function(){var m={exports:{}};(function(module,exports){\n' +
  code + '\n})(m,m.exports);return m.exports;})();';
const parser = evaluate(wrapper);
assert.equal(typeof parser, 'function');
assert.equal(parser.version, '1.2.0');
for (const name of ['load', 'html', 'text', 'xml', 'root', 'parseHTML', 'contains', 'merge']) {
  assert.equal(typeof parser[name], 'function', name);
}
assert.equal(Object.keys(ctx).length, 0);
assert.equal(parser.root().length, 0);
assert.equal(parser('<em>x</em>').text(), 'x');
// Provider pages often include inert JSON metadata. By default Cheerio must
// drop the script element, while an explicit keepScripts request retains it.
const page = '<b>yes</b><script type="application/ld+json">{"name":"Example"}</script>';
const visible = parser.parseHTML(page);
assert.equal(visible.length, 1);
assert.equal(visible[0].name, 'b');
assert.equal(visible[0].children[0].data, 'yes');
const withMetadata = parser.parseHTML(page, true);
assert.equal(withMetadata.length, 2);
assert.equal(withMetadata[1].name, 'script');
assert.equal(JSON.parse(withMetadata[1].children[0].data).name, 'Example');
const $ = parser.load('<ol id="r"><li class="video" data-lang="EN"><a href="/one">Málaga &amp; ♥</a></li>' +
  '<li><span>x</span></li><li class="video"><a href="/two">B</a></li></ol>');
assert.equal($('ol > li.video:first a').text(), 'Málaga & ♥');
assert.equal($("li[data-lang='en' i]").length, 1);
assert.equal($('li + li:not(.video)').length, 1);
assert.equal($('li:has(a[href^="/"])').length, 2);
assert.equal($('li:nth-child(2)').text(), 'x');
assert.equal($('li:contains("Málaga")').length, 1);
assert.equal($('#r li.video a').map((i, el) => $(el).attr('href')).get().join('|'), '/one|/two');
assert.equal($.contains($('#r')[0], $('a').first()[0]), true);
// Cheerio, its selectors and the browser serializer share nodes across
// domhandler versions. Overlapping roots must stay in document order.
for (const options of [{}, { _useHtmlParser2: true }]) {
  const list = parser.load('<ul><li><a href="/one">A &amp; B</a></li><li><a href="/two">C</a></li></ul>', options);
  const links = list('ul, li').find('a');
  assert.deepEqual(Array.from(links, a => list(a).attr('href')), ['/one', '/two']);
  assert.equal(links.first().parent().next().text(), 'C');
  assert.equal(links.first().html(), 'A &amp; B');
  links.last().remove();
  assert.equal(list('ul a').length, 1);
  assert.equal(list('ul').text(), 'A & B');
}
assert.equal(parser.load('<div>one', {}, false).html(), '<div>one</div>');
assert.equal(parser.load('<X attr="v"/>', { xmlMode: true })('X').attr('attr'), 'v');
// The parse5 8 path still has to construct and serialize Cheerio's tree.
const table = parser.load('<table><tr><td title="A &amp; B">🍏<td>Deux</table>', {}, false);
assert.equal(table('tbody > tr > td + td').text(), 'Deux');
assert.equal(table('td:first').attr('title'), 'A & B');
assert.equal(table('tr').html(), '<td title="A &amp; B">🍏</td><td>Deux</td>');
assert.equal(parser.load('<p>&euro; &amp; &#x1F600;</p>')('p').text(), '€ & 😀');
assert.equal(parser.load('<p>&euro; &amp; &#x1F600;</p>', { _useHtmlParser2: true })('p').text(), '€ & 😀');
for (const name of ['fromURL', 'loadBuffer', 'stringStream', 'decodeStream']) {
  assert.equal(parser[name], undefined);
}
console.log('Bare CommonJS capture and local HTML, XML, selector and entity fixtures passed');

if (process.argv[2]) {
  ctx.__vortx_cheerio = parser;
  evaluate(read(process.argv[2]));
  const fixture = `
    module.exports.getStreams = async function() {
      const a = require('cheerio');
      if (a !== require('cheerio-without-node-native') || a !== require('react-native-cheerio')) throw Error('alias');
      let denied = false;
      try { require('fs'); } catch { denied = true; }
      if (!denied) throw Error('module gate');
      const $ = a.load('<a class="v" href="/movie">A &amp; B</a>');
      return [{name: $('a.v').text(), href: $('a.v').attr('href')}];
    };
  `;
  const result = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(Error('fixture timeout')), 3000);
    ctx.__vortx_native_complete = json => { clearTimeout(timer); resolve(json); };
    ctx.__vortx_native_fail = msg => { clearTimeout(timer); reject(Error(msg)); };
    ctx.__vortx_native_fetch = () => { throw Error('unexpected network request'); };
    ctx.__vortx_run(fixture, '{}', '{}', 'local-fixture');
  });
  assert.deepEqual(JSON.parse(result), [{name: 'A & B', href: '/movie'}]);
  console.log('Runtime preamble aliases and module gate passed');
}
