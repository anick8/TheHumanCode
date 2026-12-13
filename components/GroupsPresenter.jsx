'use client'

import { useState, useEffect, useCallback, useMemo } from 'react'
import { QRCodeSVG } from 'qrcode.react'
import InstagramBadge from '@/components/InstagramBadge'
import { createClient } from '@/lib/supabase/client'
import GroupHeader from '@/components/GroupHeader'
import { MIN_GROUPS, MAX_GROUPS, groupMembers } from '@/lib/groupPalette'

const POLL_MS = 3000

// Presenter screen for a Team Split: join QR and headcount in the lobby, then one
// coloured column per group. The Participant rows are owner-only under RLS.
export default function GroupsPresenter({ sessionId, isOwner, voteUrl, onError, entriesClosed = false, onToggleEntries, togglingEntries = false, onToggleRoster, instagramHandle = null }) {
  const supabase = useMemo(() => createClient(), [])
  const [people, setPeople] = useState([])
  const [groupCount, setGroupCount] = useState(null) // null: lobby
  const [names, setNames] = useState(null)
  const [colors, setColors] = useState(null)
  // shortcut: the lobby count is page state, so a reload goes back to 2 cards; save it if hosts ask (group_count null means lobby).
  const [wanted, setWanted] = useState(MIN_GROUPS)
  const [showQr, setShowQr] = useState(true)
  const [busy, setBusy] = useState(false)
  const [dragId, setDragId] = useState(null)
  const [overIndex, setOverIndex] = useState(null)

  const refresh = useCallback(async () => {
    const [{ data: rows, error }, { data: session, error: sessionError }] = await Promise.all([
      supabase.from('participants').select('id, name, group_index').eq('session_id', sessionId).order('created_at'),
      supabase.from('sessions').select('group_count, group_names, group_colors').eq('id', sessionId).maybeSingle(),
    ])
    if (error || sessionError || !session) return
    setPeople(rows || [])
    setGroupCount(session.group_count)
    setNames(session.group_names)
    setColors(session.group_colors)
  }, [supabase, sessionId])

  useEffect(() => {
    if (!isOwner) return
    refresh()
    const timer = setInterval(refresh, POLL_MS)
    return () => clearInterval(timer)
  }, [isOwner, refresh])

  // Opening an already split session shows its own number in the stepper.
  useEffect(() => {
    if (groupCount) setWanted(groupCount)
  }, [groupCount])

  const run = async (name, args) => {
    setBusy(true)
    const { error } = await supabase.rpc(name, args)
    if (error) onError?.(error.message)
    await refresh()
    setBusy(false)
  }

  // Optimistic, so the name stays put until the next poll confirms the move.
  const move = (id, index) => {
    setPeople((rows) => rows.map((p) => (p.id === id ? { ...p, group_index: index } : p)))
    run('move_to_group', { p_participant_id: id, p_index: index })
  }

  const groups = groupMembers(people, groupCount, names, colors)
  const split = groups.length > 0
  const cards = groupMembers([], wanted, names, colors) // lobby: one editable card per group
  const enough = people.length >= wanted
  const btn = 'rounded-lg border border-border px-4 py-2.5 text-sm font-semibold text-foreground hover:bg-muted disabled:opacity-40 disabled:cursor-not-allowed'
  const qr = (size) => (
    <div className="relative rounded-2xl bg-white p-3.5 shadow-xl">
      <div className={entriesClosed ? 'opacity-20' : ''}>
        <QRCodeSVG value={voteUrl} size={size} level="M" bgColor="#ffffff" fgColor="#000000" />
      </div>
      {entriesClosed && (
        <span className="absolute inset-0 flex items-center justify-center text-center font-display text-xl font-bold text-black">Entries closed</span>
      )}
    </div>
  )

  return (
    <div className="flex w-full flex-1 flex-col">
      <div className="relative flex-1 px-6 py-6">
        {!split ? (
          <div className="flex flex-col items-center gap-5 text-center">
            <p className="text-sm font-semibold uppercase tracking-widest text-accent">{entriesClosed ? 'Entries closed' : 'Scan to join'}</p>
            {showQr && qr(280)}
            <p className="break-all font-mono text-sm text-muted-foreground">{voteUrl}</p>
            {isOwner && (
              <>
                <p className="font-display text-3xl font-bold text-foreground">
                  <span data-testid="joined-count">{people.length}</span> joined
                </p>
                <div className="flex max-w-3xl flex-wrap justify-center gap-2">
                  {people.map((p) => (
                    <span key={p.id} className="rounded-full border border-border bg-card px-3 py-1 text-sm text-foreground">{p.name}</span>
                  ))}
                </div>
                <ul data-testid="team-cards" className="grid w-full max-w-4xl grid-cols-2 gap-3 md:grid-cols-4">
                  {cards.map((g, i) => (
                    <li key={i} className="rounded-2xl border border-border bg-card shadow-lg">
                      <GroupHeader g={g} i={i} groups={cards} sessionId={sessionId} isOwner={isOwner} busy={busy} save={run} showCount={false} className="rounded-2xl" />
                    </li>
                  ))}
                </ul>
              </>
            )}
          </div>
        ) : (
          <div className="flex flex-col gap-6 lg:flex-row lg:items-start">
            <ul data-testid="group-columns" className="grid min-w-0 flex-1 grid-cols-2 gap-4 md:grid-cols-4">
              {groups.map((g, i) => (
                <li
                  key={i}
                  onDragOver={isOwner ? (e) => { e.preventDefault(); setOverIndex(i) } : undefined}
                  onDragLeave={isOwner ? () => setOverIndex((o) => (o === i ? null : o)) : undefined}
                  onDrop={isOwner ? (e) => {
                    e.preventDefault()
                    setOverIndex(null)
                    const person = people.find((p) => p.id === dragId)
                    if (person && person.group_index !== i) move(person.id, i)
                    setDragId(null)
                  } : undefined}
                  className={`rounded-2xl border bg-card shadow-lg ${overIndex === i ? 'border-foreground ring-4 ring-foreground/40' : 'border-border'}`}
                >
                  <GroupHeader g={g} i={i} groups={groups} sessionId={sessionId} isOwner={isOwner} busy={busy} save={run} />
                  <ul className="space-y-1 p-4">
                    {g.members.map((m) => (
                      <li
                        key={m.id}
                        draggable={isOwner}
                        tabIndex={isOwner ? 0 : undefined}
                        onDragStart={isOwner ? (e) => { e.dataTransfer.effectAllowed = 'move'; e.dataTransfer.setData('text/plain', m.id); setDragId(m.id) } : undefined}
                        onDragEnd={isOwner ? () => { setDragId(null); setOverIndex(null) } : undefined}
                        onKeyDown={isOwner ? (e) => {
                          const to = i + (e.key === 'ArrowRight' ? 1 : e.key === 'ArrowLeft' ? -1 : 0)
                          if (to !== i && to >= 0 && to < groups.length) { e.preventDefault(); move(m.id, to) }
                        } : undefined}
                        className={`break-words text-lg text-foreground ${isOwner ? 'cursor-grab rounded px-1 hover:bg-muted active:cursor-grabbing' : ''}`}
                      >
                        {m.name}
                      </li>
                    ))}
                  </ul>
                </li>
              ))}
            </ul>
            {showQr && <div className="self-center lg:self-start">{qr(140)}</div>}
          </div>
        )}
        {instagramHandle && <InstagramBadge handle={instagramHandle} className="absolute bottom-4 left-6 hidden lg:flex" />}
      </div>

      {isOwner && (
        <footer className="flex flex-wrap items-center justify-between gap-4 border-t border-border bg-card px-6 py-4">
          <div className="flex flex-wrap items-center gap-3">
            <div className="flex items-center gap-2" role="group" aria-label="Number of groups">
              <button className={btn} onClick={() => setWanted(wanted - 1)} disabled={wanted <= MIN_GROUPS} aria-label="Fewer groups">−</button>
              <span data-testid="group-count" className="min-w-20 text-center text-sm font-semibold text-foreground">{wanted} groups</span>
              <button className={btn} onClick={() => setWanted(wanted + 1)} disabled={wanted >= MAX_GROUPS} aria-label="More groups">+</button>
            </div>
            <button
              onClick={() => run('split_groups', { p_session_id: sessionId, p_count: wanted })}
              disabled={busy || !enough}
              className="rounded-lg bg-gradient-to-r from-primary to-accent px-8 py-3 font-display text-lg font-bold text-white shadow-lg hover:opacity-90 disabled:cursor-not-allowed disabled:opacity-45"
            >
              {split ? 'Shuffle again' : 'Split into groups'}
            </button>
            {split && <button className={btn} onClick={() => run('reset_groups', { p_session_id: sessionId })} disabled={busy}>Reset</button>}
            {!enough && <p className="text-sm text-muted-foreground">Needs at least {wanted} participants</p>}
          </div>
          <div className="flex flex-wrap items-center gap-2">
            <button className={btn} onClick={onToggleRoster}>Participants · {people.length}</button>
            <button className={btn} onClick={onToggleEntries} disabled={togglingEntries} aria-pressed={entriesClosed}>
              {entriesClosed ? 'Open entries' : 'Close entries'}
            </button>
            <button className={btn} onClick={() => setShowQr((v) => !v)}>{showQr ? 'Hide QR' : 'Show QR'}</button>
          </div>
        </footer>
      )}
    </div>
  )
}
