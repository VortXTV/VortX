# Source badges v1

[The fixture](source-badges-v1.json) defines Plain and Tinted. Classic is the default and uses the existing rows unchanged. Run `python3 -B scripts/tests/test_source_badges_contract.py` from the repository root. The test uses the Python standard library and the checked-in row and colour definitions.

## Drawing and speech

Use `lookup` on the current row facts. Replay `resolveVectors` for the visible label, short form and single spoken label. Join `rows.vectors[].case` to `id` in [the facts corpus](source-row-facts-v1.json). The ordered arrays in `devices` show where each badge, capsule or piece of text goes. The two `extraCases` supply their own facts. Keep unfamiliar text in place. A missing quality stays absent. An unlisted resolution uses its own label. Only treat advertised audio codes as languages.

Apple TV Lite follows Apple TV. iPad follows iPhone. Retain each existing compact-label mode. The ordinary iPhone row has no facts line. Android TV puts size and seeders in the meta line and uses Instant for Cached. Leave sorting, release text, selection, controls, focus and playback alone.

Each `badges` entry has a glyph made of ordered parts. Scale each named shape from its zero-origin view box, using the plate ink for fills and strokes. Start every path with M and use only the explicit absolute commands in `pathGrammar`. Separate tokens by one space. Reject malformed paths as in `parseVectors`. Use `runStyles` for the system typeface, spacing, inverted number box and channel divider. Parts in a group share a baseline. Substitute the displayed values into placeholders, appending any channel part after the full or short glyph. On a narrow phone use the short form only when the full badge cannot fit the text column. Keep the full spoken label.

In `layout`, bh is plate height, bf is the base font size and cw is the Cached border width. Multiply relative lengths by bf. Apple TV plates are 30 pt high.

## Colour

Plain uses `colour.plain`, with reversed ink and plate for quality. Both styles use the fixed warning and Cached treatments. Replay `cachedVectors` on each named surface. Composite the accent over that surface at the stated opacity and take the first readable ink from `fixed.cachedInks`. The edge stays in the VortX colour.

For Tinted, follow `colour.rule.steps` in order. Use the resolved base accent, including dynamic colours. The hue h0 is the accent's OKLCH hue, or zero for grey. Calculate from the hex inputs before rounding. The nine curated base and bright colours agree on Apple, Android and web. The two surface families are dark for TV, Android phones and web, and glass for iPhone, iPad and Mac.

Check the seven automatic hues and the final rounded plates. Keep more than 25 degrees from each status hue and more than 20 degrees from the accent. Direct shares the automatic source type colour. Automatic quality stays light cream. The comparison tolerances in `conventions` never lower the 4.5 to 1 contrast minimum. For custom colours keep the chosen hue, apply the family lightness, and warn gently when indicated by `customVectors`. Allow the choice. Cached and warnings ignore custom colours.

## Settings and first use

Each profile has its own badge style, chooser answer and tints. A new profile starts with the defaults below and gets its own choice. Settings backup includes the three values on supported paths. The style does not yet follow the profile to another device. Only include these fields in sync where the existing settings contract accepts them.

| Key | Default | Meaning |
| --- | --- | --- |
| `vortx.streams.badgeStyle` | `classic` | Also accepts `plain` and `tinted` |
| `vortx.streams.badgeStyleChooserSeen` | `false` | True after an answer or a style choice in Settings |
| `vortx.streams.badgeTints` | `{}` | Compact JSON string with sorted tintable category IDs and upper-case `#RRGGBB` values |

Replay `settings.parseVectors`, `profileCases` and `chooser.cases`. Show the chooser once when the first source list has rows. Skip Kids profiles and wait while a PIN, profile picker or playback is active. Preview Plain and Tinted on two sample rows. Back, Menu or Escape keeps Classic and records the answer. Closing the app without answering leaves the choice pending.

Show Badge colours only with Tinted. Offer the swatches and Automatic, plus a free colour picker on phones, iPad, Mac and web. Reset clears all custom tints. Keep TV choices focusable and respect Reduce Motion.
