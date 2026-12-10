'use client'

import HelpLink from '@/components/HelpLink'
import { useState, useEffect } from 'react'
import { useParams, useRouter } from 'next/navigation'
import { createClient } from '@/lib/supabase/client'
import ResultsChart from '@/components/ResultsChart'
import { formatDateTime } from '@/lib/utils'
import { tiedScores, tieNote } from '@/lib/tiebreak'
import SessionTheme from '@/components/SessionTheme'
import SessionLogo from '@/components/SessionLogo'
import PictionaryResults from '@/components/PictionaryResults'
import ClearResponsesButton from '@/components/ClearResponsesButton'
import { useAccess } from '@/app/components/AccessProvider'

const RESULTS_MODE_LABELS = { live: 'Live results', after_all: 'After all questions' }

export default function SessionResultsPage() {
  const params = useParams()
  const router = useRouter()
  const [session, setSession] = useState(null)
  const [questions, setQuestions] = useState([])
  const [optionsByQuestion, setOptionsByQuestion] = useState({})
  const [loading, setLoading] = useState(true)
  const [activeTab, setActiveTab] = useState('overview') // 'overview', 'questions', 'export'
  const [realtimeEnabled, setRealtimeEnabled] = useState(true)
  // {optionId: count}, computed from a direct votes read (see loadVotes).
  const [voteCounts, setVoteCounts] = useState({})
  // Distinct voter_token count across the whole session - a real stat,
  // unlike completion-rate/average-time which the schema has no basis for.
  const [uniqueVoters, setUniqueVoters] = useState(0)
  const [lastUpdated, setLastUpdated] = useState(null)
  const [actionError, setActionError] = useState(null)
  // Identified sessions: the roster and each participant's answers.
  const [participants, setParticipants] = useState([])
  const [participantAnswers, setParticipantAnswers] = useState({})
  // Comments sessions: [{id, body, created_at, question_id, author}], loaded
  // via a direct read (the owner has RLS SELECT on comments and participants).
  const [sessionComments, setSessionComments] = useState([])
  // Wheel sessions: every Spin, newest first (owner has RLS SELECT on wheel_spins).
  const [wheelSpins, setWheelSpins] = useState([])
  const supabase = createClient()
  // Lapsed access: results stay viewable, every control that writes is hidden.
  const { access } = useAccess()
  const readOnly = access.readOnly

  const isIdentified = session?.participation_mode === 'identified'
  const isScored = Boolean(session?.is_scored && isIdentified)
  // Round-by-round quizzes have no cumulative result, so no Scores tab, Score
  // or Time columns - only per-question answers.
  const showScores = isScored && session?.session_type !== 'pictionary' && session?.quiz_format !== 'round_by_round'
  const isComments = session?.session_type === 'comments'
  // A wheel has no questions or votes: no Overview / All Questions views.
  const isWheel = session?.session_type === 'wheel'
  // Pictionary has no Questions: a Rounds + Leaderboard tab replaces Overview,
  // All Questions and Scores.
  const isPictionary = session?.session_type === 'pictionary'

  const sessionId = params.sessionId

  useEffect(() => {
    if (sessionId) {
      loadSession()
      loadQuestionsAndOptions()
    }
  }, [sessionId])

  // Poll for new votes while "Live Updates" is on. This mirrors the pattern
  // the voter-facing page already uses (reload counts after a write) rather
  // than a Postgres changefeed subscription - simpler, and matches how the
  // votes table's realtime publication isn't otherwise consumed anywhere.
  useEffect(() => {
    if (!realtimeEnabled || questions.length === 0) return
    const interval = setInterval(() => {
      loadVotes(questions)
      if (isComments) loadComments(questions.map((q) => q.id))
    }, 5000)
    return () => clearInterval(interval)
  }, [realtimeEnabled, questions, isComments])

  const loadSession = async () => {
    try {
      const { data, error } = await supabase
        .from('sessions')
        .select('*')
        .eq('id', sessionId)
        .single()

      if (error) throw error
      // A Team Split has no results view; its roster is on the session page.
      if (data.session_type === 'groups') return router.replace(`/dashboard/sessions/${sessionId}`)
      setSession(data)

      if (data.participation_mode === 'identified') {
        await loadParticipants()
      }
      if (data.session_type === 'comments') {
        setActiveTab('comments')
      }
      if (data.session_type === 'pictionary') setActiveTab('rounds')
      if (data.session_type === 'wheel') {
        setActiveTab('spins')
        await loadSpins()
      }
    } catch (error) {
      console.error('Error loading session:', error)
    }
  }

  // Filtered by this session's own question ids - RLS alone would return
  // every session the owner has, not just this one.
  const loadComments = async (questionIds) => {
    if (!questionIds || questionIds.length === 0) {
      setSessionComments([])
      return
    }
    try {
      const { data, error } = await supabase
        .from('comments')
        .select('id, body, created_at, question_id, participant_id, participants(name, external_id)')
        .in('question_id', questionIds)
        .order('created_at', { ascending: false })
      if (error) throw error
      setSessionComments(
        (data || []).map((c) => ({
          ...c,
          author: c.participants?.name || c.participants?.external_id || 'Anonymous',
        }))
      )
    } catch (error) {
      console.error('Error loading comments:', error)
    }
  }

  // Close entries: Quiz/Comments refuse new joins, Poll refuses new votes.
  // RLS turns a non-owner's UPDATE into zero rows, so check what came back.
  const toggleEntries = async () => {
    if (readOnly) return
    setActionError(null)
    const next = !session.entries_closed
    const { data, error } = await supabase
      .from('sessions')
      .update({ entries_closed: next })
      .eq('id', sessionId)
      .select('id')
    if (error || !data?.length) {
      setActionError(error?.message || 'Could not update the session.')
      return
    }
    setSession((prev) => ({ ...prev, entries_closed: next }))
  }

  const removeParticipant = async (p) => {
    if (readOnly) return
    const label = p.name || p.external_id || 'this participant'
    if (!confirm(`Remove ${label}? Their ${isComments ? 'comments' : 'answers'} are deleted too.`)) return
    setActionError(null)
    const { error } = await supabase.rpc('remove_participant', { p_participant_id: p.id })
    if (error) {
      setActionError(error.message || 'Could not remove this participant.')
      return
    }
    setParticipants((prev) => prev.filter((x) => x.id !== p.id))
    if (isComments) setSessionComments((prev) => prev.filter((c) => c.participant_id !== p.id))
    loadVotes(questions)
  }

  const deleteComment = async (commentId) => {
    if (readOnly) return
    if (!confirm('Delete this comment?')) return
    setActionError(null)
    const { error } = await supabase.rpc('delete_comment', { p_comment_id: commentId })
    if (error) {
      setActionError(error.message || 'Could not delete this comment.')
      return
    }
    setSessionComments((prev) => prev.filter((c) => c.id !== commentId))
  }

  // After a Clear the roster, answers, comments and spins are all gone; reload
  // them (and the session, whose quiz state was rewound).
  const reloadAfterClear = async () => {
    setActionError(null)
    setParticipants([])
    setParticipantAnswers({})
    setSessionComments([])
    setWheelSpins([])
    setVoteCounts({})
    setUniqueVoters(0)
    await loadSession()
    await loadQuestionsAndOptions()
  }

  const loadSpins = async () => {
    try {
      const { data, error } = await supabase
        .from('wheel_spins')
        .select('id, label, removed, created_at')
        .eq('session_id', sessionId)
        .order('created_at', { ascending: false })
      if (error) throw error
      setWheelSpins(data || [])
    } catch (error) {
      console.error('Error loading spins:', error)
    }
  }

  const loadParticipants = async () => {
    try {
      const { data, error } = await supabase
        .from('participants')
        .select('id, name, external_id, created_at, score, answered_count, started_at, finished_at, total_response_ms')
        .eq('session_id', sessionId)
        .order('created_at')

      if (error) throw error
      setParticipants(data || [])
    } catch (error) {
      console.error('Error loading participants:', error)
    }
  }

  const loadQuestionsAndOptions = async () => {
    try {
      const { data: questionsData, error: questionsError } = await supabase
        .from('questions')
        .select('*')
        .eq('session_id', sessionId)
        .order('order_index')

      if (questionsError) throw questionsError
      const loadedQuestions = questionsData || []

      const optionsMap = {}
      for (const question of loadedQuestions) {
        const { data: optionsData, error: optionsError } = await supabase
          .from('options')
          .select('*')
          .eq('question_id', question.id)
          .order('order_index')

        if (optionsError) throw optionsError
        optionsMap[question.id] = optionsData || []
      }

      setQuestions(loadedQuestions)
      setOptionsByQuestion(optionsMap)
      await loadVotes(loadedQuestions)
      await loadComments(loadedQuestions.map((q) => q.id))
    } catch (error) {
      console.error('Error loading questions:', error)
      setQuestions([])
      setOptionsByQuestion({})
    } finally {
      setLoading(false)
    }
  }

  // Direct votes read rather than the get_vote_counts RPC: the RPC exists so
  // anonymous attendees can see aggregates without table access; the session
  // owner already has row-level SELECT on votes (database-setup.sql's "Users
  // can view votes in their sessions" policy), which also exposes voter_token
  // - needed for a real unique-voter count that the RPC doesn't return.
  const loadVotes = async (questionList) => {
    try {
      const questionIds = questionList.map((q) => q.id)
      if (questionIds.length === 0) {
        setVoteCounts({})
        setUniqueVoters(0)
        setParticipantAnswers({})
        setLastUpdated(new Date().toISOString())
        return
      }

      const { data, error } = await supabase
        .from('votes')
        .select('option_id, voter_token, question_id, participant_id')
        .in('question_id', questionIds)

      if (error) throw error

      const counts = {}
      const voters = new Set()
      const answers = {}
      for (const v of data || []) {
        counts[v.option_id] = (counts[v.option_id] || 0) + 1
        voters.add(v.voter_token)
        if (v.participant_id) {
          if (!answers[v.participant_id]) answers[v.participant_id] = {}
          answers[v.participant_id][v.question_id] = v.option_id
        }
      }
      setVoteCounts(counts)
      setUniqueVoters(voters.size)
      setParticipantAnswers(answers)
      setLastUpdated(new Date().toISOString())
    } catch (error) {
      console.error('Error loading votes:', error)
    }
  }

  const getQuestionVoteCount = (questionId) =>
    (optionsByQuestion[questionId] || []).reduce(
      (sum, o) => sum + (voteCounts[o.id] || 0),
      0
    )

  // totalVotes and uniqueVoters are real (loadVotes). completionRate and
  // averageTimePerVote have no basis in the schema - nothing here tracks
  // per-voter progress through a session or timing - so they're left out
  // rather than shown as invented numbers.
  const getVoteStats = () => {
    const totalVotes = Object.values(voteCounts).reduce((a, b) => a + b, 0)
    return {
      totalVotes,
      uniqueVoters: isIdentified ? participants.length : uniqueVoters,
      questionsAnswered: questions.length
    }
  }

  const optionLabel = (questionId, optionId) => {
    const opts = optionsByQuestion[questionId] || []
    const idx = opts.findIndex((o) => o.id === optionId)
    if (idx === -1) return null
    return `${String.fromCharCode(65 + idx)}. ${opts[idx].text}`
  }

  const elapsedSeconds = (p) =>
    p.finished_at && p.started_at
      ? Math.max(0, Math.round((new Date(p.finished_at).getTime() - new Date(p.started_at).getTime()) / 1000))
      : null

  const formatDuration = (seconds) => {
    if (seconds == null) return '—'
    const minutes = Math.floor(seconds / 60)
    const secs = seconds % 60
    return `${minutes}:${String(secs).padStart(2, '0')}`
  }

  const rankedParticipants = [...participants].sort((a, b) => {
    if ((b.score || 0) !== (a.score || 0)) return (b.score || 0) - (a.score || 0)
    // A scored quiz breaks ties by cumulative Response time; a Legacy quiz
    // keeps ordering them by when each finished.
    if (session?.is_scored && (a.total_response_ms || 0) !== (b.total_response_ms || 0)) {
      return (a.total_response_ms || 0) - (b.total_response_ms || 0)
    }
    const at = a.finished_at ? new Date(a.finished_at).getTime() : Infinity
    const bt = b.finished_at ? new Date(b.finished_at).getTime() : Infinity
    return at - bt
  })

  // Scored quiz: ranks follow the Tiebreak (Score, then cumulative Response
  // time) and exactly equal entries share a rank; a Legacy quiz keeps its
  // plain position.
  const tiedParticipantScores = session?.is_scored ? tiedScores(rankedParticipants, (p) => p.score || 0) : new Set()
  const rankOf = (p, index) =>
    session?.is_scored
      ? 1 + rankedParticipants.filter(
          (o) =>
            (o.score || 0) > (p.score || 0) ||
            ((o.score || 0) === (p.score || 0) && (o.total_response_ms || 0) < (p.total_response_ms || 0))
        ).length
      : index + 1

  const exportResults = () => {
    const data = {
      session,
      questions: questions.map((q) => ({
        ...q,
        options: (optionsByQuestion[q.id] || []).map((o) => ({
          ...o,
          votes: voteCounts[o.id] || 0
        }))
      })),
      stats: getVoteStats(),
      participants: isIdentified
        ? participants.map((p) => ({
            name: p.name,
            external_id: p.external_id,
            joinedAt: p.created_at,
            score: p.score ?? 0,
            answered: p.answered_count ?? 0,
            finishedAt: p.finished_at,
            elapsedSeconds: elapsedSeconds(p),
            totalResponseMs: p.total_response_ms ?? 0,
            answers: questions.reduce((acc, q) => {
              const optId = participantAnswers[p.id]?.[q.id]
              if (optId) acc[q.text] = optionLabel(q.id, optId) || optId
              return acc
            }, {})
          }))
        : undefined,
      comments: isComments
        ? sessionComments.map((c) => ({
            question: questions.find((q) => q.id === c.question_id)?.text,
            author: c.author,
            body: c.body,
            createdAt: c.created_at,
          }))
        : undefined,
      exportedAt: new Date().toISOString()
    }

    const dataStr = JSON.stringify(data, null, 2)
    const dataUri = 'data:application/json;charset=utf-8,'+ encodeURIComponent(dataStr)

    const exportFileDefaultName = `poll-results-${session?.slug || 'session'}-${new Date().toISOString().slice(0, 10)}.json`

    const linkElement = document.createElement('a')
    linkElement.setAttribute('href', dataUri)
    linkElement.setAttribute('download', exportFileDefaultName)
    linkElement.click()
  }

  const exportResultsCSV = () => {
    const rows = [['Question', 'Option', 'Votes', 'Percentage']]
    for (const q of questions) {
      const qOptions = optionsByQuestion[q.id] || []
      const qTotal = getQuestionVoteCount(q.id)
      for (const o of qOptions) {
        const count = voteCounts[o.id] || 0
        const pct = qTotal === 0 ? 0 : Math.round((count / qTotal) * 100)
        // Quote every field and escape embedded quotes (RFC 4180) - question
        // and option text are free-form user input and may contain commas.
        const escape = (v) => `"${String(v).replace(/"/g, '""')}"`
        rows.push([escape(q.text), escape(o.text), count, `${pct}%`])
      }
    }
    const csv = rows.map((r) => r.join(',')).join('\n')
    const dataUri = 'data:text/csv;charset=utf-8,' + encodeURIComponent(csv)
    const exportFileDefaultName = `poll-results-${session?.slug || 'session'}-${new Date().toISOString().slice(0, 10)}.csv`

    const linkElement = document.createElement('a')
    linkElement.setAttribute('href', dataUri)
    linkElement.setAttribute('download', exportFileDefaultName)
    linkElement.click()
  }

  // Identity-aware matrix export: one row per participant, one column per
  // question. Only meaningful for identified sessions.
  const exportParticipantsCSV = () => {
    const escape = (v) => `"${String(v).replace(/"/g, '""')}"`
    const header = [
      'Participant',
      'ID',
      ...(showScores ? ['Score', 'Time'] : []),
      ...questions.map((q, i) => `Q${i + 1}: ${q.text}`)
    ]
    const rows = [header.map(escape)]
    for (const p of participants) {
      const row = [
        p.name || '',
        p.external_id || '',
        ...(showScores ? [String(p.score || 0), formatDuration(elapsedSeconds(p))] : [])
      ]
      for (const q of questions) {
        const optId = participantAnswers[p.id]?.[q.id]
        row.push(optId ? (optionLabel(q.id, optId) || optId) : '')
      }
      rows.push(row.map(escape))
    }
    const csv = rows.map((r) => r.join(',')).join('\n')
    const dataUri = 'data:text/csv;charset=utf-8,' + encodeURIComponent(csv)
    const exportFileDefaultName = `participant-responses-${session?.slug || 'session'}-${new Date().toISOString().slice(0, 10)}.csv`

    const linkElement = document.createElement('a')
    linkElement.setAttribute('href', dataUri)
    linkElement.setAttribute('download', exportFileDefaultName)
    linkElement.click()
  }

  // "Most Active" means highest vote count, not "whatever is first" - pick
  // by actual votes now that real counts exist.
  const getTopQuestion = () => {
    if (questions.length === 0) return null
    return questions.reduce((top, q) =>
      getQuestionVoteCount(q.id) > getQuestionVoteCount(top.id) ? q : top
    , questions[0])
  }

  const getTopOptions = () => {
    const topQuestion = getTopQuestion()
    if (!topQuestion) return []
    return optionsByQuestion[topQuestion.id] || []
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
      </div>
    )
  }

  const stats = getVoteStats()
  const topQuestion = getTopQuestion()
  const topOptions = getTopOptions()
  const respondedCount = participants.filter(
    (p) => participantAnswers[p.id] && Object.keys(participantAnswers[p.id]).length > 0
  ).length
  const hasParticipantIds = participants.some((p) => p.external_id)

  return (
    <SessionTheme theme={session.theme} className="my-8 rounded-2xl px-6 py-8">
      {/* Header */}
      <div className="mb-8">
        <div className="flex items-center justify-between">
          <div>
            <SessionLogo theme={session.theme} className="mb-4 h-12" />
            <div className="flex items-center gap-3">
              <h1 className="font-display text-3xl font-bold text-foreground">Results: {session.title}</h1>
              <HelpLink slug="results-and-export" label="About results and export" />
            </div>
            <div className="mt-2 text-muted-foreground">
              {!isComments && !isWheel && !isPictionary && <span>{RESULTS_MODE_LABELS[session.results_mode] || session.results_mode} • </span>}
              <span>{lastUpdated ? `Updated ${formatDateTime(lastUpdated)}` : 'Loading…'}</span>
            </div>
          </div>
          <div className="flex items-center space-x-4">
            {session.session_type !== 'treasure_hunt' && !readOnly && (
              <button
                onClick={toggleEntries}
                aria-pressed={Boolean(session.entries_closed)}
                className="inline-flex items-center justify-center rounded-lg border border-border bg-card px-6 py-3 text-base font-semibold text-foreground shadow-sm hover:bg-muted transition-colors"
              >
                {isIdentified
                  ? (session.entries_closed ? 'Open entries' : 'Close entries')
                  : (session.entries_closed ? 'Open voting' : 'Close voting')}
              </button>
            )}
            {session.session_type !== 'treasure_hunt' && !readOnly && (
              <ClearResponsesButton
                sessionId={sessionId}
                rewindsQuiz={Boolean(session.is_scored)}
                onCleared={reloadAfterClear}
              />
            )}
            <button
              onClick={exportResults}
              className="inline-flex items-center justify-center rounded-lg border border-border bg-card px-6 py-3 text-base font-semibold text-foreground shadow-sm hover:bg-muted transition-colors"
            >
              <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M12 10v6m0 0l-3-3m3 3l3-3m2 8H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z" />
              </svg>
              Export Results
            </button>
            <button
              onClick={() => setRealtimeEnabled(!realtimeEnabled)}
              className={`inline-flex items-center justify-center rounded-lg px-6 py-3 text-base font-semibold shadow-sm transition-colors ${
                realtimeEnabled
                  ? 'bg-gradient-to-r from-emerald-600 to-emerald-500 text-white hover:opacity-90'
                  : 'border border-border bg-card text-foreground hover:bg-muted'
              }`}
            >
              {realtimeEnabled ? (
                <>
                  <div className="mr-2 h-3 w-3 rounded-full bg-emerald-400 animate-pulse"></div>
                  Live Updates On
                </>
              ) : (
                <>
                  <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                    <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M13.875 18.825A10.05 10.05 0 0112 19c-4.478 0-8.268-2.943-9.543-7a9.97 9.97 0 011.563-3.029m5.858.908a3 3 0 114.243 4.243M9.878 9.878l4.242 4.242M9.878 9.878L6.59 6.59m7.532 7.532l3.29 3.29M3 3l3.59 3.59m0 0A9.953 9.953 0 0112 5c4.478 0 8.268 2.943 9.543 7a10.025 10.025 0 01-4.132 5.411m0 0L21 21" />
                  </svg>
                  Live Updates Off
                </>
              )}
            </button>
          </div>
        </div>
      </div>

      {actionError && (
        <div className="mb-6 rounded-lg border border-destructive/30 bg-destructive/10 px-4 py-3 text-sm text-destructive">
          {actionError}
        </div>
      )}

      {/* Tabs */}
      <div className="mb-8 border-b border-border">
        <nav className="-mb-px flex space-x-8">
          {!isComments && !isWheel && !isPictionary && (
            <button
              onClick={() => setActiveTab('overview')}
              className={`whitespace-nowrap py-4 px-1 border-b-2 text-sm font-medium ${
                activeTab === 'overview'
                  ? 'border-ring text-accent'
                  : 'border-transparent text-muted-foreground hover:border-border hover:text-foreground'
              }`}
            >
              <svg className="mr-2 h-5 w-5 inline" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M9 19v-6a2 2 0 00-2-2H5a2 2 0 00-2 2v6a2 2 0 002 2h2a2 2 0 002-2zm0 0V9a2 2 0 012-2h2a2 2 0 012 2v10m-6 0a2 2 0 002 2h2a2 2 0 002-2m0 0V5a2 2 0 012-2h2a2 2 0 012 2v14a2 2 0 01-2 2h-2a2 2 0 01-2-2z" />
              </svg>
              Overview
            </button>
          )}
          {!isComments && !isWheel && !isPictionary && (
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
              All Questions ({questions.length})
            </button>
          )}
          {isComments && (
            <button
              onClick={() => setActiveTab('comments')}
              className={`whitespace-nowrap py-4 px-1 border-b-2 text-sm font-medium ${
                activeTab === 'comments'
                  ? 'border-ring text-accent'
                  : 'border-transparent text-muted-foreground hover:border-border hover:text-foreground'
              }`}
            >
              <svg className="mr-2 h-5 w-5 inline" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M8 12h.01M12 12h.01M16 12h.01M21 12c0 4.418-4.03 8-9 8a9.863 9.863 0 01-4.255-.949L3 20l1.395-3.72C3.512 15.042 3 13.574 3 12c0-4.418 4.03-8 9-8s9 3.582 9 8z" />
              </svg>
              Comments ({sessionComments.length})
            </button>
          )}
          {isWheel && (
            <button
              onClick={() => setActiveTab('spins')}
              className={`whitespace-nowrap py-4 px-1 border-b-2 text-sm font-medium ${
                activeTab === 'spins'
                  ? 'border-ring text-accent'
                  : 'border-transparent text-muted-foreground hover:border-border hover:text-foreground'
              }`}
            >
              Spins ({wheelSpins.length})
            </button>
          )}
          {isPictionary && (
            <button
              onClick={() => setActiveTab('rounds')}
              className={`whitespace-nowrap py-4 px-1 border-b-2 text-sm font-medium ${
                activeTab === 'rounds'
                  ? 'border-ring text-accent'
                  : 'border-transparent text-muted-foreground hover:border-border hover:text-foreground'
              }`}
            >
              Rounds & Leaderboard
            </button>
          )}
          {isIdentified && (
            <button
              onClick={() => setActiveTab('participants')}
              className={`whitespace-nowrap py-4 px-1 border-b-2 text-sm font-medium ${
                activeTab === 'participants'
                  ? 'border-ring text-accent'
                  : 'border-transparent text-muted-foreground hover:border-border hover:text-foreground'
              }`}
            >
              <svg className="mr-2 h-5 w-5 inline" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M17 20h5v-2a3 3 0 00-5.356-1.857M17 20H7m10 0v-2c0-.656-.126-1.283-.356-1.857M7 20H2v-2a3 3 0 015.356-1.857M7 20v-2c0-.656.126-1.283.356-1.857m0 0a5.002 5.002 0 019.288 0M15 7a3 3 0 11-6 0 3 3 0 016 0z" />
              </svg>
              Participants ({participants.length})
            </button>
          )}
          {showScores && (
            <button
              onClick={() => setActiveTab('scores')}
              className={`whitespace-nowrap py-4 px-1 border-b-2 text-sm font-medium ${
                activeTab === 'scores'
                  ? 'border-ring text-accent'
                  : 'border-transparent text-muted-foreground hover:border-border hover:text-foreground'
              }`}
            >
              <svg className="mr-2 h-5 w-5 inline" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M9 19v-6a2 2 0 00-2-2H5a2 2 0 00-2 2v6a2 2 0 002 2h2a2 2 0 002-2zm0 0V9a2 2 0 012-2h2a2 2 0 012 2v10m-6 0a2 2 0 002 2h2a2 2 0 002-2m0 0V5a2 2 0 012-2h2a2 2 0 012 2v14a2 2 0 01-2 2h-2a2 2 0 01-2-2z" />
              </svg>
              Scores ({participants.length})
            </button>
          )}
          <button
            onClick={() => setActiveTab('export')}
            className={`whitespace-nowrap py-4 px-1 border-b-2 text-sm font-medium ${
              activeTab === 'export'
                ? 'border-ring text-accent'
                : 'border-transparent text-muted-foreground hover:border-border hover:text-foreground'
            }`}
          >
            <svg className="mr-2 h-5 w-5 inline" fill="none" stroke="currentColor" viewBox="0 0 24 24">
              <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M12 10v6m0 0l-3-3m3 3l3-3m2 8H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z" />
            </svg>
            Export & Share
          </button>
        </nav>
      </div>

      {/* Tab Content */}
      {activeTab === 'overview' && !isComments && !isWheel && !isPictionary && (
        <div className="space-y-8">
          {/* Stats Cards - only stats the schema can actually support.
              Completion rate and average time were removed rather than
              faked: nothing tracks a voter's progress through a session or
              how long they took. */}
          <div className="grid grid-cols-1 sm:grid-cols-3 gap-6">
            <div className="rounded-xl border border-border bg-card p-6 shadow-sm">
              <div className="text-3xl font-bold text-foreground">{stats.totalVotes}</div>
              <div className="text-sm text-muted-foreground">{isScored ? 'Total Answers' : 'Total Votes'}</div>
              <div className="mt-2 text-xs text-muted-foreground">
                Across all questions
              </div>
            </div>

            <div className="rounded-xl border border-border bg-card p-6 shadow-sm">
              <div className="text-3xl font-bold text-foreground">{stats.uniqueVoters}</div>
              <div className="text-sm text-muted-foreground">{isIdentified ? 'Participants' : 'Unique Voters'}</div>
              <div className="mt-2 text-xs text-muted-foreground">
                {isIdentified ? 'Joined this session' : 'Distinct voter tokens'}
              </div>
            </div>

            <div className="rounded-xl border border-border bg-card p-6 shadow-sm">
              <div className="text-3xl font-bold text-foreground">{stats.questionsAnswered}</div>
              <div className="text-sm text-muted-foreground">Questions</div>
              <div className="mt-2 text-xs text-muted-foreground">
                In this session
              </div>
            </div>
          </div>

          {/* Top Question */}
          {topQuestion && (
            <div className="rounded-2xl border border-border bg-card p-8 shadow-lg">
              <div className="mb-6">
                <h2 className="font-display text-2xl font-bold text-foreground">Most Active Question</h2>
                <p className="mt-1 text-muted-foreground">
                  Question with the highest {isScored ? 'response' : 'voter'} engagement
                </p>
              </div>

              <div className="mb-8">
                <h3 className="text-xl font-semibold text-foreground">{topQuestion.text}</h3>
                <div className="mt-2 text-sm text-muted-foreground">
                  {topOptions.length} options • {stats.totalVotes} total {isScored ? 'answers' : 'votes'}
                </div>
              </div>

              <ResultsChart
                options={topOptions}
                voteCounts={voteCounts}
                live={realtimeEnabled}
              />
            </div>
          )}

          {/* QR Code Reminder */}
          <div className="rounded-2xl border border-border bg-muted p-8">
            <div className="flex items-start">
              <svg className="h-6 w-6 text-accent mr-3 mt-0.5" fill="currentColor" viewBox="0 0 20 20">
                <path fillRule="evenodd" d="M18 10a8 8 0 11-16 0 8 8 0 0116 0zm-7-4a1 1 0 11-2 0 1 1 0 012 0zM9 9a1 1 0 000 2v3a1 1 0 001 1h1a1 1 0 100-2v-3a1 1 0 00-1-1H9z" clipRule="evenodd" />
              </svg>
              <div>
                <h3 className="text-lg font-semibold text-foreground mb-2">Share these results</h3>
                <p className="text-accent">
                  Use the QR code from the session page to continue collecting {isScored ? 'answers' : 'votes'}.
                  Results update automatically as more people {isScored ? 'answer' : 'vote'}.
                </p>
                <div className="mt-4">
                  <a
                    href={`/dashboard/sessions/${sessionId}`}
                    className="inline-flex items-center text-sm font-medium text-accent hover:text-accent"
                  >
                    <svg className="mr-1.5 h-4 w-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                      <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M10 6H6a2 2 0 00-2 2v10a2 2 0 002 2h10a2 2 0 002-2v-4M14 4h6m0 0v6m0-6L10 14" />
                    </svg>
                    Back to session page for QR code
                  </a>
                </div>
              </div>
            </div>
          </div>
        </div>
      )}

      {activeTab === 'questions' && !isComments && !isWheel && !isPictionary && (
        <div className="space-y-8">
          {questions.map((question, index) => (
            <div key={question.id} className="rounded-2xl border border-border bg-card p-8 shadow-lg">
              <div className="mb-6">
                <div className="flex items-center justify-between">
                  <div>
                    <span className="inline-flex items-center justify-center h-8 w-8 rounded-full bg-gradient-to-r from-primary to-accent text-white font-medium text-sm mr-4">
                      {index + 1}
                    </span>
                    <h3 className="text-xl font-semibold text-foreground inline">{question.text}</h3>
                  </div>
                  <div className="text-sm text-muted-foreground">
                    {optionsByQuestion[question.id]?.length || 0} options
                  </div>
                </div>
                <p className="mt-2 text-muted-foreground">
                  See how participants {isScored ? 'answered' : 'voted on'} this question.
                </p>
              </div>

              <ResultsChart
                options={optionsByQuestion[question.id] || []}
                voteCounts={voteCounts}
                live={realtimeEnabled}
              />

              {/* Option Details. No "Trend" column: nothing in the schema
                  tracks vote history over time, so there is no real trend to
                  show - it was previously Math.random(), removed rather than
                  replaced with another fake number. */}
              {optionsByQuestion[question.id] && optionsByQuestion[question.id].length > 0 && (
                <div className="mt-8 pt-8 border-t border-border">
                  <h4 className="text-lg font-semibold text-foreground mb-4">Option Details</h4>
                  <div className="overflow-x-auto">
                    <table className="min-w-full divide-y divide-border">
                      <thead>
                        <tr>
                          <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">Option</th>
                          <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">{isScored ? 'Answers' : 'Votes'}</th>
                          <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">Percentage</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-border">
                        {(() => {
                          const qOptions = optionsByQuestion[question.id]
                          const qTotal = getQuestionVoteCount(question.id)
                          return qOptions.map((option, optionIndex) => {
                            const votes = voteCounts[option.id] || 0
                            const percentage = qTotal === 0 ? 0 : Math.round((votes / qTotal) * 100)

                            return (
                              <tr key={option.id}>
                                <td className="px-4 py-4 text-sm text-foreground">
                                  <div className="flex items-center">
                                    <span className="mr-2 text-muted-foreground">{String.fromCharCode(65 + optionIndex)}</span>
                                    {option.text}
                                  </div>
                                </td>
                                <td className="px-4 py-4 text-sm text-foreground">{votes}</td>
                                <td className="px-4 py-4 text-sm text-foreground">
                                  <div className="flex items-center">
                                    <span className="font-medium">{percentage}%</span>
                                    <div className="ml-2 h-2 w-24 bg-muted rounded-full overflow-hidden">
                                      <div className="h-full rounded-full bg-gradient-to-r from-primary to-accent" style={{ width: `${percentage}%` }}></div>
                                    </div>
                                  </div>
                                </td>
                              </tr>
                            )
                          })
                        })()}
                      </tbody>
                    </table>
                  </div>
                </div>
              )}
            </div>
          ))}
        </div>
      )}

      {activeTab === 'comments' && isComments && (
        <div className="space-y-8">
          {questions.map((question, index) => {
            const qComments = sessionComments.filter((c) => c.question_id === question.id)
            return (
              <div key={question.id} className="rounded-2xl border border-border bg-card p-8 shadow-lg">
                <div className="flex flex-col gap-4 sm:flex-row">
                  {question.image_url && (
                    <img
                      src={question.image_url}
                      alt=""
                      className="h-40 w-full shrink-0 rounded-lg border border-border object-cover sm:w-56"
                    />
                  )}
                  <div className="min-w-0 flex-1">
                    <h3 className="text-xl font-semibold text-foreground">
                      <span className="text-accent">{index + 1}.</span> {question.text}
                    </h3>
                    <p className="mt-1 text-sm text-muted-foreground">
                      {qComments.length} comment{qComments.length !== 1 ? 's' : ''}
                    </p>
                    {qComments.length === 0 ? (
                      <p className="mt-4 text-muted-foreground">No comments yet.</p>
                    ) : (
                      <div className="mt-4 space-y-3">
                        {qComments.map((c) => (
                          <div key={c.id} className="rounded-lg bg-muted p-3">
                            <div className="flex items-center justify-between">
                              <span className="text-sm font-medium text-accent">{c.author}</span>
                              <span className="flex items-center gap-3">
                                <span className="text-xs text-muted-foreground">{formatDateTime(c.created_at)}</span>
                                {!readOnly && (
                                  <button
                                    onClick={() => deleteComment(c.id)}
                                    className="text-xs font-medium text-destructive hover:underline"
                                  >
                                    Delete
                                  </button>
                                )}
                              </span>
                            </div>
                            <p className="mt-1 text-sm text-foreground">{c.body}</p>
                          </div>
                        ))}
                      </div>
                    )}
                  </div>
                </div>
              </div>
            )
          })}
          {questions.length === 0 && (
            <p className="text-muted-foreground">No images in this session yet.</p>
          )}
        </div>
      )}

      {activeTab === 'spins' && isWheel && (
        <div className="rounded-2xl border border-border bg-card p-8 shadow-lg">
          <h2 className="font-display text-2xl font-bold text-foreground">Spins</h2>
          <p className="mt-1 text-muted-foreground">Every Pick, newest first.</p>
          {wheelSpins.length === 0 ? (
            <p data-testid="spins-empty" className="mt-6 text-muted-foreground">No spins yet.</p>
          ) : (
            <ol data-testid="spins-list" className="mt-6 divide-y divide-border">
              {wheelSpins.map((s) => (
                <li key={s.id} className="flex flex-wrap items-center justify-between gap-2 py-3">
                  <span className="font-medium text-foreground">{s.label}</span>
                  <span className="text-sm text-muted-foreground">
                    {formatDateTime(s.created_at)} • {s.removed ? 'Removed from wheel' : 'Kept on wheel'}
                  </span>
                </li>
              ))}
            </ol>
          )}
        </div>
      )}

      {activeTab === 'participants' && isIdentified && (
        <div className="space-y-8">
          <div className="rounded-2xl border border-border bg-card p-8 shadow-lg">
            <div className="mb-6 flex flex-wrap items-start justify-between gap-4">
              <div>
                <h2 className="font-display text-2xl font-bold text-foreground">Participants</h2>
                <p className="mt-1 text-muted-foreground">
                  {participants.length} joined • {respondedCount} responded
                </p>
              </div>
              {participants.length > 0 && (
                <button
                  onClick={exportParticipantsCSV}
                  className="inline-flex items-center justify-center rounded-lg border border-border bg-card px-6 py-3 text-base font-semibold text-foreground shadow-sm hover:bg-muted transition-colors"
                >
                  <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                    <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M12 10v6m0 0l-3-3m3 3l3-3m2 8H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z" />
                  </svg>
                  Download responses CSV
                </button>
              )}
            </div>

            {participants.length === 0 ? (
              <p className="text-muted-foreground">No one has joined yet.</p>
            ) : (
              <div className="overflow-x-auto">
                <table className="min-w-full divide-y divide-border">
                  <thead>
                    <tr>
                      <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">Participant</th>
                      {hasParticipantIds && (
                        <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">ID</th>
                      )}
                      {showScores && (
                        <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">Score</th>
                      )}
                      {questions.map((question, index) => (
                        <th key={question.id} className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">
                          Q{index + 1}
                        </th>
                      ))}
                      <th className="px-4 py-3.5"><span className="sr-only">Actions</span></th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-border">
                    {participants.map((p) => (
                      <tr key={p.id}>
                        <td className="px-4 py-4 text-sm text-foreground">
                          {p.name || <span className="text-muted-foreground">(no name)</span>}
                        </td>
                        {hasParticipantIds && (
                          <td className="px-4 py-4 text-sm text-muted-foreground">{p.external_id || '—'}</td>
                        )}
                        {showScores && (
                          <td className="px-4 py-4 text-sm font-bold text-accent">{p.score || 0}</td>
                        )}
                        {questions.map((question) => {
                          const optId = participantAnswers[p.id]?.[question.id]
                          const label = optId ? optionLabel(question.id, optId) : null
                          return (
                            <td key={question.id} className="px-4 py-4 text-sm text-foreground">
                              {label || <span className="text-muted-foreground">—</span>}
                            </td>
                          )
                        })}
                        <td className="px-4 py-4 text-right text-sm">
                          {!readOnly && (
                            <button
                              onClick={() => removeParticipant(p)}
                              className="font-medium text-destructive hover:underline"
                            >
                              Remove
                            </button>
                          )}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </div>
        </div>
      )}

      {activeTab === 'rounds' && isPictionary && <PictionaryResults sessionId={sessionId} />}

      {activeTab === 'scores' && showScores && (
        <div className="space-y-8">
          <div className="rounded-2xl border border-border bg-card p-8 shadow-lg">
            <div className="mb-6 flex flex-wrap items-start justify-between gap-4">
              <div>
                <h2 className="font-display text-2xl font-bold text-foreground">Scoreboard</h2>
                <p className="mt-1 text-muted-foreground">
                  Ranked by score, ties broken by fastest completion. {session?.scored_closed ? 'Final.' : 'Live.'}
                </p>
              </div>
              {participants.length > 0 && (
                <button
                  onClick={exportParticipantsCSV}
                  className="inline-flex items-center justify-center rounded-lg border border-border bg-card px-6 py-3 text-base font-semibold text-foreground shadow-sm hover:bg-muted transition-colors"
                >
                  <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                    <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M12 10v6m0 0l-3-3m3 3l3-3m2 8H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z" />
                  </svg>
                  Download CSV
                </button>
              )}
            </div>

            {participants.length === 0 ? (
              <p className="text-muted-foreground">No one has joined yet.</p>
            ) : (
              <div className="overflow-x-auto">
                <table className="min-w-full divide-y divide-border">
                  <thead>
                    <tr>
                      <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">#</th>
                      <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">Participant</th>
                      {hasParticipantIds && (
                        <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">ID</th>
                      )}
                      <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">Score</th>
                      <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">Answered</th>
                      <th className="px-4 py-3.5 text-left text-sm font-semibold text-foreground">Time</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-border">
                    {rankedParticipants.map((p, index) => (
                      <tr key={p.id} className={index === 0 ? 'bg-amber-400/5' : ''}>
                        <td className="px-4 py-4 text-sm font-bold text-accent">{rankOf(p, index)}</td>
                        <td className="px-4 py-4 text-sm text-foreground">
                          {p.name || <span className="text-muted-foreground">(no name)</span>}
                        </td>
                        {hasParticipantIds && (
                          <td className="px-4 py-4 text-sm text-muted-foreground">{p.external_id || '—'}</td>
                        )}
                        <td className="px-4 py-4 text-sm font-bold text-foreground">
                          {p.score || 0}
                          {tieNote(tiedParticipantScores, p.score || 0, p.total_response_ms) && (
                            <span className="block text-xs font-normal text-muted-foreground">
                              {tieNote(tiedParticipantScores, p.score || 0, p.total_response_ms)}
                            </span>
                          )}
                        </td>
                        <td className="px-4 py-4 text-sm text-muted-foreground">
                          {p.answered_count || 0}/{questions.length}
                        </td>
                        <td className="px-4 py-4 text-sm text-muted-foreground">{formatDuration(elapsedSeconds(p))}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </div>
        </div>
      )}

      {activeTab === 'export' && (
        <div className="space-y-8">
          {/* Export Options */}
          <div className="grid grid-cols-1 md:grid-cols-2 gap-8">
            <div className="rounded-2xl border border-border bg-card p-8 shadow-sm">
              <div className="mb-4 flex h-12 w-12 items-center justify-center rounded-lg bg-primary/15">
                <svg className="h-6 w-6 text-accent" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                  <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M12 10v6m0 0l-3-3m3 3l3-3m2 8H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z" />
                </svg>
              </div>
              <h3 className="text-xl font-semibold text-foreground">JSON Export</h3>
              <p className="mt-2 text-muted-foreground">
                Download complete results as JSON for analysis in Excel, Python, or other tools.
              </p>
              <button
                onClick={exportResults}
                className="mt-6 w-full inline-flex items-center justify-center rounded-lg bg-gradient-to-r from-primary to-accent px-6 py-3 text-base font-semibold text-white shadow-sm hover:opacity-90 transition-opacity"
              >
                <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                  <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M12 10v6m0 0l-3-3m3 3l3-3m2 8H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z" />
                </svg>
                Download JSON
              </button>
            </div>

            <div className="rounded-2xl border border-border bg-card p-8 shadow-sm">
              <div className="mb-4 flex h-12 w-12 items-center justify-center rounded-lg bg-emerald-500/15">
                <svg className="h-6 w-6 text-emerald-400" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                  <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M4 16v1a3 3 0 003 3h10a3 3 0 003-3v-1m-4-8l-4-4m0 0L8 8m4-4v12" />
                </svg>
              </div>
              <h3 className="text-xl font-semibold text-foreground">CSV Export</h3>
              <p className="mt-2 text-muted-foreground">
                Export vote data as CSV for easy analysis in spreadsheet software.
              </p>
              <button
                onClick={exportResultsCSV}
                className="mt-6 w-full inline-flex items-center justify-center rounded-lg border border-border bg-card px-6 py-3 text-base font-semibold text-foreground shadow-sm hover:bg-muted transition-colors"
              >
                <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                  <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M12 10v6m0 0l-3-3m3 3l3-3m2 8H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z" />
                </svg>
                Download CSV
              </button>
            </div>
          </div>

          {/* Share Results */}
          <div className="rounded-2xl border border-border bg-card p-8 shadow-sm">
            <h3 className="text-2xl font-semibold text-foreground mb-6">Share Results</h3>
            <div className="grid grid-cols-1 md:grid-cols-2 gap-8">
              <div>
                <h4 className="text-lg font-semibold text-foreground mb-4">Public Results Page</h4>
                <p className="text-muted-foreground mb-4">
                  Create a shareable link to a read-only results page.
                </p>
                {/* /vote/[slug]/results has no route yet - matches the Embed
                    button's honest "coming soon" pattern rather than handing
                    out a URL that 404s. */}
                <button
                  onClick={() => alert('Public results page coming soon!')}
                  className="w-full inline-flex items-center justify-center rounded-lg border border-border bg-card px-4 py-3 text-sm font-medium text-foreground hover:bg-muted transition-colors"
                >
                  Generate Results Link
                </button>
              </div>

              <div>
                <h4 className="text-lg font-semibold text-foreground mb-4">Embed Code</h4>
                <p className="text-muted-foreground mb-4">
                  Embed live results in your website or presentation.
                </p>
                <button
                  onClick={() => alert('Embed feature coming soon!')}
                  className="inline-flex items-center justify-center rounded-lg bg-gradient-to-r from-primary to-accent px-6 py-3 text-base font-semibold text-white shadow-sm hover:opacity-90 transition-opacity"
                >
                  <svg className="mr-2 h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                    <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M8 16H6a2 2 0 01-2-2V6a2 2 0 012-2h8a2 2 0 012 2v2m-6 12h8a2 2 0 002-2v-8a2 2 0 00-2-2h-8a2 2 0 00-2 2v8a2 2 0 002 2z" />
                  </svg>
                  Generate Embed Code
                </button>
              </div>
            </div>
          </div>
        </div>
      )}
    </SessionTheme>
  )
}