import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const read = path => readFileSync(new URL('../../' + path, import.meta.url), 'utf8')
const binary = 'ENGINE-BINARY-LICENSE.md'

test('the kit carries the contributor grant and preserves the other licences', () => {
  const terms = read(binary)
  for (const phrase of [
    binary, 'proprietary', 'the VortX project, acting through its maintainers',
    'not under the GPL', 'limited, non-exclusive, non-transferable, revocable',
    'free of charge', 'build, run, debug and test', 'prepare contributions',
    'No redistribution', 'any build containing it', 'reverse engineer',
    'TRADEMARK.md', 'AS IS', 'terminates automatically', 'the license in LICENSE',
    'ENGINE-THIRD-PARTY-NOTICES.txt', 'Third-party components retain their own licences',
  ]) assert.ok(terms.includes(phrase), phrase)
  assert.doesNotMatch(terms, /LicenseRef-|closed[ -]source|https?:\/\//i)
})

test('public build and contribution instructions link to the same terms', () => {
  for (const doc of ['README.md', 'CONTRIBUTING.md', 'docs/BUILDING.md', 'docs/LEGAL.md']) {
    const prefix = doc.startsWith('docs/') ? '../' : ''
    const text = read(doc)
    assert.ok(text.includes('](' + prefix + binary + ')'), doc)
    assert.doesNotMatch(text, /GPL-3\.0-(?:only|or-later)/i, doc)
  }
})
