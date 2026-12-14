'use client'

import { useState, useEffect } from 'react'
import { createClient } from '@/lib/supabase/client'
import { groupMembers, groupsCsv, textOn, categoryLabel, categoryCounts } from '@/lib/groupPalette'

// Session page: the current split (made on the presenter screen) and its CSV.
export default function GroupsPanel({ sessionId }) {
  const [people, setPeople] = useState([])
  const [groupCount, setGroupCount] = useState(null)
  const [names, setNames] = useState(null)
  const [colors, setColors] = useState(null)
  const [categories, setCategories] = useState(null)

  useEffect(() => {
    const supabase = createClient()
    let cancelled = false
    const load = async () => {
      const [{ data: rows }, { data: session }] = await Promise.all([
        supabase.from('participants').select('id, name, group_index, group_category').eq('session_id', sessionId).order('created_at'),
        supabase.from('sessions').select('group_count, group_names, group_colors, group_categories').eq('id', sessionId).maybeSingle(),
      ])
      if (cancelled || !rows || !session) return
      setPeople(rows)
      setGroupCount(session.group_count)
      setNames(session.group_names)
      setColors(session.group_colors)
      setCategories(session.group_categories)
    }
    load()
    const timer = setInterval(load, 5000)
    return () => {
      cancelled = true
      clearInterval(timer)
    }
  }, [sessionId])

  const groups = groupMembers(people, groupCount, names, colors)

  const download = () => {
    const url = URL.createObjectURL(new Blob([groupsCsv(groups, categories)], { type: 'text/csv' }))
    const a = document.createElement('a')
    a.href = url
    a.download = 'groups.csv'
    a.click()
    URL.revokeObjectURL(url)
  }

  return (
    <div className="rounded-2xl border border-border bg-card p-8 shadow-sm">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h3 className="text-xl font-semibold text-foreground">Groups</h3>
          <p className="mt-1 text-muted-foreground">
            {people.length} joined. {groups.length ? 'Shuffle or reset from the presenter screen.' : 'Start presenting to split them into groups.'}
          </p>
        </div>
        {groups.length > 0 && (
          <button onClick={download} className="rounded-lg border border-border px-6 py-3 font-semibold text-foreground hover:bg-muted">
            Download CSV
          </button>
        )}
      </div>
      <div className="mt-6 grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        {groups.map((g, i) => (
          <div key={i} className="overflow-hidden rounded-xl border border-border">
            <h4 className="px-4 py-2 font-bold" style={{ background: g.hex, color: textOn(g.hex) }}>{g.name} · {g.members.length}</h4>
            {categories && <p className="px-4 pt-3 text-xs text-muted-foreground">{categoryCounts(g.members, categories)}</p>}
            <ul className="space-y-1 p-4">
              {g.members.map((m) => (
                <li key={m.id} className="break-words text-foreground">{m.name}{categories && <span className="text-xs text-muted-foreground"> · {categoryLabel(categories, m.group_category)}</span>}</li>
              ))}
            </ul>
          </div>
        ))}
      </div>
    </div>
  )
}
