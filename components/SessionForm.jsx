'use client'

import { useState, useEffect } from 'react'
import { generateSlug } from '@/lib/utils'


import { copyFor } from '@/lib/sessionCopy'

export default function SessionForm({ onSubmit, initialData = null, loading = false, lockParticipation = false, appliedSettings = null }) {
  const [formData, setFormData] = useState(() => ({
    title: initialData?.title || '',
    slug: initialData?.slug || generateSlug(),
    results_mode: initialData?.results_mode || 'live',
    session_type: initialData?.session_type || 'poll',
    participation_mode: initialData?.participation_mode || 'anonymous',
    identity_requires_name: initialData?.identity_requires_name ?? true,
    identity_requires_id: initialData?.identity_requires_id ?? false,
    is_scored: initialData?.is_scored ?? false,
    score_time_limit_seconds: initialData?.score_time_limit_seconds ?? null,
    quiz_format: initialData?.quiz_format || 'classic',
    max_participants: initialData?.max_participants ?? null,
    pictionary_round_count: initialData?.pictionary_round_count ?? 8,
    pictionary_round_seconds: initialData?.pictionary_round_seconds ?? 80,
    is_active: initialData?.is_active ?? true,
  }))
  const [formError, setFormError] = useState(null)
  // Last-saved values, so Save is only enabled for real edits. Editing an
  // existing session only; creating always has something to submit.
  const [savedData, setSavedData] = useState(formData)
  const [justSaved, setJustSaved] = useState(false)
  const isDirty = !initialData || Object.keys(formData).some((key) => formData[key] !== savedData[key])
  const typeCopy = copyFor(formData.session_type)

  const updateField = (field, value) => {
    setFormData(prev => ({ ...prev, [field]: value }))
  }

  // A session type is a preset over participation_mode/is_scored (both a DB
  // constraint and this UI keep them in sync): poll = anonymous, never scored;
  // quiz = identified, always scored; comments = identified, never scored;
  // treasure_hunt = anonymous, never scored (like poll, but its own type).
  // Switching types resets whichever flags the new type forbids.
  const setSessionType = (type) => {
    setFormData(prev => ({
      ...prev,
      session_type: type,
      participation_mode: (type === 'poll' || type === 'treasure_hunt') ? 'anonymous' : 'identified',
      is_scored: type === 'quiz' || type === 'pictionary',
      ...(type !== 'quiz' ? { score_time_limit_seconds: null, quiz_format: 'classic' } : {}),
      // The join limit is exposed for wheels only.
      ...(type !== 'wheel' ? { max_participants: null } : {}),
      // A wheel or Pictionary always requires a name and never an ID (DB-enforced preset).
      ...(['wheel', 'pictionary', 'groups'].includes(type) ? { identity_requires_name: true, identity_requires_id: false } : {}),
    }))
  }

  // Settings applied from an assistant draft. Only the fields the draft
  // actually proposed are merged, so anything already typed into this form
  // survives. Keyed on `nonce` rather than the values so applying the same
  // draft twice still takes effect.
  useEffect(() => {
    const values = appliedSettings?.values
    if (!values) return

    setFormData(prev => {
      const next = { ...prev }

      // session_type is a preset: applying it has to carry the derived flags
      // with it, or the row violates sessions_type_consistency on save.
      if (values.session_type) {
        next.session_type = values.session_type
        next.participation_mode = (values.session_type === 'poll' || values.session_type === 'treasure_hunt') ? 'anonymous' : 'identified'
        next.is_scored = values.session_type === 'quiz' || values.session_type === 'pictionary'
        if (values.session_type !== 'quiz') {
          next.score_time_limit_seconds = null
          next.quiz_format = 'classic'
        }
        if (values.session_type !== 'wheel') {
          next.max_participants = null
        }
        if (['wheel', 'pictionary', 'groups'].includes(values.session_type)) {
          next.identity_requires_name = true
          next.identity_requires_id = false
        }
      }

      for (const key of [
        'title', 'results_mode', 'identity_requires_name',
        'identity_requires_id', 'score_time_limit_seconds',
      ]) {
        if (values[key] !== undefined) next[key] = values[key]
      }

      return next
    })
  }, [appliedSettings?.nonce]) // eslint-disable-line react-hooks/exhaustive-deps

  // Any new edit retires the "Changes saved" confirmation.
  useEffect(() => {
    if (isDirty) setJustSaved(false)
  }, [isDirty])

  const handleSubmit = async (e) => {
    e.preventDefault()
    if (
      formData.participation_mode === 'identified' &&
      !formData.identity_requires_name &&
      !formData.identity_requires_id
    ) {
      setFormError('Choose at least one field to collect: name or ID.')
      return
    }
    setFormError(null)
    // The Round settings only exist on Pictionary sessions; leaving them out
    // elsewhere keeps other types saving on a database without those columns.
    const { pictionary_round_count, pictionary_round_seconds, ...rest } = formData
    const payload = formData.session_type === 'pictionary' ? formData : rest
    const ok = await onSubmit(payload)
    if (initialData && ok !== false) {
      setSavedData(formData)
      setJustSaved(true)
    }
  }

  const regenerateSlug = () => {
    setFormData(prev => ({ ...prev, slug: generateSlug() }))
  }

  return (
    <div className="rounded-2xl border border-border bg-card p-8 shadow-sm">
      <h2 className="font-display text-2xl font-semibold text-foreground mb-6">
        {initialData ? 'Edit Session' : 'Create New Session'}
      </h2>

      <form onSubmit={handleSubmit} className="space-y-8">
        {/* Title */}
        <div>
          <label htmlFor="title" className="block text-sm font-medium text-foreground mb-2">
            Session Title
          </label>
          <input
            type="text"
            id="title"
            value={formData.title}
            onChange={(e) => updateField('title', e.target.value)}
            className="block w-full rounded-lg border border-border px-4 py-3 text-foreground shadow-sm focus:border-ring focus:ring-2 focus:ring-ring focus:ring-opacity-20"
            placeholder="e.g., Conference Feedback 2024"
            required
          />
          <p className="mt-2 text-sm text-muted-foreground">
            A descriptive title for your poll session. This is only visible to you.
          </p>
        </div>

        {/* Slug */}
        <div>
          <div className="flex items-center justify-between mb-2">
            <label htmlFor="slug" className="block text-sm font-medium text-foreground">
              URL Slug
            </label>
            <button
              type="button"
              onClick={regenerateSlug}
              className="inline-flex items-center text-sm font-medium text-accent hover:text-accent"
            >
              <svg className="mr-1 h-4 w-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M4 4v5h.582m15.356 2A8.001 8.001 0 004.582 9m0 0H9m11 11v-5h-.581m0 0a8.003 8.003 0 01-15.357-2m15.357 2H15" />
              </svg>
              Generate New
            </button>
          </div>
          <div className="flex">
            <div className="flex-1">
              <input
                type="text"
                id="slug"
                value={formData.slug}
                onChange={(e) => updateField('slug', e.target.value.toLowerCase().replace(/[^a-z0-9-]/g, '-'))}
                className="block w-full rounded-l-lg border border-r-0 border-border px-4 py-3 text-foreground focus:border-ring focus:ring-2 focus:ring-ring focus:ring-opacity-20"
                pattern="[a-z0-9-]+"
                title="Use lowercase letters, numbers, and hyphens only"
                required
              />
            </div>
            <div className="inline-flex items-center rounded-r-lg border border-l-0 border-border bg-muted px-4">
              <span className="text-muted-foreground">/vote/</span>
              <span className="ml-1 font-medium text-foreground">{formData.slug}</span>
            </div>
          </div>
          <p className="mt-2 text-sm text-muted-foreground">
            The unique URL path for your session. Use only lowercase letters, numbers, and hyphens.
          </p>
        </div>

        {/* Session Type */}
        <div>
          <div className="mb-2 flex items-center justify-between">
            <label className="block text-sm font-medium text-foreground">Session Type</label>
            {lockParticipation && (
              <span className="text-xs text-muted-foreground">{typeCopy.lockedLabel}</span>
            )}
          </div>
          <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-2 gap-4">
            <label className={`relative rounded-lg border p-4 transition-colors ${
              lockParticipation ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'
            } ${
              formData.session_type === 'poll'
                ? 'border-ring bg-muted ring-2 ring-primary/20'
                : 'border-border hover:bg-muted'
            }`}>
              <input
                type="radio"
                name="session_type"
                value="poll"
                checked={formData.session_type === 'poll'}
                onChange={(e) => setSessionType(e.target.value)}
                disabled={lockParticipation}
                className="sr-only"
              />
              <div className="flex items-start">
                <div className="flex-shrink-0">
                  <div className="h-5 w-5 rounded-full border flex items-center justify-center">
                    <div className={`h-2.5 w-2.5 rounded-full ${
                      formData.session_type === 'poll' ? 'bg-primary' : 'bg-transparent'
                    }`} />
                  </div>
                </div>
                <div className="ml-3">
                  <span className="block text-sm font-semibold text-foreground">Voting poll</span>
                  <span className="block mt-1 text-sm text-muted-foreground">
                    Attendees vote with a device token. No names or IDs are collected.
                  </span>
                </div>
              </div>
            </label>

            <label className={`relative rounded-lg border p-4 transition-colors ${
              lockParticipation ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'
            } ${
              formData.session_type === 'quiz'
                ? 'border-ring bg-muted ring-2 ring-primary/20'
                : 'border-border hover:bg-muted'
            }`}>
              <input
                type="radio"
                name="session_type"
                value="quiz"
                checked={formData.session_type === 'quiz'}
                onChange={(e) => setSessionType(e.target.value)}
                disabled={lockParticipation}
                className="sr-only"
              />
              <div className="flex items-start">
                <div className="flex-shrink-0">
                  <div className="h-5 w-5 rounded-full border flex items-center justify-center">
                    <div className={`h-2.5 w-2.5 rounded-full ${
                      formData.session_type === 'quiz' ? 'bg-primary' : 'bg-transparent'
                    }`} />
                  </div>
                </div>
                <div className="ml-3">
                  <span className="block text-sm font-semibold text-foreground">Quiz</span>
                  <span className="block mt-1 text-sm text-muted-foreground">
                    Attendees join with a name and/or ID, answer scored questions, and see a leaderboard.
                  </span>
                </div>
              </div>
            </label>

            <label className={`relative rounded-lg border p-4 transition-colors ${
              lockParticipation ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'
            } ${
              formData.session_type === 'comments'
                ? 'border-ring bg-muted ring-2 ring-primary/20'
                : 'border-border hover:bg-muted'
            }`}>
              <input
                type="radio"
                name="session_type"
                value="comments"
                checked={formData.session_type === 'comments'}
                onChange={(e) => setSessionType(e.target.value)}
                disabled={lockParticipation}
                className="sr-only"
              />
              <div className="flex items-start">
                <div className="flex-shrink-0">
                  <div className="h-5 w-5 rounded-full border flex items-center justify-center">
                    <div className={`h-2.5 w-2.5 rounded-full ${
                      formData.session_type === 'comments' ? 'bg-primary' : 'bg-transparent'
                    }`} />
                  </div>
                </div>
                <div className="ml-3">
                  <span className="block text-sm font-semibold text-foreground">Image &amp; comments</span>
                  <span className="block mt-1 text-sm text-muted-foreground">
                    Upload images; named attendees send free-text comments on each one.
                  </span>
                </div>
              </div>
            </label>

            <label className={`relative rounded-lg border p-4 transition-colors ${
              lockParticipation ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'
            } ${
              formData.session_type === 'treasure_hunt'
                ? 'border-ring bg-muted ring-2 ring-primary/20'
                : 'border-border hover:bg-muted'
            }`}>
              <input
                type="radio"
                name="session_type"
                value="treasure_hunt"
                checked={formData.session_type === 'treasure_hunt'}
                onChange={(e) => setSessionType(e.target.value)}
                disabled={lockParticipation}
                className="sr-only"
              />
              <div className="flex items-start">
                <div className="flex-shrink-0">
                  <div className="h-5 w-5 rounded-full border flex items-center justify-center">
                    <div className={`h-2.5 w-2.5 rounded-full ${
                      formData.session_type === 'treasure_hunt' ? 'bg-primary' : 'bg-transparent'
                    }`} />
                  </div>
                </div>
                <div className="ml-3">
                  <span className="block text-sm font-semibold text-foreground">Treasure hunt</span>
                  <span className="block mt-1 text-sm text-muted-foreground">
                    Each clue gets its own hidden QR code. Anyone who scans one reads its message - no names or IDs.
                  </span>
                </div>
              </div>
            </label>

            <label className={`relative rounded-lg border p-4 transition-colors ${
              lockParticipation ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'
            } ${
              formData.session_type === 'wheel'
                ? 'border-ring bg-muted ring-2 ring-primary/20'
                : 'border-border hover:bg-muted'
            }`}>
              <input
                type="radio"
                name="session_type"
                value="wheel"
                checked={formData.session_type === 'wheel'}
                onChange={(e) => setSessionType(e.target.value)}
                disabled={lockParticipation}
                className="sr-only"
              />
              <div className="flex items-start">
                <div className="flex-shrink-0">
                  <div className="h-5 w-5 rounded-full border flex items-center justify-center">
                    <div className={`h-2.5 w-2.5 rounded-full ${
                      formData.session_type === 'wheel' ? 'bg-primary' : 'bg-transparent'
                    }`} />
                  </div>
                </div>
                <div className="ml-3">
                  <span className="block text-sm font-semibold text-foreground">Wheel of Fortune</span>
                  <span className="block mt-1 text-sm text-muted-foreground">
                    Attendees join with a name and land on the wheel. Spin it to pick someone at random.
                  </span>
                </div>
              </div>
            </label>

            <label className={`relative rounded-lg border p-4 transition-colors ${
              lockParticipation ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'
            } ${
              formData.session_type === 'pictionary'
                ? 'border-ring bg-muted ring-2 ring-primary/20'
                : 'border-border hover:bg-muted'
            }`}>
              <input
                type="radio"
                name="session_type"
                value="pictionary"
                checked={formData.session_type === 'pictionary'}
                onChange={(e) => setSessionType(e.target.value)}
                disabled={lockParticipation}
                className="sr-only"
              />
              <div className="flex items-start">
                <div className="flex-shrink-0">
                  <div className="h-5 w-5 rounded-full border flex items-center justify-center">
                    <div className={`h-2.5 w-2.5 rounded-full ${
                      formData.session_type === 'pictionary' ? 'bg-primary' : 'bg-transparent'
                    }`} />
                  </div>
                </div>
                <div className="ml-3">
                  <span className="block text-sm font-semibold text-foreground">Pictionary</span>
                  <span className="block mt-1 text-sm text-muted-foreground">
                    One attendee draws a secret word on their phone; everyone else races to guess it. Scored, with a leaderboard.
                  </span>
                </div>
              </div>
            </label>

            <label className={`relative rounded-lg border p-4 transition-colors ${
              lockParticipation ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'
            } ${
              formData.session_type === 'groups'
                ? 'border-ring bg-muted ring-2 ring-primary/20'
                : 'border-border hover:bg-muted'
            }`}>
              <input
                type="radio"
                name="session_type"
                value="groups"
                checked={formData.session_type === 'groups'}
                onChange={(e) => setSessionType(e.target.value)}
                disabled={lockParticipation}
                className="sr-only"
              />
              <div className="flex items-start">
                <div className="flex-shrink-0">
                  <div className="h-5 w-5 rounded-full border flex items-center justify-center">
                    <div className={`h-2.5 w-2.5 rounded-full ${
                      formData.session_type === 'groups' ? 'bg-primary' : 'bg-transparent'
                    }`} />
                  </div>
                </div>
                <div className="ml-3">
                  <span className="block text-sm font-semibold text-foreground">Team Split</span>
                  <span className="block mt-1 text-sm text-muted-foreground">
                    Attendees join with a name, you split them into random groups, and each phone turns its group&apos;s colour.
                  </span>
                </div>
              </div>
            </label>
          </div>

          {!['poll', 'treasure_hunt', 'wheel', 'pictionary', 'groups'].includes(formData.session_type) && (
            <div className="mt-4 space-y-3 rounded-lg border border-border bg-muted/60 p-4">
              <label className={`flex items-start gap-3 ${lockParticipation ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'}`}>
                <input
                  type="checkbox"
                  checked={formData.identity_requires_name}
                  onChange={(e) => updateField('identity_requires_name', e.target.checked)}
                  disabled={lockParticipation}
                  className="mt-1 h-4 w-4 rounded border-border text-accent focus:ring-ring"
                />
                <span>
                  <span className="block text-sm font-medium text-foreground">Require name</span>
                  <span className="block text-sm text-muted-foreground">
                    Participants enter their name before {typeCopy.verbGerund}.
                  </span>
                </span>
              </label>
              <label className={`flex items-start gap-3 ${lockParticipation ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'}`}>
                <input
                  type="checkbox"
                  checked={formData.identity_requires_id}
                  onChange={(e) => updateField('identity_requires_id', e.target.checked)}
                  disabled={lockParticipation}
                  className="mt-1 h-4 w-4 rounded border-border text-accent focus:ring-ring"
                />
                <span>
                  <span className="block text-sm font-medium text-foreground">Require ID</span>
                  <span className="block text-sm text-muted-foreground">
                    An external ID (employee/student number, email). Recognises a returning participant.
                  </span>
                </span>
              </label>
              {!formData.identity_requires_name && !formData.identity_requires_id && (
                <p className="text-sm font-medium text-destructive">
                  At least one of name or ID must be required.
                </p>
              )}

              {formData.session_type === 'quiz' && (
                <div className="mt-4 space-y-3 border-t border-border pt-4">
                  <p className="text-sm text-muted-foreground">
                    Every quiz is scored and host-paced: mark one correct option and points per question, then run
                    it from the presenter screen. Participants pick an answer and lock it in; you reveal each
                    question when ready, and they see a leaderboard between questions and a final ranking.
                  </p>
                  <div role="radiogroup" aria-label="Quiz format" className="space-y-2">
                    {[
                      {
                        value: 'classic',
                        label: 'Classic',
                        hint: 'Points add up across questions; one running leaderboard and a final ranking.',
                      },
                      {
                        value: 'round_by_round',
                        label: 'Round-by-round',
                        hint: 'Each question gets its own fresh leaderboard of who got it right, fastest first. Nothing adds up.',
                      },
                    ].map((option) => (
                      <label
                        key={option.value}
                        className={`flex items-start gap-3 ${lockParticipation ? 'cursor-not-allowed opacity-70' : 'cursor-pointer'}`}
                      >
                        <input
                          type="radio"
                          name="quiz_format"
                          value={option.value}
                          checked={formData.quiz_format === option.value}
                          onChange={() => updateField('quiz_format', option.value)}
                          disabled={lockParticipation}
                          className="mt-1 h-4 w-4 border-border text-accent focus:ring-ring"
                        />
                        <span>
                          <span className="block text-sm font-medium text-foreground">{option.label}</span>
                          <span className="block text-sm text-muted-foreground">{option.hint}</span>
                        </span>
                      </label>
                    ))}
                  </div>
                </div>
              )}
            </div>
          )}

          <p className="mt-2 text-sm text-muted-foreground">
            {formData.session_type === 'poll'
              ? 'Voting polls collect no names or IDs - only aggregate results.'
              : formData.session_type === 'treasure_hunt'
                ? 'Each clue is reached only by scanning its own hidden QR code. Scanning collects no names or IDs.'
                : formData.session_type === 'pictionary'
                  ? 'Attendees join with a name and take turns drawing; the server judges guesses against your word list. Always scored. The type is locked after the first round.'
                : formData.session_type === 'groups'
                  ? 'Attendees join with just a name. You choose the number of groups on the presenter screen. The type is locked while the room is split.'
                : formData.session_type === 'wheel'
                  ? 'Attendees join with just a name (up to 24 characters), which puts them on the wheel. You can also add entries yourself. The type is locked after the first spin.'
                : `Quiz and comments sessions attach ${formData.session_type === 'quiz' ? 'answers' : 'comments'} to a name and/or ID so you can see who responded. Participants are not authenticated, so an ID only prevents duplicate entries - it is not verified.`}
          </p>
          {formError && (
            <p className="mt-2 text-sm font-medium text-destructive">{formError}</p>
          )}

          {formData.session_type === 'pictionary' && (
            <div className="mt-4 grid gap-4 border-t border-border pt-4 sm:grid-cols-2">
              {[
                ['pictionary_round_count', 'Rounds', 1, 50, 'How many rounds to play (1 to 50).'],
                ['pictionary_round_seconds', 'Round time limit (seconds)', 10, 600, 'How long the drawer has once they pick a word (10 to 600).'],
              ].map(([field, label, min, max, hint]) => (
                <div key={field}>
                  <label htmlFor={field} className="block text-sm font-medium text-foreground mb-2">{label}</label>
                  <input
                    type="number"
                    id={field}
                    min={min}
                    max={max}
                    step={1}
                    inputMode="numeric"
                    required
                    value={formData[field]}
                    onChange={(e) => {
                      const n = parseInt(e.target.value, 10)
                      updateField(field, Number.isFinite(n) ? n : '')
                    }}
                    disabled={lockParticipation && field === 'pictionary_round_seconds'}
                    className="w-40 rounded-lg border border-border bg-background px-3 py-2 text-foreground focus:border-primary focus:outline-none focus:ring-2 focus:ring-primary/20 disabled:cursor-not-allowed disabled:opacity-70"
                  />
                  <p className="mt-2 text-sm text-muted-foreground">
                    {lockParticipation && field === 'pictionary_round_seconds' ? 'Locked after the first round.' : hint}
                  </p>
                </div>
              ))}
              <p className="text-sm text-muted-foreground sm:col-span-2">
                Add your word list on the session page once it is created.
              </p>
            </div>
          )}

          {formData.session_type === 'wheel' && (
            <div className="mt-4 border-t border-border pt-4">
              <label htmlFor="max_participants" className="block text-sm font-medium text-foreground mb-2">
                Max participants <span className="font-normal text-muted-foreground">(optional)</span>
              </label>
              <input
                type="number"
                id="max_participants"
                min={1}
                step={1}
                inputMode="numeric"
                value={formData.max_participants ?? ''}
                onChange={(e) => {
                  const n = parseInt(e.target.value, 10)
                  updateField('max_participants', Number.isFinite(n) && n > 0 ? n : null)
                }}
                placeholder="No limit"
                className="w-40 rounded-lg border border-border bg-background px-3 py-2 text-foreground focus:border-primary focus:outline-none focus:ring-2 focus:ring-primary/20"
              />
              <p className="mt-2 text-sm text-muted-foreground">
                Once this many people have joined, new joins are refused. Leave blank for no limit. Entries you add yourself don&apos;t count.
              </p>
            </div>
          )}
        </div>

        {/* Results Display - poll only; quiz has its own reveal-on-advance rules */}
        {formData.session_type === 'poll' && (
          <div>
            <label className="block text-sm font-medium text-foreground mb-2">
              Results Display
            </label>
            <div
              role="radiogroup"
              aria-label="Results Display"
              className="inline-flex rounded-lg border border-border bg-muted p-1"
            >
              <button
                type="button"
                role="radio"
                aria-checked={formData.results_mode === 'live'}
                onClick={() => updateField('results_mode', 'live')}
                className={`rounded-md px-4 py-2 text-sm font-semibold transition-colors ${
                  formData.results_mode === 'live'
                    ? 'bg-gradient-to-r from-primary to-accent text-white shadow-sm'
                    : 'text-muted-foreground hover:text-foreground'
                }`}
              >
                Live Results
              </button>
              <button
                type="button"
                role="radio"
                aria-checked={formData.results_mode === 'after_all'}
                onClick={() => updateField('results_mode', 'after_all')}
                className={`rounded-md px-4 py-2 text-sm font-semibold transition-colors ${
                  formData.results_mode === 'after_all'
                    ? 'bg-gradient-to-r from-primary to-accent text-white shadow-sm'
                    : 'text-muted-foreground hover:text-foreground'
                }`}
              >
                After All Questions
              </button>
            </div>
            <p className="mt-2 text-sm text-muted-foreground">
              {formData.results_mode === 'live'
                ? 'A results page shows after each question.'
                : 'Results are shown once, after the last question.'}
              {' '}You can change this later.
            </p>
          </div>
        )}

        {/* Active Status */}
        <div className="flex items-start">
          <div className="flex h-5 items-center">
            <input
              id="is_active"
              name="is_active"
              type="checkbox"
              checked={formData.is_active}
              onChange={(e) => updateField('is_active', e.target.checked)}
              className="h-4 w-4 rounded border-border text-accent focus:ring-ring"
            />
          </div>
          <div className="ml-3">
            <label htmlFor="is_active" className="text-sm font-medium text-foreground">
              Active Session
            </label>
            <p className="text-sm text-muted-foreground">
              {formData.session_type === 'treasure_hunt'
                ? 'While active, scanning a clue\'s QR code shows its message. Uncheck to hide every clue until the hunt starts (or after it ends).'
                : `When active, attendees can scan the QR code and ${typeCopy.verb}. Uncheck to temporarily disable ${typeCopy.verbGerund}.`}
            </p>
          </div>
        </div>

        {/* Action Buttons */}
        <div className="flex justify-end space-x-4 pt-6 border-t border-border">
          <button
            type="button"
            onClick={() => window.history.back()}
            className="inline-flex items-center justify-center rounded-lg border border-border bg-card px-6 py-3 text-base font-semibold text-foreground shadow-sm hover:bg-muted transition-colors"
          >
            Cancel
          </button>
          <button
            type="submit"
            disabled={loading || !isDirty}
            className="inline-flex items-center justify-center rounded-lg bg-gradient-to-r from-primary to-accent px-6 py-3 text-base font-semibold text-white shadow-sm hover:opacity-90 transition-opacity disabled:opacity-50 disabled:cursor-not-allowed"
          >
            {loading ? (
              <>
                <div className="mr-2 h-4 w-4 animate-spin rounded-full border-2 border-solid border-white border-r-transparent"></div>
                {initialData ? 'Saving...' : 'Creating...'}
              </>
            ) : (
              <>
                <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                  <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M5 13l4 4L19 7" />
                </svg>
                {initialData ? 'Save Changes' : 'Create Session'}
              </>
            )}
          </button>
        </div>
        {initialData && (justSaved && !isDirty ? (
          <p role="status" className="-mt-4 flex items-center justify-end gap-1.5 text-sm font-medium text-green-600">
            <svg className="h-4 w-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
              <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M5 13l4 4L19 7" />
            </svg>
            Changes saved
          </p>
        ) : !isDirty ? (
          <p className="-mt-4 text-right text-sm text-muted-foreground">No unsaved changes</p>
        ) : null)}
      </form>
    </div>
  )
}