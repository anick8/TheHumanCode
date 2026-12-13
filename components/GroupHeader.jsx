'use client'

import { useState } from 'react'
import { GROUP_COLORS, textOn } from '@/lib/groupPalette'

// A Team Split group's coloured header: swatch + palette, editable name and (once split)
// the headcount. Used by the lobby cards and the split columns. `save(rpc, args)` runs
// rename_group / recolor_group; non-owners get a plain title.
export default function GroupHeader({ g, i, groups, sessionId, isOwner, busy, save, showCount = true, className = 'rounded-t-2xl' }) {
  const [pickerOpen, setPickerOpen] = useState(false)
  const pick = (hex) => {
    setPickerOpen(false)
    if (hex !== g.hex) save('recolor_group', { p_session_id: sessionId, p_index: i, p_hex: hex })
  }

  return (
    <div className={`relative flex items-baseline justify-between gap-2 px-4 py-3 ${className}`} style={{ background: g.hex, color: textOn(g.hex) }}>
      {isOwner && (
        <button
          type="button"
          aria-label={`Change ${g.color} group colour`}
          aria-expanded={pickerOpen}
          onClick={() => setPickerOpen((o) => !o)}
          className="size-5 shrink-0 self-center rounded-full border-2 border-current"
          style={{ background: g.hex }}
        />
      )}
      {isOwner ? (
        <input
          key={g.name}
          defaultValue={g.name}
          maxLength={30}
          aria-label={`Rename ${g.color} group`}
          onKeyDown={(e) => {
            if (e.key === 'Enter') e.currentTarget.blur()
            if (e.key === 'Escape') { e.currentTarget.value = g.name; e.currentTarget.blur() }
          }}
          onBlur={(e) => {
            const value = e.currentTarget.value.trim()
            if (value !== g.name) save('rename_group', { p_session_id: sessionId, p_index: i, p_name: value === g.color ? '' : value })
          }}
          className="min-w-0 flex-1 truncate rounded bg-transparent font-display text-2xl font-bold uppercase outline-none hover:bg-black/10 focus:bg-black/15"
        />
      ) : (
        <h2 className="font-display text-2xl font-bold uppercase">{g.name}</h2>
      )}
      {showCount && <span className="text-lg font-bold tabular-nums">{g.members.length}</span>}
      {pickerOpen && (
        <div role="group" aria-label="Group colour" className="absolute left-2 top-full z-10 mt-1 grid grid-cols-7 gap-1.5 rounded-xl border border-border bg-card p-2 shadow-xl">
          {GROUP_COLORS.map((c) => {
            const taken = groups.some((o, j) => j !== i && o.hex === c.hex)
            return (
              <button
                key={c.hex}
                type="button"
                title={c.name}
                aria-label={c.name}
                aria-pressed={c.hex === g.hex}
                disabled={taken || busy}
                onClick={() => pick(c.hex)}
                className={`size-7 rounded-full border border-border disabled:opacity-25 ${c.hex === g.hex ? 'ring-2 ring-foreground' : ''}`}
                style={{ background: c.hex }}
              />
            )
          })}
          <label className="relative flex size-7 cursor-pointer items-center justify-center rounded-full border border-dashed border-foreground text-xs font-bold text-foreground" title="Custom colour">
            +
            {/* Native change fires when the picker closes; React's onChange fires on every drag. */}
            <input
              type="color"
              aria-label="Custom colour"
              defaultValue={g.hex}
              ref={(el) => {
                if (el) el.onchange = () => pick(el.value)
              }}
              className="absolute inset-0 size-full cursor-pointer opacity-0"
            />
          </label>
        </div>
      )}
    </div>
  )
}
