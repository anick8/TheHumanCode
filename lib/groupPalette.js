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
  // Extras: only reachable through the host's colour picker.
  { name: 'Lime', hex: '#a3e635' },
  { name: 'Brown', hex: '#92400e' },
  { name: 'Navy', hex: '#1e3a8a' },
  { name: 'Gray', hex: '#6b7280' },
]

export const MIN_GROUPS = 2
export const MAX_GROUPS = 8 // one default colour slot each

const rgb = (hex) => [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16))

// A palette entry for the hex; a custom hex keeps its value and borrows the nearest
// palette colour's name. Undefined when there is no valid hex.
export const colorFor = (hex) => {
  if (!/^#[0-9a-f]{6}$/i.test(hex || '')) return undefined
  const exact = GROUP_COLORS.find((c) => c.hex === hex.toLowerCase())
  if (exact) return exact
  const [r, g, b] = rgb(hex)
  const dist = (c) => rgb(c.hex).reduce((sum, v, i) => sum + (v - [r, g, b][i]) ** 2, 0)
  const nearest = GROUP_COLORS.reduce((best, c) => (dist(c) < dist(best) ? c : best))
  return { name: nearest.name, hex: hex.toLowerCase() }
}

export const textOn = (hex) => (contrast(hex, '#ffffff') >= contrast(hex, '#000000') ? '#ffffff' : '#000000')

// Members per group, in group order. `people` carry group_index (null in the lobby).
// `names` and `colors` are the host's custom team names and hexes by index; blank
// falls back to the slot's default.
export const groupMembers = (people, count, names, colors) =>
  GROUP_COLORS.slice(0, count || 0).map((def, i) => {
    const color = colorFor(colors?.[i]) || def
    return {
      ...color,
      color: color.name,
      name: names?.[i]?.trim() || color.name,
      members: people.filter((p) => p.group_index === i),
    }
  })

// A participant's category label; people who joined before categories existed have none.
export const categoryLabel = (categories, id) => categories?.find((c) => c.id === id)?.label ?? 'No category'

// "3 Eng · 2 Design" for a list of people, in the host's category order; "No category" only when present.
export const categoryCounts = (people, categories) => {
  if (!categories?.length) return ''
  const ids = [...categories.map((c) => c.id), null]
  return ids
    .map((id) => [id, people.filter((p) => (categories.some((c) => c.id === p.group_category) ? p.group_category : null) === id).length])
    .filter(([, n]) => n > 0)
    .map(([id, n]) => `${n} ${categoryLabel(categories, id)}`)
    .join(' · ')
}

export const groupsCsv = (groups, categories) => {
  // Names come from anonymous phones: quote them and defuse spreadsheet formulas.
  const cell = (v) => `"${String(v ?? '').replace(/^[=+\-@\t\r]/, "'$&").replace(/"/g, '""')}"`
  const withCategory = Boolean(categories?.length)
  const rows = groups.flatMap((g, i) =>
    g.members.map((m) => [i + 1, cell(g.name), g.color, cell(m.name), ...(withCategory ? [cell(categoryLabel(categories, m.group_category))] : [])].join(','))
  )
  return ['group,team,color,name' + (withCategory ? ',category' : ''), ...rows].join('\n')
}
