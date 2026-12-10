'use client'

import HelpLink from '@/components/HelpLink'
import { useState, useEffect, useMemo } from 'react'
import { useParams, useRouter, useSearchParams } from 'next/navigation'
import { createClient } from '@/lib/supabase/client'
import QRCodeDisplay from '@/components/QRCodeDisplay'
import SessionForm from '@/components/SessionForm'
import QuestionEditor from '@/components/QuestionEditor'
import WheelEntriesPanel from '@/components/WheelEntriesPanel'
import GroupsPanel from '@/components/GroupsPanel'
import { mergeWords } from '@/lib/pictionaryWords'
import PictionaryWordsPanel from '@/components/PictionaryWordsPanel'
import AssistantPanel from '@/components/AssistantPanel'
import { useAccess } from '@/app/components/AccessProvider'
import ClearResponsesButton from '@/components/ClearResponsesButton'
import { formatDateTime, getAppUrl, clampTimeLimit } from '@/lib/utils'
import { copyFor } from '@/lib/sessionCopy'
import { startPresentation, presentLabel } from '@/lib/presenting'

const RESULTS_MODE_LABELS = { live: 'Live results', after_all: 'After all questions' }

// A clue's choices as saved: trimmed {label, reveal} pairs, or null when the
// clue has none. The editor may hold blank rows mid-edit; saving rejects those.
function cleanClueChoices(choices) {
  if (!Array.isArray(choices) || choices.length === 0) return null
  return choices.map((c) => ({
    label: (c?.label ?? '').trim(),
    reveal: (c?.reveal ?? '').trim(),
  }))
}

// Comparable form of the editor's contents, used to tell whether anything
// differs from what was last loaded/saved. Only fields the editor can change
// (and saveQuestions writes) are included; blank/absent values are normalised
// so a null column and an untouched empty input compare equal.
function snapshotEditor(questions, optionsByQuestion, questionKeys) {
  return JSON.stringify(
    questions.map((q) => ({
      id: q.id,
      text: q.text ?? '',
      order_index: q.order_index,
      points: q.points ?? null,
      time_limit_seconds: q.time_limit_seconds ?? null,
      image_url: q.image_url || null,
      clue_label: q.clue_label?.trim() || null,
      clue_choices: cleanClueChoices(q.clue_choices),
      clue_confirm_choice: !!q.clue_confirm_choice,
      key: questionKeys[q.id] ?? null,
      options: (optionsByQuestion[q.id] || []).map((o) => ({
        id: o.id,
        text: o.text ?? '',
        order_index: o.order_index,
      })),
    }))
  )
}

