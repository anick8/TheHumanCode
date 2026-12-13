import { contrast } from './wheelPalette.js'

// Team Split colours, by group index. Each is shown with its name, so groups
// stay distinguishable without colour vision.
export const GROUP_COLORS = [
  { name: 'Red', hex: '#dc2626' },
  { name: 'Blue', hex: '#1d4ed8' },
  { name: 'Green', hex: '#15803d' },
  { name: 'Yellow', hex: '#facc15' },
  { name: 'Purple', hex: '#7e22ce' },
  { name: 'Orange', hex: '#f97316' },
  { name: 'Pink', hex: '#f9a8d4' },
  { name: 'Teal', hex: '#2dd4bf' },
]

export const MIN_GROUPS = 2
export const MAX_GROUPS = GROUP_COLORS.length

export const textOn = (hex) => (contrast(hex, '#ffffff') >= contrast(hex, '#000000') ? '#ffffff' : '#000000')

// Members per group, in group order. `people` carry group_index (null in the lobby).
// `names` are the host's custom team names by index; blank falls back to the colour.
export const groupMembers = (people, count, names) =>
  GROUP_COLORS.slice(0, count || 0).map((color, i) => ({
    ...color,
    color: color.name,
    name: names?.[i]?.trim() || color.name,
    members: people.filter((p) => p.group_index === i),
  }))

export const groupsCsv = (groups) => {
  // Names come from anonymous phones: quote them and defuse spreadsheet formulas.
  const cell = (v) => `"${String(v ?? '').replace(/^[=+\-@\t\r]/, "'$&").replace(/"/g, '""')}"`
  const rows = groups.flatMap((g, i) => g.members.map((m) => [i + 1, cell(g.name), g.color, cell(m.name)].join(',')))
  return ['group,team,color,name', ...rows].join('\n')
}
