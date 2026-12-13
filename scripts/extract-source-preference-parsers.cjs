// The word list and pattern parsers SourcePreferences.swift builds its ranking snapshot with, copied out as
// they are so the shared source preference vectors run through the real parsing, not a test copy.
const fs = require('node:fs');
const root = process.argv[2];
const prefs = fs.readFileSync(root + '/app/SourcesShared/SourcePreferences.swift', 'utf8');
function block(source, anchor) {
  const start = source.indexOf(anchor), open = source.indexOf('{', start);
  if (start < 0 || open < 0 || source.indexOf(anchor, start + 1) >= 0) throw Error('nonunique/missing: ' + anchor);
  let depth = 1, end = open + 1;
  for (; depth && end < source.length; end++) {
    if (source[end] === '{') depth++;
    if (source[end] === '}') depth--;
  }
  if (depth) throw Error('unbalanced: ' + anchor);
  return source.slice(start, end) + '\n';
}
const terms = block(prefs, 'private nonisolated static func terms(_ csv: String) -> [String] {');
const pattern = block(prefs, 'private nonisolated static func compilePattern(_ pattern: String, enabled: Bool) -> NSRegularExpression? {');
process.stdout.write('import Foundation\n\nenum SourcePreferenceParsers {\n' +
  [terms, pattern].map((fn) => '    ' + fn.replace('private nonisolated static func', 'static func')).join('\n') + '}\n');