export default function SessionDetailPage() {
  const params = useParams()
  const router = useRouter()
  const [loading, setLoading] = useState(true)
  const [session, setSession] = useState(null)
  const [questions, setQuestions] = useState([])
  const [optionsByQuestion, setOptionsByQuestion] = useState({})
  const [activeTab, setActiveTab] = useState('questions') // 'questions' or 'qr'
  const [saving, setSaving] = useState(false)
  const [saveError, setSaveError] = useState(null)
  const [saveMessage, setSaveMessage] = useState(null)
  const [userId, setUserId] = useState(null)
  const [hasVotes, setHasVotes] = useState(false)
  // A wheel has no votes; its Spins lock the session type instead.
  const [hasSpins, setHasSpins] = useState(false)
  // Likewise a Pictionary session's Rounds lock its type and Word list.
  const [hasRounds, setHasRounds] = useState(false)
  const [wordsKey, setWordsKey] = useState(0)
  const [questionKeys, setQuestionKeys] = useState({})
  // Editor contents as last loaded/saved; null until the first load finishes.
  const [savedSnapshot, setSavedSnapshot] = useState(null)
  const [assistantOpen, setAssistantOpen] = useState(false)
  const [appliedSettings, setAppliedSettings] = useState(null)
  const typeCopy = copyFor(session?.session_type)
  const questionsDirty = useMemo(
    () => savedSnapshot !== null && snapshotEditor(questions, optionsByQuestion, questionKeys) !== savedSnapshot,
    [savedSnapshot, questions, optionsByQuestion, questionKeys]
  )
  const [editingTitle, setEditingTitle] = useState(false)
  const [titleDraft, setTitleDraft] = useState('')
  const supabase = createClient()
  const searchParams = useSearchParams()

  const sessionId = params.sessionId
  // Handed over by the dashboard's "Create with AI" composer, which creates the
  // session row and then sends the organizer straight here with their prompt.
  const seedPrompt = searchParams.get('prompt')
  const isOwner = Boolean(userId && session && userId === session.owner_id)
  // Expired, revoked or upcoming access: everything stays viewable, nothing writes.
  const { access } = useAccess()
  const readOnly = access.readOnly
  const canEdit = isOwner && !readOnly
  const isComments = session?.session_type === 'comments'
  const isTreasureHunt = session?.session_type === 'treasure_hunt'
  const isWheel = session?.session_type === 'wheel'
  const isPictionary = session?.session_type === 'pictionary'
  const isGroups = session?.session_type === 'groups'

  useEffect(() => {
    if (sessionId) {
      loadSession()
      loadQuestions()
    }
  }, [sessionId])

  // Spins happen on the presenter screen, so re-check when this tab regains focus.
  useEffect(() => {
    if (!sessionId || !isWheel) return
    const check = () =>
      supabase
        .from('wheel_spins')
        .select('id', { count: 'exact', head: true })
        .eq('session_id', sessionId)
        .then(({ count }) => setHasSpins((count || 0) > 0))
    check()
    window.addEventListener('focus', check)
    return () => window.removeEventListener('focus', check)
  }, [sessionId, isWheel]) // eslint-disable-line react-hooks/exhaustive-deps

  // Rounds are played on the presenter screen, so re-check on focus too.
  useEffect(() => {
    if (!sessionId || !isPictionary) return
    const check = () =>
      supabase
        .from('pictionary_rounds')
        .select('id', { count: 'exact', head: true })
        .eq('session_id', sessionId)
        .then(({ count }) => setHasRounds((count || 0) > 0))
    check()
    window.addEventListener('focus', check)
    return () => window.removeEventListener('focus', check)
  }, [sessionId, isPictionary]) // eslint-disable-line react-hooks/exhaustive-deps

  useEffect(() => {
    if (searchParams.get('assistant') === '1') setAssistantOpen(true)
  }, [searchParams])

  const loadSession = async () => {
    try {
      const [{ data: { user } }, { data, error }] = await Promise.all([
        supabase.auth.getUser(),
        supabase.from('sessions').select('*').eq('id', sessionId).single(),
      ])

      if (error) throw error
      setUserId(user?.id ?? null)
      setSession(data)
    } catch (error) {
      console.error('Error loading session:', error)
      // Session might not exist - redirect to dashboard
      router.push('/dashboard')
    }
  }

  const loadQuestions = async () => {
    try {
      // Try to load questions and options
      const { data: questionsData, error: questionsError } = await supabase
        .from('questions')
        .select('*')
        .eq('session_id', sessionId)
        .order('order_index')

      if (questionsError && !questionsError.message.includes('does not exist')) {
        throw questionsError
      }

      const loadedQuestions = questionsData || []

      // Load options for each question
      const optionsMap = {}
      for (const question of loadedQuestions) {
        const { data: optionsData, error: optionsError } = await supabase
          .from('options')
          .select('*')
          .eq('question_id', question.id)
          .order('order_index')

        if (!optionsError) {
          optionsMap[question.id] = optionsData || []
        }
      }

      setQuestions(loadedQuestions)
      setOptionsByQuestion(optionsMap)

      const questionIds = loadedQuestions.map((q) => q.id)
      let loadedKeys = {}

      // Answer keys are owner-only; the select returns nothing for non-owners.
      if (questionIds.length > 0) {
        const { data: keysData, error: keysError } = await supabase
          .from('question_keys')
          .select('question_id, option_id')
          .in('question_id', questionIds)
        if (keysError && !keysError.message.includes('does not exist')) throw keysError
        const keyMap = {}
        for (const key of keysData || []) keyMap[key.question_id] = key.option_id
        setQuestionKeys(keyMap)
        loadedKeys = keyMap
      } else {
        setQuestionKeys({})
      }
      setSavedSnapshot(snapshotEditor(loadedQuestions, optionsMap, loadedKeys))

      // The session type is locked once voting has started (the DB trigger is
      // the real guard; this drives the disabled form state).
      if (questionIds.length > 0) {
        const { count } = await supabase
          .from('votes')
          .select('id', { count: 'exact', head: true })
          .in('question_id', questionIds)
        setHasVotes((count || 0) > 0)
      } else {
        setHasVotes(false)
      }
    } catch (error) {
      console.error('Error loading questions:', error)
      // Tables might not exist yet - that's ok
      setQuestions([])
      setOptionsByQuestion({})
      setSavedSnapshot(snapshotEditor([], {}, {}))
    } finally {
      setLoading(false)
    }
  }

  // Image upload for comments-session questions, same pattern as the design
  // page's logo upload: storage RLS only allows writes under the uploader's
  // own uid folder, so the path is keyed by userId, not the question.
  const uploadQuestionImage = async (file, questionId) => {
    if (readOnly) throw new Error('Uploads are unavailable while your account is read-only.')
    const IMAGE_TYPES = ['image/png', 'image/jpeg', 'image/webp', 'image/gif']
    const IMAGE_MAX_BYTES = 5 * 1024 * 1024
    if (!IMAGE_TYPES.includes(file.type)) {
      throw new Error('Image must be a PNG, JPG, WebP or GIF.')
    }
    if (file.size > IMAGE_MAX_BYTES) {
      throw new Error('Image must be 5 MB or smaller.')
    }
    const ext = file.name.split('.').pop()?.toLowerCase() || 'png'
    const path = `${userId}/${sessionId}-${questionId}-${Date.now()}.${ext}`
    const { error } = await supabase.storage.from('session-images').upload(path, file, {
      contentType: file.type,
      cacheControl: '31536000',
    })
    if (error) throw new Error(error.message)
    const { data } = supabase.storage.from('session-images').getPublicUrl(path)
    return data.publicUrl
  }

  const updateSession = async (formData) => {
    if (readOnly) return false
    try {
      const { data, error } = await supabase
        .from('sessions')
        .update(formData)
        .eq('id', sessionId)
        .select()

      if (error) throw error

      if (data?.[0]) {
        setSession(data[0])
      }
      return true
    } catch (error) {
      console.error('Error updating session:', error)
      alert('Failed to update session. Please try again.')
      return false
    }
  }

  // Inline title edit in the header, separate from the full Settings form.
  // Reuses updateSession's generic sessions.update() with just the one field.
  const startEditingTitle = () => {
    setTitleDraft(session.title)
    setEditingTitle(true)
  }

  const commitTitleEdit = async () => {
    setEditingTitle(false)
    const next = titleDraft.trim()
    if (next && next !== session.title) {
      await updateSession({ title: next })
    }
  }

  const cancelTitleEdit = () => {
    setEditingTitle(false)
  }

  // Editor state only. QuestionEditor fires this on every keystroke, so writes
  // are deferred to saveQuestions() rather than hitting the database per char.
  const updateQuestions = (updatedQuestions, updatedOptions) => {
    setQuestions(updatedQuestions)
    setOptionsByQuestion(updatedOptions)
    setSaveMessage(null)
  }

  const updateQuestionKey = (questionId, optionId) => {
    setQuestionKeys((prev) => ({ ...prev, [questionId]: optionId }))
    setSaveMessage(null)
  }

  // Apply an assistant draft to the editor. This writes nothing to the
  // database - it produces the same temp-id shapes QuestionEditor creates by
  // hand, so the existing saveQuestions() persists them unchanged once the
  // organizer has reviewed the draft and pressed Save.
  const applyProposal = async (kind, input) => {
    if (kind === 'words') {
      // The Word list lives behind RPCs (hidden from client tables), so unlike
      // questions it is saved here, through the same RPC the Words panel uses.
      const { data: existing, error: readError } = await supabase.rpc('get_pictionary_words', { p_session_id: sessionId })
      const merged = mergeWords(existing, input?.words ?? [], input?.mode)
      const { data, error: saveError } = readError
        ? { error: readError }
        : await supabase.rpc('set_pictionary_words', { p_session_id: sessionId, p_words: merged })
      if (saveError) {
        setSaveMessage(null)
        setSaveError(saveError.message)
        return false
      }
      setSaveError(null)
      setWordsKey((k) => k + 1) // remount the panel so it reloads the saved list
      setActiveTab('questions')
      setSaveMessage(`Saved ${data} ${data === 1 ? 'word' : 'words'} to the word list.`)
      return true
    }

    if (kind === 'settings') {
      // Merged into SessionForm's own state, not written. The organizer still
      // presses Save there, exactly as if they had changed the fields by hand.
      setAppliedSettings({ nonce: Date.now(), values: input?.settings ?? {} })
      setActiveTab('settings')
      setSaveMessage('Draft settings applied below — review them, then press Save.')
      return
    }

    const stamp = Date.now()
    const newQuestions = []
    const newOptions = {}
    const newKeys = {}

    ;(input?.questions ?? []).forEach((question, index) => {
      const questionId = `temp_${stamp}_${index}`
      newQuestions.push({
        id: questionId,
        text: question.text,
        order_index: index,
        points: Number.isInteger(question.points) ? question.points : 10,
        time_limit_seconds: clampTimeLimit(question.time_limit_seconds),
        options: [],
      })
      newOptions[questionId] = (question.options ?? []).map((option, optionIndex) => ({
        id: `opt_${questionId}_${optionIndex}`,
        text: option.text,
        order_index: optionIndex,
      }))
      const correct = question.correct_option_index
      if (Number.isInteger(correct) && newOptions[questionId][correct]) {
        newKeys[questionId] = newOptions[questionId][correct].id
      }
    })

    if (input?.mode === 'replace') {
      const reindexed = newQuestions.map((question, index) => ({ ...question, order_index: index }))
      updateQuestions(reindexed, newOptions)
      setQuestionKeys(newKeys)
    } else {
      const offset = questions.length
      const appended = newQuestions.map((question, index) => ({
        ...question,
        order_index: offset + index,
      }))
      updateQuestions([...questions, ...appended], { ...optionsByQuestion, ...newOptions })
      setQuestionKeys((prev) => ({ ...prev, ...newKeys }))
    }

    setActiveTab('questions')
    setSaveMessage('Draft questions applied below — review them, then press Save.')
  }

  // Persist the editor's current state to Supabase. New rows carry temp ids
  // (temp_/opt_ prefixes) and are inserted; existing uuids are updated; rows
  // removed in the editor are deleted. Deleting a question cascades to its
  // options and any votes cast on them.
  const saveQuestions = async () => {
    if (readOnly) return
    // RLS rejects writes to sessions the user doesn't own (including the
    // ownerless demo sessions); say so plainly instead of surfacing the
    // raw "violates row-level security policy" error.
    if (!isOwner) {
      setSaveError("You can't edit this session because it doesn't belong to your account. Create your own session to add questions.")
      return
    }
    const blankIndex = questions.findIndex((q) => !(q.text || '').trim())
    if (blankIndex !== -1) {
      setSaveError(
        `Question ${blankIndex + 1} has no text. Add text or delete it before saving.`
      )
      setSaveMessage(null)
      return
    }

    if (session?.is_scored) {
      const invalidIndex = questions.findIndex((q) => {
        const opts = (optionsByQuestion[q.id] || []).filter((o) => (o.text || '').trim())
        const correctId = questionKeys[q.id]
        return opts.length < 2 || !correctId || !opts.some((o) => o.id === correctId)
      })
      if (invalidIndex !== -1) {
        setSaveError(
          `Question ${invalidIndex + 1} needs at least 2 options and a marked correct answer before saving.`
        )
        setSaveMessage(null)
        return
      }
    }

    if (isTreasureHunt) {
      for (const [i, q] of questions.entries()) {
        const choices = cleanClueChoices(q.clue_choices)
        if (!choices) continue
        if (choices.length < 2 || choices.length > 4) {
          setSaveError(`Clue ${i + 1} needs 2 to 4 choices, or none. Add a choice or turn choices off.`)
          setSaveMessage(null)
          return
        }
        if (choices.some((c) => !c.label || !c.reveal)) {
          setSaveError(`Clue ${i + 1} has a choice with an empty button label or reveal text. Fill it in or remove it.`)
          setSaveMessage(null)
          return
        }
      }
    }

    if (isComments) {
      const missingImage = questions.findIndex((q) => !q.image_url)
      if (missingImage !== -1) {
        setSaveError(`Question ${missingImage + 1} has no image. Upload one or delete it before saving.`)
        setSaveMessage(null)
        return
      }
    }

    setSaving(true)
    setSaveError(null)
    setSaveMessage(null)

    try {
      // Rows currently in the database for this session
      const { data: dbQuestions, error: dbError } = await supabase
        .from('questions')
        .select('id')
        .eq('session_id', sessionId)

      if (dbError) throw dbError

      const dbQuestionIds = new Set((dbQuestions || []).map((q) => q.id))
      const keptQuestionIds = new Set(
        questions
          .filter((q) => !String(q.id).startsWith('temp_'))
          .map((q) => q.id)
      )

      // Questions the organizer removed in the editor
      const questionsToDelete = [...dbQuestionIds].filter(
        (id) => !keptQuestionIds.has(id)
      )
      if (questionsToDelete.length > 0) {
        const { error } = await supabase
          .from('questions')
          .delete()
          .in('id', questionsToDelete)
        if (error) throw error
      }

      // Insert or update each question, recording temp id -> real uuid so the
      // options below can reference a row that actually exists.
      const questionIdMap = {}
      for (const [index, question] of questions.entries()) {
        const text = question.text.trim()
        const points = Number.isFinite(Number(question.points))
          ? Math.max(0, Math.round(Number(question.points)))
          : 10

        // image_url only applies to comments-session questions; undefined for
        // poll/quiz rows leaves the column untouched.
        const fields = {
          text,
          order_index: index,
          points,
          time_limit_seconds: clampTimeLimit(question.time_limit_seconds),
        }
        if (isComments) fields.image_url = question.image_url || null
        // Organizer-only QR caption; blank clears it back to "Clue #N".
        if (isTreasureHunt) {
          fields.clue_label = question.clue_label?.trim() || null
          // 2-4 {label, reveal} buttons, or null for a plain clue.
          fields.clue_choices = cleanClueChoices(question.clue_choices)
          // Only meaningful while the clue has choices.
          fields.clue_confirm_choice = !!fields.clue_choices && !!question.clue_confirm_choice
        }

        if (String(question.id).startsWith('temp_')) {
          const { data, error } = await supabase
            .from('questions')
            .insert({ session_id: sessionId, ...fields })
            .select('id')
            .single()
          if (error) throw error
          questionIdMap[question.id] = data.id
        } else {
          const { error } = await supabase
            .from('questions')
            .update(fields)
            .eq('id', question.id)
          if (error) throw error
          questionIdMap[question.id] = question.id
        }
      }

      // Comments and Treasure Hunt questions have no options or answer key -
      // a comments question is an image + prompt, a clue is just a message -
      // so skip both passes below entirely.
      const optionIdMap = {}
      for (const question of (isComments || isTreasureHunt) ? [] : questions) {
        const realQuestionId = questionIdMap[question.id]
        if (!realQuestionId) continue
        optionIdMap[question.id] = {}

        const editorOptions = (optionsByQuestion[question.id] || []).filter((o) =>
          (o.text || '').trim()
        )

        const { data: dbOptions, error: optionsError } = await supabase
          .from('options')
          .select('id')
          .eq('question_id', realQuestionId)
        if (optionsError) throw optionsError

        const dbOptionIds = new Set((dbOptions || []).map((o) => o.id))
        const keptOptionIds = new Set(
          editorOptions.filter((o) => dbOptionIds.has(o.id)).map((o) => o.id)
        )

        const optionsToDelete = [...dbOptionIds].filter(
          (id) => !keptOptionIds.has(id)
        )
        if (optionsToDelete.length > 0) {
          const { error } = await supabase
            .from('options')
            .delete()
            .in('id', optionsToDelete)
          if (error) throw error
        }

        for (const [index, option] of editorOptions.entries()) {
          const text = option.text.trim()

          if (dbOptionIds.has(option.id)) {
            const { error } = await supabase
              .from('options')
              .update({ text, order_index: index })
              .eq('id', option.id)
            if (error) throw error
            optionIdMap[question.id][option.id] = option.id
          } else {
            const { data: inserted, error } = await supabase
              .from('options')
              .insert({ question_id: realQuestionId, text, order_index: index })
              .select('id')
              .single()
            if (error) throw error
            optionIdMap[question.id][option.id] = inserted.id
          }
        }
      }

      // Reconcile answer keys for scored sessions (owner-only table).
      if (session?.is_scored) {
        for (const question of questions) {
          const realQuestionId = questionIdMap[question.id]
          if (!realQuestionId) continue
          const desired = questionKeys[question.id]
          const realOptionId = desired ? optionIdMap[question.id]?.[desired] : null

          if (realOptionId) {
            const { error } = await supabase
              .from('question_keys')
              .upsert(
                { question_id: realQuestionId, option_id: realOptionId },
                { onConflict: 'question_id' }
              )
            if (error) throw error
          } else {
            const { error } = await supabase
              .from('question_keys')
              .delete()
              .eq('question_id', realQuestionId)
            if (error) throw error
          }
        }
      }

      // Reload so temp ids are replaced by the real uuids just written
      await loadQuestions()
      setSaveMessage('Questions saved. Attendees can now see them.')
    } catch (error) {
      console.error('Error saving questions:', error)
      setSaveError(
        error.message ||
          'Failed to save questions. Make sure you are signed in as the session owner.'
      )
    } finally {
      setSaving(false)
    }
  }

  const viewResults = () => {
    router.push(`/dashboard/sessions/${sessionId}/results`)
  }

  // Start (or resume) a host-driven presentation; the lobby reset lives in
  // lib/presenting.js so the dashboard inspector behaves identically.
  const startPresenting = async () => {
    if (readOnly) return
    const { error } = await startPresentation(supabase, session, questions.length)
    if (error) {
      alert(error)
      return
    }
    router.push(`/present/${sessionId}`)
  }

  if (loading) {
    return (
      <div className="py-8">
        <div className="animate-pulse">
          <div className="h-8 bg-muted rounded w-48 mb-8"></div>
          <div className="h-64 bg-muted rounded-lg"></div>
        </div>
      </div>
    )
  }

  if (!session) {
    return (
      <div className="py-8 text-center">
        <h2 className="font-display text-2xl font-bold text-foreground">Session not found</h2>
        <p className="mt-2 text-muted-foreground">The session you're looking for doesn't exist.</p>
        <button
          onClick={() => router.push('/dashboard')}
          className="mt-6 inline-flex items-center justify-center rounded-lg bg-gradient-to-r from-primary to-accent px-6 py-3 text-base font-semibold text-white shadow-sm hover:opacity-90 transition-opacity"
        >
          Back to Dashboard
        </button>
      </div>
    )
  }

  return (
    <div className="py-8">
      {!isOwner && (
        <div className="mb-6 rounded-lg border border-amber-500/30 bg-amber-500/10 px-4 py-3 text-sm text-amber-300">
          This session doesn&apos;t belong to your account, so it&apos;s read-only. Changes to questions, settings or design won&apos;t save.
        </div>
      )}
      {/* Header */}
      <div className="mb-8">
        <div className="flex flex-col gap-4 lg:flex-row lg:items-center lg:justify-between">
          <div className="min-w-0">
            {editingTitle ? (
              <input
                type="text"
                value={titleDraft}
                autoFocus
                onChange={(e) => setTitleDraft(e.target.value)}
                onBlur={commitTitleEdit}
                onKeyDown={(e) => {
                  if (e.key === 'Enter') { e.preventDefault(); e.target.blur() }
                  if (e.key === 'Escape') { e.preventDefault(); cancelTitleEdit() }
                }}
                className="font-display text-3xl font-bold text-foreground bg-transparent border-b-2 border-ring focus:outline-none w-full max-w-xl"
              />
            ) : (
              <div className="group flex items-center gap-2">
                <h1 className="font-display text-3xl font-bold text-foreground">{session.title}</h1>
                <HelpLink slug="session-settings" label="About session settings" />
                {canEdit && (
                  <button
                    onClick={startEditingTitle}
                    className="inline-flex items-center p-1.5 text-muted-foreground hover:text-accent hover:bg-muted rounded-lg opacity-0 group-hover:opacity-100 focus:opacity-100 transition-opacity"
                    title="Edit title"
                  >
                    <svg className="h-4 w-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                      <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M11 5H6a2 2 0 00-2 2v11a2 2 0 002 2h11a2 2 0 002-2v-5m-1.414-9.414a2 2 0 112.828 2.828L11.828 15H9v-2.828l8.586-8.586z" />
                    </svg>
                  </button>
                )}
              </div>
            )}
            <div className="mt-2 flex items-center text-muted-foreground">
              <span className="flex items-center">
                <svg className="h-4 w-4 mr-1.5" fill="currentColor" viewBox="0 0 20 20">
                  <path fillRule="evenodd" d="M10 18a8 8 0 100-16 8 8 0 000 16zm1-12a1 1 0 10-2 0v4a1 1 0 00.293.707l2.828 2.829a1 1 0 101.415-1.415L11 9.586V6z" clipRule="evenodd" />
                </svg>
                Created {formatDateTime(session.created_at)}
              </span>
            </div>
            <div className="mt-2 flex flex-wrap items-center gap-2">
              <span className={`inline-flex items-center rounded-full px-3 py-1 text-xs font-medium ${
                session.is_active
                  ? 'bg-emerald-500/15 text-emerald-300'
                  : 'bg-muted text-foreground'
              }`}>
                {session.is_active ? 'Active' : 'Inactive'}
              </span>
              <span className="inline-flex items-center rounded-full bg-primary/15 px-3 py-1 text-xs font-medium text-accent capitalize">
                {typeCopy.typeLabel}
              </span>
              {session.session_type === 'quiz' && !session.is_scored && (
                <span className="inline-flex items-center rounded-full bg-muted px-3 py-1 text-xs font-medium text-muted-foreground">
                  Legacy · unscored
                </span>
              )}
              {!isComments && !isTreasureHunt && !isWheel && !isPictionary && !isGroups && (
                <span className="inline-flex items-center rounded-full bg-primary/15 px-3 py-1 text-xs font-medium text-accent">
                  {RESULTS_MODE_LABELS[session.results_mode] || session.results_mode}
                </span>
              )}
            </div>
          </div>
          <div className="flex flex-wrap gap-3">
            {!isTreasureHunt && !readOnly && (
              <button
                onClick={startPresenting}
                className="inline-flex items-center justify-center rounded-lg bg-gradient-to-r from-primary to-accent px-6 py-3 text-base font-semibold text-white shadow-sm hover:opacity-90 transition-opacity"
              >
                <svg className="mr-2 h-5 w-5" fill="currentColor" viewBox="0 0 20 20">
                  <path fillRule="evenodd" d="M10 18a8 8 0 100-16 8 8 0 000 16zM9.555 7.168A1 1 0 008 8v4a1 1 0 001.555.832l3-2a1 1 0 000-1.664l-3-2z" clipRule="evenodd" />
                </svg>
                {presentLabel(session, questions.length)}
              </button>
            )}
            {canEdit && !isWheel && !isGroups && (
              <button
                onClick={() => setAssistantOpen(true)}
                className="inline-flex items-center justify-center rounded-lg border border-border bg-card px-6 py-3 text-base font-semibold text-foreground shadow-sm hover:bg-muted transition-colors"
              >
                <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                  <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M5 3v4M3 5h4M6 17v4m-2-2h4m5-16l2.286 6.857L21 12l-5.714 2.143L13 21l-2.286-6.857L5 12l5.714-2.143L13 3z" />
                </svg>
                AI Assistant
              </button>
            )}
            {!readOnly && (
            <button
              onClick={() => router.push(`/dashboard/sessions/${sessionId}/design`)}
              className="inline-flex items-center justify-center rounded-lg border border-border bg-card px-6 py-3 text-base font-semibold text-foreground shadow-sm hover:bg-muted transition-colors"
            >
              <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M7 21a4 4 0 01-4-4V5a2 2 0 012-2h4a2 2 0 012 2v12a4 4 0 01-4 4zm0 0h12a2 2 0 002-2v-4a2 2 0 00-2-2h-2.343M11 7.343l1.657-1.657a2 2 0 012.828 0l2.829 2.829a2 2 0 010 2.828l-8.486 8.485M7 17h.01" />
              </svg>
              Design
            </button>
            )}
            {!isTreasureHunt && !isGroups && (
              <button
                onClick={viewResults}
                className="inline-flex items-center justify-center rounded-lg border border-border bg-card px-6 py-3 text-base font-semibold text-foreground shadow-sm hover:bg-muted transition-colors"
              >
                <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                  <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M9 19v-6a2 2 0 00-2-2H5a2 2 0 00-2 2v6a2 2 0 002 2h2a2 2 0 002-2zm0 0V9a2 2 0 012-2h2a2 2 0 012 2v10m-6 0a2 2 0 002 2h2a2 2 0 002-2m0 0V5a2 2 0 012-2h2a2 2 0 012 2v14a2 2 0 01-2 2h-2a2 2 0 01-2-2z" />
                </svg>
                View Results
              </button>
            )}
            {!isTreasureHunt && !isPictionary && !readOnly && (
              <ClearResponsesButton
                sessionId={sessionId}
                rewindsQuiz={Boolean(session.is_scored)}
                onCleared={() => {
                  setHasVotes(false)
                  setHasSpins(false)
                  loadSession()
                }}
              />
            )}
          </div>
        </div>
      </div>

      {/* Tabs */}
      <div className="mb-8 border-b border-border">
        <nav className="-mb-px flex space-x-8">
          <button
            onClick={() => setActiveTab('questions')}
            className={`whitespace-nowrap py-4 px-1 border-b-2 text-sm font-medium ${
              activeTab === 'questions'
                ? 'border-ring text-accent'
                : 'border-transparent text-muted-foreground hover:border-border hover:text-foreground'
            }`}
          >
            <svg className="mr-2 h-5 w-5 inline" fill="none" stroke="currentColor" viewBox="0 0 24 24">
              <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M8.228 9c.549-1.165 2.03-2 3.772-2 2.21 0 4 1.343 4 3 0 1.4-1.278 2.575-3.006 2.907-.542.104-.994.54-.994 1.093m0 3h.01M21 12a9 9 0 11-18 0 9 9 0 0118 0z" />
            </svg>
            {isWheel ? 'Entries' : isPictionary ? 'Words' : isGroups ? 'Groups' : 'Questions'}
          </button>
          <button
            onClick={() => setActiveTab('qr')}
            className={`whitespace-nowrap py-4 px-1 border-b-2 text-sm font-medium ${
              activeTab === 'qr'
                ? 'border-ring text-accent'
                : 'border-transparent text-muted-foreground hover:border-border hover:text-foreground'
            }`}
          >
            <svg className="mr-2 h-5 w-5 inline" fill="none" stroke="currentColor" viewBox="0 0 24 24">
              <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M12 4v1m6 11h2m-6 0h-2v4m0-11v3m0 0h.01M12 12h4.01M16 20h4M4 12h4m12 0h.01M5 8h2a1 1 0 001-1V5a1 1 0 00-1-1H5a1 1 0 00-1 1v2a1 1 0 001 1zm12 0h2a1 1 0 001-1V5a1 1 0 00-1-1h-2a1 1 0 00-1 1v2a1 1 0 001 1zM5 20h2a1 1 0 001-1v-2a1 1 0 00-1-1H5a1 1 0 00-1 1v2a1 1 0 001 1z" />
            </svg>
            {isTreasureHunt ? 'Clue QR Codes' : 'QR Code'}
          </button>
          <button
            onClick={() => setActiveTab('settings')}
            className={`whitespace-nowrap py-4 px-1 border-b-2 text-sm font-medium ${
              activeTab === 'settings'
                ? 'border-ring text-accent'
                : 'border-transparent text-muted-foreground hover:border-border hover:text-foreground'
            }`}
          >
            <svg className="mr-2 h-5 w-5 inline" fill="none" stroke="currentColor" viewBox="0 0 24 24">
              <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M10.325 4.317c.426-1.756 2.924-1.756 3.35 0a1.724 1.724 0 002.573 1.066c1.543-.94 3.31.826 2.37 2.37a1.724 1.724 0 001.065 2.572c1.756.426 1.756 2.924 0 3.35a1.724 1.724 0 00-1.066 2.573c.94 1.543-.826 3.31-2.37 2.37a1.724 1.724 0 00-2.572 1.065c-.426 1.756-2.924 1.756-3.35 0a1.724 1.724 0 00-2.573-1.066c-1.543.94-3.31-.826-2.37-2.37a1.724 1.724 0 00-1.065-2.572c-1.756-.426-1.756-2.924 0-3.35a1.724 1.724 0 001.066-2.573c-.94-1.543.826-3.31 2.37-2.37.996.608 2.296.07 2.572-1.065z" />
              <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M15 12a3 3 0 11-6 0 3 3 0 016 0z" />
            </svg>
            Settings
          </button>
        </nav>
      </div>

      {/* Tab Content */}
      {activeTab === 'questions' && isWheel && (
        <WheelEntriesPanel sessionId={sessionId} pollMs={5000} disabled={!canEdit} />
      )}

      {activeTab === 'questions' && isGroups && <GroupsPanel sessionId={sessionId} />}

      {activeTab === 'questions' && isPictionary && (saveError || saveMessage) && (
        <p role="status" className={`mb-4 text-sm font-medium ${saveError ? 'text-destructive' : 'text-emerald-300'}`}>
          {saveError || saveMessage}
        </p>
      )}

      {activeTab === 'questions' && isPictionary && (
        <PictionaryWordsPanel key={wordsKey} sessionId={sessionId} locked={hasRounds} disabled={!canEdit} />
      )}

      {activeTab === 'questions' && !isWheel && !isPictionary && !isGroups && (
        <div className="space-y-8">
          <fieldset disabled={readOnly} className={readOnly ? 'min-w-0 opacity-70' : 'min-w-0'}>
          <QuestionEditor
            questions={questions}
            optionsByQuestion={optionsByQuestion}
            onQuestionsChange={updateQuestions}
            questionKeys={questionKeys}
            onQuestionKeysChange={updateQuestionKey}
            isScored={Boolean(session?.is_scored)}
            hidePoints={session?.quiz_format === 'round_by_round'}
            sessionType={session?.session_type}
            onImageUpload={uploadQuestionImage}
            locked={hasVotes && Boolean(session?.is_scored)}
            loading={loading}
          />
          </fieldset>

          {/* Save bar */}
          {!readOnly && (
          <div className="rounded-2xl border border-border bg-card p-6 shadow-sm">
            <div className="flex items-center justify-between gap-6">
              <div className="min-w-0">
                <h3 className="text-lg font-semibold text-foreground">
                  Publish to attendees
                </h3>
                <p className="mt-1 text-sm text-muted-foreground">
                  {isTreasureHunt ? (
                    'Edits above are held in the browser until you save. Only saved clues get a working QR code.'
                  ) : (
                    <>
                      Edits above are held in the browser until you save. Participants at{' '}
                      <code className="text-foreground">/vote/{session.slug}</code> only see
                      saved questions.
                    </>
                  )}
                </p>
              </div>
              <button
                onClick={saveQuestions}
                disabled={saving || !questionsDirty}
                className="inline-flex shrink-0 items-center justify-center rounded-lg bg-gradient-to-r from-primary to-accent px-6 py-3 text-base font-semibold text-white shadow-sm hover:opacity-90 transition-opacity disabled:opacity-50 disabled:cursor-not-allowed"
              >
                {saving ? 'Saving…' : 'Save Questions'}
              </button>
            </div>

            {saveError && (
              <div className="mt-4 rounded-lg border border-destructive/30 bg-destructive/10 p-4">
                <p className="text-sm font-medium text-destructive">{saveError}</p>
              </div>
            )}

            {saveMessage && (
              <div className="mt-4 rounded-lg border border-emerald-500/30 bg-emerald-500/10 p-4">
                <p role="status" className="text-sm font-medium text-emerald-300">{saveMessage}</p>
              </div>
            )}

            {!questionsDirty && !saving && !saveMessage && !saveError && savedSnapshot !== null && (
              <p className="mt-4 text-right text-sm text-muted-foreground">No unsaved changes</p>
            )}
          </div>
          )}
        </div>
      )}

      {activeTab === 'qr' && (
        isTreasureHunt ? (
          <div className="rounded-2xl border border-border bg-card p-8 shadow-sm text-center">
            <h3 className="text-xl font-semibold text-foreground mb-2">Clue QR codes</h3>
            <p className="text-muted-foreground mb-6 max-w-xl mx-auto">
              Each clue gets its own QR code, generated from the clues saved above. Open the printable
              sheet to download or print them for hiding around the venue.
            </p>
            <button
              onClick={() => router.push(`/dashboard/sessions/${sessionId}/clues`)}
              className="inline-flex items-center justify-center rounded-lg bg-gradient-to-r from-primary to-accent px-6 py-3 text-base font-semibold text-white shadow-sm hover:opacity-90 transition-opacity"
            >
              Open Printable Sheet
            </button>
          </div>
        ) : (
          <QRCodeDisplay slug={session.slug} />
        )
      )}

      {activeTab === 'settings' && (
        <div className="space-y-8">
          {saveMessage && (
            <div className="rounded-lg border border-emerald-500/30 bg-emerald-500/10 p-4">
              <p className="text-sm font-medium text-emerald-300">{saveMessage}</p>
            </div>
          )}

          <fieldset disabled={readOnly} className={readOnly ? 'min-w-0 opacity-70' : 'min-w-0'}>
            <SessionForm
              initialData={session}
              onSubmit={updateSession}
              loading={loading}
              lockParticipation={hasVotes || hasSpins || hasRounds}
              appliedSettings={appliedSettings}
            />
          </fieldset>

          {/* Session URL - a Treasure Hunt has no single shared URL: each clue
              is only reachable through its own QR code, from the tab above. */}
          {!isTreasureHunt && (
            <div className="rounded-2xl border border-border bg-card p-8 shadow-sm">
              <h3 className="text-xl font-semibold text-foreground mb-4">{typeCopy.urlLabel}</h3>
              <p className="text-muted-foreground mb-4">
                Share this URL with attendees. They can open it directly without scanning the QR code.
              </p>
              <div className="bg-muted rounded-lg p-4">
                <code className="text-foreground break-all">
                  {getAppUrl()}/vote/{session.slug}
                </code>
              </div>
              <div className="mt-4 flex space-x-4">
                <button
                  onClick={() => navigator.clipboard.writeText(`${getAppUrl()}/vote/${session.slug}`)}
                  className="inline-flex items-center justify-center rounded-lg border border-border bg-card px-6 py-3 text-base font-semibold text-foreground shadow-sm hover:bg-muted transition-colors"
                >
                  <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                    <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M8 16H6a2 2 0 01-2-2V6a2 2 0 012-2h8a2 2 0 012 2v2m-6 12h8a2 2 0 002-2v-8a2 2 0 00-2-2h-8a2 2 0 00-2 2v8a2 2 0 002 2z" />
                  </svg>
                  Copy URL
                </button>
                <button
                  onClick={() => window.open(`/vote/${session.slug}`, '_blank')}
                  className="inline-flex items-center justify-center rounded-lg bg-gradient-to-r from-primary to-accent px-6 py-3 text-base font-semibold text-white shadow-sm hover:opacity-90 transition-opacity"
                >
                  <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                    <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M10 6H6a2 2 0 00-2 2v10a2 2 0 002 2h10a2 2 0 002-2v-4M14 4h6m0 0v6m0-6L10 14" />
                  </svg>
                  Open Voting Page
                </button>
              </div>
            </div>
          )}
        </div>
      )}

      {canEdit && !isWheel && !isGroups && (
        <AssistantPanel
          open={assistantOpen}
          onClose={() => setAssistantOpen(false)}
          sessionId={sessionId}
          seedPrompt={seedPrompt}
          onApplyProposal={applyProposal}
          hasVotes={hasVotes}
          isScored={Boolean(session?.is_scored)}
          wordsLocked={hasRounds}
        />
      )}
    </div>
  )
}