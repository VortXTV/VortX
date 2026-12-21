// The conditional package export can prefer the Node entry. Select the pinned browser file explicitly.
const { load } = require('./node_modules/cheerio/dist/browser/index.js');
// Older providers may call the module or its static methods without first loading a document.
const empty = load('', undefined, false);
module.exports = Object.assign(empty, {
  root: () => empty([]),
  version: '1.2.0',
});
