import test from 'node:test'
import assert from 'node:assert/strict'
import { GROUP_COLORS, textOn, groupMembers, groupsCsv, colorFor } from './groupPalette.js'
import { contrast } from './wheelPalette.js'

test('twelve distinct colours, each with readable text', () => {
  assert.equal(new Set(GROUP_COLORS.map((c) => c.hex)).size, 12)
  for (const { name, hex } of GROUP_COLORS) assert.ok(contrast(hex, textOn(hex)) >= 4.5, name)
})

test('members are grouped by index and the CSV defuses formulas', () => {
  const groups = groupMembers([{ name: '=1+1', group_index: 1 }, { name: 'A "b"', group_index: 0 }, { name: 'late', group_index: null }], 2)
  assert.equal(groupsCsv(groups), 'group,team,color,name\n1,"Red",Red,"A ""b"""\n2,"Blue",Blue,"\'=1+1"')
})

test('a colour override changes hex, colour name and default team name', () => {
  const groups = groupMembers([{ name: 'A', group_index: 1 }], 2, null, [null, '#a3e635'])
  assert.deepEqual(groups.map((g) => [g.hex, g.name]), [['#dc2626', 'Red'], ['#a3e635', 'Lime']])
  assert.equal(groupsCsv(groups), 'group,team,color,name\n2,"Lime",Lime,"A"')
})

test('a custom hex keeps its value and takes the nearest colour name', () => {
  assert.deepEqual(colorFor('#14b8a6'), { name: 'Teal', hex: '#14b8a6' })
  assert.equal(colorFor('#DC2626'), GROUP_COLORS[0])
  assert.equal(colorFor('nope'), undefined)
  const [g] = groupMembers([], 1, null, ['#14b8a6'])
  assert.deepEqual([g.hex, g.name, g.color], ['#14b8a6', 'Teal', 'Teal'])
})

test('a custom team name replaces the colour name, a blank one does not', () => {
  const groups = groupMembers([{ name: 'A', group_index: 0 }], 2, ['  Tigers ', ' '])
  assert.deepEqual(groups.map((g) => [g.name, g.color]), [['Tigers', 'Red'], ['Blue', 'Blue']])
  assert.equal(groupsCsv(groups), 'group,team,color,name\n1,"Tigers",Red,"A"')
})

test('lobby cards: no one assigned, custom names and colours by slot', () => {
  const people = [{ name: 'A', group_index: null }]
  const cards = groupMembers(people, 3, ['Owls', null, ' '], ['#1e3a8a', null, '#a3e635'])
  assert.deepEqual(cards.map((g) => [g.name, g.hex, g.members.length]), [['Owls', '#1e3a8a', 0], ['Blue', '#1d4ed8', 0], ['Lime', '#a3e635', 0]])
})

test('categories: labels, counts per group and an optional CSV column', async () => {
  const { categoryLabel, categoryCounts } = await import('./groupPalette.js')
  const cats = [{ id: 'a', label: 'Eng' }, { id: 'b', label: 'Design' }]
  const people = [
    { name: 'A', group_index: 0, group_category: 'a' },
    { name: 'B', group_index: 0, group_category: 'b' },
    { name: 'C', group_index: 0, group_category: 'a' },
    { name: 'D', group_index: 0, group_category: null },
  ]
  assert.equal(categoryLabel(cats, 'b'), 'Design')
  assert.equal(categoryLabel(cats, null), 'No category')
  assert.equal(categoryCounts(people, cats), '2 Eng · 1 Design · 1 No category')
  assert.equal(categoryCounts(people, null), '')
  assert.equal(groupsCsv(groupMembers(people.slice(0, 2), 2), cats), 'group,team,color,name,category\n1,"Red",Red,"A","Eng"\n1,"Red",Red,"B","Design"')
})
