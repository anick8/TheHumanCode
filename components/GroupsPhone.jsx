'use client'

import { useState, useEffect } from 'react'
import { createClient } from '@/lib/supabase/client'
import { GROUP_COLORS, colorFor, textOn } from '@/lib/groupPalette'

const POLL_MS = 3000

// Phone surface for a Team Split: a waiting card until the host splits, then the
// whole screen turns the group's colour. It reads only its own group.
export default function GroupsPhone({ participant, onSwitch }) {
  const [group, setGroup] = useState(null)
  const [teamName, setTeamName] = useState(null)
  const [teamHex, setTeamHex] = useState(null)
  const [category, setCategory] = useState(null)
  const joinToken = participant?.join_token

  useEffect(() => {
    if (!joinToken) return
    const supabase = createClient()
    let cancelled = false
    const load = async () => {
      const { data, error } = await supabase.rpc('get_my_group', { p_join_token: joinToken })
      if (error || cancelled) return
      setGroup(data?.[0]?.group_index ?? null)
      setTeamName(data?.[0]?.group_name ?? null)
      setTeamHex(data?.[0]?.group_color ?? null)
      setCategory(data?.[0]?.group_category ?? null)
    }
    load()
    const timer = setInterval(load, POLL_MS)
    const onVisible = () => { if (document.visibilityState === 'visible') load() }
    document.addEventListener('visibilitychange', onVisible)
    return () => {
      cancelled = true
      clearInterval(timer)
      document.removeEventListener('visibilitychange', onVisible)
    }
  }, [joinToken])

  const color = GROUP_COLORS[group] && (colorFor(teamHex) || GROUP_COLORS[group])

  if (color) {
    return (
      <div
        role="status"
        data-testid="group-screen"
        className="fixed inset-0 z-50 flex flex-col items-center justify-center gap-4 px-6 text-center"
        style={{ background: color.hex, color: textOn(color.hex) }}
      >
        <p className="font-display text-7xl font-bold uppercase break-words">{teamName?.trim() || color.name}</p>
        <p className="text-xl font-semibold break-words">{participant?.name}</p>
        {category && <p className="text-lg break-words opacity-80">{category}</p>}
      </div>
    )
  }

  return (
    <main className="container mx-auto px-4 py-10">
      <div className="mx-auto max-w-md rounded-2xl border border-border bg-card p-10 text-center shadow-lg">
        <h2 className="font-display text-2xl font-bold text-foreground">You&apos;re in ✓</h2>
        <p className="mt-2 text-muted-foreground">
          {participant?.name ? `Joined as ${participant.name}. ` : ''}Waiting for the host to split the groups…
        </p>
        <button onClick={onSwitch} className="mt-4 text-sm font-medium text-accent hover:underline">
          Not you? Switch
        </button>
      </div>
    </main>
  )
}
