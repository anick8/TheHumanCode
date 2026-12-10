'use client'

import { useState, useEffect, useCallback, useMemo } from 'react'
import { QRCodeSVG } from 'qrcode.react'
import InstagramBadge from '@/components/InstagramBadge'
import { createClient } from '@/lib/supabase/client'
import { MIN_GROUPS, MAX_GROUPS, textOn, groupMembers } from '@/lib/groupPalette'

const POLL_MS = 3000

// Presenter screen for a Team Split: join QR and headcount in the lobby, then one
// coloured column per group. The Participant rows are owner-only under RLS.
export default function GroupsPresenter({ sessionId, isOwner, voteUrl, onError, entriesClosed = false, onToggleEntries, togglingEntries = false, onToggleRoster, instagramHandle = null }) {
  const supabase = useMemo(() => createClient(), [])
  const [people, setPeople] = useState([])
  const [groupCount, setGroupCount] = useState(null) // null: lobby
  const [wanted, setWanted] = useState(MIN_GROUPS)
  const [showQr, setShowQr] = useState(true)
  const [busy, setBusy] = useState(false)

  const refresh = useCallback(async () => {
    const [{ data: rows, error }, { data: session, error: sessionError }] = await Promise.all([
      supabase.from('participants').select('id, name, group_index').eq('session_id', sessionId).order('created_at'),
      supabase.from('sessions').select('group_count').eq('id', sessionId).maybeSingle(),
    ])
    if (error || sessionError || !session) return
    setPeople(rows || [])
    setGroupCount(session.group_count)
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

  const groups = groupMembers(people, groupCount)
  const split = groups.length > 0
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
              </>
            )}
          </div>
        ) : (
          <div className="flex flex-col gap-6 lg:flex-row lg:items-start">
            <ul data-testid="group-columns" className="grid min-w-0 flex-1 grid-cols-2 gap-4 md:grid-cols-4">
              {groups.map((g) => (
                <li key={g.name} className="overflow-hidden rounded-2xl border border-border bg-card shadow-lg">
                  <div className="flex items-baseline justify-between gap-2 px-4 py-3" style={{ background: g.hex, color: textOn(g.hex) }}>
                    <h2 className="font-display text-2xl font-bold uppercase">{g.name}</h2>
                    <span className="text-lg font-bold tabular-nums">{g.members.length}</span>
                  </div>
                  <ul className="space-y-1 p-4">
                    {g.members.map((m) => (
                      <li key={m.id} className="break-words text-lg text-foreground">{m.name}</li>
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
