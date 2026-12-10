import test from 'node:test'
import assert from 'node:assert/strict'
import { GROUP_COLORS, textOn, groupMembers, groupsCsv } from './groupPalette.js'
import { contrast } from './wheelPalette.js'

test('eight distinct colours, each with readable text', () => {
  assert.equal(new Set(GROUP_COLORS.map((c) => c.hex)).size, 8)
  for (const { name, hex } of GROUP_COLORS) assert.ok(contrast(hex, textOn(hex)) >= 4.5, name)
})

test('members are grouped by index and the CSV defuses formulas', () => {
  const groups = groupMembers([{ name: '=1+1', group_index: 1 }, { name: 'A "b"', group_index: 0 }, { name: 'late', group_index: null }], 2)
  assert.equal(groupsCsv(groups), 'group,color,name\n1,Red,"A ""b"""\n2,Blue,"\'=1+1"')
})
