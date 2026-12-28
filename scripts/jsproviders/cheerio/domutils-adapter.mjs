// Cheerio 1.2 and css-select 5 still use the domutils 3 selector adapter.
// Version 4 leaves isTag to domhandler. Only include the browser consumers'
// operations so the second serializer stays out of the bundle.
export { isTag } from 'domhandler';
export {
  existsOne, find, findAll, findOne, getAttributeValue, getChildren, getFeed,
  getName, getParent, getSiblings, getText, hasAttrib, innerText, nextElementSibling,
  prevElementSibling, removeElement, removeSubsets, textContent, uniqueSort,
} from './node_modules/domutils/dist/index.js';
