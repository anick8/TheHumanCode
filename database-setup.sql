-- LivePolls - Supabase Database Schema
-- Run this in the Supabase SQL Editor
--
-- This script is idempotent: it is safe to run repeatedly. Tables and indexes
-- are created only if absent, policies/triggers/views are dropped and recreated,
-- and the sample data is inserted with ON CONFLICT DO NOTHING.
--
-- NOTE: CREATE TABLE IF NOT EXISTS does NOT migrate an existing table. If you
-- change a column definition below, drop the affected table first (or write a
-- proper ALTER TABLE migration) - re-running this script alone will not apply it.

-- Enable UUID extension
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- ============================================================================
-- 0. ORGANIZER ALLOWLIST & LEAD CAPTURE
-- ============================================================================
-- Only emails in allowed_emails may hold organizer capabilities (own
-- sessions, spend AI credits, upload to storage, read attributed comments).
-- Anyone else who signs up gets a plain authenticated account that owns
-- nothing, and is recorded in `leads`. Enforced in RLS, not just app
-- redirects, since the browser talks to Supabase's REST API directly with
-- the user's JWT - a middleware-only gate would be bypassable.

CREATE TABLE IF NOT EXISTS allowed_emails (
  email text PRIMARY KEY CHECK (email = lower(email)),
  note text,
  created_at timestamptz DEFAULT now()
);

ALTER TABLE allowed_emails ENABLE ROW LEVEL SECURITY;
-- Deliberately no policies: invisible and unwritable from anon/authenticated.
-- Managed from the Supabase SQL editor / table editor (service role, bypasses RLS).

CREATE TABLE IF NOT EXISTS leads (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email text NOT NULL,
  user_id uuid REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz DEFAULT now()
);

ALTER TABLE leads ENABLE ROW LEVEL SECURITY;
-- Deliberately no policies: only readable via the Supabase dashboard.

-- is_organizer(): true when the signed-in user's email is on the allowlist.
-- SECURITY DEFINER because a policy subquery runs as the invoker, who cannot
-- read allowed_emails (no policies) or auth.users (not selectable directly).
CREATE OR REPLACE FUNCTION public.is_organizer()
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.allowed_emails a
    JOIN auth.users u ON lower(u.email) = a.email
    WHERE u.id = auth.uid()
  );
$$;

REVOKE ALL ON FUNCTION public.is_organizer() FROM public;
GRANT EXECUTE ON FUNCTION public.is_organizer() TO anon, authenticated;

-- capture_lead(): fires after every new auth.users row. Records non-
-- allowlisted signups as leads. Runs in the database so it can't be skipped
-- by calling Supabase's auth API directly instead of going through the app.
CREATE OR REPLACE FUNCTION public.capture_lead()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.allowed_emails WHERE email = lower(NEW.email)
  ) THEN
    INSERT INTO public.leads (email, user_id) VALUES (lower(NEW.email), NEW.id);
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created_capture_lead ON auth.users;
CREATE TRIGGER on_auth_user_created_capture_lead
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.capture_lead();

-- Seed the allowlist. Add further organizers from the Supabase SQL editor:
--   INSERT INTO allowed_emails (email, note) VALUES ('friend@example.com', 'friend') ON CONFLICT DO NOTHING;
INSERT INTO allowed_emails (email, note) VALUES
  ('anick8ak@gmail.com', 'owner')
ON CONFLICT (email) DO NOTHING;

-- Backfill: capture existing non-allowlisted accounts as leads too, since the
-- trigger above only fires on new signups from this point forward.
INSERT INTO leads (email, user_id)
SELECT lower(u.email), u.id
FROM auth.users u
WHERE NOT EXISTS (SELECT 1 FROM allowed_emails a WHERE a.email = lower(u.email))
  AND NOT EXISTS (SELECT 1 FROM leads l WHERE l.user_id = u.id);

-- 1. SESSIONS table (one per poll session)
CREATE TABLE IF NOT EXISTS sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid REFERENCES auth.users(id) ON DELETE CASCADE,
  title text NOT NULL DEFAULT 'Untitled Session',
  slug text UNIQUE NOT NULL,
  is_active boolean DEFAULT true,
  results_mode text DEFAULT 'live' CHECK (results_mode IN ('live', 'after_all')),
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);

-- Presenter position for host-driven sessions (/present/[sessionId]). Added
-- with ALTER rather than in CREATE TABLE so existing installs pick it up too.
--   NULL = not presenting (attendees self-pace), -1 = lobby,
--   0..n-1 = question at that order position, n = finished
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS current_question_index integer
  CHECK (current_question_index IS NULL OR current_question_index >= -1);

-- Host option: reveal each question's results before moving on. With it on,
-- the presenter's Next first sets results_revealed (results shown on every
-- device, voting closed for that question), then advances and resets it.
-- show_results_between is superseded by results_mode ('live' = reveal after
-- each question) and is no longer read by the app.
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS show_results_between boolean NOT NULL DEFAULT false;
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS results_revealed boolean NOT NULL DEFAULT false;

-- Per-session branding from the Design editor (lib/theme.js):
-- { primary, background, foreground, card, headingFont, bodyFont, logoUrl }.
-- Only keys that differ from the default are stored; '{}' = default look.
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS theme jsonb NOT NULL DEFAULT '{}'::jsonb;

-- Logo uploads: public-read bucket; owners write only under <their uid>/.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('session-logos', 'session-logos', true, 2097152,
        ARRAY['image/png','image/jpeg','image/svg+xml','image/webp'])
ON CONFLICT (id) DO UPDATE SET public = true, file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS "session_logos_owner_insert" ON storage.objects;
CREATE POLICY "session_logos_owner_insert" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK ((select public.is_organizer()) AND bucket_id = 'session-logos' AND (storage.foldername(name))[1] = (select auth.uid())::text);
DROP POLICY IF EXISTS "session_logos_owner_update" ON storage.objects;
CREATE POLICY "session_logos_owner_update" ON storage.objects FOR UPDATE TO authenticated
  USING ((select public.is_organizer()) AND bucket_id = 'session-logos' AND (storage.foldername(name))[1] = (select auth.uid())::text);
DROP POLICY IF EXISTS "session_logos_owner_delete" ON storage.objects;
CREATE POLICY "session_logos_owner_delete" ON storage.objects FOR DELETE TO authenticated
  USING ((select public.is_organizer()) AND bucket_id = 'session-logos' AND (storage.foldername(name))[1] = (select auth.uid())::text);

-- 2. QUESTIONS table (questions within a session)
CREATE TABLE IF NOT EXISTS questions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid REFERENCES sessions(id) ON DELETE CASCADE,
  text text NOT NULL,
  order_index integer NOT NULL DEFAULT 0,
  created_at timestamptz DEFAULT now(),
  CONSTRAINT fk_session FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE CASCADE
);

-- 3. OPTIONS table (answer choices for questions)
CREATE TABLE IF NOT EXISTS options (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  question_id uuid REFERENCES questions(id) ON DELETE CASCADE,
  text text NOT NULL,
  order_index integer NOT NULL DEFAULT 0,
  created_at timestamptz DEFAULT now(),
  CONSTRAINT fk_question FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
);

-- 4. VOTES table (votes from anonymous attendees)
CREATE TABLE IF NOT EXISTS votes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  option_id uuid REFERENCES options(id) ON DELETE CASCADE,
  question_id uuid REFERENCES questions(id) ON DELETE CASCADE,
  voter_token text NOT NULL,
  created_at timestamptz DEFAULT now(),
  UNIQUE(question_id, voter_token), -- Prevent double-voting per question
  CONSTRAINT fk_option FOREIGN KEY (option_id) REFERENCES options(id) ON DELETE CASCADE,
  CONSTRAINT fk_question FOREIGN KEY (question_id) REFERENCES questions(id) ON DELETE CASCADE
);

-- 5. Create indexes for performance
CREATE INDEX IF NOT EXISTS idx_sessions_owner ON sessions(owner_id);
CREATE INDEX IF NOT EXISTS idx_sessions_slug ON sessions(slug);
CREATE INDEX IF NOT EXISTS idx_questions_session ON questions(session_id);
CREATE INDEX IF NOT EXISTS idx_options_question ON options(question_id);
CREATE INDEX IF NOT EXISTS idx_votes_option ON votes(option_id);
CREATE INDEX IF NOT EXISTS idx_votes_question ON votes(question_id);
CREATE INDEX IF NOT EXISTS idx_votes_voter_token ON votes(voter_token);

-- 6. Enable Row Level Security (RLS)
ALTER TABLE sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE questions ENABLE ROW LEVEL SECURITY;
ALTER TABLE options ENABLE ROW LEVEL SECURITY;
ALTER TABLE votes ENABLE ROW LEVEL SECURITY;

-- 7. POLICIES
-- Dropped first so edits to a policy body take effect on re-run.

-- Sessions policies
DROP POLICY IF EXISTS "Users can manage their own sessions" ON sessions;
CREATE POLICY "Users can manage their own sessions" ON sessions
  FOR ALL USING ((select public.is_organizer()) AND auth.uid() = owner_id)
  WITH CHECK ((select public.is_organizer()) AND auth.uid() = owner_id);

DROP POLICY IF EXISTS "Anyone can view active sessions by slug" ON sessions;
CREATE POLICY "Anyone can view active sessions by slug" ON sessions
  FOR SELECT USING (is_active = true);

-- Questions policies
DROP POLICY IF EXISTS "Users can manage questions in their sessions" ON questions;
CREATE POLICY "Users can manage questions in their sessions" ON questions
  FOR ALL USING (
    EXISTS (
      SELECT 1 FROM sessions
      WHERE sessions.id = questions.session_id
      AND sessions.owner_id = auth.uid()
    )
  );

DROP POLICY IF EXISTS "Anyone can view questions for active sessions" ON questions;
CREATE POLICY "Anyone can view questions for active sessions" ON questions
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM sessions
      WHERE sessions.id = questions.session_id
      AND sessions.is_active = true
    )
  );

-- Options policies
DROP POLICY IF EXISTS "Users can manage options in their sessions" ON options;
CREATE POLICY "Users can manage options in their sessions" ON options
  FOR ALL USING (
    EXISTS (
      SELECT 1 FROM questions
      JOIN sessions ON sessions.id = questions.session_id
      WHERE questions.id = options.question_id
      AND sessions.owner_id = auth.uid()
    )
  );

DROP POLICY IF EXISTS "Anyone can view options for active sessions" ON options;
CREATE POLICY "Anyone can view options for active sessions" ON options
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM questions
      JOIN sessions ON sessions.id = questions.session_id
      WHERE questions.id = options.question_id
      AND sessions.is_active = true
    )
  );

-- Votes policies
DROP POLICY IF EXISTS "Anyone can vote" ON votes;
CREATE POLICY "Anyone can vote" ON votes
  FOR INSERT WITH CHECK (true);

DROP POLICY IF EXISTS "Users can view votes in their sessions" ON votes;
CREATE POLICY "Users can view votes in their sessions" ON votes
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM options
      JOIN questions ON questions.id = options.question_id
      JOIN sessions ON sessions.id = questions.session_id
      WHERE options.id = votes.option_id
      AND sessions.owner_id = auth.uid()
    )
  );

-- 8. Enable realtime for votes table
-- ALTER PUBLICATION ... ADD TABLE errors if the table is already a member,
-- so add it only when absent.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (
       SELECT 1 FROM pg_publication_tables
       WHERE pubname = 'supabase_realtime'
         AND schemaname = 'public'
         AND tablename = 'votes'
     )
  THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE votes;
  END IF;
END $$;

-- Attendee devices subscribe to UPDATEs on their session row so the
-- presenter's Next reaches every phone. Realtime respects RLS, and the
-- "Anyone can view active sessions by slug" policy already makes the row
-- readable by anon, so this adds no new exposure.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (
       SELECT 1 FROM pg_publication_tables
       WHERE pubname = 'supabase_realtime'
         AND schemaname = 'public'
         AND tablename = 'sessions'
     )
  THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE sessions;
  END IF;
END $$;

-- 9. Create trigger for updated_at timestamp
-- search_path is pinned so the function cannot be hijacked by a caller placing
-- a malicious object earlier in the resolution path.
CREATE OR REPLACE FUNCTION public.update_updated_at_column()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS update_sessions_updated_at ON sessions;
CREATE TRIGGER update_sessions_updated_at BEFORE UPDATE ON sessions
    FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

-- 10. Create view for vote counts (for easy querying)
-- Dropped rather than replaced: CREATE OR REPLACE VIEW fails if the column
-- list changes, which defeats re-running after a schema edit.
DROP VIEW IF EXISTS vote_counts;
CREATE VIEW vote_counts AS
SELECT
  q.session_id,
  q.id as question_id,
  o.id as option_id,
  o.text as option_text,
  COUNT(v.id) as vote_count,
  q.text as question_text
FROM questions q
JOIN options o ON o.question_id = q.id
LEFT JOIN votes v ON v.option_id = o.id
GROUP BY q.session_id, q.id, o.id, o.text, q.text
ORDER BY q.order_index, o.order_index;

-- Views default to the CREATOR's permissions, which bypasses RLS entirely and
-- exposes every session (including is_active = false) to anyone holding the
-- public anon key. security_invoker makes the QUERYING user's RLS apply.
ALTER VIEW vote_counts SET (security_invoker = on);

-- 11. Create view for session statistics
DROP VIEW IF EXISTS session_stats;
CREATE VIEW session_stats AS
SELECT
  s.id as session_id,
  s.title,
  s.slug,
  s.results_mode,
  s.is_active,
  s.created_at,
  COUNT(DISTINCT q.id) as question_count,
  COUNT(DISTINCT o.id) as option_count,
  COUNT(DISTINCT v.voter_token) as voter_count,
  COUNT(v.id) as total_votes
FROM sessions s
LEFT JOIN questions q ON q.session_id = s.id
LEFT JOIN options o ON o.question_id = q.id
LEFT JOIN votes v ON v.option_id = o.id
GROUP BY s.id, s.title, s.slug, s.results_mode, s.is_active, s.created_at;

ALTER VIEW session_stats SET (security_invoker = on);

-- 12. Insert sample data (optional - for testing)
-- Untargeted ON CONFLICT DO NOTHING so a re-run is skipped on ANY unique
-- violation (primary key or the sessions.slug unique constraint).
INSERT INTO sessions (id, title, slug, results_mode, is_active) VALUES
('00000000-0000-0000-0000-000000000001', 'Conference Feedback', 'conf2024', 'live', true),
('00000000-0000-0000-0000-000000000002', 'Team Workshop Poll', 'team-q2', 'after_all', true)
ON CONFLICT DO NOTHING;

INSERT INTO questions (id, session_id, text, order_index) VALUES
('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000001', 'How would you rate today''s keynote?', 1),
('10000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-000000000001', 'What topics interest you for next year?', 2),
('10000000-0000-0000-0000-000000000003', '00000000-0000-0000-0000-000000000002', 'Which project should we prioritize?', 1)
ON CONFLICT DO NOTHING;

INSERT INTO options (id, question_id, text, order_index) VALUES
('20000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'Excellent', 1),
('20000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000001', 'Good', 2),
('20000000-0000-0000-0000-000000000003', '10000000-0000-0000-0000-000000000001', 'Average', 3),
('20000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-000000000001', 'Needs Improvement', 4),
('20000000-0000-0000-0000-000000000005', '10000000-0000-0000-0000-000000000002', 'AI & Machine Learning', 1),
('20000000-0000-0000-0000-000000000006', '10000000-0000-0000-0000-000000000002', 'Web3 & Blockchain', 2),
('20000000-0000-0000-0000-000000000007', '10000000-0000-0000-0000-000000000002', 'Cloud Infrastructure', 3),
('20000000-0000-0000-0000-000000000008', '10000000-0000-0000-0000-000000000002', 'Mobile Development', 4),
('20000000-0000-0000-0000-000000000009', '10000000-0000-0000-0000-000000000003', 'Customer Portal Redesign', 1),
('20000000-0000-0000-0000-000000000010', '10000000-0000-0000-0000-000000000003', 'Mobile App Performance', 2),
('20000000-0000-0000-0000-000000000011', '10000000-0000-0000-0000-000000000003', 'Analytics Dashboard', 3)
ON CONFLICT DO NOTHING;

-- Note: Votes are created dynamically by users, so no sample votes needed

-- 13. Public vote counts for attendees
-- The votes table is deliberately not readable by attendees: it holds
-- voter_token, and exposing rows would let anyone correlate an individual
-- voter's choices across questions. This SECURITY DEFINER function returns only
-- aggregate counts, and only for sessions that are currently active.
CREATE OR REPLACE FUNCTION public.get_vote_counts(p_session_id uuid)
RETURNS TABLE (opt_id uuid, q_id uuid, vote_total bigint)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT o.id, q.id, count(v.id)
  FROM public.questions q
  JOIN public.options o ON o.question_id = q.id
  LEFT JOIN public.votes v ON v.option_id = o.id
  WHERE q.session_id = p_session_id
    AND EXISTS (
      SELECT 1 FROM public.sessions s
      WHERE s.id = p_session_id AND s.is_active = true
    )
  GROUP BY o.id, q.id;
$$;

REVOKE ALL ON FUNCTION public.get_vote_counts(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_vote_counts(uuid) TO anon, authenticated;

-- 14. Create a function to generate random slugs
-- Note: unused by the app, which generates slugs client-side with nanoid
-- (lib/utils.js:6). Kept for SQL-side session creation.
-- Table references are schema-qualified because search_path is empty.
CREATE OR REPLACE FUNCTION public.generate_random_slug(length integer DEFAULT 8)
RETURNS text
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  chars text := '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
  result text := '';
  i integer := 0;
BEGIN
  FOR i IN 1..length LOOP
    result := result || substr(chars, floor(random() * length(chars) + 1)::integer, 1);
  END LOOP;

  -- Check if slug exists, regenerate if needed
  WHILE EXISTS (SELECT 1 FROM public.sessions WHERE slug = result) LOOP
    result := public.generate_random_slug(length);
  END LOOP;

  RETURN result;
END;
$$;

-- 15. Identified (non-anonymous) participation
-- A session is either 'anonymous' (device token only, the original behavior)
-- or 'identified': each attendee joins with a name and/or ID before voting,
-- and every answer is attributed to that participant. Identity is
-- self-declared - there is no attendee auth - so an external_id is a dedupe
-- key, not proof of identity. Participant rows stay owner-readable; attendees
-- only ever see aggregates.
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS participation_mode text NOT NULL DEFAULT 'anonymous'
  CHECK (participation_mode IN ('anonymous', 'identified'));
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS identity_requires_name boolean NOT NULL DEFAULT true;
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS identity_requires_id boolean NOT NULL DEFAULT false;

-- An identified session must collect at least one identifier.
ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_identity_requirements;
ALTER TABLE sessions ADD CONSTRAINT sessions_identity_requirements
  CHECK (participation_mode <> 'identified' OR identity_requires_name OR identity_requires_id);

CREATE TABLE IF NOT EXISTS participants (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  name text,
  external_id text,
  join_token text NOT NULL,
  created_at timestamptz DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_participants_session ON participants(session_id);
-- Dedupe by external ID when supplied; name-only joins are not deduped.
CREATE UNIQUE INDEX IF NOT EXISTS idx_participants_session_external
  ON participants(session_id, external_id) WHERE external_id IS NOT NULL;

ALTER TABLE votes ADD COLUMN IF NOT EXISTS participant_id uuid REFERENCES participants(id) ON DELETE CASCADE;
CREATE UNIQUE INDEX IF NOT EXISTS idx_votes_question_participant
  ON votes(question_id, participant_id) WHERE participant_id IS NOT NULL;

ALTER TABLE participants ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view participants in their sessions" ON participants;
CREATE POLICY "Users can view participants in their sessions" ON participants
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM sessions
      WHERE sessions.id = participants.session_id
      AND sessions.owner_id = auth.uid()
    )
  );

-- Identified votes are written only through submit_identified_vote() below
-- (SECURITY DEFINER, which validates the join token and the option's
-- ownership). Anonymous devices keep inserting directly, but may not attach a
-- participant - that closes off writing identified rows around the RPC.
DROP POLICY IF EXISTS "Anyone can vote" ON votes;
DROP POLICY IF EXISTS "Anyone can vote anonymously" ON votes;
CREATE POLICY "Anyone can vote anonymously" ON votes FOR INSERT TO anon, authenticated
  WITH CHECK (
    participant_id IS NULL
    AND EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = votes.question_id AND s.is_active = true
    )
  );

-- Lock the session type once voting has started: existing rows may be
-- anonymous (no identity), and switching mid-flight would silently strand them.
CREATE OR REPLACE FUNCTION public.prevent_identity_change_after_votes()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF (NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id)
     AND EXISTS (
       SELECT 1 FROM public.votes v
       JOIN public.questions q ON q.id = v.question_id
       WHERE q.session_id = NEW.id
     )
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after voting has started';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS prevent_identity_change_after_votes ON sessions;
CREATE TRIGGER prevent_identity_change_after_votes BEFORE UPDATE ON sessions
  FOR EACH ROW EXECUTE FUNCTION prevent_identity_change_after_votes();

-- join_session: idempotent join for identified sessions. Validates that the
-- session is active and identified, enforces the required fields server-side,
-- and - when an external_id is supplied - resolves a rejoin to the same
-- participant, rotating the join token to the new device.
CREATE OR REPLACE FUNCTION public.join_session(
  p_session_id uuid,
  p_name text,
  p_external_id text,
  p_join_token text
)
RETURNS TABLE (participant_id uuid, participant_name text, participant_external_id text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_name text := nullif(btrim(coalesce(p_name, '')), '');
  v_external text := nullif(btrim(coalesce(p_external_id, '')), '');
  v_id uuid;
BEGIN
  SELECT * INTO v_session FROM public.sessions
   WHERE id = p_session_id AND is_active = true;

  IF NOT FOUND OR v_session.participation_mode <> 'identified' THEN
    RAISE EXCEPTION 'This session is not accepting identified participants';
  END IF;
  IF v_session.identity_requires_name AND v_name IS NULL THEN
    RAISE EXCEPTION 'A name is required to join';
  END IF;
  IF v_session.identity_requires_id AND v_external IS NULL THEN
    RAISE EXCEPTION 'An ID is required to join';
  END IF;
  IF p_join_token IS NULL OR btrim(p_join_token) = '' THEN
    RAISE EXCEPTION 'A join token is required';
  END IF;

  IF v_external IS NOT NULL THEN
    -- A rejoin with the SAME external_id must also present the SAME
    -- join_token to be treated as the same participant (e.g. a page
    -- reload replaying the token already in localStorage). Without this,
    -- anyone who merely learns another participant's external_id could
    -- call join_session with their own chosen token and silently steal
    -- that participant's identity, since join_token was otherwise
    -- unconditionally overwritten on conflict.
    INSERT INTO public.participants (session_id, name, external_id, join_token)
    VALUES (p_session_id, v_name, v_external, p_join_token)
    ON CONFLICT (session_id, external_id) WHERE external_id IS NOT NULL
    DO UPDATE SET name = EXCLUDED.name
      WHERE public.participants.join_token = EXCLUDED.join_token
    RETURNING id INTO v_id;

    IF v_id IS NULL THEN
      RAISE EXCEPTION 'This ID has already joined this session from a different device';
    END IF;
  ELSE
    INSERT INTO public.participants (session_id, name, external_id, join_token)
    VALUES (p_session_id, v_name, NULL, p_join_token)
    RETURNING id INTO v_id;
  END IF;

  RETURN QUERY
    SELECT p.id, p.name, p.external_id FROM public.participants p WHERE p.id = v_id;
END;
$$;

REVOKE ALL ON FUNCTION public.join_session(uuid, text, text, text) FROM public;
GRANT EXECUTE ON FUNCTION public.join_session(uuid, text, text, text) TO anon, authenticated;

-- submit_identified_vote is defined in full in section 16 (scored quizzes).
-- Dropped here so a re-run replaces the earlier two-column version instead of
-- colliding with the scored signature.
DROP FUNCTION IF EXISTS public.submit_identified_vote(text, uuid, uuid);

-- get_participant_answers: the caller's own answers, keyed by the join token.
-- Lets a participant resume on reload or a new device without exposing anyone
-- else's rows.
CREATE OR REPLACE FUNCTION public.get_participant_answers(p_join_token text)
RETURNS TABLE (answer_question_id uuid, answer_option_id uuid)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT v.question_id, v.option_id
  FROM public.votes v
  JOIN public.participants p ON p.id = v.participant_id
  WHERE p.join_token = p_join_token;
$$;

REVOKE ALL ON FUNCTION public.get_participant_answers(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_participant_answers(text) TO anon, authenticated;

-- get_participant_count: public aggregate for the presenter lobby, mirroring
-- get_vote_counts - a count, never rows.
CREATE OR REPLACE FUNCTION public.get_participant_count(p_session_id uuid)
RETURNS bigint
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT count(*)::bigint
  FROM public.participants p
  WHERE p.session_id = p_session_id
    AND EXISTS (
      SELECT 1 FROM public.sessions s
      WHERE s.id = p_session_id AND s.is_active = true
    );
$$;

REVOKE ALL ON FUNCTION public.get_participant_count(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_participant_count(uuid) TO anon, authenticated;

-- Owner presenter lobby can subscribe to joins live; realtime respects RLS,
-- so only the owner receives these events.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (
       SELECT 1 FROM pg_publication_tables
       WHERE pubname = 'supabase_realtime'
         AND schemaname = 'public'
         AND tablename = 'participants'
     )
  THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE participants;
  END IF;
END $$;

-- 16. Scored quizzes
-- Opt-in scoring for identified sessions. Each question carries manual points
-- and exactly one correct option. The answer key lives in question_keys, which
-- attendees can never read; submissions are judged server-side inside the
-- SECURITY DEFINER RPC. Timing is per participant: the stopwatch starts at
-- start_scored_session() and finished_at is stamped on the last answer.

ALTER TABLE sessions ADD COLUMN IF NOT EXISTS is_scored boolean NOT NULL DEFAULT false;
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS score_time_limit_seconds integer;
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS scored_closed boolean NOT NULL DEFAULT false;

ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_scored_requires_identified;
ALTER TABLE sessions ADD CONSTRAINT sessions_scored_requires_identified
  CHECK (NOT is_scored OR participation_mode = 'identified');
ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_score_time_limit_positive;
ALTER TABLE sessions ADD CONSTRAINT sessions_score_time_limit_positive
  CHECK (score_time_limit_seconds IS NULL OR score_time_limit_seconds > 0);

ALTER TABLE questions ADD COLUMN IF NOT EXISTS points integer NOT NULL DEFAULT 10;
ALTER TABLE questions DROP CONSTRAINT IF EXISTS questions_points_nonnegative;
ALTER TABLE questions ADD CONSTRAINT questions_points_nonnegative CHECK (points >= 0);

ALTER TABLE participants ADD COLUMN IF NOT EXISTS score integer NOT NULL DEFAULT 0;
ALTER TABLE participants ADD COLUMN IF NOT EXISTS answered_count integer NOT NULL DEFAULT 0;
ALTER TABLE participants ADD COLUMN IF NOT EXISTS started_at timestamptz;
ALTER TABLE participants ADD COLUMN IF NOT EXISTS finished_at timestamptz;

ALTER TABLE votes ADD COLUMN IF NOT EXISTS is_correct boolean;
ALTER TABLE votes ADD COLUMN IF NOT EXISTS awarded_points integer NOT NULL DEFAULT 0;

-- Private answer key. One correct option per question.
CREATE TABLE IF NOT EXISTS question_keys (
  question_id uuid PRIMARY KEY REFERENCES questions(id) ON DELETE CASCADE,
  option_id uuid NOT NULL REFERENCES options(id) ON DELETE CASCADE,
  created_at timestamptz DEFAULT now()
);

ALTER TABLE question_keys ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can manage question keys in their sessions" ON question_keys;
CREATE POLICY "Users can manage question keys in their sessions" ON question_keys
  FOR ALL USING (
    EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = question_keys.question_id
      AND s.owner_id = auth.uid()
    )
  ) WITH CHECK (
    EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = question_keys.question_id
      AND s.owner_id = auth.uid()
    )
  );

CREATE OR REPLACE FUNCTION public.validate_question_key()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.options o
    WHERE o.id = NEW.option_id AND o.question_id = NEW.question_id
  ) THEN
    RAISE EXCEPTION 'The correct option must belong to its question';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS validate_question_key ON question_keys;
CREATE TRIGGER validate_question_key BEFORE INSERT OR UPDATE ON question_keys
  FOR EACH ROW EXECUTE FUNCTION validate_question_key();

-- Extend the identity lock to cover the scoring configuration.
CREATE OR REPLACE FUNCTION public.prevent_identity_change_after_votes()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF (NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored
      OR NEW.score_time_limit_seconds IS DISTINCT FROM OLD.score_time_limit_seconds)
     AND EXISTS (
       SELECT 1 FROM public.votes v
       JOIN public.questions q ON q.id = v.question_id
       WHERE q.session_id = NEW.id
     )
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after voting has started';
  END IF;
  RETURN NEW;
END;
$$;

-- Points and answer keys freeze once a question has been answered, so an
-- in-flight scoreboard can't be rewritten.
CREATE OR REPLACE FUNCTION public.prevent_points_change_after_votes()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.points IS DISTINCT FROM OLD.points
     AND EXISTS (SELECT 1 FROM public.votes v WHERE v.question_id = NEW.id)
  THEN
    RAISE EXCEPTION 'Question points cannot change after voting has started';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS prevent_points_change_after_votes ON questions;
CREATE TRIGGER prevent_points_change_after_votes BEFORE UPDATE ON questions
  FOR EACH ROW EXECUTE FUNCTION prevent_points_change_after_votes();

CREATE OR REPLACE FUNCTION public.prevent_key_change_after_votes()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_question uuid;
  v_session uuid;
BEGIN
  IF TG_OP = 'DELETE' THEN v_question := OLD.question_id; ELSE v_question := NEW.question_id; END IF;
  SELECT q.session_id INTO v_session FROM public.questions q WHERE q.id = v_question;

  IF EXISTS (
    SELECT 1 FROM public.votes v
    JOIN public.questions q ON q.id = v.question_id
    WHERE q.session_id = v_session
  ) THEN
    RAISE EXCEPTION 'The answer key cannot change after voting has started';
  END IF;

  IF TG_OP = 'DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END;
$$;

DROP TRIGGER IF EXISTS prevent_key_change_after_votes ON question_keys;
CREATE TRIGGER prevent_key_change_after_votes BEFORE INSERT OR UPDATE OR DELETE ON question_keys
  FOR EACH ROW EXECUTE FUNCTION prevent_key_change_after_votes();

-- A scored quiz's question set is fixed once answering begins.
CREATE OR REPLACE FUNCTION public.prevent_scored_structure_change()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_session uuid;
  v_scored boolean;
BEGIN
  IF TG_TABLE_NAME = 'questions' THEN
    IF TG_OP = 'DELETE' THEN v_session := OLD.session_id; ELSE v_session := NEW.session_id; END IF;
  ELSE
    IF TG_OP = 'DELETE' THEN
      SELECT q.session_id INTO v_session FROM public.questions q WHERE q.id = OLD.question_id;
    ELSE
      SELECT q.session_id INTO v_session FROM public.questions q WHERE q.id = NEW.question_id;
    END IF;
  END IF;

  SELECT s.is_scored INTO v_scored FROM public.sessions s WHERE s.id = v_session;

  IF v_scored AND EXISTS (
    SELECT 1 FROM public.votes v
    JOIN public.questions q ON q.id = v.question_id
    WHERE q.session_id = v_session
  ) THEN
    RAISE EXCEPTION 'Questions and options cannot change after a scored quiz has started';
  END IF;

  IF TG_OP = 'DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END;
$$;

DROP TRIGGER IF EXISTS prevent_scored_structure_change ON questions;
CREATE TRIGGER prevent_scored_structure_change BEFORE INSERT OR DELETE ON questions
  FOR EACH ROW EXECUTE FUNCTION prevent_scored_structure_change();

DROP TRIGGER IF EXISTS prevent_scored_structure_change ON options;
CREATE TRIGGER prevent_scored_structure_change BEFORE INSERT OR DELETE ON options
  FOR EACH ROW EXECUTE FUNCTION prevent_scored_structure_change();

-- start_scored_session: begins (or resumes) a participant's stopwatch. Returns
-- the session's own deadline (null when no limit) plus the quiz shape.
CREATE OR REPLACE FUNCTION public.start_scored_session(p_join_token text)
RETURNS TABLE (started_at timestamptz, deadline timestamptz, question_count integer, total_points integer)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_session public.sessions%ROWTYPE;
  v_started timestamptz;
  v_count integer;
  v_total integer;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown participant';
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_participant.session_id;
  IF NOT FOUND OR v_session.is_active = false THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;
  IF NOT v_session.is_scored THEN
    RAISE EXCEPTION 'This session is not scored';
  END IF;
  IF v_session.scored_closed THEN
    RAISE EXCEPTION 'This quiz is closed';
  END IF;

  v_started := coalesce(v_participant.started_at, now());
  IF v_participant.started_at IS NULL THEN
    UPDATE public.participants SET started_at = v_started WHERE id = v_participant.id;
  END IF;

  SELECT count(*), coalesce(sum(points), 0) INTO v_count, v_total
  FROM public.questions WHERE session_id = v_session.id;

  RETURN QUERY SELECT
    v_started,
    CASE WHEN v_session.score_time_limit_seconds IS NULL THEN NULL
         ELSE v_started + make_interval(secs => v_session.score_time_limit_seconds) END,
    v_count,
    v_total;
END;
$$;

REVOKE ALL ON FUNCTION public.start_scored_session(text) FROM public;
GRANT EXECUTE ON FUNCTION public.start_scored_session(text) TO anon, authenticated;

-- submit_identified_vote: now judges scored answers. Replaces the earlier
-- two-column version, so drop it first (CREATE OR REPLACE cannot change the
-- OUT column list).
DROP FUNCTION IF EXISTS public.submit_identified_vote(text, uuid, uuid);

CREATE OR REPLACE FUNCTION public.submit_identified_vote(
  p_join_token text,
  p_question_id uuid,
  p_option_id uuid
)
RETURNS TABLE (
  recorded_option_id uuid,
  recorded boolean,
  is_correct boolean,
  awarded_points integer,
  total_score integer,
  answered_count integer,
  finished_at timestamptz,
  time_up boolean,
  closed boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_session public.sessions%ROWTYPE;
  v_existing public.votes%ROWTYPE;
  v_correct boolean;
  v_points integer := 0;
  v_score integer;
  v_answered integer;
  v_finished timestamptz;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown participant';
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_participant.session_id;
  IF NOT FOUND OR v_session.is_active = false THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.options WHERE id = p_option_id AND question_id = p_question_id
  ) THEN
    RAISE EXCEPTION 'That option does not belong to the question';
  END IF;

  -- Scored sessions: the host's close and the participant's own deadline are
  -- returned as flags, not raised, so the client can show a result screen.
  IF v_session.is_scored THEN
    IF v_session.scored_closed THEN
      RETURN QUERY SELECT NULL::uuid, false, NULL::boolean, 0, v_participant.score,
        v_participant.answered_count, v_participant.finished_at, false, true;
      RETURN;
    END IF;
    IF v_session.score_time_limit_seconds IS NOT NULL
       AND (v_participant.started_at IS NULL
            OR now() > v_participant.started_at + make_interval(secs => v_session.score_time_limit_seconds)) THEN
      RETURN QUERY SELECT NULL::uuid, false, NULL::boolean, 0, v_participant.score,
        v_participant.answered_count, v_participant.finished_at, true, false;
      RETURN;
    END IF;
  END IF;

  -- Answered before: return the stored row and never score twice.
  SELECT * INTO v_existing FROM public.votes v
   WHERE v.question_id = p_question_id AND v.participant_id = v_participant.id;
  IF FOUND THEN
    RETURN QUERY SELECT v_existing.option_id, false, v_existing.is_correct,
      v_existing.awarded_points, v_participant.score, v_participant.answered_count,
      v_participant.finished_at, false, v_session.scored_closed;
    RETURN;
  END IF;

  IF v_session.is_scored THEN
    SELECT EXISTS (
      SELECT 1 FROM public.question_keys k
      WHERE k.question_id = p_question_id AND k.option_id = p_option_id
    ) INTO v_correct;
    IF v_correct THEN
      SELECT q.points INTO v_points FROM public.questions q WHERE q.id = p_question_id;
      v_points := coalesce(v_points, 0);
    END IF;
  ELSE
    v_correct := NULL;
  END IF;

  INSERT INTO public.votes (option_id, question_id, voter_token, participant_id, is_correct, awarded_points)
  VALUES (p_option_id, p_question_id, v_participant.id::text, v_participant.id, v_correct, v_points);

  UPDATE public.participants p
     SET score = p.score + v_points,
         answered_count = p.answered_count + 1,
         finished_at = CASE
           WHEN p.finished_at IS NOT NULL THEN p.finished_at
           WHEN p.answered_count + 1 >= (
             SELECT count(*) FROM public.questions q WHERE q.session_id = v_participant.session_id
           ) THEN now()
           ELSE NULL
         END
   WHERE p.id = v_participant.id
  RETURNING p.score, p.answered_count, p.finished_at INTO v_score, v_answered, v_finished;

  RETURN QUERY SELECT p_option_id, true, v_correct, v_points, v_score, v_answered, v_finished, false, false;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_identified_vote(text, uuid, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.submit_identified_vote(text, uuid, uuid) TO anon, authenticated;

-- get_participant_standing: a participant's own score and rank only.
CREATE OR REPLACE FUNCTION public.get_participant_standing(p_join_token text)
RETURNS TABLE (total_score integer, participant_rank bigint, total_participants bigint, answered_count integer, finished_at timestamptz)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT p.score, r.rnk, r.total, p.answered_count, p.finished_at
  FROM public.participants p
  JOIN (
    SELECT id,
           rank() OVER (ORDER BY score DESC, finished_at ASC NULLS LAST) AS rnk,
           count(*) OVER () AS total
    FROM public.participants p2
    WHERE p2.session_id = (SELECT session_id FROM public.participants WHERE join_token = p_join_token)
  ) r ON r.id = p.id
  WHERE p.join_token = p_join_token;
$$;

REVOKE ALL ON FUNCTION public.get_participant_standing(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_participant_standing(text) TO anon, authenticated;

-- get_quiz_review: correct answers, but only once the host has closed the quiz.
CREATE OR REPLACE FUNCTION public.get_quiz_review(p_join_token text)
RETURNS TABLE (
  review_question_id uuid,
  review_question_text text,
  chosen_option_id uuid,
  chosen_option_text text,
  correct_option_id uuid,
  correct_option_text text,
  review_awarded_points integer
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT q.id, q.text, v.option_id, o.text, k.option_id, co.text, v.awarded_points
  FROM public.participants p
  JOIN public.sessions s ON s.id = p.session_id
  JOIN public.questions q ON q.session_id = s.id
  LEFT JOIN public.votes v ON v.question_id = q.id AND v.participant_id = p.id
  LEFT JOIN public.options o ON o.id = v.option_id
  LEFT JOIN public.question_keys k ON k.question_id = q.id
  LEFT JOIN public.options co ON co.id = k.option_id
  WHERE p.join_token = p_join_token
    AND s.scored_closed = true
  ORDER BY q.order_index;
$$;

REVOKE ALL ON FUNCTION public.get_quiz_review(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_quiz_review(text) TO anon, authenticated;

-- get_leaderboard: the shareable ranked standings for a scored quiz. Unlike
-- get_participant_standing (self only), this returns every participant's
-- display name and score so attendees can see a live competitive board. It is
-- deliberately coarse-grained: only scores, counts and timestamps, never the
-- underlying answers or join tokens, and only for a session that is active
-- and scored.
CREATE OR REPLACE FUNCTION public.get_leaderboard(p_session_id uuid)
RETURNS TABLE (
  participant_id uuid,
  display_name text,
  score integer,
  answered_count integer,
  finished_at timestamptz,
  rank bigint
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT sub.id, sub.display_name, sub.score, sub.answered_count, sub.finished_at, sub.rnk
  FROM (
    SELECT p.id,
           coalesce(p.name, p.external_id, 'Player') AS display_name,
           p.score,
           p.answered_count,
           p.finished_at,
           rank() OVER (ORDER BY p.score DESC, p.finished_at ASC NULLS LAST) AS rnk
    FROM public.participants p
    WHERE p.session_id = p_session_id
  ) sub
  WHERE EXISTS (
    SELECT 1 FROM public.sessions s
    WHERE s.id = p_session_id AND s.is_active = true AND s.is_scored = true
  )
  ORDER BY sub.rnk;
$$;

REVOKE ALL ON FUNCTION public.get_leaderboard(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_leaderboard(uuid) TO anon, authenticated;

-- 17. Session types
-- The organizer-facing "session type" is a thin label over the existing
-- participation_mode/is_scored flags, kept so every RPC, RLS policy and
-- constraint written above keeps working unchanged:
--   poll     -> participation_mode='anonymous', is_scored=false
--   quiz     -> participation_mode='identified', is_scored=true (see section 19
--               for the "every quiz is scored" migration; the CHECK below stays
--               permissive so a legacy unscored quiz that already has votes,
--               frozen by prevent_points_change_after_votes, remains valid)
--   comments -> participation_mode='identified', is_scored=false
--   treasure_hunt -> participation_mode='anonymous', is_scored=false (see
--               section 20 - added later, so its membership check is a
--               separate, named constraint rather than this inline one)
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS session_type text NOT NULL DEFAULT 'poll'
  CHECK (session_type IN ('poll', 'quiz', 'comments'));

-- Backfill existing rows from their current flags before the consistency
-- constraint below would otherwise reject them.
UPDATE sessions SET session_type =
  CASE WHEN participation_mode = 'identified' THEN 'quiz' ELSE 'poll' END
WHERE session_type = 'poll' AND participation_mode = 'identified';

ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_type_consistency;
ALTER TABLE sessions ADD CONSTRAINT sessions_type_consistency CHECK (
     (session_type = 'poll'     AND participation_mode = 'anonymous'  AND NOT is_scored)
  OR (session_type = 'quiz'     AND participation_mode = 'identified')
  OR (session_type = 'comments' AND participation_mode = 'identified' AND NOT is_scored)
);

-- An image + prompt for a 'comments' session's question row. Unused by poll
-- and quiz questions.
ALTER TABLE questions ADD COLUMN IF NOT EXISTS image_url text;

-- Image uploads for comments sessions: public-read bucket, owners write only
-- under <their uid>/, same shape as session-logos above.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('session-images', 'session-images', true, 5242880,
        ARRAY['image/png','image/jpeg','image/webp','image/gif'])
ON CONFLICT (id) DO UPDATE SET public = true, file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS "session_images_owner_insert" ON storage.objects;
CREATE POLICY "session_images_owner_insert" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK ((select public.is_organizer()) AND bucket_id = 'session-images' AND (storage.foldername(name))[1] = (select auth.uid())::text);
DROP POLICY IF EXISTS "session_images_owner_update" ON storage.objects;
CREATE POLICY "session_images_owner_update" ON storage.objects FOR UPDATE TO authenticated
  USING ((select public.is_organizer()) AND bucket_id = 'session-images' AND (storage.foldername(name))[1] = (select auth.uid())::text);
DROP POLICY IF EXISTS "session_images_owner_delete" ON storage.objects;
CREATE POLICY "session_images_owner_delete" ON storage.objects FOR DELETE TO authenticated
  USING ((select public.is_organizer()) AND bucket_id = 'session-images' AND (storage.foldername(name))[1] = (select auth.uid())::text);

-- Comments: free-text responses to an image+prompt question, from named
-- (identified) participants only. Like votes, this table is never read
-- directly by attendees - it holds participant_id, and a direct SELECT policy
-- would let anyone correlate a named person's comments. All attendee access
-- goes through the two SECURITY DEFINER functions below.
CREATE TABLE IF NOT EXISTS comments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  question_id uuid NOT NULL REFERENCES questions(id) ON DELETE CASCADE,
  participant_id uuid NOT NULL REFERENCES participants(id) ON DELETE CASCADE,
  body text NOT NULL CHECK (char_length(btrim(body)) BETWEEN 1 AND 500),
  created_at timestamptz DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_comments_question ON comments(question_id, created_at DESC);

ALTER TABLE comments ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can manage comments in their sessions" ON comments;
CREATE POLICY "Users can manage comments in their sessions" ON comments
  FOR ALL USING (
    EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = comments.question_id
      AND s.owner_id = auth.uid()
    )
  );

-- submit_comment: validates the participant's token, that the question
-- belongs to their own session, the body length, and - when the presenter is
-- driving the session - that this question is the one currently on screen.
-- That last check is stricter than the plain "Anyone can vote" insert path:
-- a comment cannot be backdated onto a question the room has moved past.
CREATE OR REPLACE FUNCTION public.submit_comment(
  p_join_token text,
  p_question_id uuid,
  p_body text
)
RETURNS TABLE (comment_id uuid, created_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_session public.sessions%ROWTYPE;
  v_question public.questions%ROWTYPE;
  v_body text := btrim(coalesce(p_body, ''));
  v_index integer;
  v_id uuid;
  v_created timestamptz;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown participant';
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_participant.session_id;
  IF NOT FOUND OR v_session.is_active = false THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;
  IF v_session.session_type <> 'comments' THEN
    RAISE EXCEPTION 'This session does not accept comments';
  END IF;

  SELECT * INTO v_question FROM public.questions
   WHERE id = p_question_id AND session_id = v_session.id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'That image does not belong to this session';
  END IF;

  IF char_length(v_body) < 1 OR char_length(v_body) > 500 THEN
    RAISE EXCEPTION 'A comment must be between 1 and 500 characters';
  END IF;

  -- Presenter-driven session: only the question currently on screen accepts
  -- comments. Self-paced sessions (current_question_index IS NULL) accept a
  -- comment on any of the session's own questions.
  --
  -- The position must be computed over ALL of the session's questions before
  -- filtering to p_question_id - filtering first would leave a one-row set,
  -- where row_number() always returns 1 (index 0) regardless of the
  -- question's real order, making every image past the first fail this check.
  IF v_session.current_question_index IS NOT NULL THEN
    SELECT sub.idx INTO v_index FROM (
      SELECT id, (row_number() OVER (ORDER BY order_index) - 1) AS idx
      FROM public.questions WHERE session_id = v_session.id
    ) sub WHERE sub.id = p_question_id;

    IF v_index IS DISTINCT FROM v_session.current_question_index THEN
      RAISE EXCEPTION 'This image is not currently open for comments';
    END IF;
  END IF;

  INSERT INTO public.comments (question_id, participant_id, body)
  VALUES (p_question_id, v_participant.id, v_body)
  RETURNING id, comments.created_at INTO v_id, v_created;

  RETURN QUERY SELECT v_id, v_created;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_comment(text, uuid, text) FROM public;
GRANT EXECUTE ON FUNCTION public.submit_comment(text, uuid, text) TO anon, authenticated;

-- get_comments: the session owner's live wall, with each comment attributed
-- to its author's display name. Unlike get_vote_counts (a public aggregate),
-- this returns attributed text, so it is owner-only - the DB, not just the
-- protected /present route, is what actually stops another attendee from
-- calling this RPC directly and dumping everyone's comments.
CREATE OR REPLACE FUNCTION public.get_comments(p_session_id uuid, p_question_id uuid DEFAULT NULL)
RETURNS TABLE (
  comment_id uuid,
  comment_question_id uuid,
  comment_body text,
  author_name text,
  comment_created_at timestamptz
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT c.id, c.question_id, c.body,
         coalesce(p.name, p.external_id, 'Anonymous'), c.created_at
  FROM public.comments c
  JOIN public.questions q ON q.id = c.question_id
  JOIN public.participants p ON p.id = c.participant_id
  WHERE q.session_id = p_session_id
    AND (p_question_id IS NULL OR c.question_id = p_question_id)
    AND public.is_organizer()
    AND EXISTS (
      SELECT 1 FROM public.sessions s
      WHERE s.id = p_session_id AND s.owner_id = auth.uid()
    )
  ORDER BY c.created_at DESC;
$$;

REVOKE ALL ON FUNCTION public.get_comments(uuid, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_comments(uuid, uuid) TO anon, authenticated;

-- get_own_comments: a participant's own comments on one image, keyed by their
-- join token - the attendee-facing counterpart to get_comments, exposing no
-- other participant's name or text.
CREATE OR REPLACE FUNCTION public.get_own_comments(p_join_token text, p_question_id uuid)
RETURNS TABLE (comment_id uuid, comment_body text, comment_created_at timestamptz)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT c.id, c.body, c.created_at
  FROM public.comments c
  JOIN public.participants p ON p.id = c.participant_id
  WHERE p.join_token = p_join_token
    AND c.question_id = p_question_id
  ORDER BY c.created_at DESC;
$$;

REVOKE ALL ON FUNCTION public.get_own_comments(text, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_own_comments(text, uuid) TO anon, authenticated;

-- Presenter's comment wall subscribes live; realtime respects RLS, and
-- comments has no attendee SELECT policy, so only the owner receives events.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (
       SELECT 1 FROM pg_publication_tables
       WHERE pubname = 'supabase_realtime'
         AND schemaname = 'public'
         AND tablename = 'comments'
     )
  THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE comments;
  END IF;
END $$;

-- ============================================================================
-- 18. AI assistant usage metering
-- ============================================================================

-- The /api/assistant endpoint spends real money per call, and any signed-up
-- user can reach it, so usage is metered per user. There is no Redis and no
-- service-role key in this project, so the counter lives in Postgres and is
-- read through the caller's own RLS-bound client.
CREATE TABLE IF NOT EXISTS ai_usage (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_ai_usage_user_time ON ai_usage(user_id, created_at DESC);

ALTER TABLE ai_usage ENABLE ROW LEVEL SECURITY;

-- Users may only see and record their own usage. A user cannot read anyone
-- else's counter, and cannot insert a row attributed to another user, so the
-- limit cannot be evaded by writing rows as someone else.
DROP POLICY IF EXISTS "Users can view their own AI usage" ON ai_usage;
CREATE POLICY "Users can view their own AI usage" ON ai_usage FOR SELECT
  TO authenticated USING ((select public.is_organizer()) AND (select auth.uid()) = user_id);

DROP POLICY IF EXISTS "Users can record their own AI usage" ON ai_usage;
CREATE POLICY "Users can record their own AI usage" ON ai_usage FOR INSERT
  TO authenticated WITH CHECK ((select public.is_organizer()) AND (select auth.uid()) = user_id);

-- ============================================================================
-- 19. Every quiz is scored
-- ============================================================================

-- The "Scored quiz" checkbox is gone from the UI: session_type='quiz' now
-- always implies is_scored=true going forward. A quiz that already has votes
-- is left untouched (its points/answer key are frozen by
-- prevent_points_change_after_votes, so it could not be safely turned into a
-- scored quiz retroactively); the app labels those as legacy unscored quizzes.
UPDATE sessions SET is_scored = true
WHERE session_type = 'quiz'
  AND NOT is_scored
  AND NOT EXISTS (
    SELECT 1 FROM votes v
    JOIN questions q ON q.id = v.question_id
    WHERE q.session_id = sessions.id
  );

-- ============================================================================
-- 20. Host-paced quiz: Lock -> Reveal -> Leaderboard
-- ============================================================================

-- A scored quiz is no longer self-paced. The presenter screen drives it like
-- a poll: current_question_index picks the open question, results_revealed
-- gates the reveal step, and this new flag gates the leaderboard step that
-- follows it. A participant's "Answer submitted" locks a choice with no
-- judging; reveal_quiz_question() below judges every locked answer for the
-- open question at once and adds the points, so nothing about correctness or
-- score ever leaks before the host reveals.
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS show_leaderboard boolean NOT NULL DEFAULT false;

-- submit_identified_vote: a scored quiz now only accepts a lock for the
-- question currently open on the presenter screen, before it is revealed,
-- and never judges it - is_correct/awarded_points stay NULL/0 until
-- reveal_quiz_question() runs. A legacy unscored quiz (is_scored=false) is
-- unaffected: it keeps behaving exactly as before this migration.
DROP FUNCTION IF EXISTS public.submit_identified_vote(text, uuid, uuid);

CREATE OR REPLACE FUNCTION public.submit_identified_vote(
  p_join_token text,
  p_question_id uuid,
  p_option_id uuid
)
RETURNS TABLE (
  recorded_option_id uuid,
  recorded boolean,
  is_correct boolean,
  awarded_points integer,
  total_score integer,
  answered_count integer,
  finished_at timestamptz,
  time_up boolean,
  closed boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_session public.sessions%ROWTYPE;
  v_question public.questions%ROWTYPE;
  v_existing public.votes%ROWTYPE;
  v_score integer;
  v_answered integer;
  v_finished timestamptz;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown participant';
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_participant.session_id;
  IF NOT FOUND OR v_session.is_active = false THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.options WHERE id = p_option_id AND question_id = p_question_id
  ) THEN
    RAISE EXCEPTION 'That option does not belong to the question';
  END IF;

  IF v_session.is_scored THEN
    IF v_session.scored_closed THEN
      RETURN QUERY SELECT NULL::uuid, false, NULL::boolean, 0, v_participant.score,
        v_participant.answered_count, v_participant.finished_at, false, true;
      RETURN;
    END IF;

    SELECT * INTO v_question FROM public.questions WHERE id = p_question_id;
    IF v_session.current_question_index IS NULL
       OR v_question.order_index IS DISTINCT FROM v_session.current_question_index
       OR v_session.results_revealed THEN
      RAISE EXCEPTION 'This question is not open for answers';
    END IF;
  END IF;

  -- Locked before: return the stored row and never lock twice.
  SELECT * INTO v_existing FROM public.votes v
   WHERE v.question_id = p_question_id AND v.participant_id = v_participant.id;
  IF FOUND THEN
    RETURN QUERY SELECT v_existing.option_id, false, v_existing.is_correct,
      v_existing.awarded_points, v_participant.score, v_participant.answered_count,
      v_participant.finished_at, false, v_session.scored_closed;
    RETURN;
  END IF;

  INSERT INTO public.votes (option_id, question_id, voter_token, participant_id, is_correct, awarded_points)
  VALUES (p_option_id, p_question_id, v_participant.id::text, v_participant.id, NULL, 0);

  UPDATE public.participants p
     SET answered_count = p.answered_count + 1,
         finished_at = CASE
           WHEN p.finished_at IS NOT NULL THEN p.finished_at
           WHEN p.answered_count + 1 >= (
             SELECT count(*) FROM public.questions q WHERE q.session_id = v_participant.session_id
           ) THEN now()
           ELSE NULL
         END
   WHERE p.id = v_participant.id
  RETURNING p.score, p.answered_count, p.finished_at INTO v_score, v_answered, v_finished;

  RETURN QUERY SELECT p_option_id, true, NULL::boolean, 0, v_score, v_answered, v_finished, false, false;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_identified_vote(text, uuid, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.submit_identified_vote(text, uuid, uuid) TO anon, authenticated;

-- reveal_quiz_question: the host action that judges every locked (unjudged)
-- answer for the currently open question against question_keys, awards
-- points once each, and flips results_revealed. Owner-only. Idempotent - a
-- second call finds no unjudged votes left and does nothing.
CREATE OR REPLACE FUNCTION public.reveal_quiz_question(p_session_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_question_id uuid;
BEGIN
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id <> auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF NOT v_session.is_scored THEN
    RAISE EXCEPTION 'This session is not scored';
  END IF;
  IF v_session.current_question_index IS NULL OR v_session.current_question_index < 0 THEN
    RAISE EXCEPTION 'No question is currently open';
  END IF;

  SELECT id INTO v_question_id FROM public.questions
  WHERE session_id = p_session_id AND order_index = v_session.current_question_index;
  IF v_question_id IS NULL THEN
    RAISE EXCEPTION 'No question at this position';
  END IF;

  WITH judged AS (
    UPDATE public.votes v
    SET is_correct = (k.option_id IS NOT NULL AND k.option_id = v.option_id),
        awarded_points = CASE WHEN k.option_id IS NOT NULL AND k.option_id = v.option_id
                               THEN coalesce(q.points, 0) ELSE 0 END
    FROM public.questions q
    LEFT JOIN public.question_keys k ON k.question_id = q.id
    WHERE v.question_id = v_question_id
      AND q.id = v_question_id
      AND v.is_correct IS NULL
    RETURNING v.participant_id, v.awarded_points
  )
  UPDATE public.participants p
  SET score = p.score + judged.awarded_points,
      finished_at = CASE
        WHEN p.finished_at IS NOT NULL THEN p.finished_at
        WHEN p.answered_count >= (SELECT count(*) FROM public.questions WHERE session_id = p_session_id)
        THEN now() ELSE p.finished_at END
  FROM judged
  WHERE p.id = judged.participant_id;

  UPDATE public.sessions SET results_revealed = true, show_leaderboard = false WHERE id = p_session_id;
END;
$$;

REVOKE ALL ON FUNCTION public.reveal_quiz_question(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.reveal_quiz_question(uuid) TO authenticated;

-- get_question_result: a participant's own correct/wrong + points for one
-- question, visible only once that question has been revealed (its position
-- is before the current one, or it is current and results_revealed is set).
-- Before that, returns no rows - there is nothing to leak.
CREATE OR REPLACE FUNCTION public.get_question_result(p_join_token text, p_question_id uuid)
RETURNS TABLE (
  correct_option_id uuid,
  chosen_option_id uuid,
  is_correct boolean,
  awarded_points integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_session public.sessions%ROWTYPE;
  v_question public.questions%ROWTYPE;
  v_revealed boolean;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN RETURN; END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_participant.session_id;
  SELECT * INTO v_question FROM public.questions WHERE id = p_question_id AND session_id = v_session.id;
  IF NOT FOUND THEN RETURN; END IF;

  v_revealed := v_session.current_question_index IS NOT NULL AND (
    v_question.order_index < v_session.current_question_index
    OR (v_question.order_index = v_session.current_question_index AND v_session.results_revealed)
  );
  IF NOT v_revealed THEN RETURN; END IF;

  RETURN QUERY
  SELECT k.option_id, v.option_id, v.is_correct, coalesce(v.awarded_points, 0)
  FROM (SELECT 1 AS x) dummy
  LEFT JOIN public.question_keys k ON k.question_id = p_question_id
  LEFT JOIN public.votes v ON v.question_id = p_question_id AND v.participant_id = v_participant.id;
END;
$$;

REVOKE ALL ON FUNCTION public.get_question_result(text, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_question_result(text, uuid) TO anon, authenticated;

-- get_vote_counts: for a scored quiz, an option's count only counts votes
-- already judged (is_correct IS NOT NULL) - i.e. only once its question has
-- been revealed - so the split can't hint at the answer beforehand. A poll's
-- counts (is_scored=false) are unaffected.
CREATE OR REPLACE FUNCTION public.get_vote_counts(p_session_id uuid)
RETURNS TABLE (opt_id uuid, q_id uuid, vote_total bigint)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT o.id, q.id, count(v.id) FILTER (WHERE NOT s.is_scored OR v.is_correct IS NOT NULL)
  FROM public.questions q
  JOIN public.sessions s ON s.id = q.session_id
  JOIN public.options o ON o.question_id = q.id
  LEFT JOIN public.votes v ON v.option_id = o.id
  WHERE q.session_id = p_session_id
    AND EXISTS (
      SELECT 1 FROM public.sessions s2
      WHERE s2.id = p_session_id AND s2.is_active = true
    )
  GROUP BY o.id, q.id;
$$;

REVOKE ALL ON FUNCTION public.get_vote_counts(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_vote_counts(uuid) TO anon, authenticated;

-- 20. Treasure Hunt session type
-- The organizer hides QR-coded Clues; whoever scans one reads its message.
-- Clues reuse the `questions` table (text = message, order_index = clue
-- number); no options or scoring apply, and participation is anonymous - like
-- a poll, but its own session_type so every RPC/policy above can tell it
-- apart from a real poll's questions.
ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_session_type_check;
ALTER TABLE sessions ADD CONSTRAINT sessions_session_type_check
  CHECK (session_type IN ('poll', 'quiz', 'comments', 'treasure_hunt'));

ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_type_consistency;
ALTER TABLE sessions ADD CONSTRAINT sessions_type_consistency CHECK (
     (session_type = 'poll'          AND participation_mode = 'anonymous'  AND NOT is_scored)
  OR (session_type = 'quiz'          AND participation_mode = 'identified')
  OR (session_type = 'comments'      AND participation_mode = 'identified' AND NOT is_scored)
  OR (session_type = 'treasure_hunt' AND participation_mode = 'anonymous'  AND NOT is_scored)
);

-- Each clue gets a random, unguessable, permanent token at creation. Never
-- regenerated on edit, so printed QR codes keep working across text edits.
ALTER TABLE questions ADD COLUMN IF NOT EXISTS clue_token text UNIQUE
  DEFAULT encode(extensions.gen_random_bytes(9), 'hex');

-- Optional organizer-facing caption printed with the clue's QR code. Never
-- returned by get_clue(); falls back to "Clue #N" in the UI when null.
ALTER TABLE questions ADD COLUMN IF NOT EXISTS clue_label text;

-- Attendees never select `questions` directly for a Treasure Hunt (that would
-- expose every clue's message and token to anyone who found one). They only
-- ever reach a clue's message through get_clue(), scoped to its own token.
DROP POLICY IF EXISTS "Anyone can view questions for active sessions" ON questions;
CREATE POLICY "Anyone can view questions for active sessions" ON questions
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM sessions
      WHERE sessions.id = questions.session_id
      AND sessions.is_active = true
      AND sessions.session_type <> 'treasure_hunt'
    )
  );

-- Public scan endpoint for /h/<token>. Returns only what that one clue's
-- token unlocks - never the session's other clues - and only while the
-- session is active; the message itself is withheld otherwise.
CREATE OR REPLACE FUNCTION public.get_clue(p_token text)
RETURNS TABLE (
  status text,
  clue_message text,
  clue_number integer,
  session_title text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_question public.questions;
  v_session public.sessions;
BEGIN
  SELECT * INTO v_question FROM public.questions WHERE clue_token = p_token;
  IF NOT FOUND THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text, NULL::integer, NULL::text;
    RETURN;
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_question.session_id;
  IF NOT FOUND OR v_session.session_type <> 'treasure_hunt' THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text, NULL::integer, NULL::text;
    RETURN;
  END IF;

  IF NOT v_session.is_active THEN
    RETURN QUERY SELECT 'not_live'::text, NULL::text, v_question.order_index + 1, v_session.title;
    RETURN;
  END IF;

  RETURN QUERY SELECT 'live'::text, v_question.text, v_question.order_index + 1, v_session.title;
END;
$$;

REVOKE ALL ON FUNCTION public.get_clue(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_clue(text) TO anon, authenticated;

-- ============================================================================
-- 21. Rate limiting: anonymous votes and organizer write volume
-- ============================================================================

-- Anonymous votes used to be a raw INSERT allowed by "Anyone can vote"
-- (WITH CHECK (true)) with a client-generated voter_token, so nothing stopped
-- votes into inactive sessions, closed questions, or mismatched options, or a
-- script minting tokens. They now go through submit_anonymous_vote, which
-- validates the vote and caps votes per network per question.
ALTER TABLE votes ADD COLUMN IF NOT EXISTS voter_ip_hash text;
CREATE INDEX IF NOT EXISTS idx_votes_question_ip ON votes(question_id, voter_ip_hash);

CREATE OR REPLACE FUNCTION public.submit_anonymous_vote(
  p_voter_token text,
  p_question_id uuid,
  p_option_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  -- Per question, per network. Generous on purpose: a whole room on one
  -- conference Wi-Fi shares a single IP. It stops scripted stuffing, not crowds.
  c_ip_cap CONSTANT integer := 300;
  v_session public.sessions%ROWTYPE;
  v_question public.questions%ROWTYPE;
  v_index integer;
  v_ip text;
  v_ip_hash text;
BEGIN
  IF p_voter_token IS NULL OR char_length(p_voter_token) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'Invalid voter token';
  END IF;

  SELECT * INTO v_question FROM public.questions WHERE id = p_question_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown question';
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_question.session_id;
  IF NOT FOUND OR v_session.is_active = false THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;
  IF v_session.participation_mode <> 'anonymous' THEN
    RAISE EXCEPTION 'This session requires joining first';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.options WHERE id = p_option_id AND question_id = p_question_id
  ) THEN
    RAISE EXCEPTION 'That option does not belong to the question';
  END IF;

  -- Presenter-driven session: only the question on screen accepts votes, and
  -- not once its results are revealed. Self-paced (index IS NULL) accepts any.
  IF v_session.current_question_index IS NOT NULL THEN
    SELECT sub.idx INTO v_index FROM (
      SELECT id, (row_number() OVER (ORDER BY order_index) - 1) AS idx
      FROM public.questions WHERE session_id = v_session.id
    ) sub WHERE sub.id = p_question_id;

    IF v_index IS DISTINCT FROM v_session.current_question_index
       OR v_session.results_revealed THEN
      RAISE EXCEPTION 'This question is not open for votes';
    END IF;
  END IF;

  -- Only a hash of the caller's IP is stored. Absent header (e.g. local dev)
  -- skips the cap rather than failing the vote.
  v_ip := btrim(split_part(
    coalesce(current_setting('request.headers', true)::json ->> 'x-forwarded-for', ''), ',', 1));
  IF v_ip <> '' THEN
    v_ip_hash := md5(v_ip);
    IF (SELECT count(*) FROM public.votes
         WHERE question_id = p_question_id AND voter_ip_hash = v_ip_hash) >= c_ip_cap THEN
      RAISE EXCEPTION 'Too many votes from this network';
    END IF;
  END IF;

  -- A repeat from the same browser is a no-op, matching the old 23505 handling.
  INSERT INTO public.votes (option_id, question_id, voter_token, voter_ip_hash)
  VALUES (p_option_id, p_question_id, p_voter_token, v_ip_hash)
  ON CONFLICT (question_id, voter_token) DO NOTHING;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_anonymous_vote(text, uuid, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.submit_anonymous_vote(text, uuid, uuid) TO anon, authenticated;

-- With RLS on and no INSERT policy, raw inserts are denied: the RPC above is
-- the only way in. An earlier section replaced "Anyone can vote" with the "anonymously"
-- variant, so drop both names.
DROP POLICY IF EXISTS "Anyone can vote" ON votes;
DROP POLICY IF EXISTS "Anyone can vote anonymously" ON votes;

-- Organizer write volume. One editor save writes many rows, so a per-request
-- limit doesn't fit; cap the volume at the table instead.
CREATE OR REPLACE FUNCTION public.limit_sessions_per_hour()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF (SELECT count(*) FROM public.sessions
       WHERE owner_id = NEW.owner_id
         AND created_at > now() - interval '1 hour') >= 30 THEN
    RAISE EXCEPTION 'You have created too many sessions in the last hour. Try again later.';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS limit_sessions_per_hour ON sessions;
CREATE TRIGGER limit_sessions_per_hour
  BEFORE INSERT ON sessions
  FOR EACH ROW EXECUTE FUNCTION public.limit_sessions_per_hour();

CREATE OR REPLACE FUNCTION public.limit_questions_per_session()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF (SELECT count(*) FROM public.questions WHERE session_id = NEW.session_id) >= 200 THEN
    RAISE EXCEPTION 'A session can have at most 200 questions.';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS limit_questions_per_session ON questions;
CREATE TRIGGER limit_questions_per_session
  BEFORE INSERT ON questions
  FOR EACH ROW EXECUTE FUNCTION public.limit_questions_per_session();

-- ============================================================================
-- 22. Quiz Time limit
-- ============================================================================

-- Every Quiz question has a Time limit: how long, from when the host first
-- opens it, it accepts a Lock. Default 20s, organizer-editable within 5-120s.
-- Polls, Comments and Treasure Hunt rows carry the default and ignore it.
ALTER TABLE questions ADD COLUMN IF NOT EXISTS time_limit_seconds integer NOT NULL DEFAULT 20;
ALTER TABLE questions DROP CONSTRAINT IF EXISTS questions_time_limit_range;
ALTER TABLE questions ADD CONSTRAINT questions_time_limit_range
  CHECK (time_limit_seconds BETWEEN 5 AND 120);

-- The Time limit freezes with points once a question has been answered, so
-- the window can't be rewritten under a running quiz.
CREATE OR REPLACE FUNCTION public.prevent_points_change_after_votes()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.points IS DISTINCT FROM OLD.points
     AND EXISTS (SELECT 1 FROM public.votes v WHERE v.question_id = NEW.id)
  THEN
    RAISE EXCEPTION 'Question points cannot change after voting has started';
  END IF;
  IF NEW.time_limit_seconds IS DISTINCT FROM OLD.time_limit_seconds
     AND EXISTS (SELECT 1 FROM public.votes v WHERE v.question_id = NEW.id)
  THEN
    RAISE EXCEPTION 'Question Time limit cannot change after voting has started';
  END IF;
  RETURN NEW;
END;
$$;

-- ============================================================================
-- 23. Quiz question clock and Lock deadline
-- ============================================================================

-- The moment the host FIRST opened a question. Stamped once by the trigger
-- below and never moved, so restarting to the lobby and reopening a question
-- can't hand anyone extra time. NULL for questions opened before this shipped,
-- which therefore have no deadline.
ALTER TABLE questions ADD COLUMN IF NOT EXISTS opened_at timestamptz;

-- The presenter advances a quiz by updating current_question_index straight
-- from the browser, so the stamp has to be a trigger. It matches the question
-- the same way reveal_quiz_question() and the Lock RPC do (order_index).
CREATE OR REPLACE FUNCTION public.stamp_question_opened_at()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.questions q
     SET opened_at = now()
   WHERE q.session_id = NEW.id
     AND q.order_index = NEW.current_question_index
     AND q.opened_at IS NULL;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.stamp_question_opened_at() FROM public;

DROP TRIGGER IF EXISTS stamp_question_opened_at ON sessions;
CREATE TRIGGER stamp_question_opened_at AFTER UPDATE OF current_question_index ON sessions
  FOR EACH ROW
  WHEN (NEW.is_scored
        AND NEW.current_question_index IS NOT NULL
        AND NEW.current_question_index >= 0
        AND NEW.current_question_index IS DISTINCT FROM OLD.current_question_index)
  EXECUTE FUNCTION public.stamp_question_opened_at();

-- submit_identified_vote: as section 20, plus the deadline. A Lock arriving
-- after opened_at + the question's Time limit + 1s grace is refused with
-- time_up = true and stores nothing. A repeat Lock still returns the stored
-- row, even after the deadline.
CREATE OR REPLACE FUNCTION public.submit_identified_vote(
  p_join_token text,
  p_question_id uuid,
  p_option_id uuid
)
RETURNS TABLE (
  recorded_option_id uuid,
  recorded boolean,
  is_correct boolean,
  awarded_points integer,
  total_score integer,
  answered_count integer,
  finished_at timestamptz,
  time_up boolean,
  closed boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  -- Covers network latency between a phone's last tap and the server.
  c_grace CONSTANT interval := interval '1 second';
  v_participant public.participants%ROWTYPE;
  v_session public.sessions%ROWTYPE;
  v_question public.questions%ROWTYPE;
  v_existing public.votes%ROWTYPE;
  v_score integer;
  v_answered integer;
  v_finished timestamptz;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown participant';
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_participant.session_id;
  IF NOT FOUND OR v_session.is_active = false THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.options WHERE id = p_option_id AND question_id = p_question_id
  ) THEN
    RAISE EXCEPTION 'That option does not belong to the question';
  END IF;

  IF v_session.is_scored THEN
    IF v_session.scored_closed THEN
      RETURN QUERY SELECT NULL::uuid, false, NULL::boolean, 0, v_participant.score,
        v_participant.answered_count, v_participant.finished_at, false, true;
      RETURN;
    END IF;

    SELECT * INTO v_question FROM public.questions WHERE id = p_question_id;
    IF v_session.current_question_index IS NULL
       OR v_question.order_index IS DISTINCT FROM v_session.current_question_index
       OR v_session.results_revealed THEN
      RAISE EXCEPTION 'This question is not open for answers';
    END IF;
  END IF;

  -- Locked before: return the stored row and never lock twice.
  SELECT * INTO v_existing FROM public.votes v
   WHERE v.question_id = p_question_id AND v.participant_id = v_participant.id;
  IF FOUND THEN
    RETURN QUERY SELECT v_existing.option_id, false, v_existing.is_correct,
      v_existing.awarded_points, v_participant.score, v_participant.answered_count,
      v_participant.finished_at, false, v_session.scored_closed;
    RETURN;
  END IF;

  -- Past the Time limit: refuse. Questions with no open time have no deadline.
  IF v_session.is_scored
     AND v_question.opened_at IS NOT NULL
     AND now() > v_question.opened_at + make_interval(secs => v_question.time_limit_seconds) + c_grace
  THEN
    RETURN QUERY SELECT NULL::uuid, false, NULL::boolean, 0, v_participant.score,
      v_participant.answered_count, v_participant.finished_at, true, false;
    RETURN;
  END IF;

  INSERT INTO public.votes (option_id, question_id, voter_token, participant_id, is_correct, awarded_points)
  VALUES (p_option_id, p_question_id, v_participant.id::text, v_participant.id, NULL, 0);

  UPDATE public.participants p
     SET answered_count = p.answered_count + 1,
         finished_at = CASE
           WHEN p.finished_at IS NOT NULL THEN p.finished_at
           WHEN p.answered_count + 1 >= (
             SELECT count(*) FROM public.questions q WHERE q.session_id = v_participant.session_id
           ) THEN now()
           ELSE NULL
         END
   WHERE p.id = v_participant.id
  RETURNING p.score, p.answered_count, p.finished_at INTO v_score, v_answered, v_finished;

  RETURN QUERY SELECT p_option_id, true, NULL::boolean, 0, v_score, v_answered, v_finished, false, false;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_identified_vote(text, uuid, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.submit_identified_vote(text, uuid, uuid) TO anon, authenticated;

-- ============================================================================
-- 24. Quiz Response-time Tiebreak
-- ============================================================================

-- Score stays flat points. Speed only breaks ties: Participants on the same
-- Score rank by lowest cumulative Response time (Lock minus the question's
-- first open, capped at its Time limit; a missed question counts the full
-- limit). Accrued once per question, at Reveal.
ALTER TABLE questions ADD COLUMN IF NOT EXISTS revealed_at timestamptz;
ALTER TABLE participants ADD COLUMN IF NOT EXISTS total_response_ms bigint NOT NULL DEFAULT 0;

-- A late joiner starts as if they missed every question already revealed.
-- Done as a trigger so join_session's rejoin/upsert logic stays untouched.
CREATE OR REPLACE FUNCTION public.seed_participant_response_ms()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.sessions s WHERE s.id = NEW.session_id AND s.is_scored) THEN
    SELECT coalesce(sum(q.time_limit_seconds * 1000), 0) INTO NEW.total_response_ms
      FROM public.questions q
     WHERE q.session_id = NEW.session_id
       AND q.revealed_at IS NOT NULL
       AND q.opened_at IS NOT NULL;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.seed_participant_response_ms() FROM public;

DROP TRIGGER IF EXISTS seed_participant_response_ms ON participants;
CREATE TRIGGER seed_participant_response_ms BEFORE INSERT ON participants
  FOR EACH ROW EXECUTE FUNCTION public.seed_participant_response_ms();

-- reveal_quiz_question: as section 20 (judges every locked answer, awards
-- points once each), plus the Response-time accrual. The accrual is guarded by
-- revealed_at IS NULL so a repeat Reveal, or a restart and reopen followed by
-- another Reveal, never adds time twice. A question with no open time (opened
-- before this shipped) adds nothing for anyone.
CREATE OR REPLACE FUNCTION public.reveal_quiz_question(p_session_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_question public.questions%ROWTYPE;
BEGIN
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id <> auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF NOT v_session.is_scored THEN
    RAISE EXCEPTION 'This session is not scored';
  END IF;
  IF v_session.current_question_index IS NULL OR v_session.current_question_index < 0 THEN
    RAISE EXCEPTION 'No question is currently open';
  END IF;

  SELECT * INTO v_question FROM public.questions
  WHERE session_id = p_session_id AND order_index = v_session.current_question_index;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'No question at this position';
  END IF;

  WITH judged AS (
    UPDATE public.votes v
    SET is_correct = (k.option_id IS NOT NULL AND k.option_id = v.option_id),
        awarded_points = CASE WHEN k.option_id IS NOT NULL AND k.option_id = v.option_id
                               THEN coalesce(q.points, 0) ELSE 0 END
    FROM public.questions q
    LEFT JOIN public.question_keys k ON k.question_id = q.id
    WHERE v.question_id = v_question.id
      AND q.id = v_question.id
      AND v.is_correct IS NULL
    RETURNING v.participant_id, v.awarded_points
  )
  UPDATE public.participants p
  SET score = p.score + judged.awarded_points,
      finished_at = CASE
        WHEN p.finished_at IS NOT NULL THEN p.finished_at
        WHEN p.answered_count >= (SELECT count(*) FROM public.questions WHERE session_id = p_session_id)
        THEN now() ELSE p.finished_at END
  FROM judged
  WHERE p.id = judged.participant_id;

  IF v_question.revealed_at IS NULL THEN
    IF v_question.opened_at IS NOT NULL THEN
      UPDATE public.participants p
         SET total_response_ms = p.total_response_ms + coalesce(
               (SELECT least(
                         greatest(0, round(extract(epoch FROM v.created_at - v_question.opened_at) * 1000)),
                         v_question.time_limit_seconds * 1000
                       )::bigint
                  FROM public.votes v
                 WHERE v.question_id = v_question.id AND v.participant_id = p.id),
               v_question.time_limit_seconds * 1000)
       WHERE p.session_id = p_session_id;
    END IF;
    UPDATE public.questions SET revealed_at = now() WHERE id = v_question.id;
  END IF;

  UPDATE public.sessions SET results_revealed = true, show_leaderboard = false WHERE id = p_session_id;
END;
$$;

REVOKE ALL ON FUNCTION public.reveal_quiz_question(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.reveal_quiz_question(uuid) TO authenticated;

-- get_leaderboard: ranked by Score, then lowest cumulative Response time,
-- compared to the millisecond - exactly equal values share a rank. A Legacy
-- (unscored) quiz keeps ordering ties by when each finished. Now also returns
-- total_response_ms so a view can explain a tie.
DROP FUNCTION IF EXISTS public.get_leaderboard(uuid);
CREATE FUNCTION public.get_leaderboard(p_session_id uuid)
RETURNS TABLE (
  participant_id uuid,
  display_name text,
  score integer,
  answered_count integer,
  finished_at timestamptz,
  rank bigint,
  total_response_ms bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT sub.id, sub.display_name, sub.score, sub.answered_count, sub.finished_at, sub.rnk, sub.total_response_ms
  FROM (
    SELECT p.id,
           coalesce(p.name, p.external_id, 'Player') AS display_name,
           p.score,
           p.answered_count,
           p.finished_at,
           p.total_response_ms,
           rank() OVER (
             ORDER BY p.score DESC,
                      p.total_response_ms ASC,
                      CASE WHEN s.is_scored THEN NULL ELSE p.finished_at END ASC NULLS LAST
           ) AS rnk
    FROM public.participants p
    JOIN public.sessions s ON s.id = p.session_id
    WHERE p.session_id = p_session_id
  ) sub
  WHERE EXISTS (
    SELECT 1 FROM public.sessions s
    WHERE s.id = p_session_id AND s.is_active = true AND s.is_scored = true
  )
  ORDER BY sub.rnk;
$$;

REVOKE ALL ON FUNCTION public.get_leaderboard(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_leaderboard(uuid) TO anon, authenticated;

-- get_participant_standing: the participant's own rank follows the same rule.
CREATE OR REPLACE FUNCTION public.get_participant_standing(p_join_token text)
RETURNS TABLE (total_score integer, participant_rank bigint, total_participants bigint, answered_count integer, finished_at timestamptz)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p.score, r.rnk, r.total, p.answered_count, p.finished_at
  FROM public.participants p
  JOIN (
    SELECT p2.id,
           rank() OVER (
             ORDER BY p2.score DESC,
                      p2.total_response_ms ASC,
                      CASE WHEN s.is_scored THEN NULL ELSE p2.finished_at END ASC NULLS LAST
           ) AS rnk,
           count(*) OVER () AS total
    FROM public.participants p2
    JOIN public.sessions s ON s.id = p2.session_id
    WHERE p2.session_id = (SELECT session_id FROM public.participants WHERE join_token = p_join_token)
  ) r ON r.id = p.id
  WHERE p.join_token = p_join_token;
$$;

REVOKE ALL ON FUNCTION public.get_participant_standing(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_participant_standing(text) TO anon, authenticated;

-- ============================================================================
-- 25. Wheel of Fortune session type
-- ============================================================================
-- Also shipped as docs/migrations/2026-10-07-wheel-of-fortune.sql.
--
-- A wheel session is identified (name required, no ID), never scored. Each
-- attendee who joins is put on the wheel as a joined Entry; the organizer may
-- add manual Entries. The organizer Spins: the SERVER picks one active Entry
-- uniformly at random and records a Spin. Phones never read Entries - only the
-- latest Pick, through a join-token-scoped read.

-- ---- session type ----------------------------------------------------------
ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_session_type_check;
ALTER TABLE sessions ADD CONSTRAINT sessions_session_type_check
  CHECK (session_type IN ('poll', 'quiz', 'comments', 'treasure_hunt', 'wheel'));

ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_type_consistency;
ALTER TABLE sessions ADD CONSTRAINT sessions_type_consistency CHECK (
     (session_type = 'poll'          AND participation_mode = 'anonymous'  AND NOT is_scored)
  OR (session_type = 'quiz'          AND participation_mode = 'identified')
  OR (session_type = 'comments'      AND participation_mode = 'identified' AND NOT is_scored)
  OR (session_type = 'treasure_hunt' AND participation_mode = 'anonymous'  AND NOT is_scored)
  OR (session_type = 'wheel'         AND participation_mode = 'identified' AND NOT is_scored
                                     AND identity_requires_name AND NOT identity_requires_id)
);

-- ---- Entries ---------------------------------------------------------------
-- One row per Entry on the wheel. removed_at NULL = active.
CREATE TABLE IF NOT EXISTS wheel_entries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  participant_id uuid REFERENCES participants(id) ON DELETE CASCADE,
  label text NOT NULL CHECK (char_length(label) BETWEEN 1 AND 24),
  kind text NOT NULL CHECK (kind IN ('joined', 'manual')),
  removed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((kind = 'joined') = (participant_id IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS idx_wheel_entries_session ON wheel_entries(session_id);
CREATE UNIQUE INDEX IF NOT EXISTS idx_wheel_entries_participant
  ON wheel_entries(participant_id) WHERE participant_id IS NOT NULL;

-- ---- Spins -----------------------------------------------------------------
-- One row per Spin. entry_id goes NULL if the Entry row is ever deleted; the
-- label snapshot keeps the history honest either way.
CREATE TABLE IF NOT EXISTS wheel_spins (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  entry_id uuid REFERENCES wheel_entries(id) ON DELETE SET NULL,
  label text NOT NULL,
  removed boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  resolved_at timestamptz
);
-- resolved_at: set when the organizer chose remove or keep for this Pick. Null on
-- Spins from before the column existed; only a session's LATEST Spin can be pending.
ALTER TABLE wheel_spins ADD COLUMN IF NOT EXISTS resolved_at timestamptz;
CREATE INDEX IF NOT EXISTS idx_wheel_spins_session ON wheel_spins(session_id, created_at DESC);

-- ---- RLS: organizer reads; every write goes through the RPCs below ----------
ALTER TABLE wheel_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE wheel_spins ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Organizers can view their wheel entries" ON wheel_entries;
CREATE POLICY "Organizers can view their wheel entries" ON wheel_entries FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM sessions s WHERE s.id = wheel_entries.session_id AND s.owner_id = auth.uid()));

DROP POLICY IF EXISTS "Organizers can view their wheel spins" ON wheel_spins;
CREATE POLICY "Organizers can view their wheel spins" ON wheel_spins FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM sessions s WHERE s.id = wheel_spins.session_id AND s.owner_id = auth.uid()));

-- ---- Joining puts the Participant on the wheel -----------------------------
-- A trigger, so join_session's rejoin/upsert logic stays untouched. Raising
-- here rolls the Participant insert back, so an over-long name leaves nothing.
CREATE OR REPLACE FUNCTION public.add_joined_wheel_entry()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.sessions s WHERE s.id = NEW.session_id AND s.session_type = 'wheel') THEN
    IF char_length(NEW.name) > 24 THEN
      RAISE EXCEPTION 'A name can be at most 24 characters';
    END IF;
    INSERT INTO public.wheel_entries (session_id, participant_id, label, kind)
    VALUES (NEW.session_id, NEW.id, NEW.name, 'joined');
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.add_joined_wheel_entry() FROM public;

DROP TRIGGER IF EXISTS add_joined_wheel_entry ON participants;
CREATE TRIGGER add_joined_wheel_entry AFTER INSERT ON participants
  FOR EACH ROW EXECUTE FUNCTION public.add_joined_wheel_entry();

-- ---- Entry management (organizer only) -------------------------------------
-- add_wheel_entries: one path for a single add and a bulk paste. Trims, drops
-- blank lines, truncates to 24 characters. Returns how many Entries it added.
CREATE OR REPLACE FUNCTION public.add_wheel_entries(p_session_id uuid, p_labels text[])
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_added integer;
BEGIN
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type <> 'wheel' THEN
    RAISE EXCEPTION 'This session is not a Wheel of Fortune';
  END IF;

  WITH cleaned AS (
    SELECT left(btrim(l.label), 24) AS label, l.ord
      FROM unnest(coalesce(p_labels, '{}'::text[])) WITH ORDINALITY AS l(label, ord)
     WHERE btrim(coalesce(l.label, '')) <> ''
  ), ins AS (
    INSERT INTO public.wheel_entries (session_id, label, kind, created_at)
    SELECT p_session_id, c.label, 'manual', clock_timestamp() + c.ord * interval '1 microsecond'
      FROM cleaned c ORDER BY c.ord
    RETURNING 1
  )
  SELECT count(*) INTO v_added FROM ins;
  RETURN v_added;
END;
$$;

REVOKE ALL ON FUNCTION public.add_wheel_entries(uuid, text[]) FROM public;
GRANT EXECUTE ON FUNCTION public.add_wheel_entries(uuid, text[]) TO authenticated;

-- remove_wheel_entry / restore_wheel_entry: flip removed_at. Past Spins keep
-- their label snapshot, so removal never rewrites history.
CREATE OR REPLACE FUNCTION public.remove_wheel_entry(p_entry_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
BEGIN
  PERFORM 1 FROM public.wheel_entries e
    JOIN public.sessions s ON s.id = e.session_id
   WHERE e.id = p_entry_id AND s.owner_id = auth.uid();
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  UPDATE public.wheel_entries SET removed_at = coalesce(removed_at, now()) WHERE id = p_entry_id;
END;
$$;

REVOKE ALL ON FUNCTION public.remove_wheel_entry(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.remove_wheel_entry(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.restore_wheel_entry(p_entry_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
BEGIN
  PERFORM 1 FROM public.wheel_entries e
    JOIN public.sessions s ON s.id = e.session_id
   WHERE e.id = p_entry_id AND s.owner_id = auth.uid();
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  UPDATE public.wheel_entries SET removed_at = NULL WHERE id = p_entry_id;
END;
$$;

REVOKE ALL ON FUNCTION public.restore_wheel_entry(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.restore_wheel_entry(uuid) TO authenticated;

-- ---- Spin ------------------------------------------------------------------
-- The SERVER chooses the Pick: uniformly at random among the Entries active at
-- this moment, recorded before the presenter animates, so the draw is fair and
-- survives a reload. Needs at least 2 active Entries.
CREATE OR REPLACE FUNCTION public.spin_wheel(p_session_id uuid)
RETURNS TABLE (spin_id uuid, entry_id uuid, label text, created_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_entry public.wheel_entries%ROWTYPE;
  v_active integer;
BEGIN
  -- Locks the session row so two simultaneous Spins are serialised.
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id FOR UPDATE;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type <> 'wheel' THEN
    RAISE EXCEPTION 'This session is not a Wheel of Fortune';
  END IF;

  SELECT count(*) INTO v_active FROM public.wheel_entries e
   WHERE e.session_id = p_session_id AND e.removed_at IS NULL;
  IF v_active < 2 THEN
    RAISE EXCEPTION 'Add at least 2 entries before spinning';
  END IF;

  SELECT * INTO v_entry FROM public.wheel_entries e
   WHERE e.session_id = p_session_id AND e.removed_at IS NULL
   ORDER BY random() LIMIT 1;

  RETURN QUERY
    INSERT INTO public.wheel_spins AS w (session_id, entry_id, label)
    VALUES (p_session_id, v_entry.id, v_entry.label)
    RETURNING w.id, w.entry_id, w.label, w.created_at;
END;
$$;

REVOKE ALL ON FUNCTION public.spin_wheel(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.spin_wheel(uuid) TO authenticated;

-- resolve_wheel_pick: the organizer's choice after a Spin. Remove takes the
-- Pick's Entry off the wheel and marks the Spin; keep changes nothing to the
-- wheel. Both stamp resolved_at. Refused if already resolved, if the Spin is not
-- the session's latest, or if the session is not a wheel.
CREATE OR REPLACE FUNCTION public.resolve_wheel_pick(p_spin_id uuid, p_remove boolean)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_spin public.wheel_spins%ROWTYPE;
  v_session public.sessions%ROWTYPE;
  v_latest uuid;
BEGIN
  SELECT s.* INTO v_session FROM public.sessions s
   WHERE s.id = (SELECT w.session_id FROM public.wheel_spins w WHERE w.id = p_spin_id)
     AND s.owner_id = auth.uid()
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type <> 'wheel' THEN
    RAISE EXCEPTION 'This session is not a Wheel of Fortune';
  END IF;
  SELECT * INTO v_spin FROM public.wheel_spins w WHERE w.id = p_spin_id;
  IF v_spin.resolved_at IS NOT NULL THEN
    RAISE EXCEPTION 'This Pick has already been resolved';
  END IF;
  SELECT w.id INTO v_latest FROM public.wheel_spins w
   WHERE w.session_id = v_spin.session_id
   ORDER BY w.created_at DESC, w.id DESC LIMIT 1;
  IF v_latest IS DISTINCT FROM p_spin_id THEN
    RAISE EXCEPTION 'Only the latest Spin can be resolved';
  END IF;
  IF p_remove IS TRUE THEN
    UPDATE public.wheel_entries SET removed_at = coalesce(removed_at, now()) WHERE id = v_spin.entry_id;
    UPDATE public.wheel_spins SET removed = true WHERE id = p_spin_id;
  END IF;
  UPDATE public.wheel_spins SET resolved_at = now() WHERE id = p_spin_id;
END;
$$;

REVOKE ALL ON FUNCTION public.resolve_wheel_pick(uuid, boolean) FROM public;
GRANT EXECUTE ON FUNCTION public.resolve_wheel_pick(uuid, boolean) TO authenticated;

-- ---- Reset -----------------------------------------------------------------
-- Clears the Spin history and puts every Entry back on the wheel. Participants
-- (and their joined Entries) stay, so the same room can play again.
CREATE OR REPLACE FUNCTION public.reset_wheel(p_session_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type <> 'wheel' THEN
    RAISE EXCEPTION 'This session is not a Wheel of Fortune';
  END IF;
  DELETE FROM public.wheel_spins WHERE session_id = p_session_id;
  UPDATE public.wheel_entries SET removed_at = NULL
   WHERE session_id = p_session_id AND removed_at IS NOT NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.reset_wheel(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.reset_wheel(uuid) TO authenticated;

-- ---- Session type lock -----------------------------------------------------
-- As before (votes lock the type), plus: a wheel session counts Spins as
-- responses. The type changes freely until the first Spin and unlocks again
-- once no Spins remain (after Reset).
CREATE OR REPLACE FUNCTION public.prevent_identity_change_after_votes()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF (NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored
      OR NEW.score_time_limit_seconds IS DISTINCT FROM OLD.score_time_limit_seconds)
     AND EXISTS (
       SELECT 1 FROM public.votes v
       JOIN public.questions q ON q.id = v.question_id
       WHERE q.session_id = NEW.id
     )
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after voting has started';
  END IF;

  -- Wheel -> Comments changes no flag above, so the type itself is checked.
  IF (NEW.session_type IS DISTINCT FROM OLD.session_type
      OR NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored)
     AND EXISTS (SELECT 1 FROM public.wheel_spins w WHERE w.session_id = NEW.id)
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after the wheel has been spun';
  END IF;
  RETURN NEW;
END;
$$;

-- ---- Phone read ------------------------------------------------------------
-- The latest Pick that is older than 7 seconds (the presenter's wheel animation
-- is 5s, so a phone never reveals a Pick early), scoped by join token. Returns
-- no row when there is no such Spin. A newer Spin is ignored until it ages in,
-- so the phone keeps showing the previous Pick meanwhile.
-- Never exposes the Entry list or anyone else's identity beyond the Pick's
-- label, which the whole room sees on the presenter screen anyway.
CREATE OR REPLACE FUNCTION public.get_wheel_latest_pick(p_join_token text)
RETURNS TABLE (spin_id uuid, label text, picked_at timestamptz, is_you boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown participant';
  END IF;

  RETURN QUERY
    SELECT w.id, w.label, w.created_at,
           coalesce(w.entry_id = (SELECT e.id FROM public.wheel_entries e
                                   WHERE e.participant_id = v_participant.id), false)
      FROM public.wheel_spins w
     WHERE w.session_id = v_participant.session_id
       AND w.created_at <= clock_timestamp() - interval '7 seconds'
     ORDER BY w.created_at DESC, w.id DESC
     LIMIT 1;
END;
$$;

REVOKE ALL ON FUNCTION public.get_wheel_latest_pick(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_wheel_latest_pick(text) TO anon, authenticated;

-- ============================================================================
-- 26. Close entries and host removal
-- ============================================================================

-- The host's "close entries" switch. Quiz and Comments: nobody new can join
-- (a device that already joined keeps playing). Poll has no join step, so the
-- same flag closes voting for everyone. Manual only, reopenable.
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS entries_closed boolean NOT NULL DEFAULT false;

-- join_session: as section 2, plus the closed check. A rejoin that presents a
-- join token already stored for this session still resolves, so a reload on a
-- phone that is already in keeps working while entries are closed.
CREATE OR REPLACE FUNCTION public.join_session(
  p_session_id uuid,
  p_name text,
  p_external_id text,
  p_join_token text
)
RETURNS TABLE (participant_id uuid, participant_name text, participant_external_id text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_name text := nullif(btrim(coalesce(p_name, '')), '');
  v_external text := nullif(btrim(coalesce(p_external_id, '')), '');
  v_id uuid;
BEGIN
  SELECT * INTO v_session FROM public.sessions
   WHERE id = p_session_id AND is_active = true;

  IF NOT FOUND OR v_session.participation_mode <> 'identified' THEN
    RAISE EXCEPTION 'This session is not accepting identified participants';
  END IF;
  IF v_session.identity_requires_name AND v_name IS NULL THEN
    RAISE EXCEPTION 'A name is required to join';
  END IF;
  IF v_session.identity_requires_id AND v_external IS NULL THEN
    RAISE EXCEPTION 'An ID is required to join';
  END IF;
  IF p_join_token IS NULL OR btrim(p_join_token) = '' THEN
    RAISE EXCEPTION 'A join token is required';
  END IF;

  IF v_session.entries_closed AND NOT EXISTS (
    SELECT 1 FROM public.participants
     WHERE session_id = p_session_id AND join_token = p_join_token
  ) THEN
    RAISE EXCEPTION 'Entries are closed for this session';
  END IF;

  IF v_external IS NOT NULL THEN
    -- Same-token rule as before: a rejoin with the same external_id must also
    -- present the same join_token, so knowing an ID alone cannot steal it.
    INSERT INTO public.participants (session_id, name, external_id, join_token)
    VALUES (p_session_id, v_name, v_external, p_join_token)
    ON CONFLICT (session_id, external_id) WHERE external_id IS NOT NULL
    DO UPDATE SET name = EXCLUDED.name
      WHERE public.participants.join_token = EXCLUDED.join_token
    RETURNING id INTO v_id;

    IF v_id IS NULL THEN
      RAISE EXCEPTION 'This ID has already joined this session from a different device';
    END IF;
  ELSE
    INSERT INTO public.participants (session_id, name, external_id, join_token)
    VALUES (p_session_id, v_name, NULL, p_join_token)
    RETURNING id INTO v_id;
  END IF;

  RETURN QUERY
    SELECT p.id, p.name, p.external_id FROM public.participants p WHERE p.id = v_id;
END;
$$;

REVOKE ALL ON FUNCTION public.join_session(uuid, text, text, text) FROM public;
GRANT EXECUTE ON FUNCTION public.join_session(uuid, text, text, text) TO anon, authenticated;

-- submit_anonymous_vote: as section 21, plus "Voting is closed" for a Poll
-- whose host closed entries. A repeat vote is refused too - nothing gets in.
CREATE OR REPLACE FUNCTION public.submit_anonymous_vote(
  p_voter_token text,
  p_question_id uuid,
  p_option_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  -- Per question, per network. Generous on purpose: a whole room on one
  -- conference Wi-Fi shares a single IP. It stops scripted stuffing, not crowds.
  c_ip_cap CONSTANT integer := 300;
  v_session public.sessions%ROWTYPE;
  v_question public.questions%ROWTYPE;
  v_index integer;
  v_ip text;
  v_ip_hash text;
BEGIN
  IF p_voter_token IS NULL OR char_length(p_voter_token) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'Invalid voter token';
  END IF;

  SELECT * INTO v_question FROM public.questions WHERE id = p_question_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown question';
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_question.session_id;
  IF NOT FOUND OR v_session.is_active = false THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;
  IF v_session.participation_mode <> 'anonymous' THEN
    RAISE EXCEPTION 'This session requires joining first';
  END IF;
  IF v_session.entries_closed THEN
    RAISE EXCEPTION 'Voting is closed';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.options WHERE id = p_option_id AND question_id = p_question_id
  ) THEN
    RAISE EXCEPTION 'That option does not belong to the question';
  END IF;

  -- Presenter-driven session: only the question on screen accepts votes, and
  -- not once its results are revealed. Self-paced (index IS NULL) accepts any.
  IF v_session.current_question_index IS NOT NULL THEN
    SELECT sub.idx INTO v_index FROM (
      SELECT id, (row_number() OVER (ORDER BY order_index) - 1) AS idx
      FROM public.questions WHERE session_id = v_session.id
    ) sub WHERE sub.id = p_question_id;

    IF v_index IS DISTINCT FROM v_session.current_question_index
       OR v_session.results_revealed THEN
      RAISE EXCEPTION 'This question is not open for votes';
    END IF;
  END IF;

  -- Only a hash of the caller's IP is stored. Absent header (e.g. local dev)
  -- skips the cap rather than failing the vote.
  v_ip := btrim(split_part(
    coalesce(current_setting('request.headers', true)::json ->> 'x-forwarded-for', ''), ',', 1));
  IF v_ip <> '' THEN
    v_ip_hash := md5(v_ip);
    IF (SELECT count(*) FROM public.votes
         WHERE question_id = p_question_id AND voter_ip_hash = v_ip_hash) >= c_ip_cap THEN
      RAISE EXCEPTION 'Too many votes from this network';
    END IF;
  END IF;

  -- A repeat from the same browser is a no-op, matching the old 23505 handling.
  INSERT INTO public.votes (option_id, question_id, voter_token, voter_ip_hash)
  VALUES (p_option_id, p_question_id, p_voter_token, v_ip_hash)
  ON CONFLICT (question_id, voter_token) DO NOTHING;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_anonymous_vote(text, uuid, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.submit_anonymous_vote(text, uuid, uuid) TO anon, authenticated;

-- participant_exists: lets a phone find out the host removed it. Returns only
-- a boolean for the caller's own join token, so it leaks nothing.
CREATE OR REPLACE FUNCTION public.participant_exists(p_join_token text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.participants WHERE join_token = p_join_token);
$$;

REVOKE ALL ON FUNCTION public.participant_exists(text) FROM public;
GRANT EXECUTE ON FUNCTION public.participant_exists(text) TO anon, authenticated;

-- remove_participant: the host kicks a Participant out of a Quiz or Comments
-- session. Hard delete; their votes/comments cascade and the Leaderboard
-- re-ranks without them. They may rejoin while entries are open.
CREATE OR REPLACE FUNCTION public.remove_participant(p_participant_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  SELECT s.* INTO v_session
    FROM public.participants p
    JOIN public.sessions s ON s.id = p.session_id
   WHERE p.id = p_participant_id;

  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Participant not found';
  END IF;
  IF v_session.session_type NOT IN ('quiz', 'comments') THEN
    RAISE EXCEPTION 'Participants can only be removed from a quiz or comments session';
  END IF;

  DELETE FROM public.participants WHERE id = p_participant_id;
END;
$$;

REVOKE ALL ON FUNCTION public.remove_participant(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.remove_participant(uuid) TO authenticated;

-- delete_comment: the host removes one Comment. Hard delete.
CREATE OR REPLACE FUNCTION public.delete_comment(p_comment_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_owner uuid;
BEGIN
  SELECT s.owner_id INTO v_owner
    FROM public.comments c
    JOIN public.questions q ON q.id = c.question_id
    JOIN public.sessions s ON s.id = q.session_id
   WHERE c.id = p_comment_id;

  IF NOT FOUND OR v_owner IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Comment not found';
  END IF;

  DELETE FROM public.comments WHERE id = p_comment_id;
END;
$$;

REVOKE ALL ON FUNCTION public.delete_comment(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.delete_comment(uuid) TO authenticated;

-- ============================================================================
-- 27. Clear responses
-- ============================================================================

-- The host's "Clear" action wipes what the audience produced (Participants,
-- Votes, Comments, joined wheel Entries, Spins) and keeps what the host
-- authored (Questions, Options, images, answer keys, manual wheel Entries,
-- theme and settings). responses_cleared_at lets open phones tell a Clear
-- apart from an individual removal: after a Clear they quietly return to the
-- join form (or, in a Poll, to an open question) instead of a "removed" screen.
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS responses_cleared_at timestamptz;

-- get_clearable_counts: what a Clear would delete, for the confirm dialog.
CREATE OR REPLACE FUNCTION public.get_clearable_counts(p_session_id uuid)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  RETURN json_build_object(
    'participants', (SELECT count(*) FROM public.participants WHERE session_id = p_session_id),
    'votes', (SELECT count(*) FROM public.votes v
                JOIN public.questions q ON q.id = v.question_id
               WHERE q.session_id = p_session_id),
    'comments', (SELECT count(*) FROM public.comments c
                   JOIN public.questions q ON q.id = c.question_id
                  WHERE q.session_id = p_session_id),
    'spins', (SELECT count(*) FROM public.wheel_spins WHERE session_id = p_session_id)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_clearable_counts(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_clearable_counts(uuid) TO authenticated;

-- clear_session_responses: the Clear itself. Hard delete, one transaction.
-- Votes go first so the scored-quiz structure locks are already lifted.
-- A quiz is also rewound to not-started; the other settings are untouched.
CREATE OR REPLACE FUNCTION public.clear_session_responses(p_session_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type = 'treasure_hunt' THEN
    RAISE EXCEPTION 'A treasure hunt has no responses to clear';
  END IF;

  DELETE FROM public.votes
   WHERE question_id IN (SELECT id FROM public.questions WHERE session_id = p_session_id);
  DELETE FROM public.wheel_spins WHERE session_id = p_session_id;
  -- Cascades to comments, identified votes and joined wheel Entries.
  DELETE FROM public.participants WHERE session_id = p_session_id;

  UPDATE public.wheel_entries SET removed_at = NULL
   WHERE session_id = p_session_id AND removed_at IS NOT NULL;

  IF v_session.is_scored THEN
    UPDATE public.questions SET opened_at = NULL, revealed_at = NULL
     WHERE session_id = p_session_id;
    UPDATE public.sessions
       SET current_question_index = CASE WHEN current_question_index IS NULL THEN NULL ELSE -1 END,
           results_revealed = false,
           show_leaderboard = false,
           scored_closed = false
     WHERE id = p_session_id;
  END IF;

  UPDATE public.sessions SET responses_cleared_at = now() WHERE id = p_session_id;
END;
$$;

REVOKE ALL ON FUNCTION public.clear_session_responses(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.clear_session_responses(uuid) TO authenticated;

-- ============================================================================
-- 28. Join limit
-- ============================================================================

-- An optional cap on how many Participants may join a session (the Wheel of
-- Fortune form exposes it). NULL means no limit. Manual Wheel Entries are not
-- Participants and never count.
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS max_participants integer;
ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_max_participants_positive;
ALTER TABLE sessions ADD CONSTRAINT sessions_max_participants_positive
  CHECK (max_participants IS NULL OR max_participants > 0);

-- join_session: as section 26, plus the limit. The session row is locked so two
-- concurrent joins cannot both take the last slot. Unlike closed entries, a
-- full session refuses every join_session call, known token or not: that call
-- always inserts a new Participant. A phone that already joined keeps playing
-- from its stored Participant, which never calls join_session again.
CREATE OR REPLACE FUNCTION public.join_session(
  p_session_id uuid,
  p_name text,
  p_external_id text,
  p_join_token text
)
RETURNS TABLE (participant_id uuid, participant_name text, participant_external_id text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_name text := nullif(btrim(coalesce(p_name, '')), '');
  v_external text := nullif(btrim(coalesce(p_external_id, '')), '');
  v_id uuid;
  v_known boolean;
BEGIN
  SELECT * INTO v_session FROM public.sessions
   WHERE id = p_session_id AND is_active = true
   FOR UPDATE;

  IF NOT FOUND OR v_session.participation_mode <> 'identified' THEN
    RAISE EXCEPTION 'This session is not accepting identified participants';
  END IF;
  IF v_session.identity_requires_name AND v_name IS NULL THEN
    RAISE EXCEPTION 'A name is required to join';
  END IF;
  IF v_session.identity_requires_id AND v_external IS NULL THEN
    RAISE EXCEPTION 'An ID is required to join';
  END IF;
  IF p_join_token IS NULL OR btrim(p_join_token) = '' THEN
    RAISE EXCEPTION 'A join token is required';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.participants
     WHERE session_id = p_session_id AND join_token = p_join_token
  ) INTO v_known;

  IF v_session.entries_closed AND NOT v_known THEN
    RAISE EXCEPTION 'Entries are closed for this session';
  END IF;

  IF v_session.max_participants IS NOT NULL AND
     (SELECT count(*) FROM public.participants WHERE session_id = p_session_id)
       >= v_session.max_participants THEN
    RAISE EXCEPTION 'This session is full';
  END IF;

  IF v_external IS NOT NULL THEN
    -- Same-token rule as before: a rejoin with the same external_id must also
    -- present the same join_token, so knowing an ID alone cannot steal it.
    INSERT INTO public.participants (session_id, name, external_id, join_token)
    VALUES (p_session_id, v_name, v_external, p_join_token)
    ON CONFLICT (session_id, external_id) WHERE external_id IS NOT NULL
    DO UPDATE SET name = EXCLUDED.name
      WHERE public.participants.join_token = EXCLUDED.join_token
    RETURNING id INTO v_id;

    IF v_id IS NULL THEN
      RAISE EXCEPTION 'This ID has already joined this session from a different device';
    END IF;
  ELSE
    INSERT INTO public.participants (session_id, name, external_id, join_token)
    VALUES (p_session_id, v_name, NULL, p_join_token)
    RETURNING id INTO v_id;
  END IF;

  RETURN QUERY
    SELECT p.id, p.name, p.external_id FROM public.participants p WHERE p.id = v_id;
END;
$$;

REVOKE ALL ON FUNCTION public.join_session(uuid, text, text, text) FROM public;
GRANT EXECUTE ON FUNCTION public.join_session(uuid, text, text, text) TO anon, authenticated;

-- ============================================================================
-- 29. Round-by-round quiz format
-- ============================================================================

-- A Quiz has one of two formats. Classic keeps the cumulative Leaderboard.
-- Round-by-round ranks each question on its own (only Participants who got it
-- right, fastest first) and never adds anything up. Everything else about a
-- Quiz - join, Lock, Reveal, Time limit - is shared.
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS quiz_format text NOT NULL DEFAULT 'classic';
ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_quiz_format_check;
ALTER TABLE sessions ADD CONSTRAINT sessions_quiz_format_check
  CHECK (quiz_format IN ('classic', 'round_by_round'));
ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_round_by_round_requires_quiz;
ALTER TABLE sessions ADD CONSTRAINT sessions_round_by_round_requires_quiz
  CHECK (quiz_format = 'classic' OR (session_type = 'quiz' AND is_scored));

-- Session type lock: as section 25, plus the format freezes with the first
-- Answer, like the type and the Time limit.
CREATE OR REPLACE FUNCTION public.prevent_identity_change_after_votes()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF (NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored
      OR NEW.score_time_limit_seconds IS DISTINCT FROM OLD.score_time_limit_seconds
      OR NEW.quiz_format IS DISTINCT FROM OLD.quiz_format)
     AND EXISTS (
       SELECT 1 FROM public.votes v
       JOIN public.questions q ON q.id = v.question_id
       WHERE q.session_id = NEW.id
     )
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after voting has started';
  END IF;

  -- Wheel -> Comments changes no flag above, so the type itself is checked.
  IF (NEW.session_type IS DISTINCT FROM OLD.session_type
      OR NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored)
     AND EXISTS (SELECT 1 FROM public.wheel_spins w WHERE w.session_id = NEW.id)
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after the wheel has been spun';
  END IF;
  RETURN NEW;
END;
$$;

-- round_board_rows: every correct Answer to a revealed question of a
-- Round-by-round quiz, ranked within its question by Response time (Lock minus
-- first open, capped at the Time limit; exactly equal times share a rank).
-- Internal: no grant, reached only through the SECURITY DEFINER readers below.
CREATE OR REPLACE FUNCTION public.round_board_rows(p_session_id uuid)
RETURNS TABLE (
  question_id uuid,
  participant_id uuid,
  display_name text,
  response_ms bigint,
  rank bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT t.question_id, t.participant_id, t.display_name, t.response_ms,
         rank() OVER (PARTITION BY t.question_id ORDER BY t.response_ms)
  FROM (
    SELECT q.id AS question_id,
           p.id AS participant_id,
           coalesce(p.name, p.external_id, 'Player') AS display_name,
           least(
             greatest(0, round(extract(epoch FROM v.created_at - q.opened_at) * 1000)),
             q.time_limit_seconds * 1000
           )::bigint AS response_ms
    FROM public.votes v
    JOIN public.questions q ON q.id = v.question_id
    JOIN public.participants p ON p.id = v.participant_id
    JOIN public.sessions s ON s.id = q.session_id
    WHERE q.session_id = p_session_id
      AND q.revealed_at IS NOT NULL
      AND q.opened_at IS NOT NULL
      AND v.is_correct = true
      AND s.is_active = true
      AND s.is_scored = true
      AND s.quiz_format = 'round_by_round'
  ) t;
$$;

REVOKE ALL ON FUNCTION public.round_board_rows(uuid) FROM public;

-- get_question_leaderboard: the board for one revealed question. Empty before
-- Reveal, for a Classic quiz, and when nobody got it right.
CREATE OR REPLACE FUNCTION public.get_question_leaderboard(p_session_id uuid, p_question_id uuid)
RETURNS TABLE (
  participant_id uuid,
  display_name text,
  response_ms bigint,
  rank bigint,
  correct_count bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.participant_id, b.display_name, b.response_ms, b.rank, count(*) OVER ()
  FROM public.round_board_rows(p_session_id) b
  WHERE b.question_id = p_question_id
  ORDER BY b.rank, b.display_name;
$$;

REVOKE ALL ON FUNCTION public.get_question_leaderboard(uuid, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_question_leaderboard(uuid, uuid) TO anon, authenticated;

-- get_round_recap: one row per revealed question, in order, with its fastest
-- correct Participant(s). A question nobody got right has empty winner arrays.
-- Winners are only the rank-1 rows; there is deliberately no running tally.
CREATE OR REPLACE FUNCTION public.get_round_recap(p_session_id uuid)
RETURNS TABLE (
  question_id uuid,
  order_index integer,
  question_text text,
  winner_ids uuid[],
  winner_names text[],
  winner_ms bigint,
  correct_count bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT q.id,
         q.order_index,
         q.text,
         coalesce(array_agg(b.participant_id ORDER BY b.display_name) FILTER (WHERE b.rank = 1), '{}'),
         coalesce(array_agg(b.display_name ORDER BY b.display_name) FILTER (WHERE b.rank = 1), '{}'),
         min(b.response_ms),
         count(b.participant_id)
  FROM public.questions q
  JOIN public.sessions s ON s.id = q.session_id
  LEFT JOIN public.round_board_rows(p_session_id) b ON b.question_id = q.id
  WHERE q.session_id = p_session_id
    AND q.revealed_at IS NOT NULL
    AND s.is_active = true
    AND s.is_scored = true
    AND s.quiz_format = 'round_by_round'
  GROUP BY q.id, q.order_index, q.text
  ORDER BY q.order_index;
$$;

REVOKE ALL ON FUNCTION public.get_round_recap(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_round_recap(uuid) TO anon, authenticated;

-- ============================================================================
-- 30. Rentals: Super admin and time-boxed organizer access (Grants)
-- ============================================================================

-- Super admin is separate from Organizer: its own table of emails with no
-- policies (invisible and unwritable from the browser), answered by a
-- SECURITY DEFINER predicate. Managed from the backend (psql), never the app.
CREATE TABLE IF NOT EXISTS super_admins (
  email text PRIMARY KEY CHECK (email = lower(email)),
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE super_admins ENABLE ROW LEVEL SECURITY;
-- Deliberately no policies.

INSERT INTO super_admins (email) VALUES ('anick8ak@gmail.com')
ON CONFLICT (email) DO NOTHING;

CREATE OR REPLACE FUNCTION public.is_super_admin()
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.super_admins s
    JOIN auth.users u ON lower(u.email) = s.email
    WHERE u.id = auth.uid()
  );
$$;

REVOKE ALL ON FUNCTION public.is_super_admin() FROM public;
GRANT EXECUTE ON FUNCTION public.is_super_admin() TO anon, authenticated;

-- A Grant is a row of the organizer allowlist. starts_at defaults to now() and
-- existing rows keep the migration time, so they are already started. A null
-- expires_at never expires, a null revoked_at is not revoked, a null
-- ai_allowance is unlimited. Renewal edits the dates in place.
ALTER TABLE allowed_emails ADD COLUMN IF NOT EXISTS starts_at timestamptz NOT NULL DEFAULT now();
ALTER TABLE allowed_emails ADD COLUMN IF NOT EXISTS expires_at timestamptz;
ALTER TABLE allowed_emails ADD COLUMN IF NOT EXISTS revoked_at timestamptz;
ALTER TABLE allowed_emails ADD COLUMN IF NOT EXISTS ai_allowance integer
  CHECK (ai_allowance IS NULL OR ai_allowance >= 0);

-- How long an Organizer keeps working after a Grant ends, so a live event that
-- runs late is not cut off. Expiry only: revocation never gets a grace.
CREATE OR REPLACE FUNCTION public.organizer_grace()
RETURNS interval
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$ SELECT interval '6 hours' $$;

-- The access state of an account: admin, active, upcoming, expired, revoked
-- or none. 'active' includes the grace window. Not callable by clients (it
-- takes any user id); the predicates and RPCs below are the interface.
CREATE OR REPLACE FUNCTION public.organizer_state_for(p_user uuid)
RETURNS text
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT CASE
    WHEN p_user IS NULL THEN 'none'
    WHEN EXISTS (
      SELECT 1 FROM public.super_admins s
      JOIN auth.users u ON lower(u.email) = s.email
      WHERE u.id = p_user
    ) THEN 'admin'
    ELSE coalesce((
      SELECT CASE
        WHEN a.revoked_at IS NOT NULL THEN 'revoked'
        WHEN a.starts_at > now() THEN 'upcoming'
        WHEN a.expires_at IS NULL OR now() < a.expires_at + public.organizer_grace() THEN 'active'
        ELSE 'expired'
      END
      FROM public.allowed_emails a
      JOIN auth.users u ON lower(u.email) = a.email
      WHERE u.id = p_user
    ), 'none')
  END;
$$;

REVOKE ALL ON FUNCTION public.organizer_state_for(uuid) FROM public, anon, authenticated;

-- AI calls a user has made inside their Grant window: from the Grant start to
-- its end, open-ended without one. All calls for an account with no Grant.
-- Moving the dates moves the window, which restarts the count.
CREATE OR REPLACE FUNCTION public.ai_calls_in_window(p_user uuid)
RETURNS integer
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT count(*)::integer
  FROM public.ai_usage au
  LEFT JOIN auth.users u ON u.id = au.user_id
  LEFT JOIN public.allowed_emails a ON a.email = lower(u.email)
  WHERE au.user_id = p_user
    AND (a.email IS NULL OR (
      au.created_at >= a.starts_at
      AND (a.expires_at IS NULL OR au.created_at <= a.expires_at)
    ));
$$;

REVOKE ALL ON FUNCTION public.ai_calls_in_window(uuid) FROM public, anon, authenticated;

-- Organizer predicate: a Super admin, or a Grant that is not revoked, has
-- started, and has no end or an end within the grace. Every Organizer
-- capability already routes through this one function.
CREATE OR REPLACE FUNCTION public.is_organizer()
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT public.organizer_state_for(auth.uid()) IN ('admin', 'active');
$$;

REVOKE ALL ON FUNCTION public.is_organizer() FROM public;
GRANT EXECUTE ON FUNCTION public.is_organizer() TO anon, authenticated;

-- What the dashboard, middleware and /pending read, so the UI never derives
-- access from raw dates. One row for the caller: state, Grant start and end,
-- AI calls used in the Grant window and the AI allowance (null = unlimited).
CREATE OR REPLACE FUNCTION public.organizer_access_status()
RETURNS TABLE (state text, starts_at timestamptz, expires_at timestamptz, ai_used integer, ai_allowance integer)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT
    public.organizer_state_for(auth.uid()),
    a.starts_at,
    a.expires_at,
    CASE WHEN auth.uid() IS NULL THEN 0 ELSE public.ai_calls_in_window(auth.uid()) END,
    CASE WHEN public.organizer_state_for(auth.uid()) = 'admin' THEN NULL ELSE a.ai_allowance END
  FROM (SELECT 1) one
  LEFT JOIN auth.users u ON u.id = auth.uid()
  LEFT JOIN public.allowed_emails a ON a.email = lower(u.email);
$$;

REVOKE ALL ON FUNCTION public.organizer_access_status() FROM public;
GRANT EXECUTE ON FUNCTION public.organizer_access_status() TO anon, authenticated;

-- Grants and Leads are Super admin only. Policies are the real gate; the
-- /admin route guard is UX. There is no service-role key in this project.
DROP POLICY IF EXISTS "Super admins manage Grants" ON allowed_emails;
CREATE POLICY "Super admins manage Grants" ON allowed_emails FOR ALL
  TO authenticated USING ((select public.is_super_admin()))
  WITH CHECK ((select public.is_super_admin()));

DROP POLICY IF EXISTS "Super admins read Leads" ON leads;
CREATE POLICY "Super admins read Leads" ON leads FOR SELECT
  TO authenticated USING ((select public.is_super_admin()));

-- Grant list for /admin, joined with account data. Refuses non-Super-admins.
CREATE OR REPLACE FUNCTION public.admin_list_grants()
RETURNS TABLE (
  email text, note text, created_at timestamptz,
  starts_at timestamptz, expires_at timestamptz, revoked_at timestamptz,
  ai_allowance integer, status text,
  session_count integer, ai_used integer, last_sign_in_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
#variable_conflict use_column
BEGIN
  IF NOT public.is_super_admin() THEN
    RAISE EXCEPTION 'not authorized' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT a.email, a.note, a.created_at,
         a.starts_at, a.expires_at, a.revoked_at,
         a.ai_allowance,
         CASE
           WHEN a.revoked_at IS NOT NULL THEN 'revoked'
           WHEN a.starts_at > now() THEN 'upcoming'
           WHEN a.expires_at IS NULL OR now() < a.expires_at + public.organizer_grace() THEN 'active'
           ELSE 'expired'
         END,
         coalesce((SELECT count(*)::integer FROM public.sessions s WHERE s.owner_id = u.id), 0),
         CASE WHEN u.id IS NULL THEN 0 ELSE public.ai_calls_in_window(u.id) END,
         u.last_sign_in_at
  FROM public.allowed_emails a
  LEFT JOIN auth.users u ON lower(u.email) = a.email
  ORDER BY a.created_at DESC, a.email;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_list_grants() FROM public;
GRANT EXECUTE ON FUNCTION public.admin_list_grants() TO authenticated;

-- ============================================================================
-- 31. Rentals soft lock
-- ============================================================================

-- A lapsed owner (Grant expired past the grace, or revoked) is soft-locked:
-- they keep read access to their own Sessions and results, but every write,
-- presenter RPC and storage write needs an Organizer, and their attendees are
-- refused with a neutral "closed" message. Nothing is deleted.

-- Does the owner of a session currently have access? Ownerless sessions (the
-- seeded samples) stay open. An owner inside the grace counts as active.
-- Server-side only: it takes any user id, so clients cannot call it.
CREATE OR REPLACE FUNCTION public.owner_has_access(p_owner uuid)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT p_owner IS NULL
      OR public.organizer_state_for(p_owner) IN ('admin', 'active');
$$;

REVOKE ALL ON FUNCTION public.owner_has_access(uuid) FROM public, anon, authenticated;

-- What the attendee vote page asks, so it can say "This session is closed"
-- without learning anything about expiry or billing. True when the session's
-- owner has access (or the session does not exist or has no owner).
CREATE OR REPLACE FUNCTION public.session_owner_has_access(p_session_id uuid)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT public.owner_has_access(
    (SELECT s.owner_id FROM public.sessions s WHERE s.id = p_session_id)
  );
$$;

REVOKE ALL ON FUNCTION public.session_owner_has_access(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.session_owner_has_access(uuid) TO anon, authenticated;

-- Owner policies split into a read side (owner only, no Organizer needed) and
-- a write side (owner and Organizer). Permissive policies are OR-ed, so the
-- old FOR ALL policies are dropped first.

-- Sessions
DROP POLICY IF EXISTS "Users can manage their own sessions" ON sessions;
DROP POLICY IF EXISTS "Owners can view their own sessions" ON sessions;
CREATE POLICY "Owners can view their own sessions" ON sessions
  FOR SELECT USING (auth.uid() = owner_id);
DROP POLICY IF EXISTS "Organizers can create their own sessions" ON sessions;
CREATE POLICY "Organizers can create their own sessions" ON sessions
  FOR INSERT WITH CHECK ((select public.is_organizer()) AND auth.uid() = owner_id);
DROP POLICY IF EXISTS "Organizers can update their own sessions" ON sessions;
CREATE POLICY "Organizers can update their own sessions" ON sessions
  FOR UPDATE USING ((select public.is_organizer()) AND auth.uid() = owner_id)
  WITH CHECK ((select public.is_organizer()) AND auth.uid() = owner_id);
DROP POLICY IF EXISTS "Organizers can delete their own sessions" ON sessions;
CREATE POLICY "Organizers can delete their own sessions" ON sessions
  FOR DELETE USING ((select public.is_organizer()) AND auth.uid() = owner_id);

-- Questions
DROP POLICY IF EXISTS "Users can manage questions in their sessions" ON questions;
DROP POLICY IF EXISTS "Owners can view questions in their sessions" ON questions;
CREATE POLICY "Owners can view questions in their sessions" ON questions
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM sessions
      WHERE sessions.id = questions.session_id
      AND sessions.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can insert questions in their sessions" ON questions;
CREATE POLICY "Organizers can insert questions in their sessions" ON questions
  FOR INSERT WITH CHECK (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM sessions
      WHERE sessions.id = questions.session_id
      AND sessions.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can update questions in their sessions" ON questions;
CREATE POLICY "Organizers can update questions in their sessions" ON questions
  FOR UPDATE USING (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM sessions
      WHERE sessions.id = questions.session_id
      AND sessions.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can delete questions in their sessions" ON questions;
CREATE POLICY "Organizers can delete questions in their sessions" ON questions
  FOR DELETE USING (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM sessions
      WHERE sessions.id = questions.session_id
      AND sessions.owner_id = auth.uid()
    )
  );

-- Options
DROP POLICY IF EXISTS "Users can manage options in their sessions" ON options;
DROP POLICY IF EXISTS "Owners can view options in their sessions" ON options;
CREATE POLICY "Owners can view options in their sessions" ON options
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM questions
      JOIN sessions ON sessions.id = questions.session_id
      WHERE questions.id = options.question_id
      AND sessions.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can insert options in their sessions" ON options;
CREATE POLICY "Organizers can insert options in their sessions" ON options
  FOR INSERT WITH CHECK (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM questions
      JOIN sessions ON sessions.id = questions.session_id
      WHERE questions.id = options.question_id
      AND sessions.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can update options in their sessions" ON options;
CREATE POLICY "Organizers can update options in their sessions" ON options
  FOR UPDATE USING (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM questions
      JOIN sessions ON sessions.id = questions.session_id
      WHERE questions.id = options.question_id
      AND sessions.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can delete options in their sessions" ON options;
CREATE POLICY "Organizers can delete options in their sessions" ON options
  FOR DELETE USING (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM questions
      JOIN sessions ON sessions.id = questions.session_id
      WHERE questions.id = options.question_id
      AND sessions.owner_id = auth.uid()
    )
  );

-- Answer keys
DROP POLICY IF EXISTS "Users can manage question keys in their sessions" ON question_keys;
DROP POLICY IF EXISTS "Owners can view question keys in their sessions" ON question_keys;
CREATE POLICY "Owners can view question keys in their sessions" ON question_keys
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = question_keys.question_id
      AND s.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can insert question keys in their sessions" ON question_keys;
CREATE POLICY "Organizers can insert question keys in their sessions" ON question_keys
  FOR INSERT WITH CHECK (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = question_keys.question_id
      AND s.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can update question keys in their sessions" ON question_keys;
CREATE POLICY "Organizers can update question keys in their sessions" ON question_keys
  FOR UPDATE USING (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = question_keys.question_id
      AND s.owner_id = auth.uid()
    )
  ) WITH CHECK (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = question_keys.question_id
      AND s.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can delete question keys in their sessions" ON question_keys;
CREATE POLICY "Organizers can delete question keys in their sessions" ON question_keys
  FOR DELETE USING (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = question_keys.question_id
      AND s.owner_id = auth.uid()
    )
  );

-- Comments (attendees insert through submit_comment; the owner moderates)
DROP POLICY IF EXISTS "Users can manage comments in their sessions" ON comments;
DROP POLICY IF EXISTS "Owners can view comments in their sessions" ON comments;
CREATE POLICY "Owners can view comments in their sessions" ON comments
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = comments.question_id
      AND s.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can insert comments in their sessions" ON comments;
CREATE POLICY "Organizers can insert comments in their sessions" ON comments
  FOR INSERT WITH CHECK (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = comments.question_id
      AND s.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can update comments in their sessions" ON comments;
CREATE POLICY "Organizers can update comments in their sessions" ON comments
  FOR UPDATE USING (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = comments.question_id
      AND s.owner_id = auth.uid()
    )
  );
DROP POLICY IF EXISTS "Organizers can delete comments in their sessions" ON comments;
CREATE POLICY "Organizers can delete comments in their sessions" ON comments
  FOR DELETE USING (
    (select public.is_organizer()) AND EXISTS (
      SELECT 1 FROM questions q
      JOIN sessions s ON s.id = q.session_id
      WHERE q.id = comments.question_id
      AND s.owner_id = auth.uid()
    )
  );

-- Votes, participants, wheel Entries and Spins already have owner-only SELECT
-- policies and no write policy; they read through the sessions policy above.

-- Owner RPCs: presenter and moderation calls now also need an Organizer.

-- reveal_quiz_question: needs an Organizer.
CREATE OR REPLACE FUNCTION public.reveal_quiz_question(p_session_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_question public.questions%ROWTYPE;
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id <> auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF NOT v_session.is_scored THEN
    RAISE EXCEPTION 'This session is not scored';
  END IF;
  IF v_session.current_question_index IS NULL OR v_session.current_question_index < 0 THEN
    RAISE EXCEPTION 'No question is currently open';
  END IF;

  SELECT * INTO v_question FROM public.questions
  WHERE session_id = p_session_id AND order_index = v_session.current_question_index;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'No question at this position';
  END IF;

  WITH judged AS (
    UPDATE public.votes v
    SET is_correct = (k.option_id IS NOT NULL AND k.option_id = v.option_id),
        awarded_points = CASE WHEN k.option_id IS NOT NULL AND k.option_id = v.option_id
                               THEN coalesce(q.points, 0) ELSE 0 END
    FROM public.questions q
    LEFT JOIN public.question_keys k ON k.question_id = q.id
    WHERE v.question_id = v_question.id
      AND q.id = v_question.id
      AND v.is_correct IS NULL
    RETURNING v.participant_id, v.awarded_points
  )
  UPDATE public.participants p
  SET score = p.score + judged.awarded_points,
      finished_at = CASE
        WHEN p.finished_at IS NOT NULL THEN p.finished_at
        WHEN p.answered_count >= (SELECT count(*) FROM public.questions WHERE session_id = p_session_id)
        THEN now() ELSE p.finished_at END
  FROM judged
  WHERE p.id = judged.participant_id;

  IF v_question.revealed_at IS NULL THEN
    IF v_question.opened_at IS NOT NULL THEN
      UPDATE public.participants p
         SET total_response_ms = p.total_response_ms + coalesce(
               (SELECT least(
                         greatest(0, round(extract(epoch FROM v.created_at - v_question.opened_at) * 1000)),
                         v_question.time_limit_seconds * 1000
                       )::bigint
                  FROM public.votes v
                 WHERE v.question_id = v_question.id AND v.participant_id = p.id),
               v_question.time_limit_seconds * 1000)
       WHERE p.session_id = p_session_id;
    END IF;
    UPDATE public.questions SET revealed_at = now() WHERE id = v_question.id;
  END IF;

  UPDATE public.sessions SET results_revealed = true, show_leaderboard = false WHERE id = p_session_id;
END;
$$;

REVOKE ALL ON FUNCTION public.reveal_quiz_question(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.reveal_quiz_question(uuid) TO authenticated;

-- add_wheel_entries: needs an Organizer.
CREATE OR REPLACE FUNCTION public.add_wheel_entries(p_session_id uuid, p_labels text[])
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_added integer;
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type <> 'wheel' THEN
    RAISE EXCEPTION 'This session is not a Wheel of Fortune';
  END IF;

  WITH cleaned AS (
    SELECT left(btrim(l.label), 24) AS label, l.ord
      FROM unnest(coalesce(p_labels, '{}'::text[])) WITH ORDINALITY AS l(label, ord)
     WHERE btrim(coalesce(l.label, '')) <> ''
  ), ins AS (
    INSERT INTO public.wheel_entries (session_id, label, kind, created_at)
    SELECT p_session_id, c.label, 'manual', clock_timestamp() + c.ord * interval '1 microsecond'
      FROM cleaned c ORDER BY c.ord
    RETURNING 1
  )
  SELECT count(*) INTO v_added FROM ins;
  RETURN v_added;
END;
$$;

REVOKE ALL ON FUNCTION public.add_wheel_entries(uuid, text[]) FROM public;
GRANT EXECUTE ON FUNCTION public.add_wheel_entries(uuid, text[]) TO authenticated;

-- remove_wheel_entry: needs an Organizer.
CREATE OR REPLACE FUNCTION public.remove_wheel_entry(p_entry_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  PERFORM 1 FROM public.wheel_entries e
    JOIN public.sessions s ON s.id = e.session_id
   WHERE e.id = p_entry_id AND s.owner_id = auth.uid();
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  UPDATE public.wheel_entries SET removed_at = coalesce(removed_at, now()) WHERE id = p_entry_id;
END;
$$;

REVOKE ALL ON FUNCTION public.remove_wheel_entry(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.remove_wheel_entry(uuid) TO authenticated;

-- restore_wheel_entry: needs an Organizer.
CREATE OR REPLACE FUNCTION public.restore_wheel_entry(p_entry_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  PERFORM 1 FROM public.wheel_entries e
    JOIN public.sessions s ON s.id = e.session_id
   WHERE e.id = p_entry_id AND s.owner_id = auth.uid();
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  UPDATE public.wheel_entries SET removed_at = NULL WHERE id = p_entry_id;
END;
$$;

REVOKE ALL ON FUNCTION public.restore_wheel_entry(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.restore_wheel_entry(uuid) TO authenticated;

-- spin_wheel: needs an Organizer.
CREATE OR REPLACE FUNCTION public.spin_wheel(p_session_id uuid)
RETURNS TABLE (spin_id uuid, entry_id uuid, label text, created_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_entry public.wheel_entries%ROWTYPE;
  v_active integer;
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  -- Locks the session row so two simultaneous Spins are serialised.
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id FOR UPDATE;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type <> 'wheel' THEN
    RAISE EXCEPTION 'This session is not a Wheel of Fortune';
  END IF;

  SELECT count(*) INTO v_active FROM public.wheel_entries e
   WHERE e.session_id = p_session_id AND e.removed_at IS NULL;
  IF v_active < 2 THEN
    RAISE EXCEPTION 'Add at least 2 entries before spinning';
  END IF;

  SELECT * INTO v_entry FROM public.wheel_entries e
   WHERE e.session_id = p_session_id AND e.removed_at IS NULL
   ORDER BY random() LIMIT 1;

  RETURN QUERY
    INSERT INTO public.wheel_spins AS w (session_id, entry_id, label)
    VALUES (p_session_id, v_entry.id, v_entry.label)
    RETURNING w.id, w.entry_id, w.label, w.created_at;
END;
$$;

REVOKE ALL ON FUNCTION public.spin_wheel(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.spin_wheel(uuid) TO authenticated;

-- resolve_wheel_pick: needs an Organizer.
CREATE OR REPLACE FUNCTION public.resolve_wheel_pick(p_spin_id uuid, p_remove boolean)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_spin public.wheel_spins%ROWTYPE;
  v_session public.sessions%ROWTYPE;
  v_latest uuid;
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  SELECT s.* INTO v_session FROM public.sessions s
   WHERE s.id = (SELECT w.session_id FROM public.wheel_spins w WHERE w.id = p_spin_id)
     AND s.owner_id = auth.uid()
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type <> 'wheel' THEN
    RAISE EXCEPTION 'This session is not a Wheel of Fortune';
  END IF;
  SELECT * INTO v_spin FROM public.wheel_spins w WHERE w.id = p_spin_id;
  IF v_spin.resolved_at IS NOT NULL THEN
    RAISE EXCEPTION 'This Pick has already been resolved';
  END IF;
  SELECT w.id INTO v_latest FROM public.wheel_spins w
   WHERE w.session_id = v_spin.session_id
   ORDER BY w.created_at DESC, w.id DESC LIMIT 1;
  IF v_latest IS DISTINCT FROM p_spin_id THEN
    RAISE EXCEPTION 'Only the latest Spin can be resolved';
  END IF;
  IF p_remove IS TRUE THEN
    UPDATE public.wheel_entries SET removed_at = coalesce(removed_at, now()) WHERE id = v_spin.entry_id;
    UPDATE public.wheel_spins SET removed = true WHERE id = p_spin_id;
  END IF;
  UPDATE public.wheel_spins SET resolved_at = now() WHERE id = p_spin_id;
END;
$$;

REVOKE ALL ON FUNCTION public.resolve_wheel_pick(uuid, boolean) FROM public;
GRANT EXECUTE ON FUNCTION public.resolve_wheel_pick(uuid, boolean) TO authenticated;

-- reset_wheel: needs an Organizer.
CREATE OR REPLACE FUNCTION public.reset_wheel(p_session_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type <> 'wheel' THEN
    RAISE EXCEPTION 'This session is not a Wheel of Fortune';
  END IF;
  DELETE FROM public.wheel_spins WHERE session_id = p_session_id;
  UPDATE public.wheel_entries SET removed_at = NULL
   WHERE session_id = p_session_id AND removed_at IS NOT NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.reset_wheel(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.reset_wheel(uuid) TO authenticated;

-- remove_participant: needs an Organizer.
CREATE OR REPLACE FUNCTION public.remove_participant(p_participant_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  SELECT s.* INTO v_session
    FROM public.participants p
    JOIN public.sessions s ON s.id = p.session_id
   WHERE p.id = p_participant_id;

  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Participant not found';
  END IF;
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type NOT IN ('quiz', 'comments') THEN
    RAISE EXCEPTION 'Participants can only be removed from a quiz or comments session';
  END IF;

  DELETE FROM public.participants WHERE id = p_participant_id;
END;
$$;

REVOKE ALL ON FUNCTION public.remove_participant(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.remove_participant(uuid) TO authenticated;

-- delete_comment: needs an Organizer.
CREATE OR REPLACE FUNCTION public.delete_comment(p_comment_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_owner uuid;
BEGIN
  SELECT s.owner_id INTO v_owner
    FROM public.comments c
    JOIN public.questions q ON q.id = c.question_id
    JOIN public.sessions s ON s.id = q.session_id
   WHERE c.id = p_comment_id;

  IF NOT FOUND OR v_owner IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Comment not found';
  END IF;
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  DELETE FROM public.comments WHERE id = p_comment_id;
END;
$$;

REVOKE ALL ON FUNCTION public.delete_comment(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.delete_comment(uuid) TO authenticated;

-- get_clearable_counts: needs an Organizer.
CREATE OR REPLACE FUNCTION public.get_clearable_counts(p_session_id uuid)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  RETURN json_build_object(
    'participants', (SELECT count(*) FROM public.participants WHERE session_id = p_session_id),
    'votes', (SELECT count(*) FROM public.votes v
                JOIN public.questions q ON q.id = v.question_id
               WHERE q.session_id = p_session_id),
    'comments', (SELECT count(*) FROM public.comments c
                   JOIN public.questions q ON q.id = c.question_id
                  WHERE q.session_id = p_session_id),
    'spins', (SELECT count(*) FROM public.wheel_spins WHERE session_id = p_session_id)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_clearable_counts(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_clearable_counts(uuid) TO authenticated;

-- clear_session_responses: needs an Organizer.
CREATE OR REPLACE FUNCTION public.clear_session_responses(p_session_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type = 'treasure_hunt' THEN
    RAISE EXCEPTION 'A treasure hunt has no responses to clear';
  END IF;

  DELETE FROM public.votes
   WHERE question_id IN (SELECT id FROM public.questions WHERE session_id = p_session_id);
  DELETE FROM public.wheel_spins WHERE session_id = p_session_id;
  -- Cascades to comments, identified votes and joined wheel Entries.
  DELETE FROM public.participants WHERE session_id = p_session_id;

  UPDATE public.wheel_entries SET removed_at = NULL
   WHERE session_id = p_session_id AND removed_at IS NOT NULL;

  IF v_session.is_scored THEN
    UPDATE public.questions SET opened_at = NULL, revealed_at = NULL
     WHERE session_id = p_session_id;
    UPDATE public.sessions
       SET current_question_index = CASE WHEN current_question_index IS NULL THEN NULL ELSE -1 END,
           results_revealed = false,
           show_leaderboard = false,
           scored_closed = false
     WHERE id = p_session_id;
  END IF;

  UPDATE public.sessions SET responses_cleared_at = now() WHERE id = p_session_id;
END;
$$;

REVOKE ALL ON FUNCTION public.clear_session_responses(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.clear_session_responses(uuid) TO authenticated;

-- Attendee paths: refused when the session owner has no access.

CREATE OR REPLACE FUNCTION public.join_session(
  p_session_id uuid,
  p_name text,
  p_external_id text,
  p_join_token text
)
RETURNS TABLE (participant_id uuid, participant_name text, participant_external_id text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_name text := nullif(btrim(coalesce(p_name, '')), '');
  v_external text := nullif(btrim(coalesce(p_external_id, '')), '');
  v_id uuid;
  v_known boolean;
BEGIN
  SELECT * INTO v_session FROM public.sessions
   WHERE id = p_session_id AND is_active = true
   FOR UPDATE;

  IF NOT FOUND OR v_session.participation_mode <> 'identified' THEN
    RAISE EXCEPTION 'This session is not accepting identified participants';
  END IF;
  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RAISE EXCEPTION 'This session is closed';
  END IF;
  IF v_session.identity_requires_name AND v_name IS NULL THEN
    RAISE EXCEPTION 'A name is required to join';
  END IF;
  IF v_session.identity_requires_id AND v_external IS NULL THEN
    RAISE EXCEPTION 'An ID is required to join';
  END IF;
  IF p_join_token IS NULL OR btrim(p_join_token) = '' THEN
    RAISE EXCEPTION 'A join token is required';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.participants
     WHERE session_id = p_session_id AND join_token = p_join_token
  ) INTO v_known;

  IF v_session.entries_closed AND NOT v_known THEN
    RAISE EXCEPTION 'Entries are closed for this session';
  END IF;

  IF v_session.max_participants IS NOT NULL AND
     (SELECT count(*) FROM public.participants WHERE session_id = p_session_id)
       >= v_session.max_participants THEN
    RAISE EXCEPTION 'This session is full';
  END IF;

  IF v_external IS NOT NULL THEN
    -- Same-token rule as before: a rejoin with the same external_id must also
    -- present the same join_token, so knowing an ID alone cannot steal it.
    INSERT INTO public.participants (session_id, name, external_id, join_token)
    VALUES (p_session_id, v_name, v_external, p_join_token)
    ON CONFLICT (session_id, external_id) WHERE external_id IS NOT NULL
    DO UPDATE SET name = EXCLUDED.name
      WHERE public.participants.join_token = EXCLUDED.join_token
    RETURNING id INTO v_id;

    IF v_id IS NULL THEN
      RAISE EXCEPTION 'This ID has already joined this session from a different device';
    END IF;
  ELSE
    INSERT INTO public.participants (session_id, name, external_id, join_token)
    VALUES (p_session_id, v_name, NULL, p_join_token)
    RETURNING id INTO v_id;
  END IF;

  RETURN QUERY
    SELECT p.id, p.name, p.external_id FROM public.participants p WHERE p.id = v_id;
END;
$$;

REVOKE ALL ON FUNCTION public.join_session(uuid, text, text, text) FROM public;
GRANT EXECUTE ON FUNCTION public.join_session(uuid, text, text, text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.submit_anonymous_vote(
  p_voter_token text,
  p_question_id uuid,
  p_option_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  -- Per question, per network. Generous on purpose: a whole room on one
  -- conference Wi-Fi shares a single IP. It stops scripted stuffing, not crowds.
  c_ip_cap CONSTANT integer := 300;
  v_session public.sessions%ROWTYPE;
  v_question public.questions%ROWTYPE;
  v_index integer;
  v_ip text;
  v_ip_hash text;
BEGIN
  IF p_voter_token IS NULL OR char_length(p_voter_token) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'Invalid voter token';
  END IF;

  SELECT * INTO v_question FROM public.questions WHERE id = p_question_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown question';
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_question.session_id;
  IF NOT FOUND OR v_session.is_active = false THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;
  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RAISE EXCEPTION 'This session is closed';
  END IF;
  IF v_session.participation_mode <> 'anonymous' THEN
    RAISE EXCEPTION 'This session requires joining first';
  END IF;
  IF v_session.entries_closed THEN
    RAISE EXCEPTION 'Voting is closed';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.options WHERE id = p_option_id AND question_id = p_question_id
  ) THEN
    RAISE EXCEPTION 'That option does not belong to the question';
  END IF;

  -- Presenter-driven session: only the question on screen accepts votes, and
  -- not once its results are revealed. Self-paced (index IS NULL) accepts any.
  IF v_session.current_question_index IS NOT NULL THEN
    SELECT sub.idx INTO v_index FROM (
      SELECT id, (row_number() OVER (ORDER BY order_index) - 1) AS idx
      FROM public.questions WHERE session_id = v_session.id
    ) sub WHERE sub.id = p_question_id;

    IF v_index IS DISTINCT FROM v_session.current_question_index
       OR v_session.results_revealed THEN
      RAISE EXCEPTION 'This question is not open for votes';
    END IF;
  END IF;

  -- Only a hash of the caller's IP is stored. Absent header (e.g. local dev)
  -- skips the cap rather than failing the vote.
  v_ip := btrim(split_part(
    coalesce(current_setting('request.headers', true)::json ->> 'x-forwarded-for', ''), ',', 1));
  IF v_ip <> '' THEN
    v_ip_hash := md5(v_ip);
    IF (SELECT count(*) FROM public.votes
         WHERE question_id = p_question_id AND voter_ip_hash = v_ip_hash) >= c_ip_cap THEN
      RAISE EXCEPTION 'Too many votes from this network';
    END IF;
  END IF;

  -- A repeat from the same browser is a no-op, matching the old 23505 handling.
  INSERT INTO public.votes (option_id, question_id, voter_token, voter_ip_hash)
  VALUES (p_option_id, p_question_id, p_voter_token, v_ip_hash)
  ON CONFLICT (question_id, voter_token) DO NOTHING;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_anonymous_vote(text, uuid, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.submit_anonymous_vote(text, uuid, uuid) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.submit_identified_vote(
  p_join_token text,
  p_question_id uuid,
  p_option_id uuid
)
RETURNS TABLE (
  recorded_option_id uuid,
  recorded boolean,
  is_correct boolean,
  awarded_points integer,
  total_score integer,
  answered_count integer,
  finished_at timestamptz,
  time_up boolean,
  closed boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  -- Covers network latency between a phone's last tap and the server.
  c_grace CONSTANT interval := interval '1 second';
  v_participant public.participants%ROWTYPE;
  v_session public.sessions%ROWTYPE;
  v_question public.questions%ROWTYPE;
  v_existing public.votes%ROWTYPE;
  v_score integer;
  v_answered integer;
  v_finished timestamptz;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown participant';
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_participant.session_id;
  IF NOT FOUND OR v_session.is_active = false THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;
  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RAISE EXCEPTION 'This session is closed';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.options WHERE id = p_option_id AND question_id = p_question_id
  ) THEN
    RAISE EXCEPTION 'That option does not belong to the question';
  END IF;

  IF v_session.is_scored THEN
    IF v_session.scored_closed THEN
      RETURN QUERY SELECT NULL::uuid, false, NULL::boolean, 0, v_participant.score,
        v_participant.answered_count, v_participant.finished_at, false, true;
      RETURN;
    END IF;

    SELECT * INTO v_question FROM public.questions WHERE id = p_question_id;
    IF v_session.current_question_index IS NULL
       OR v_question.order_index IS DISTINCT FROM v_session.current_question_index
       OR v_session.results_revealed THEN
      RAISE EXCEPTION 'This question is not open for answers';
    END IF;
  END IF;

  -- Locked before: return the stored row and never lock twice.
  SELECT * INTO v_existing FROM public.votes v
   WHERE v.question_id = p_question_id AND v.participant_id = v_participant.id;
  IF FOUND THEN
    RETURN QUERY SELECT v_existing.option_id, false, v_existing.is_correct,
      v_existing.awarded_points, v_participant.score, v_participant.answered_count,
      v_participant.finished_at, false, v_session.scored_closed;
    RETURN;
  END IF;

  -- Past the Time limit: refuse. Questions with no open time have no deadline.
  IF v_session.is_scored
     AND v_question.opened_at IS NOT NULL
     AND now() > v_question.opened_at + make_interval(secs => v_question.time_limit_seconds) + c_grace
  THEN
    RETURN QUERY SELECT NULL::uuid, false, NULL::boolean, 0, v_participant.score,
      v_participant.answered_count, v_participant.finished_at, true, false;
    RETURN;
  END IF;

  INSERT INTO public.votes (option_id, question_id, voter_token, participant_id, is_correct, awarded_points)
  VALUES (p_option_id, p_question_id, v_participant.id::text, v_participant.id, NULL, 0);

  UPDATE public.participants p
     SET answered_count = p.answered_count + 1,
         finished_at = CASE
           WHEN p.finished_at IS NOT NULL THEN p.finished_at
           WHEN p.answered_count + 1 >= (
             SELECT count(*) FROM public.questions q WHERE q.session_id = v_participant.session_id
           ) THEN now()
           ELSE NULL
         END
   WHERE p.id = v_participant.id
  RETURNING p.score, p.answered_count, p.finished_at INTO v_score, v_answered, v_finished;

  RETURN QUERY SELECT p_option_id, true, NULL::boolean, 0, v_score, v_answered, v_finished, false, false;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_identified_vote(text, uuid, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.submit_identified_vote(text, uuid, uuid) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.start_scored_session(p_join_token text)
RETURNS TABLE (started_at timestamptz, deadline timestamptz, question_count integer, total_points integer)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_session public.sessions%ROWTYPE;
  v_started timestamptz;
  v_count integer;
  v_total integer;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown participant';
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_participant.session_id;
  IF NOT FOUND OR v_session.is_active = false THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;
  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RAISE EXCEPTION 'This session is closed';
  END IF;
  IF NOT v_session.is_scored THEN
    RAISE EXCEPTION 'This session is not scored';
  END IF;
  IF v_session.scored_closed THEN
    RAISE EXCEPTION 'This quiz is closed';
  END IF;

  v_started := coalesce(v_participant.started_at, now());
  IF v_participant.started_at IS NULL THEN
    UPDATE public.participants SET started_at = v_started WHERE id = v_participant.id;
  END IF;

  SELECT count(*), coalesce(sum(points), 0) INTO v_count, v_total
  FROM public.questions WHERE session_id = v_session.id;

  RETURN QUERY SELECT
    v_started,
    CASE WHEN v_session.score_time_limit_seconds IS NULL THEN NULL
         ELSE v_started + make_interval(secs => v_session.score_time_limit_seconds) END,
    v_count,
    v_total;
END;
$$;

REVOKE ALL ON FUNCTION public.start_scored_session(text) FROM public;
GRANT EXECUTE ON FUNCTION public.start_scored_session(text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.submit_comment(
  p_join_token text,
  p_question_id uuid,
  p_body text
)
RETURNS TABLE (comment_id uuid, created_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_session public.sessions%ROWTYPE;
  v_question public.questions%ROWTYPE;
  v_body text := btrim(coalesce(p_body, ''));
  v_index integer;
  v_id uuid;
  v_created timestamptz;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown participant';
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_participant.session_id;
  IF NOT FOUND OR v_session.is_active = false THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;
  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RAISE EXCEPTION 'This session is closed';
  END IF;
  IF v_session.session_type <> 'comments' THEN
    RAISE EXCEPTION 'This session does not accept comments';
  END IF;

  SELECT * INTO v_question FROM public.questions
   WHERE id = p_question_id AND session_id = v_session.id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'That image does not belong to this session';
  END IF;

  IF char_length(v_body) < 1 OR char_length(v_body) > 500 THEN
    RAISE EXCEPTION 'A comment must be between 1 and 500 characters';
  END IF;

  -- Presenter-driven session: only the question currently on screen accepts
  -- comments. Self-paced sessions (current_question_index IS NULL) accept a
  -- comment on any of the session's own questions.
  --
  -- The position must be computed over ALL of the session's questions before
  -- filtering to p_question_id - filtering first would leave a one-row set,
  -- where row_number() always returns 1 (index 0) regardless of the
  -- question's real order, making every image past the first fail this check.
  IF v_session.current_question_index IS NOT NULL THEN
    SELECT sub.idx INTO v_index FROM (
      SELECT id, (row_number() OVER (ORDER BY order_index) - 1) AS idx
      FROM public.questions WHERE session_id = v_session.id
    ) sub WHERE sub.id = p_question_id;

    IF v_index IS DISTINCT FROM v_session.current_question_index THEN
      RAISE EXCEPTION 'This image is not currently open for comments';
    END IF;
  END IF;

  INSERT INTO public.comments (question_id, participant_id, body)
  VALUES (p_question_id, v_participant.id, v_body)
  RETURNING id, comments.created_at INTO v_id, v_created;

  RETURN QUERY SELECT v_id, v_created;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_comment(text, uuid, text) FROM public;
GRANT EXECUTE ON FUNCTION public.submit_comment(text, uuid, text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.get_clue(p_token text)
RETURNS TABLE (
  status text,
  clue_message text,
  clue_number integer,
  session_title text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_question public.questions;
  v_session public.sessions;
BEGIN
  SELECT * INTO v_question FROM public.questions WHERE clue_token = p_token;
  IF NOT FOUND THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text, NULL::integer, NULL::text;
    RETURN;
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_question.session_id;
  IF NOT FOUND OR v_session.session_type <> 'treasure_hunt' THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text, NULL::integer, NULL::text;
    RETURN;
  END IF;

  IF NOT v_session.is_active THEN
    RETURN QUERY SELECT 'not_live'::text, NULL::text, v_question.order_index + 1, v_session.title;
    RETURN;
  END IF;

  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RETURN QUERY SELECT 'closed'::text, NULL::text, v_question.order_index + 1, v_session.title;
    RETURN;
  END IF;

  RETURN QUERY SELECT 'live'::text, v_question.text, v_question.order_index + 1, v_session.title;
END;
$$;

REVOKE ALL ON FUNCTION public.get_clue(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_clue(text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.get_wheel_latest_pick(p_join_token text)
RETURNS TABLE (spin_id uuid, label text, picked_at timestamptz, is_you boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown participant';
  END IF;

  -- A lapsed owner's wheel stops showing picks on phones.
  IF NOT public.owner_has_access(
       (SELECT s.owner_id FROM public.sessions s WHERE s.id = v_participant.session_id)) THEN
    RETURN;
  END IF;

  RETURN QUERY
    SELECT w.id, w.label, w.created_at,
           coalesce(w.entry_id = (SELECT e.id FROM public.wheel_entries e
                                   WHERE e.participant_id = v_participant.id), false)
      FROM public.wheel_spins w
     WHERE w.session_id = v_participant.session_id
       AND w.created_at <= clock_timestamp() - interval '7 seconds'
     ORDER BY w.created_at DESC, w.id DESC
     LIMIT 1;
END;
$$;

REVOKE ALL ON FUNCTION public.get_wheel_latest_pick(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_wheel_latest_pick(text) TO anon, authenticated;

-- ============================================================================
-- 32. Rentals AI allowance
-- ============================================================================

-- How many assistant calls the signed-in user's Grant still allows: null is
-- unlimited (no cap, or a Super admin), 0 is spent. Calls are counted from the
-- Grant start, so changing the Grant's dates restarts the count. Takes no
-- user argument, so it can only ever answer for the caller. SECURITY DEFINER
-- because ai_usage is only readable by current Organizers.
CREATE OR REPLACE FUNCTION public.ai_allowance_left()
RETURNS integer
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT CASE
    WHEN auth.uid() IS NULL THEN 0
    WHEN public.is_super_admin() THEN NULL
    ELSE (
      SELECT CASE WHEN a.ai_allowance IS NULL THEN NULL
        ELSE greatest(a.ai_allowance - public.ai_calls_in_window(auth.uid()), 0) END
      FROM auth.users u
      JOIN public.allowed_emails a ON a.email = lower(u.email)
      WHERE u.id = auth.uid()
    )
  END;
$$;

REVOKE ALL ON FUNCTION public.ai_allowance_left() FROM public;
GRANT EXECUTE ON FUNCTION public.ai_allowance_left() TO authenticated;

-- ============================================================================
-- 33. Rentals review fixes
-- ============================================================================

-- AI calls a user has made inside their Grant window: from the Grant start
-- through its end plus the organizer grace, open-ended without one. A call
-- made during the grace (the event running late) counts against the allowance.
-- All calls for an account with no Grant.
CREATE OR REPLACE FUNCTION public.ai_calls_in_window(p_user uuid)
RETURNS integer
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT count(*)::integer
  FROM public.ai_usage au
  LEFT JOIN auth.users u ON u.id = au.user_id
  LEFT JOIN public.allowed_emails a ON a.email = lower(u.email)
  WHERE au.user_id = p_user
    AND (a.email IS NULL OR (
      au.created_at >= a.starts_at
      AND (a.expires_at IS NULL OR au.created_at <= a.expires_at + public.organizer_grace())
    ));
$$;

REVOKE ALL ON FUNCTION public.ai_calls_in_window(uuid) FROM public, anon, authenticated;

-- ============================================================================
-- 34. Rentals: signed-out callers cannot execute the Grant list or AI allowance
-- ============================================================================

-- Supabase's default privileges grant EXECUTE on new functions to anon as
-- well, so REVOKE ALL ... FROM public did not remove it. Both are for
-- signed-in users only (and already return nothing useful when signed out).
REVOKE EXECUTE ON FUNCTION public.admin_list_grants() FROM anon;
REVOKE EXECUTE ON FUNCTION public.ai_allowance_left() FROM anon;

-- ============================================================================
-- 35. Treasure Hunt: Clue choices
-- ============================================================================

-- A clue may offer 2-4 buttons; tapping one reveals organizer-written text
-- (the further clue). Choices are reveal text, not links between clues, so
-- clues stay unchained and nothing is recorded about who tapped what.
-- Stored as [{"label": "...", "reveal": "..."}]; NULL means no choices.
ALTER TABLE questions ADD COLUMN IF NOT EXISTS clue_choices jsonb;

CREATE OR REPLACE FUNCTION public.clue_choices_valid(p jsonb)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p IS NULL THEN true
    WHEN jsonb_typeof(p) <> 'array' THEN false
    WHEN jsonb_array_length(p) NOT BETWEEN 2 AND 4 THEN false
    ELSE NOT EXISTS (
      SELECT 1
      FROM jsonb_array_elements(p) AS e
      WHERE jsonb_typeof(e) <> 'object'
        OR jsonb_typeof(e -> 'label') IS DISTINCT FROM 'string'
        OR jsonb_typeof(e -> 'reveal') IS DISTINCT FROM 'string'
        OR char_length(btrim(e ->> 'label')) NOT BETWEEN 1 AND 40
        OR char_length(btrim(e ->> 'reveal')) NOT BETWEEN 1 AND 500
    )
  END;
$$;

ALTER TABLE questions DROP CONSTRAINT IF EXISTS questions_clue_choices_valid;
ALTER TABLE questions ADD CONSTRAINT questions_clue_choices_valid
  CHECK (public.clue_choices_valid(clue_choices));

-- get_clue now also returns the button labels (never the reveal text, which
-- only reveal_clue_choice() hands out, one choice at a time). The return
-- type changes, so the function is dropped and recreated.
DROP FUNCTION IF EXISTS public.get_clue(text);

CREATE FUNCTION public.get_clue(p_token text)
RETURNS TABLE (
  status text,
  clue_message text,
  clue_number integer,
  session_title text,
  choices jsonb
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_question public.questions;
  v_session public.sessions;
  v_labels jsonb;
BEGIN
  SELECT * INTO v_question FROM public.questions WHERE clue_token = p_token;
  IF NOT FOUND THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text, NULL::integer, NULL::text, NULL::jsonb;
    RETURN;
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_question.session_id;
  IF NOT FOUND OR v_session.session_type <> 'treasure_hunt' THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text, NULL::integer, NULL::text, NULL::jsonb;
    RETURN;
  END IF;

  IF NOT v_session.is_active THEN
    RETURN QUERY SELECT 'not_live'::text, NULL::text, v_question.order_index + 1, v_session.title, NULL::jsonb;
    RETURN;
  END IF;

  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RETURN QUERY SELECT 'closed'::text, NULL::text, v_question.order_index + 1, v_session.title, NULL::jsonb;
    RETURN;
  END IF;

  IF v_question.clue_choices IS NOT NULL THEN
    SELECT jsonb_agg(t.e -> 'label' ORDER BY t.ord) INTO v_labels
    FROM jsonb_array_elements(v_question.clue_choices) WITH ORDINALITY AS t(e, ord);
  END IF;

  RETURN QUERY SELECT 'live'::text, v_question.text, v_question.order_index + 1, v_session.title, v_labels;
END;
$$;

REVOKE ALL ON FUNCTION public.get_clue(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_clue(text) TO anon, authenticated;

-- Reveals one choice's text (p_index is 0-based, matching the order of the
-- labels get_clue returned). Same live/closed gate as get_clue; nothing is
-- stored about the tap.
CREATE OR REPLACE FUNCTION public.reveal_clue_choice(p_token text, p_index integer)
RETURNS TABLE (status text, reveal text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_question public.questions;
  v_session public.sessions;
BEGIN
  SELECT * INTO v_question FROM public.questions WHERE clue_token = p_token;
  IF NOT FOUND THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text;
    RETURN;
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_question.session_id;
  IF NOT FOUND OR v_session.session_type <> 'treasure_hunt' THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text;
    RETURN;
  END IF;

  IF NOT v_session.is_active THEN
    RETURN QUERY SELECT 'not_live'::text, NULL::text;
    RETURN;
  END IF;

  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RETURN QUERY SELECT 'closed'::text, NULL::text;
    RETURN;
  END IF;

  IF v_question.clue_choices IS NULL
     OR p_index IS NULL
     OR p_index < 0
     OR p_index >= jsonb_array_length(v_question.clue_choices) THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text;
    RETURN;
  END IF;

  RETURN QUERY SELECT 'live'::text, v_question.clue_choices -> p_index ->> 'reveal';
END;
$$;

REVOKE ALL ON FUNCTION public.reveal_clue_choice(text, integer) FROM public;
GRANT EXECUTE ON FUNCTION public.reveal_clue_choice(text, integer) TO anon, authenticated;

-- ============================================================================
-- 35. Account page analytics
-- ============================================================================

-- Totals, a 12-week activity series and the busiest sessions for the signed-in
-- organizer's own sessions, for the Account page. "Responses" is votes plus
-- comments. "People" is identified participants plus distinct anonymous voter
-- tokens. Weeks start on Monday in India time, the same day reference as Grants,
-- and weeks with no activity are present with a zero. Read-only, so a lapsed
-- account can still see its numbers.
CREATE OR REPLACE FUNCTION public.account_stats()
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  WITH mine AS (
    SELECT s.id, s.title, s.slug, s.session_type
    FROM public.sessions s
    WHERE s.owner_id = auth.uid()
  ),
  qs AS (
    SELECT q.id, q.session_id, q.opened_at
    FROM public.questions q
    JOIN mine ON mine.id = q.session_id
  ),
  v AS (
    SELECT qs.session_id, vt.voter_token, vt.participant_id, vt.created_at
    FROM public.votes vt
    JOIN qs ON qs.id = vt.question_id
  ),
  c AS (
    SELECT qs.session_id, cm.created_at
    FROM public.comments cm
    JOIN qs ON qs.id = cm.question_id
  ),
  p AS (
    SELECT pt.session_id
    FROM public.participants pt
    JOIN mine ON mine.id = pt.session_id
  ),
  w AS (
    SELECT ws.session_id, ws.created_at
    FROM public.wheel_spins ws
    JOIN mine ON mine.id = ws.session_id
  ),
  anon AS (
    SELECT DISTINCT session_id, voter_token FROM v WHERE participant_id IS NULL
  ),
  activity AS (
    SELECT session_id, created_at AS happened_at FROM v
    UNION ALL SELECT session_id, created_at FROM c
    UNION ALL SELECT session_id, created_at FROM w
    UNION ALL SELECT session_id, opened_at FROM qs WHERE opened_at IS NOT NULL
  ),
  per AS (
    SELECT m.id, m.title, m.slug, m.session_type,
      (SELECT count(*) FROM v WHERE v.session_id = m.id)
        + (SELECT count(*) FROM c WHERE c.session_id = m.id) AS responses,
      (SELECT count(*) FROM p WHERE p.session_id = m.id)
        + (SELECT count(*) FROM anon WHERE anon.session_id = m.id) AS people,
      (SELECT max(a.happened_at) FROM activity a WHERE a.session_id = m.id) AS last_activity_at
    FROM mine m
  ),
  weeks AS (
    SELECT (date_trunc('week', now() AT TIME ZONE 'Asia/Kolkata') - n * interval '7 days')::date AS week_start
    FROM generate_series(11, 0, -1) n
  ),
  responses AS (
    SELECT created_at FROM v
    UNION ALL SELECT created_at FROM c
  )
  SELECT jsonb_build_object(
    'totals', jsonb_build_object(
      'sessions', (SELECT count(*) FROM mine),
      'by_type', coalesce(
        (SELECT jsonb_object_agg(t.session_type, t.n)
         FROM (SELECT session_type, count(*) AS n FROM mine GROUP BY session_type) t),
        '{}'::jsonb),
      'questions', (SELECT count(*) FROM qs),
      'votes', (SELECT count(*) FROM v),
      'comments', (SELECT count(*) FROM c),
      'responses', (SELECT count(*) FROM responses),
      'participants', (SELECT count(*) FROM p),
      'anonymous_voters', (SELECT count(*) FROM anon),
      'people', (SELECT count(*) FROM p) + (SELECT count(*) FROM anon),
      'wheel_spins', (SELECT count(*) FROM w),
      'sessions_run', (SELECT count(DISTINCT session_id) FROM activity),
      'last_activity_at', (SELECT max(happened_at) FROM activity)
    ),
    'weekly', (
      SELECT jsonb_agg(
        jsonb_build_object(
          'week_start', wk.week_start,
          'responses', (
            SELECT count(*) FROM responses r
            WHERE date_trunc('week', r.created_at AT TIME ZONE 'Asia/Kolkata')::date = wk.week_start
          )
        )
        ORDER BY wk.week_start
      )
      FROM weeks wk
    ),
    'top_sessions', coalesce(
      (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.responses DESC, t.last_activity_at DESC NULLS LAST)
       FROM (
         SELECT id, title, slug, session_type, responses, people, last_activity_at
         FROM per
         WHERE responses > 0
         ORDER BY responses DESC, last_activity_at DESC NULLS LAST
         LIMIT 5
       ) t),
      '[]'::jsonb)
  );
$$;

REVOKE ALL ON FUNCTION public.account_stats() FROM public;
REVOKE EXECUTE ON FUNCTION public.account_stats() FROM anon;
GRANT EXECUTE ON FUNCTION public.account_stats() TO authenticated;

-- ============================================================================
-- 36. Treasure Hunt: Optional confirmation before a clue choice is revealed
-- ============================================================================

-- When true (and the clue has choices), the finder's phone asks "are you
-- sure?" before revealing the tapped choice. The confirmation is a browser
-- courtesy only: reveal_clue_choice() is unchanged and enforces nothing.
ALTER TABLE questions ADD COLUMN IF NOT EXISTS clue_confirm_choice boolean NOT NULL DEFAULT false;

-- get_clue now also returns confirm_choice. The return type changes, so the
-- function is dropped and recreated.
DROP FUNCTION IF EXISTS public.get_clue(text);

CREATE FUNCTION public.get_clue(p_token text)
RETURNS TABLE (
  status text,
  clue_message text,
  clue_number integer,
  session_title text,
  choices jsonb,
  confirm_choice boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_question public.questions;
  v_session public.sessions;
  v_labels jsonb;
BEGIN
  SELECT * INTO v_question FROM public.questions WHERE clue_token = p_token;
  IF NOT FOUND THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text, NULL::integer, NULL::text, NULL::jsonb, NULL::boolean;
    RETURN;
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_question.session_id;
  IF NOT FOUND OR v_session.session_type <> 'treasure_hunt' THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text, NULL::integer, NULL::text, NULL::jsonb, NULL::boolean;
    RETURN;
  END IF;

  IF NOT v_session.is_active THEN
    RETURN QUERY SELECT 'not_live'::text, NULL::text, v_question.order_index + 1, v_session.title, NULL::jsonb, NULL::boolean;
    RETURN;
  END IF;

  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RETURN QUERY SELECT 'closed'::text, NULL::text, v_question.order_index + 1, v_session.title, NULL::jsonb, NULL::boolean;
    RETURN;
  END IF;

  IF v_question.clue_choices IS NOT NULL THEN
    SELECT jsonb_agg(t.e -> 'label' ORDER BY t.ord) INTO v_labels
    FROM jsonb_array_elements(v_question.clue_choices) WITH ORDINALITY AS t(e, ord);
  END IF;

  RETURN QUERY SELECT
    'live'::text,
    v_question.text,
    v_question.order_index + 1,
    v_session.title,
    v_labels,
    (v_question.clue_confirm_choice AND v_question.clue_choices IS NOT NULL);
END;
$$;

REVOKE ALL ON FUNCTION public.get_clue(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_clue(text) TO anon, authenticated;

-- ============================================================================
-- 37. Treasure Hunt: clue page theme
-- ============================================================================

-- get_clue also returns the session's theme (colors, fonts, logo) so the
-- public clue page can wear the organizer's Design. The return type changes,
-- so the function is dropped and recreated.
DROP FUNCTION IF EXISTS public.get_clue(text);

CREATE FUNCTION public.get_clue(p_token text)
RETURNS TABLE (
  status text,
  clue_message text,
  clue_number integer,
  session_title text,
  choices jsonb,
  confirm_choice boolean,
  theme jsonb
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_question public.questions;
  v_session public.sessions;
  v_labels jsonb;
BEGIN
  SELECT * INTO v_question FROM public.questions WHERE clue_token = p_token;
  IF NOT FOUND THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text, NULL::integer, NULL::text, NULL::jsonb, NULL::boolean, NULL::jsonb;
    RETURN;
  END IF;

  SELECT * INTO v_session FROM public.sessions WHERE id = v_question.session_id;
  IF NOT FOUND OR v_session.session_type <> 'treasure_hunt' THEN
    RETURN QUERY SELECT 'missing'::text, NULL::text, NULL::integer, NULL::text, NULL::jsonb, NULL::boolean, NULL::jsonb;
    RETURN;
  END IF;

  IF NOT v_session.is_active THEN
    RETURN QUERY SELECT 'not_live'::text, NULL::text, v_question.order_index + 1, v_session.title, NULL::jsonb, NULL::boolean, v_session.theme;
    RETURN;
  END IF;

  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RETURN QUERY SELECT 'closed'::text, NULL::text, v_question.order_index + 1, v_session.title, NULL::jsonb, NULL::boolean, v_session.theme;
    RETURN;
  END IF;

  IF v_question.clue_choices IS NOT NULL THEN
    SELECT jsonb_agg(t.e -> 'label' ORDER BY t.ord) INTO v_labels
    FROM jsonb_array_elements(v_question.clue_choices) WITH ORDINALITY AS t(e, ord);
  END IF;

  RETURN QUERY SELECT
    'live'::text,
    v_question.text,
    v_question.order_index + 1,
    v_session.title,
    v_labels,
    (v_question.clue_confirm_choice AND v_question.clue_choices IS NOT NULL),
    v_session.theme;
END;
$$;

REVOKE ALL ON FUNCTION public.get_clue(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_clue(text) TO anon, authenticated;

-- ============================================================================
-- Pictionary: session type, hidden Words and the Round lifecycle (no guessing)
-- ============================================================================

-- A live drawing game. One Participant (the Drawer) picks a secret Word from
-- three offered and draws it; the others guess. This migration holds the
-- schema and the Round lifecycle only: Guess judging and scoring come later.
-- The Word lives in a table no client can read; the public Round record
-- carries it only after the Round is revealed.

-- Fuzzy matching for Guess judging (a later ticket); needs to exist in the
-- scratch database and on hosted Supabase.
CREATE EXTENSION IF NOT EXISTS fuzzystrmatch WITH SCHEMA extensions;

-- ---- session type and settings ---------------------------------------------
ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_session_type_check;
ALTER TABLE sessions ADD CONSTRAINT sessions_session_type_check
  CHECK (session_type IN ('poll', 'quiz', 'comments', 'treasure_hunt', 'wheel', 'pictionary'));

ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_type_consistency;
ALTER TABLE sessions ADD CONSTRAINT sessions_type_consistency CHECK (
     (session_type = 'poll'          AND participation_mode = 'anonymous'  AND NOT is_scored)
  OR (session_type = 'quiz'          AND participation_mode = 'identified')
  OR (session_type = 'comments'      AND participation_mode = 'identified' AND NOT is_scored)
  OR (session_type = 'treasure_hunt' AND participation_mode = 'anonymous'  AND NOT is_scored)
  OR (session_type = 'wheel'         AND participation_mode = 'identified' AND NOT is_scored
                                     AND identity_requires_name AND NOT identity_requires_id)
  OR (session_type = 'pictionary'    AND participation_mode = 'identified' AND is_scored
                                     AND identity_requires_name AND NOT identity_requires_id)
);

ALTER TABLE sessions ADD COLUMN IF NOT EXISTS pictionary_round_count integer NOT NULL DEFAULT 8;
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS pictionary_round_seconds integer NOT NULL DEFAULT 80;
ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_pictionary_round_count_check;
ALTER TABLE sessions ADD CONSTRAINT sessions_pictionary_round_count_check
  CHECK (pictionary_round_count BETWEEN 1 AND 50);
ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_pictionary_round_seconds_check;
ALTER TABLE sessions ADD CONSTRAINT sessions_pictionary_round_seconds_check
  CHECK (pictionary_round_seconds BETWEEN 10 AND 600);

-- ---- Rounds (public, realtime) ---------------------------------------------
-- status: choosing (Drawer picks a Word, 15s) -> drawing (timer runs) -> revealed.
-- word stays NULL until revealed. winner_* and drawer_points are filled by the
-- Guess tickets; a Round ended by Skip or timeout leaves them empty / 0.
CREATE TABLE IF NOT EXISTS pictionary_rounds (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  round_number integer NOT NULL CHECK (round_number > 0),
  drawer_id uuid REFERENCES participants(id) ON DELETE SET NULL,
  status text NOT NULL DEFAULT 'choosing' CHECK (status IN ('choosing', 'drawing', 'revealed')),
  word text,
  choose_deadline timestamptz,
  started_at timestamptz,
  ends_at timestamptz,
  ended_at timestamptz,
  end_reason text CHECK (end_reason IN ('guessed', 'timeout', 'skipped')),
  winner_participant_id uuid REFERENCES participants(id) ON DELETE SET NULL,
  winner_points integer,
  drawer_points integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (session_id, round_number)
);

-- ---- hidden Word store -------------------------------------------------------
-- offered_round_id: on offer to that Round's Drawer. used_round_id: picked.
-- A Word with neither is in the pool.
CREATE TABLE IF NOT EXISTS pictionary_words (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  word text NOT NULL CHECK (char_length(word) BETWEEN 1 AND 40),
  position integer NOT NULL,
  offered_round_id uuid REFERENCES pictionary_rounds(id) ON DELETE SET NULL,
  used_round_id uuid REFERENCES pictionary_rounds(id) ON DELETE SET NULL
);
CREATE INDEX IF NOT EXISTS idx_pictionary_words_session ON pictionary_words(session_id);

-- ---- Guesses reuse Comments ----------------------------------------------------
ALTER TABLE comments ALTER COLUMN question_id DROP NOT NULL;
ALTER TABLE comments ADD COLUMN IF NOT EXISTS round_id uuid REFERENCES pictionary_rounds(id) ON DELETE CASCADE;
ALTER TABLE comments DROP CONSTRAINT IF EXISTS comments_question_or_round;
ALTER TABLE comments ADD CONSTRAINT comments_question_or_round
  CHECK (question_id IS NOT NULL OR round_id IS NOT NULL);
CREATE INDEX IF NOT EXISTS idx_comments_round ON comments(round_id, created_at);

ALTER TABLE pictionary_rounds ADD COLUMN IF NOT EXISTS winner_comment_id uuid REFERENCES comments(id) ON DELETE SET NULL;

-- ---- RLS ---------------------------------------------------------------------
-- Rounds: readable like Questions (active sessions, or the owner); every write
-- goes through the functions below. Words: no policy and no grant, so no client
-- can read or write them directly.
ALTER TABLE pictionary_rounds ENABLE ROW LEVEL SECURITY;
ALTER TABLE pictionary_words ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Anyone can view rounds of active sessions" ON pictionary_rounds;
CREATE POLICY "Anyone can view rounds of active sessions" ON pictionary_rounds FOR SELECT
  USING (EXISTS (SELECT 1 FROM sessions s WHERE s.id = pictionary_rounds.session_id AND s.is_active = true));

DROP POLICY IF EXISTS "Owners can view their rounds" ON pictionary_rounds;
CREATE POLICY "Owners can view their rounds" ON pictionary_rounds FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM sessions s WHERE s.id = pictionary_rounds.session_id AND s.owner_id = auth.uid()));

REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON pictionary_rounds FROM anon, authenticated;
REVOKE ALL ON pictionary_words FROM anon, authenticated;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (
       SELECT 1 FROM pg_publication_tables
       WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'pictionary_rounds'
     )
  THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE pictionary_rounds;
  END IF;
END $$;

-- ---- type lock ---------------------------------------------------------------
-- As before, plus the type freezes once the first Pictionary Round exists.
CREATE OR REPLACE FUNCTION public.prevent_identity_change_after_votes()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF (NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored
      OR NEW.score_time_limit_seconds IS DISTINCT FROM OLD.score_time_limit_seconds
      OR NEW.quiz_format IS DISTINCT FROM OLD.quiz_format)
     AND EXISTS (
       SELECT 1 FROM public.votes v
       JOIN public.questions q ON q.id = v.question_id
       WHERE q.session_id = NEW.id
     )
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after voting has started';
  END IF;

  -- Wheel -> Comments changes no flag above, so the type itself is checked.
  IF (NEW.session_type IS DISTINCT FROM OLD.session_type
      OR NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored)
     AND EXISTS (SELECT 1 FROM public.wheel_spins w WHERE w.session_id = NEW.id)
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after the wheel has been spun';
  END IF;

  IF (NEW.session_type IS DISTINCT FROM OLD.session_type
      OR NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored)
     AND EXISTS (SELECT 1 FROM public.pictionary_rounds r WHERE r.session_id = NEW.id)
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after the first Pictionary round has started';
  END IF;
  RETURN NEW;
END;
$$;

-- ---- internal helpers (no client grants) ---------------------------------------
-- The caller's own Pictionary session, locked; refuses anyone else.
CREATE OR REPLACE FUNCTION public.pictionary_owned_session(p_session_id uuid)
RETURNS public.sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id FOR UPDATE;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type <> 'pictionary' THEN
    RAISE EXCEPTION 'This session is not a Pictionary';
  END IF;
  RETURN v_session;
END;
$$;

-- The Participant behind a join token, in a live Pictionary session.
CREATE OR REPLACE FUNCTION public.pictionary_participant(p_join_token text)
RETURNS public.participants
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_session public.sessions%ROWTYPE;
BEGIN
  SELECT * INTO v_participant FROM public.participants WHERE join_token = p_join_token;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown participant';
  END IF;
  SELECT * INTO v_session FROM public.sessions WHERE id = v_participant.session_id;
  IF NOT FOUND OR v_session.is_active = false OR v_session.session_type <> 'pictionary' THEN
    RAISE EXCEPTION 'This session is not active';
  END IF;
  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RAISE EXCEPTION 'This session is closed';
  END IF;
  RETURN v_participant;
END;
$$;

-- The Participant of the session who has drawn least (random among ties), so
-- everyone draws once before anyone draws again. p_exclude is never chosen.
CREATE OR REPLACE FUNCTION public.pictionary_pick_drawer(p_session_id uuid, p_exclude uuid)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p.id FROM public.participants p
   WHERE p.session_id = p_session_id AND p.id IS DISTINCT FROM p_exclude
   ORDER BY (SELECT count(*) FROM public.pictionary_rounds r WHERE r.drawer_id = p.id), random()
   LIMIT 1;
$$;

-- Offers up to 3 pool Words to a Round, replacing any earlier offer. An empty
-- pool starts over, so a long game never runs out.
CREATE OR REPLACE FUNCTION public.pictionary_offer_words(p_round_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session uuid;
BEGIN
  SELECT session_id INTO v_session FROM public.pictionary_rounds WHERE id = p_round_id;
  UPDATE public.pictionary_words SET offered_round_id = NULL WHERE offered_round_id = p_round_id;
  IF NOT EXISTS (SELECT 1 FROM public.pictionary_words WHERE session_id = v_session AND used_round_id IS NULL) THEN
    UPDATE public.pictionary_words SET used_round_id = NULL WHERE session_id = v_session;
  END IF;
  UPDATE public.pictionary_words SET offered_round_id = p_round_id
   WHERE id IN (SELECT id FROM public.pictionary_words
                 WHERE session_id = v_session AND used_round_id IS NULL
                 ORDER BY random() LIMIT 3);
END;
$$;

-- Picks a Word for a Round: the unchosen offers return to the pool and the
-- timer starts.
CREATE OR REPLACE FUNCTION public.pictionary_begin_drawing(p_round_id uuid, p_word_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  UPDATE public.pictionary_words SET used_round_id = p_round_id WHERE id = p_word_id;
  UPDATE public.pictionary_words SET offered_round_id = NULL WHERE offered_round_id = p_round_id;
  UPDATE public.pictionary_rounds r
     SET status = 'drawing', started_at = now(),
         ends_at = now() + make_interval(secs => s.pictionary_round_seconds)
    FROM public.sessions s
   WHERE r.id = p_round_id AND s.id = r.session_id
  RETURNING r.* INTO v_round;
  RETURN v_round;
END;
$$;

-- Ends a Round with no winner and reveals its Word (when one was picked). The
-- Guess tickets set winner_* themselves. Releases any Words still on offer.
CREATE OR REPLACE FUNCTION public.end_pictionary_round(p_round_id uuid, p_reason text)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  UPDATE public.pictionary_words SET offered_round_id = NULL WHERE offered_round_id = p_round_id;
  UPDATE public.pictionary_rounds
     SET status = 'revealed', ended_at = now(), end_reason = p_reason,
         word = (SELECT w.word FROM public.pictionary_words w WHERE w.used_round_id = p_round_id)
   WHERE id = p_round_id
  RETURNING * INTO v_round;
  RETURN v_round;
END;
$$;

REVOKE ALL ON FUNCTION public.pictionary_owned_session(uuid) FROM public, anon, authenticated;
REVOKE ALL ON FUNCTION public.pictionary_participant(text) FROM public, anon, authenticated;
REVOKE ALL ON FUNCTION public.pictionary_pick_drawer(uuid, uuid) FROM public, anon, authenticated;
REVOKE ALL ON FUNCTION public.pictionary_offer_words(uuid) FROM public, anon, authenticated;
REVOKE ALL ON FUNCTION public.pictionary_begin_drawing(uuid, uuid) FROM public, anon, authenticated;
REVOKE ALL ON FUNCTION public.end_pictionary_round(uuid, text) FROM public, anon, authenticated;

-- ---- Word list (organizer) -----------------------------------------------------
-- One Word per line; trimmed, blanks dropped, duplicates (any case) dropped.
-- Locked once the first Round exists. Returns how many Words were stored.
CREATE OR REPLACE FUNCTION public.set_pictionary_words(p_session_id uuid, p_words text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_count integer;
BEGIN
  PERFORM public.pictionary_owned_session(p_session_id);
  IF EXISTS (SELECT 1 FROM public.pictionary_rounds WHERE session_id = p_session_id) THEN
    RAISE EXCEPTION 'The word list cannot be changed once the first round has started';
  END IF;

  DELETE FROM public.pictionary_words WHERE session_id = p_session_id;
  WITH lines AS (
    SELECT left(btrim(l.w), 40) AS word, l.ord
      FROM regexp_split_to_table(coalesce(p_words, ''), E'\r?\n') WITH ORDINALITY AS l(w, ord)
     WHERE btrim(l.w) <> ''
  ), uniq AS (
    SELECT DISTINCT ON (lower(word)) word, ord FROM lines ORDER BY lower(word), ord
  ), ins AS (
    INSERT INTO public.pictionary_words (session_id, word, position)
    SELECT p_session_id, word, row_number() OVER (ORDER BY ord) FROM uniq
    RETURNING 1
  )
  SELECT count(*) INTO v_count FROM ins;
  IF v_count > 200 THEN
    RAISE EXCEPTION 'A word list can have at most 200 words';
  END IF;
  RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_pictionary_words(p_session_id uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
BEGIN
  IF NOT public.is_organizer() OR NOT EXISTS (
    SELECT 1 FROM public.sessions s
     WHERE s.id = p_session_id AND s.owner_id = auth.uid() AND s.session_type = 'pictionary'
  ) THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  RETURN coalesce((SELECT string_agg(word, E'\n' ORDER BY position)
                     FROM public.pictionary_words WHERE session_id = p_session_id), '');
END;
$$;

-- ---- Round lifecycle (organizer) -------------------------------------------------
-- Starts the next Round (also used for "Next"). p_drawer_id NULL = random among
-- Participants who have drawn least. Refuses while a Round is live, past the
-- last Round, under 2 Participants or under 3 Words.
CREATE OR REPLACE FUNCTION public.start_pictionary_round(p_session_id uuid, p_drawer_id uuid DEFAULT NULL)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_last public.pictionary_rounds%ROWTYPE;
  v_drawer uuid := p_drawer_id;
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  v_session := public.pictionary_owned_session(p_session_id);

  SELECT * INTO v_last FROM public.pictionary_rounds WHERE session_id = p_session_id ORDER BY round_number DESC LIMIT 1;
  IF FOUND AND v_last.status <> 'revealed' THEN
    RAISE EXCEPTION 'A round is still in progress';
  END IF;
  IF FOUND AND v_last.round_number >= v_session.pictionary_round_count THEN
    RAISE EXCEPTION 'All rounds have been played';
  END IF;
  IF (SELECT count(*) FROM public.participants WHERE session_id = p_session_id) < 2 THEN
    RAISE EXCEPTION 'Start needs at least 2 participants';
  END IF;
  IF (SELECT count(*) FROM public.pictionary_words WHERE session_id = p_session_id) < 3 THEN
    RAISE EXCEPTION 'Add at least 3 words before starting';
  END IF;

  IF v_drawer IS NULL THEN
    v_drawer := public.pictionary_pick_drawer(p_session_id, NULL);
  ELSIF NOT EXISTS (SELECT 1 FROM public.participants WHERE id = v_drawer AND session_id = p_session_id) THEN
    RAISE EXCEPTION 'That participant is not in this session';
  END IF;

  INSERT INTO public.pictionary_rounds (session_id, round_number, drawer_id, choose_deadline)
  VALUES (p_session_id, coalesce(v_last.round_number, 0) + 1, v_drawer, now() + interval '15 seconds')
  RETURNING * INTO v_round;
  PERFORM public.pictionary_offer_words(v_round.id);
  RETURN v_round;
END;
$$;

-- Presenter fallback: after the 15s choosing window, picks a random offered Word.
CREATE OR REPLACE FUNCTION public.auto_pick_pictionary_word(p_session_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
  v_word uuid;
BEGIN
  PERFORM public.pictionary_owned_session(p_session_id);
  SELECT * INTO v_round FROM public.pictionary_rounds WHERE session_id = p_session_id ORDER BY round_number DESC LIMIT 1;
  IF NOT FOUND OR v_round.status <> 'choosing' THEN
    RAISE EXCEPTION 'No word is waiting to be picked';
  END IF;
  IF now() < v_round.choose_deadline THEN
    RAISE EXCEPTION 'The time to choose is not up yet';
  END IF;
  SELECT id INTO v_word FROM public.pictionary_words WHERE offered_round_id = v_round.id ORDER BY random() LIMIT 1;
  RETURN public.pictionary_begin_drawing(v_round.id, v_word);
END;
$$;

-- Ends a Round whose time has run out: Word revealed, no winner, no points.
CREATE OR REPLACE FUNCTION public.timeout_pictionary_round(p_session_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  PERFORM public.pictionary_owned_session(p_session_id);
  SELECT * INTO v_round FROM public.pictionary_rounds WHERE session_id = p_session_id ORDER BY round_number DESC LIMIT 1;
  IF NOT FOUND OR v_round.status <> 'drawing' THEN
    RAISE EXCEPTION 'No round is being drawn';
  END IF;
  IF now() < v_round.ends_at THEN
    RAISE EXCEPTION 'The time is not up yet';
  END IF;
  RETURN public.end_pictionary_round(v_round.id, 'timeout');
END;
$$;

-- Skip: ends a Choosing or Drawing Round with no winner and no points.
CREATE OR REPLACE FUNCTION public.skip_pictionary_round(p_session_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  PERFORM public.pictionary_owned_session(p_session_id);
  SELECT * INTO v_round FROM public.pictionary_rounds WHERE session_id = p_session_id ORDER BY round_number DESC LIMIT 1;
  IF NOT FOUND OR v_round.status = 'revealed' THEN
    RAISE EXCEPTION 'This round has already ended';
  END IF;
  RETURN public.end_pictionary_round(v_round.id, 'skipped');
END;
$$;

-- Pick another Drawer mid-round: the Round goes back to Choosing with fresh
-- Words (a Word already picked returns to the pool) and a new 15s window.
-- p_drawer_id NULL = random among the others who have drawn least.
CREATE OR REPLACE FUNCTION public.pick_another_pictionary_drawer(p_session_id uuid, p_drawer_id uuid DEFAULT NULL)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
  v_drawer uuid := p_drawer_id;
BEGIN
  PERFORM public.pictionary_owned_session(p_session_id);
  SELECT * INTO v_round FROM public.pictionary_rounds WHERE session_id = p_session_id ORDER BY round_number DESC LIMIT 1;
  IF NOT FOUND OR v_round.status = 'revealed' THEN
    RAISE EXCEPTION 'There is no live round to change the drawer of';
  END IF;

  IF v_drawer IS NULL THEN
    v_drawer := public.pictionary_pick_drawer(p_session_id, v_round.drawer_id);
    IF v_drawer IS NULL THEN
      RAISE EXCEPTION 'There is no other participant to draw';
    END IF;
  ELSIF v_drawer IS NOT DISTINCT FROM v_round.drawer_id THEN
    RAISE EXCEPTION 'That participant is already the drawer';
  ELSIF NOT EXISTS (SELECT 1 FROM public.participants WHERE id = v_drawer AND session_id = p_session_id) THEN
    RAISE EXCEPTION 'That participant is not in this session';
  END IF;

  UPDATE public.pictionary_words SET used_round_id = NULL WHERE used_round_id = v_round.id;
  UPDATE public.pictionary_rounds
     SET drawer_id = v_drawer, status = 'choosing', started_at = NULL, ends_at = NULL,
         choose_deadline = now() + interval '15 seconds'
   WHERE id = v_round.id
  RETURNING * INTO v_round;
  PERFORM public.pictionary_offer_words(v_round.id);
  RETURN v_round;
END;
$$;

REVOKE ALL ON FUNCTION public.set_pictionary_words(uuid, text) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.set_pictionary_words(uuid, text) TO authenticated;
REVOKE ALL ON FUNCTION public.get_pictionary_words(uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.get_pictionary_words(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.start_pictionary_round(uuid, uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.start_pictionary_round(uuid, uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.auto_pick_pictionary_word(uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.auto_pick_pictionary_word(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.timeout_pictionary_round(uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.timeout_pictionary_round(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.skip_pictionary_round(uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.skip_pictionary_round(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.pick_another_pictionary_drawer(uuid, uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.pick_another_pictionary_drawer(uuid, uuid) TO authenticated;

-- ---- Drawer (join token) -----------------------------------------------------------
-- The Words on offer to the caller, who must be the Drawer of a Choosing Round.
CREATE OR REPLACE FUNCTION public.get_pictionary_choices(p_join_token text)
RETURNS TABLE (word_id uuid, word text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  v_participant := public.pictionary_participant(p_join_token);
  SELECT * INTO v_round FROM public.pictionary_rounds
   WHERE session_id = v_participant.session_id ORDER BY round_number DESC LIMIT 1;
  IF NOT FOUND OR v_round.status <> 'choosing' OR v_round.drawer_id IS DISTINCT FROM v_participant.id THEN
    RAISE EXCEPTION 'You are not choosing a word';
  END IF;
  RETURN QUERY SELECT w.id, w.word FROM public.pictionary_words w
   WHERE w.offered_round_id = v_round.id ORDER BY w.word;
END;
$$;

-- The Drawer picks one of the offered Words; the timer starts.
CREATE OR REPLACE FUNCTION public.choose_pictionary_word(p_join_token text, p_word_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  v_participant := public.pictionary_participant(p_join_token);
  SELECT * INTO v_round FROM public.pictionary_rounds
   WHERE session_id = v_participant.session_id ORDER BY round_number DESC LIMIT 1 FOR UPDATE;
  IF NOT FOUND OR v_round.status <> 'choosing' OR v_round.drawer_id IS DISTINCT FROM v_participant.id THEN
    RAISE EXCEPTION 'You are not choosing a word';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.pictionary_words WHERE id = p_word_id AND offered_round_id = v_round.id) THEN
    RAISE EXCEPTION 'That word was not offered to you';
  END IF;
  RETURN public.pictionary_begin_drawing(v_round.id, p_word_id);
END;
$$;

-- The current Word, for the Drawer (by join token) or, with a NULL token, the
-- session's owner. Only once it has been picked.
CREATE OR REPLACE FUNCTION public.get_pictionary_word(p_session_id uuid, p_join_token text DEFAULT NULL)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
  v_participant public.participants%ROWTYPE;
  v_word text;
BEGIN
  SELECT * INTO v_round FROM public.pictionary_rounds
   WHERE session_id = p_session_id ORDER BY round_number DESC LIMIT 1;

  IF p_join_token IS NULL THEN
    IF NOT public.is_organizer() OR NOT EXISTS (
      SELECT 1 FROM public.sessions s WHERE s.id = p_session_id AND s.owner_id = auth.uid()
    ) THEN
      RAISE EXCEPTION 'Not authorized';
    END IF;
  ELSE
    v_participant := public.pictionary_participant(p_join_token);
    IF v_participant.session_id <> p_session_id OR v_round.drawer_id IS DISTINCT FROM v_participant.id THEN
      RAISE EXCEPTION 'You are not the drawer';
    END IF;
  END IF;

  SELECT w.word INTO v_word FROM public.pictionary_words w WHERE w.used_round_id = v_round.id;
  IF v_word IS NULL THEN
    RAISE EXCEPTION 'No word has been picked yet';
  END IF;
  RETURN v_word;
END;
$$;

REVOKE ALL ON FUNCTION public.get_pictionary_choices(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_pictionary_choices(text) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.choose_pictionary_word(text, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.choose_pictionary_word(text, uuid) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.get_pictionary_word(uuid, text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_pictionary_word(uuid, text) TO anon, authenticated;

-- ============================================================================
-- Pictionary: Guess judging, host-picked winner, scoring, leaderboard, results
-- ============================================================================

-- Guesses are stored as comments linked to the Round (comments.round_id). The
-- server judges each one with a fuzzy match against the hidden Word; the first
-- match wins the Round. The Organizer can also pick (and later change) the
-- winner by hand. Points always come from the winning Guess's submit time.

-- ---- matching (internal) -------------------------------------------------------
-- Lowercase, strip punctuation, optionally drop a leading a/an/the, remove
-- spaces, drop a trailing es/s.
CREATE OR REPLACE FUNCTION public.pictionary_norm(p_text text, p_drop_article boolean)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_s text := btrim(regexp_replace(lower(coalesce(p_text, '')), '[^[:alnum:][:space:]]', '', 'g'));
BEGIN
  IF p_drop_article THEN
    v_s := regexp_replace(v_s, '^(a|an|the)\s+', '');
  END IF;
  v_s := regexp_replace(v_s, '\s+', '', 'g');
  IF v_s ~ '.es$' THEN
    v_s := left(v_s, -2);
  ELSIF v_s ~ '.s$' THEN
    v_s := left(v_s, -1);
  END IF;
  RETURN v_s;
END;
$$;

-- Does the Guess match the Word? Equal, or within the typo allowance (0 for up
-- to 4 letters, 1 for 5-8, 2 for 9+). A Guess of up to 5 words also matches on
-- any single word or any adjacent pair.
CREATE OR REPLACE FUNCTION public.pictionary_matches(p_guess text, p_word text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_word text := public.pictionary_norm(p_word, true);
  v_allow integer;
  v_words text[] := regexp_split_to_array(
    btrim(regexp_replace(lower(coalesce(p_guess, '')), '[^[:alnum:][:space:]]', '', 'g')), '\s+');
  v_cands text[] := ARRAY[public.pictionary_norm(p_guess, true)];
  v_c text;
BEGIN
  IF v_word = '' THEN RETURN false; END IF;
  v_allow := CASE WHEN char_length(v_word) <= 4 THEN 0 WHEN char_length(v_word) <= 8 THEN 1 ELSE 2 END;
  IF array_length(v_words, 1) BETWEEN 2 AND 5 THEN
    FOR i IN 1..array_length(v_words, 1) LOOP
      v_cands := v_cands || public.pictionary_norm(v_words[i], false);
      IF i < array_length(v_words, 1) THEN
        v_cands := v_cands || public.pictionary_norm(v_words[i] || v_words[i + 1], false);
      END IF;
    END LOOP;
  END IF;
  FOREACH v_c IN ARRAY v_cands LOOP
    -- the length check also keeps levenshtein under its 255-character limit
    IF v_c <> '' AND abs(char_length(v_c) - char_length(v_word)) <= v_allow
       AND extensions.levenshtein(v_c, v_word) <= v_allow THEN
      RETURN true;
    END IF;
  END LOOP;
  RETURN false;
END;
$$;

-- Makes a Guess the Round's winner (first win or Change winner) and scores it:
-- guesser max(300, 1000 x time left / Round time) at the Guess's submit time,
-- Drawer a flat 500. Points live on the Round, so a change simply replaces them.
CREATE OR REPLACE FUNCTION public.pictionary_award(p_round_id uuid, p_comment_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  UPDATE public.pictionary_rounds r
     SET winner_comment_id = c.id,
         winner_participant_id = c.participant_id,
         winner_points = greatest(300, least(1000, floor(
           1000 * greatest(0, extract(epoch FROM r.ends_at - c.created_at)) / s.pictionary_round_seconds)::integer)),
         drawer_points = 500,
         end_reason = 'guessed'
    FROM public.comments c, public.sessions s
   WHERE r.id = p_round_id AND c.id = p_comment_id AND s.id = r.session_id
  RETURNING r.* INTO v_round;
  RETURN v_round;
END;
$$;

REVOKE ALL ON FUNCTION public.pictionary_norm(text, boolean) FROM public, anon, authenticated;
REVOKE ALL ON FUNCTION public.pictionary_matches(text, text) FROM public, anon, authenticated;
REVOKE ALL ON FUNCTION public.pictionary_award(uuid, uuid) FROM public, anon, authenticated;

-- ---- submit a Guess (join token) -------------------------------------------------
-- Only a joined Participant who is not the Drawer, inside the Drawing window,
-- one Guess per 2 seconds. The Round row is locked, so the first match wins and
-- a Guess arriving after it finds the Round closed and is refused. Returns the
-- stored Guess and whether it won.
CREATE OR REPLACE FUNCTION public.submit_pictionary_guess(p_join_token text, p_body text)
RETURNS TABLE (comment_id uuid, won boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_round public.pictionary_rounds%ROWTYPE;
  v_body text := btrim(coalesce(p_body, ''));
  v_id uuid;
  v_won boolean;
BEGIN
  v_participant := public.pictionary_participant(p_join_token);
  SELECT * INTO v_round FROM public.pictionary_rounds
   WHERE session_id = v_participant.session_id ORDER BY round_number DESC LIMIT 1 FOR UPDATE;
  IF NOT FOUND OR v_round.status <> 'drawing' OR now() >= v_round.ends_at THEN
    RAISE EXCEPTION 'Guesses are not open right now';
  END IF;
  IF v_round.drawer_id = v_participant.id THEN
    RAISE EXCEPTION 'The drawer cannot guess';
  END IF;
  IF v_body = '' THEN
    RAISE EXCEPTION 'Type a guess first';
  END IF;
  IF EXISTS (SELECT 1 FROM public.comments c
              WHERE c.participant_id = v_participant.id AND c.round_id IS NOT NULL
                AND c.created_at > now() - interval '2 seconds') THEN
    RAISE EXCEPTION 'Please wait a moment before guessing again';
  END IF;

  INSERT INTO public.comments (round_id, participant_id, body)
  VALUES (v_round.id, v_participant.id, left(v_body, 500))
  RETURNING id INTO v_id;

  v_won := public.pictionary_matches(v_body,
    (SELECT w.word FROM public.pictionary_words w WHERE w.used_round_id = v_round.id));
  IF v_won THEN
    PERFORM public.end_pictionary_round(v_round.id, 'guessed');
    PERFORM public.pictionary_award(v_round.id, v_id);
  END IF;
  RETURN QUERY SELECT v_id, v_won;
END;
$$;

-- ---- host pick / Change winner (organizer) ---------------------------------------
-- Makes any Guess of the newest Round the winner: ends a Round still drawing,
-- awards a timed-out or skipped one, or moves the win from the old winner.
-- Allowed until the next Round starts.
CREATE OR REPLACE FUNCTION public.pick_pictionary_winner(p_session_id uuid, p_comment_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  PERFORM public.pictionary_owned_session(p_session_id);
  SELECT * INTO v_round FROM public.pictionary_rounds
   WHERE session_id = p_session_id ORDER BY round_number DESC LIMIT 1;
  IF NOT FOUND OR v_round.status = 'choosing' THEN
    RAISE EXCEPTION 'There is no round to pick a winner for';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.comments WHERE id = p_comment_id AND round_id = v_round.id) THEN
    RAISE EXCEPTION 'That guess is not from the current round';
  END IF;
  IF v_round.status = 'drawing' THEN
    PERFORM public.end_pictionary_round(v_round.id, 'guessed');
  END IF;
  RETURN public.pictionary_award(v_round.id, p_comment_id);
END;
$$;

REVOKE ALL ON FUNCTION public.pick_pictionary_winner(uuid, uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.pick_pictionary_winner(uuid, uuid) TO authenticated;

-- ---- reads ------------------------------------------------------------------------
-- The Guess feed of a Round (default: the newest), oldest first. comments has
-- no policy for Round Guesses, so everyone reads the feed through this.
CREATE OR REPLACE FUNCTION public.get_pictionary_guesses(p_session_id uuid, p_round_id uuid DEFAULT NULL)
RETURNS TABLE (
  comment_id uuid,
  round_id uuid,
  participant_id uuid,
  author_name text,
  body text,
  created_at timestamptz,
  is_winner boolean
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT c.id, c.round_id, c.participant_id, coalesce(p.name, p.external_id, 'Player'),
         c.body, c.created_at, (r.winner_comment_id = c.id)
    FROM public.pictionary_rounds r
    JOIN public.sessions s ON s.id = r.session_id
    JOIN public.comments c ON c.round_id = r.id
    JOIN public.participants p ON p.id = c.participant_id
   WHERE r.session_id = p_session_id
     AND (s.is_active = true OR s.owner_id = auth.uid())
     AND r.id = coalesce(p_round_id, (SELECT r2.id FROM public.pictionary_rounds r2
                                       WHERE r2.session_id = p_session_id
                                       ORDER BY r2.round_number DESC LIMIT 1))
   ORDER BY c.created_at, c.id;
$$;

-- Ranked totals in the columns the Leaderboard component reads. A
-- Participant's Score is the winner_points of Rounds they won plus the
-- drawer_points of Rounds they drew. Equal Scores share a rank.
CREATE OR REPLACE FUNCTION public.get_pictionary_leaderboard(p_session_id uuid)
RETURNS TABLE (
  participant_id uuid,
  display_name text,
  score integer,
  answered_count integer,
  finished_at timestamptz,
  rank bigint,
  total_response_ms bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT sub.id, sub.display_name, sub.score, 0, NULL::timestamptz,
         rank() OVER (ORDER BY sub.score DESC), 0::bigint
    FROM (
      SELECT p.id, coalesce(p.name, p.external_id, 'Player') AS display_name,
             (coalesce((SELECT sum(r.winner_points) FROM public.pictionary_rounds r WHERE r.winner_participant_id = p.id), 0)
            + coalesce((SELECT sum(r.drawer_points) FROM public.pictionary_rounds r WHERE r.drawer_id = p.id), 0))::integer AS score
        FROM public.participants p
        JOIN public.sessions s ON s.id = p.session_id
       WHERE p.session_id = p_session_id AND s.session_type = 'pictionary'
         AND (s.is_active = true OR s.owner_id = auth.uid())
    ) sub
   ORDER BY 6, 2;
$$;

-- One row per revealed Round: the Word, Drawer, winner (NULL = nobody), points
-- and seconds from the start of drawing to the winning Guess.
CREATE OR REPLACE FUNCTION public.get_pictionary_results(p_session_id uuid)
RETURNS TABLE (
  round_number integer,
  word text,
  drawer_id uuid,
  drawer_name text,
  winner_participant_id uuid,
  winner_name text,
  winner_points integer,
  drawer_points integer,
  seconds_to_guess numeric,
  end_reason text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT r.round_number, r.word, r.drawer_id, coalesce(d.name, d.external_id, 'Player'),
         r.winner_participant_id, CASE WHEN w.id IS NULL THEN NULL ELSE coalesce(w.name, w.external_id, 'Player') END,
         r.winner_points, r.drawer_points,
         round(extract(epoch FROM c.created_at - r.started_at)::numeric, 1),
         r.end_reason
    FROM public.pictionary_rounds r
    JOIN public.sessions s ON s.id = r.session_id
    LEFT JOIN public.participants d ON d.id = r.drawer_id
    LEFT JOIN public.participants w ON w.id = r.winner_participant_id
    LEFT JOIN public.comments c ON c.id = r.winner_comment_id
   WHERE r.session_id = p_session_id AND r.status = 'revealed'
     AND (s.is_active = true OR s.owner_id = auth.uid())
   ORDER BY r.round_number;
$$;

REVOKE ALL ON FUNCTION public.submit_pictionary_guess(text, text) FROM public;
GRANT EXECUTE ON FUNCTION public.submit_pictionary_guess(text, text) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.get_pictionary_guesses(uuid, uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_pictionary_guesses(uuid, uuid) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.get_pictionary_leaderboard(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_pictionary_leaderboard(uuid) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.get_pictionary_results(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.get_pictionary_results(uuid) TO anon, authenticated;

-- Pictionary: public letter blanks. word_pattern is the Word with letters/digits masked
-- as "_" (punctuation kept, whitespace collapsed to single spaces), e.g. "ice cream" -> "___ _____".
-- NULL until a Word is chosen; the Word itself stays hidden until the reveal.
ALTER TABLE public.pictionary_rounds ADD COLUMN IF NOT EXISTS word_pattern text;

CREATE OR REPLACE FUNCTION public.pictionary_word_pattern(p_word text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT regexp_replace(regexp_replace(btrim(p_word), '\w', '_', 'g'), '\s+', ' ', 'g')
$$;
REVOKE ALL ON FUNCTION public.pictionary_word_pattern(text) FROM public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.pictionary_begin_drawing(p_round_id uuid, p_word_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  UPDATE public.pictionary_words SET used_round_id = p_round_id WHERE id = p_word_id;
  UPDATE public.pictionary_words SET offered_round_id = NULL WHERE offered_round_id = p_round_id;
  UPDATE public.pictionary_rounds r
     SET status = 'drawing', started_at = now(),
         ends_at = now() + make_interval(secs => s.pictionary_round_seconds),
         word_pattern = (SELECT public.pictionary_word_pattern(w.word) FROM public.pictionary_words w WHERE w.id = p_word_id)
    FROM public.sessions s
   WHERE r.id = p_round_id AND s.id = r.session_id
  RETURNING r.* INTO v_round;
  RETURN v_round;
END;
$$;
REVOKE ALL ON FUNCTION public.pictionary_begin_drawing(uuid, uuid) FROM public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.pick_another_pictionary_drawer(p_session_id uuid, p_drawer_id uuid DEFAULT NULL)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
  v_drawer uuid := p_drawer_id;
BEGIN
  PERFORM public.pictionary_owned_session(p_session_id);
  SELECT * INTO v_round FROM public.pictionary_rounds WHERE session_id = p_session_id ORDER BY round_number DESC LIMIT 1;
  IF NOT FOUND OR v_round.status = 'revealed' THEN
    RAISE EXCEPTION 'There is no live round to change the drawer of';
  END IF;

  IF v_drawer IS NULL THEN
    v_drawer := public.pictionary_pick_drawer(p_session_id, v_round.drawer_id);
    IF v_drawer IS NULL THEN
      RAISE EXCEPTION 'There is no other participant to draw';
    END IF;
  ELSIF v_drawer IS NOT DISTINCT FROM v_round.drawer_id THEN
    RAISE EXCEPTION 'That participant is already the drawer';
  ELSIF NOT EXISTS (SELECT 1 FROM public.participants WHERE id = v_drawer AND session_id = p_session_id) THEN
    RAISE EXCEPTION 'That participant is not in this session';
  END IF;

  UPDATE public.pictionary_words SET used_round_id = NULL WHERE used_round_id = v_round.id;
  UPDATE public.pictionary_rounds
     SET drawer_id = v_drawer, status = 'choosing', started_at = NULL, ends_at = NULL,
         word_pattern = NULL, choose_deadline = now() + interval '15 seconds'
   WHERE id = v_round.id
  RETURNING * INTO v_round;
  PERFORM public.pictionary_offer_words(v_round.id);
  RETURN v_round;
END;
$$;
REVOKE ALL ON FUNCTION public.pick_another_pictionary_drawer(uuid, uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.pick_another_pictionary_drawer(uuid, uuid) TO authenticated;

-- ============================================================================
-- Pictionary review fixes: plural matching, Round timing, swap and race fixes
-- ============================================================================

-- ---- matching ---------------------------------------------------------------
-- Lowercase and strip punctuation (shared by norm and the word splitter).
CREATE OR REPLACE FUNCTION public.pictionary_clean(p_text text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT btrim(regexp_replace(lower(coalesce(p_text, '')), '[^[:alnum:][:space:]]', '', 'g'))
$$;

-- Clean, optionally drop a leading a/an/the, remove spaces. No plural stripping:
-- pictionary_forms adds those so both sides are compared with and without it.
CREATE OR REPLACE FUNCTION public.pictionary_norm(p_text text, p_drop_article boolean)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_s text := public.pictionary_clean(p_text);
BEGIN
  IF p_drop_article THEN
    v_s := regexp_replace(v_s, '^(a|an|the)\s+', '');
  END IF;
  RETURN regexp_replace(v_s, '\s+', '', 'g');
END;
$$;

-- The string plus its singular guesses (drop s, drop es). A stem under 3 letters
-- is never produced, so "bus" is not "bu" and short words stay strict.
CREATE OR REPLACE FUNCTION public.pictionary_forms(p_s text)
RETURNS text[]
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT ARRAY[p_s]
      || CASE WHEN p_s ~ 's$' AND char_length(p_s) >= 4 THEN ARRAY[left(p_s, -1)] ELSE ARRAY[]::text[] END
      || CASE WHEN p_s ~ 'es$' AND char_length(p_s) >= 5 THEN ARRAY[left(p_s, -2)] ELSE ARRAY[]::text[] END
$$;

-- Does the Guess match the Word? Equal (with or without a plural), or within the
-- typo allowance (0 for up to 4 letters, 1 for 5-8, 2 for 9+). A Guess of up to 5
-- words also matches on any single word or any adjacent pair.
CREATE OR REPLACE FUNCTION public.pictionary_matches(p_guess text, p_word text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_word text := public.pictionary_norm(p_word, true);
  v_wforms text[] := public.pictionary_forms(v_word);
  v_allow integer;
  v_words text[] := regexp_split_to_array(public.pictionary_clean(p_guess), '\s+');
  v_cands text[] := ARRAY[public.pictionary_norm(p_guess, true)];
  v_c text;
  v_cf text;
  v_wf text;
BEGIN
  IF v_word = '' THEN RETURN false; END IF;
  v_allow := CASE WHEN char_length(v_word) <= 4 THEN 0 WHEN char_length(v_word) <= 8 THEN 1 ELSE 2 END;
  IF array_length(v_words, 1) BETWEEN 2 AND 5 THEN
    FOR i IN 1..array_length(v_words, 1) LOOP
      v_cands := v_cands || public.pictionary_norm(v_words[i], false);
      IF i < array_length(v_words, 1) THEN
        v_cands := v_cands || public.pictionary_norm(v_words[i] || v_words[i + 1], false);
      END IF;
    END LOOP;
  END IF;
  FOREACH v_c IN ARRAY v_cands LOOP
    IF v_c = '' THEN CONTINUE; END IF;
    FOREACH v_cf IN ARRAY public.pictionary_forms(v_c) LOOP
      FOREACH v_wf IN ARRAY v_wforms LOOP
        -- the length check also keeps levenshtein under its 255-character limit
        IF abs(char_length(v_cf) - char_length(v_wf)) <= v_allow
           AND extensions.levenshtein(v_cf, v_wf) <= v_allow THEN
          RETURN true;
        END IF;
      END LOOP;
    END LOOP;
  END LOOP;
  RETURN false;
END;
$$;
REVOKE ALL ON FUNCTION public.pictionary_clean(text) FROM public, anon, authenticated;
REVOKE ALL ON FUNCTION public.pictionary_forms(text) FROM public, anon, authenticated;

-- ---- scoring from the Round's own timing -------------------------------------
-- Round time is started_at to ends_at, so editing the session setting never
-- changes a live Round's scores or Change winner.
CREATE OR REPLACE FUNCTION public.pictionary_award(p_round_id uuid, p_comment_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  UPDATE public.pictionary_rounds r
     SET winner_comment_id = c.id,
         winner_participant_id = c.participant_id,
         winner_points = greatest(300, least(1000, floor(
           1000 * greatest(0, extract(epoch FROM r.ends_at - c.created_at))
                / nullif(extract(epoch FROM r.ends_at - r.started_at), 0))::integer)),
         drawer_points = 500,
         end_reason = 'guessed'
    FROM public.comments c
   WHERE r.id = p_round_id AND c.id = p_comment_id
  RETURNING r.* INTO v_round;
  RETURN v_round;
END;
$$;
REVOKE ALL ON FUNCTION public.pictionary_award(uuid, uuid) FROM public, anon, authenticated;

-- ---- round time lock ---------------------------------------------------------
-- As before, plus pictionary_round_seconds freezes once the first Round exists.
CREATE OR REPLACE FUNCTION public.prevent_identity_change_after_votes()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF (NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored
      OR NEW.score_time_limit_seconds IS DISTINCT FROM OLD.score_time_limit_seconds
      OR NEW.quiz_format IS DISTINCT FROM OLD.quiz_format)
     AND EXISTS (
       SELECT 1 FROM public.votes v
       JOIN public.questions q ON q.id = v.question_id
       WHERE q.session_id = NEW.id
     )
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after voting has started';
  END IF;

  -- Wheel -> Comments changes no flag above, so the type itself is checked.
  IF (NEW.session_type IS DISTINCT FROM OLD.session_type
      OR NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored)
     AND EXISTS (SELECT 1 FROM public.wheel_spins w WHERE w.session_id = NEW.id)
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after the wheel has been spun';
  END IF;

  IF (NEW.session_type IS DISTINCT FROM OLD.session_type
      OR NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored)
     AND EXISTS (SELECT 1 FROM public.pictionary_rounds r WHERE r.session_id = NEW.id)
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after the first Pictionary round has started';
  END IF;

  IF NEW.pictionary_round_seconds IS DISTINCT FROM OLD.pictionary_round_seconds
     AND EXISTS (SELECT 1 FROM public.pictionary_rounds r WHERE r.session_id = NEW.id)
  THEN
    RAISE EXCEPTION 'The round time cannot be changed after the first Pictionary round has started';
  END IF;
  RETURN NEW;
END;
$$;

-- ---- submit a Guess: lock the session row, stamp real server time -----------------
-- Same session-row lock as the owner functions, so a Guess, a skip, a timeout and
-- an auto-pick are serialised and each re-reads the Round after the lock. created_at
-- is clock_timestamp(), so first match = order of real server time, not of
-- transaction start.
CREATE OR REPLACE FUNCTION public.submit_pictionary_guess(p_join_token text, p_body text)
RETURNS TABLE (comment_id uuid, won boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_round public.pictionary_rounds%ROWTYPE;
  v_body text := btrim(coalesce(p_body, ''));
  v_id uuid;
  v_won boolean;
BEGIN
  v_participant := public.pictionary_participant(p_join_token);
  PERFORM 1 FROM public.sessions WHERE id = v_participant.session_id FOR UPDATE;
  SELECT * INTO v_round FROM public.pictionary_rounds
   WHERE session_id = v_participant.session_id ORDER BY round_number DESC LIMIT 1 FOR UPDATE;
  IF NOT FOUND OR v_round.status <> 'drawing' OR clock_timestamp() >= v_round.ends_at THEN
    RAISE EXCEPTION 'Guesses are not open right now';
  END IF;
  IF v_round.drawer_id = v_participant.id THEN
    RAISE EXCEPTION 'The drawer cannot guess';
  END IF;
  IF v_body = '' THEN
    RAISE EXCEPTION 'Type a guess first';
  END IF;
  IF EXISTS (SELECT 1 FROM public.comments c
              WHERE c.participant_id = v_participant.id AND c.round_id IS NOT NULL
                AND c.created_at > clock_timestamp() - interval '2 seconds') THEN
    RAISE EXCEPTION 'Please wait a moment before guessing again';
  END IF;

  INSERT INTO public.comments (round_id, participant_id, body, created_at)
  VALUES (v_round.id, v_participant.id, left(v_body, 500), clock_timestamp())
  RETURNING id INTO v_id;

  v_won := public.pictionary_matches(v_body,
    (SELECT w.word FROM public.pictionary_words w WHERE w.used_round_id = v_round.id));
  IF v_won THEN
    PERFORM public.end_pictionary_round(v_round.id, 'guessed');
    PERFORM public.pictionary_award(v_round.id, v_id);
  END IF;
  RETURN QUERY SELECT v_id, v_won;
END;
$$;

-- ---- the Drawer's pick: same lock ------------------------------------------------
CREATE OR REPLACE FUNCTION public.choose_pictionary_word(p_join_token text, p_word_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_participant public.participants%ROWTYPE;
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  v_participant := public.pictionary_participant(p_join_token);
  PERFORM 1 FROM public.sessions WHERE id = v_participant.session_id FOR UPDATE;
  SELECT * INTO v_round FROM public.pictionary_rounds
   WHERE session_id = v_participant.session_id ORDER BY round_number DESC LIMIT 1 FOR UPDATE;
  IF NOT FOUND OR v_round.status <> 'choosing' OR v_round.drawer_id IS DISTINCT FROM v_participant.id THEN
    RAISE EXCEPTION 'You are not choosing a word';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.pictionary_words WHERE id = p_word_id AND offered_round_id = v_round.id) THEN
    RAISE EXCEPTION 'That word was not offered to you';
  END IF;
  RETURN public.pictionary_begin_drawing(v_round.id, p_word_id);
END;
$$;

-- ---- auto-pick: a no-op unless the Round is still choosing with offers ------------
CREATE OR REPLACE FUNCTION public.auto_pick_pictionary_word(p_session_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
  v_word uuid;
BEGIN
  PERFORM public.pictionary_owned_session(p_session_id);
  SELECT * INTO v_round FROM public.pictionary_rounds WHERE session_id = p_session_id ORDER BY round_number DESC LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'No word is waiting to be picked';
  END IF;
  -- the Drawer picked (or the Round ended) while this call waited for the lock
  IF v_round.status <> 'choosing' THEN
    RETURN v_round;
  END IF;
  IF now() < v_round.choose_deadline THEN
    RAISE EXCEPTION 'The time to choose is not up yet';
  END IF;
  SELECT id INTO v_word FROM public.pictionary_words WHERE offered_round_id = v_round.id ORDER BY random() LIMIT 1;
  IF v_word IS NULL THEN
    RETURN v_round;
  END IF;
  RETURN public.pictionary_begin_drawing(v_round.id, v_word);
END;
$$;

-- ---- pick another Drawer: Guesses belong to the old Word and timer --------------
-- The Round's Guesses are deleted with the swap: they were judged against the old
-- Word and scored against the old ends_at, and one may be by the new Drawer.
CREATE OR REPLACE FUNCTION public.pick_another_pictionary_drawer(p_session_id uuid, p_drawer_id uuid DEFAULT NULL)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
  v_drawer uuid := p_drawer_id;
BEGIN
  PERFORM public.pictionary_owned_session(p_session_id);
  SELECT * INTO v_round FROM public.pictionary_rounds WHERE session_id = p_session_id ORDER BY round_number DESC LIMIT 1;
  IF NOT FOUND OR v_round.status = 'revealed' THEN
    RAISE EXCEPTION 'There is no live round to change the drawer of';
  END IF;

  IF v_drawer IS NULL THEN
    v_drawer := public.pictionary_pick_drawer(p_session_id, v_round.drawer_id);
    IF v_drawer IS NULL THEN
      RAISE EXCEPTION 'There is no other participant to draw';
    END IF;
  ELSIF v_drawer IS NOT DISTINCT FROM v_round.drawer_id THEN
    RAISE EXCEPTION 'That participant is already the drawer';
  ELSIF NOT EXISTS (SELECT 1 FROM public.participants WHERE id = v_drawer AND session_id = p_session_id) THEN
    RAISE EXCEPTION 'That participant is not in this session';
  END IF;

  DELETE FROM public.comments WHERE round_id = v_round.id;
  UPDATE public.pictionary_words SET used_round_id = NULL WHERE used_round_id = v_round.id;
  UPDATE public.pictionary_rounds
     SET drawer_id = v_drawer, status = 'choosing', started_at = NULL, ends_at = NULL,
         word_pattern = NULL, choose_deadline = now() + interval '15 seconds'
   WHERE id = v_round.id
  RETURNING * INTO v_round;
  PERFORM public.pictionary_offer_words(v_round.id);
  RETURN v_round;
END;
$$;
REVOKE ALL ON FUNCTION public.pick_another_pictionary_drawer(uuid, uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.pick_another_pictionary_drawer(uuid, uuid) TO authenticated;

-- ---- host pick: never the Drawer's own Guess --------------------------------------
CREATE OR REPLACE FUNCTION public.pick_pictionary_winner(p_session_id uuid, p_comment_id uuid)
RETURNS public.pictionary_rounds
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_round public.pictionary_rounds%ROWTYPE;
BEGIN
  PERFORM public.pictionary_owned_session(p_session_id);
  SELECT * INTO v_round FROM public.pictionary_rounds
   WHERE session_id = p_session_id ORDER BY round_number DESC LIMIT 1;
  IF NOT FOUND OR v_round.status = 'choosing' THEN
    RAISE EXCEPTION 'There is no round to pick a winner for';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.comments WHERE id = p_comment_id AND round_id = v_round.id) THEN
    RAISE EXCEPTION 'That guess is not from the current round';
  END IF;
  IF EXISTS (SELECT 1 FROM public.comments WHERE id = p_comment_id AND participant_id = v_round.drawer_id) THEN
    RAISE EXCEPTION 'The drawer cannot win their own round';
  END IF;
  IF v_round.status = 'drawing' THEN
    PERFORM public.end_pictionary_round(v_round.id, 'guessed');
  END IF;
  RETURN public.pictionary_award(v_round.id, p_comment_id);
END;
$$;
REVOKE ALL ON FUNCTION public.pick_pictionary_winner(uuid, uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.pick_pictionary_winner(uuid, uuid) TO authenticated;

-- Pictionary: the host can Remove a participant (spec #50, story 24). Same as the existing
-- function plus 'pictionary'. Round, winner and Drawer references are ON DELETE SET NULL, so a
-- removed Drawer leaves the Round recoverable with Pick another Drawer, and Guesses cascade.
CREATE OR REPLACE FUNCTION public.remove_participant(p_participant_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  SELECT s.* INTO v_session
    FROM public.participants p
    JOIN public.sessions s ON s.id = p.session_id
   WHERE p.id = p_participant_id;

  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Participant not found';
  END IF;
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type NOT IN ('quiz', 'comments', 'pictionary') THEN
    RAISE EXCEPTION 'Participants can only be removed from a quiz, comments or Pictionary session';
  END IF;

  DELETE FROM public.participants WHERE id = p_participant_id;
END;
$$;

REVOKE ALL ON FUNCTION public.remove_participant(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.remove_participant(uuid) TO authenticated;


-- ============================================================================
-- Team Split
-- ============================================================================

-- Team Split: Participants join by QR, the host splits them at random into
-- 2 to 8 groups, and each phone turns its group's colour. A group is just an
-- index (0..N-1) on the Participant; the colours live in lib/groupPalette.js.

ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_session_type_check;
ALTER TABLE sessions ADD CONSTRAINT sessions_session_type_check
  CHECK (session_type IN ('poll', 'quiz', 'comments', 'treasure_hunt', 'wheel', 'pictionary', 'groups'));

ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_type_consistency;
ALTER TABLE sessions ADD CONSTRAINT sessions_type_consistency CHECK (
     (session_type = 'poll'          AND participation_mode = 'anonymous'  AND NOT is_scored)
  OR (session_type = 'quiz'          AND participation_mode = 'identified')
  OR (session_type = 'comments'      AND participation_mode = 'identified' AND NOT is_scored)
  OR (session_type = 'treasure_hunt' AND participation_mode = 'anonymous'  AND NOT is_scored)
  OR (session_type = 'wheel'         AND participation_mode = 'identified' AND NOT is_scored
                                     AND identity_requires_name AND NOT identity_requires_id)
  OR (session_type = 'pictionary'    AND participation_mode = 'identified' AND is_scored
                                     AND identity_requires_name AND NOT identity_requires_id)
  OR (session_type = 'groups'        AND participation_mode = 'identified' AND NOT is_scored
                                     AND identity_requires_name AND NOT identity_requires_id)
);

-- NULL group_count: not split yet (the lobby).
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS group_count integer;
ALTER TABLE sessions DROP CONSTRAINT IF EXISTS sessions_group_count_check;
ALTER TABLE sessions ADD CONSTRAINT sessions_group_count_check CHECK (group_count BETWEEN 2 AND 8);
ALTER TABLE participants ADD COLUMN IF NOT EXISTS group_index integer;

-- ---- a late joiner goes into the smallest group (lowest index on a tie) -----
CREATE OR REPLACE FUNCTION public.assign_late_joiner_group()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_count integer;
BEGIN
  -- Session row lock: serialises with split_groups and other joins.
  SELECT s.group_count INTO v_count FROM public.sessions s
   WHERE s.id = NEW.session_id AND s.session_type = 'groups'
   FOR UPDATE;
  NEW.group_index := NULL;
  IF v_count IS NOT NULL THEN
    SELECT g INTO NEW.group_index
      FROM generate_series(0, v_count - 1) g
      LEFT JOIN public.participants p ON p.session_id = NEW.session_id AND p.group_index = g
     GROUP BY g ORDER BY count(p.id), g LIMIT 1;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.assign_late_joiner_group() FROM public;
DROP TRIGGER IF EXISTS assign_late_joiner_group ON participants;
CREATE TRIGGER assign_late_joiner_group BEFORE INSERT ON participants
  FOR EACH ROW EXECUTE FUNCTION public.assign_late_joiner_group();

-- ---- host controls ------------------------------------------------------------
-- Locks and returns the caller's own Team Split session, or refuses.
CREATE OR REPLACE FUNCTION public.owned_groups_session(p_session_id uuid)
RETURNS public.sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  SELECT * INTO v_session FROM public.sessions
   WHERE id = p_session_id AND owner_id = auth.uid() FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type <> 'groups' THEN
    RAISE EXCEPTION 'This session is not a Team Split';
  END IF;
  RETURN v_session;
END;
$$;
REVOKE ALL ON FUNCTION public.owned_groups_session(uuid) FROM public, anon, authenticated;

-- Split, and Shuffle again: everyone is re-dealt at random into p_count groups
-- whose sizes differ by at most one.
CREATE OR REPLACE FUNCTION public.split_groups(p_session_id uuid, p_count integer)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM public.owned_groups_session(p_session_id);
  IF p_count IS NULL OR p_count < 2 OR p_count > 8 THEN
    RAISE EXCEPTION 'Choose between 2 and 8 groups';
  END IF;
  IF (SELECT count(*) FROM public.participants WHERE session_id = p_session_id) < p_count THEN
    RAISE EXCEPTION 'There are not enough participants for % groups', p_count;
  END IF;
  UPDATE public.sessions SET group_count = p_count WHERE id = p_session_id;
  UPDATE public.participants p SET group_index = (d.n - 1) % p_count
    FROM (SELECT id, row_number() OVER (ORDER BY random()) AS n
            FROM public.participants WHERE session_id = p_session_id) d
   WHERE p.id = d.id;
END;
$$;
REVOKE ALL ON FUNCTION public.split_groups(uuid, integer) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.split_groups(uuid, integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.reset_groups(p_session_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM public.owned_groups_session(p_session_id);
  UPDATE public.sessions SET group_count = NULL WHERE id = p_session_id;
  UPDATE public.participants SET group_index = NULL WHERE session_id = p_session_id;
END;
$$;
REVOKE ALL ON FUNCTION public.reset_groups(uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.reset_groups(uuid) TO authenticated;

-- ---- the phone reads only its own group --------------------------------------
CREATE OR REPLACE FUNCTION public.get_my_group(p_join_token text)
RETURNS TABLE (group_index integer)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT p.group_index FROM public.participants p
    JOIN public.sessions s ON s.id = p.session_id
   WHERE p.join_token = p_join_token AND s.session_type = 'groups';
$$;
REVOKE ALL ON FUNCTION public.get_my_group(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_my_group(text) TO anon, authenticated;

-- ---- as before, plus the type is locked while the room is split --------------
CREATE OR REPLACE FUNCTION public.prevent_identity_change_after_votes()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF (NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored
      OR NEW.score_time_limit_seconds IS DISTINCT FROM OLD.score_time_limit_seconds
      OR NEW.quiz_format IS DISTINCT FROM OLD.quiz_format)
     AND EXISTS (
       SELECT 1 FROM public.votes v
       JOIN public.questions q ON q.id = v.question_id
       WHERE q.session_id = NEW.id
     )
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after voting has started';
  END IF;

  -- Wheel -> Comments changes no flag above, so the type itself is checked.
  IF (NEW.session_type IS DISTINCT FROM OLD.session_type
      OR NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored)
     AND EXISTS (SELECT 1 FROM public.wheel_spins w WHERE w.session_id = NEW.id)
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after the wheel has been spun';
  END IF;

  IF (NEW.session_type IS DISTINCT FROM OLD.session_type
      OR NEW.participation_mode IS DISTINCT FROM OLD.participation_mode
      OR NEW.identity_requires_name IS DISTINCT FROM OLD.identity_requires_name
      OR NEW.identity_requires_id IS DISTINCT FROM OLD.identity_requires_id
      OR NEW.is_scored IS DISTINCT FROM OLD.is_scored)
     AND EXISTS (SELECT 1 FROM public.pictionary_rounds r WHERE r.session_id = NEW.id)
  THEN
    RAISE EXCEPTION 'The session type cannot be changed after the first Pictionary round has started';
  END IF;

  IF (NEW.session_type IS DISTINCT FROM OLD.session_type
      OR NEW.participation_mode IS DISTINCT FROM OLD.participation_mode)
     AND OLD.group_count IS NOT NULL
  THEN
    RAISE EXCEPTION 'The session type cannot be changed while the room is split into groups';
  END IF;

  IF NEW.pictionary_round_seconds IS DISTINCT FROM OLD.pictionary_round_seconds
     AND EXISTS (SELECT 1 FROM public.pictionary_rounds r WHERE r.session_id = NEW.id)
  THEN
    RAISE EXCEPTION 'The round time cannot be changed after the first Pictionary round has started';
  END IF;
  RETURN NEW;
END;
$$;

-- ---- as before, plus Clear also returns the room to the lobby ----------------
CREATE OR REPLACE FUNCTION public.clear_session_responses(p_session_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  SELECT * INTO v_session FROM public.sessions WHERE id = p_session_id;
  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type = 'treasure_hunt' THEN
    RAISE EXCEPTION 'A treasure hunt has no responses to clear';
  END IF;

  DELETE FROM public.votes
   WHERE question_id IN (SELECT id FROM public.questions WHERE session_id = p_session_id);
  DELETE FROM public.wheel_spins WHERE session_id = p_session_id;
  -- Cascades to comments, identified votes and joined wheel Entries.
  DELETE FROM public.participants WHERE session_id = p_session_id;

  UPDATE public.wheel_entries SET removed_at = NULL
   WHERE session_id = p_session_id AND removed_at IS NOT NULL;

  IF v_session.is_scored THEN
    UPDATE public.questions SET opened_at = NULL, revealed_at = NULL
     WHERE session_id = p_session_id;
    UPDATE public.sessions
       SET current_question_index = CASE WHEN current_question_index IS NULL THEN NULL ELSE -1 END,
           results_revealed = false,
           show_leaderboard = false,
           scored_closed = false
     WHERE id = p_session_id;
  END IF;

  UPDATE public.sessions SET responses_cleared_at = now(), group_count = NULL WHERE id = p_session_id;
END;
$$;
REVOKE ALL ON FUNCTION public.clear_session_responses(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.clear_session_responses(uuid) TO authenticated;

-- ---- as before, plus Team Split ----------------------------------------------
CREATE OR REPLACE FUNCTION public.remove_participant(p_participant_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  SELECT s.* INTO v_session
    FROM public.participants p
    JOIN public.sessions s ON s.id = p.session_id
   WHERE p.id = p_participant_id;

  IF NOT FOUND OR v_session.owner_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Participant not found';
  END IF;
  IF NOT public.is_organizer() THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF v_session.session_type NOT IN ('quiz', 'comments', 'pictionary', 'groups') THEN
    RAISE EXCEPTION 'Participants can only be removed from a quiz, comments, Pictionary or Team Split session';
  END IF;

  DELETE FROM public.participants WHERE id = p_participant_id;
END;
$$;
REVOKE ALL ON FUNCTION public.remove_participant(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.remove_participant(uuid) TO authenticated;

-- Team Split: the host can name each group. Names are by colour slot (index
-- 0..7) and survive Shuffle and Reset. NULL or blank means the colour's name.
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS group_names text[];

CREATE OR REPLACE FUNCTION public.rename_group(p_session_id uuid, p_index integer, p_name text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_names text[];
  v_name text := left(btrim(coalesce(p_name, '')), 30);
BEGIN
  PERFORM public.owned_groups_session(p_session_id);
  IF p_index IS NULL OR p_index < 0 OR p_index > 7 THEN
    RAISE EXCEPTION 'Choose a group between 1 and 8';
  END IF;
  SELECT coalesce(group_names, ARRAY[]::text[]) INTO v_names FROM public.sessions WHERE id = p_session_id;
  -- Pad with NULLs so a name can be set past the current end of the array.
  WHILE coalesce(array_length(v_names, 1), 0) < 8 LOOP
    v_names := v_names || NULL::text;
  END LOOP;
  v_names[p_index + 1] := nullif(v_name, '');
  UPDATE public.sessions SET group_names = v_names WHERE id = p_session_id;
END;
$$;
REVOKE ALL ON FUNCTION public.rename_group(uuid, integer, text) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.rename_group(uuid, integer, text) TO authenticated;

-- ---- as before, plus the group's custom name ---------------------------------
DROP FUNCTION IF EXISTS public.get_my_group(text);
CREATE FUNCTION public.get_my_group(p_join_token text)
RETURNS TABLE (group_index integer, group_name text)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT p.group_index, s.group_names[p.group_index + 1] FROM public.participants p
    JOIN public.sessions s ON s.id = p.session_id
   WHERE p.join_token = p_join_token AND s.session_type = 'groups';
$$;
REVOKE ALL ON FUNCTION public.get_my_group(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_my_group(text) TO anon, authenticated;

-- Team Split: the host can drag a Participant into another group.
CREATE OR REPLACE FUNCTION public.move_to_group(p_participant_id uuid, p_index integer)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
BEGIN
  -- An unknown Participant gives a NULL session id, which the owner check refuses.
  SELECT * INTO v_session FROM public.owned_groups_session(
    (SELECT session_id FROM public.participants WHERE id = p_participant_id));
  IF v_session.group_count IS NULL THEN
    RAISE EXCEPTION 'Split the room first';
  END IF;
  IF p_index IS NULL OR p_index < 0 OR p_index >= v_session.group_count THEN
    RAISE EXCEPTION 'Choose one of the current groups';
  END IF;
  UPDATE public.participants SET group_index = p_index WHERE id = p_participant_id;
END;
$$;
REVOKE ALL ON FUNCTION public.move_to_group(uuid, integer) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.move_to_group(uuid, integer) TO authenticated;

-- Team Split: the host can recolour each group from a fixed palette. Colours are
-- by slot (index 0..7) and survive Shuffle and Reset. NULL means the slot's default.
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS group_colors text[];

CREATE OR REPLACE FUNCTION public.recolor_group(p_session_id uuid, p_index integer, p_hex text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_colors text[];
  v_hex text := lower(btrim(coalesce(p_hex, '')));
BEGIN
  PERFORM public.owned_groups_session(p_session_id);
  IF p_index IS NULL OR p_index < 0 OR p_index > 7 THEN
    RAISE EXCEPTION 'Choose a group between 1 and 8';
  END IF;
  IF v_hex <> '' AND v_hex !~ '^#[0-9a-f]{6}$' THEN
    RAISE EXCEPTION 'Choose a colour from the palette';
  END IF;
  SELECT coalesce(group_colors, ARRAY[]::text[]) INTO v_colors FROM public.sessions WHERE id = p_session_id;
  WHILE coalesce(array_length(v_colors, 1), 0) < 8 LOOP
    v_colors := v_colors || NULL::text;
  END LOOP;
  v_colors[p_index + 1] := nullif(v_hex, '');
  UPDATE public.sessions SET group_colors = v_colors WHERE id = p_session_id;
END;
$$;
REVOKE ALL ON FUNCTION public.recolor_group(uuid, integer, text) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.recolor_group(uuid, integer, text) TO authenticated;

-- ---- as before, plus the group's custom colour -------------------------------
DROP FUNCTION IF EXISTS public.get_my_group(text);
CREATE FUNCTION public.get_my_group(p_join_token text)
RETURNS TABLE (group_index integer, group_name text, group_color text)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT p.group_index, s.group_names[p.group_index + 1], s.group_colors[p.group_index + 1] FROM public.participants p
    JOIN public.sessions s ON s.id = p.session_id
   WHERE p.join_token = p_join_token AND s.session_type = 'groups';
$$;
REVOKE ALL ON FUNCTION public.get_my_group(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_my_group(text) TO anon, authenticated;

-- Team Split: the host can define Categories (e.g. Engineering / Design) before
-- people join. A participant picks one when joining, and the split deals every
-- category evenly across the groups. NULL or no categories means today's
-- random split. Categories are session setup: Reset and Clear keep them.
-- group_categories is a jsonb array of {"id","label"}; participants hold the id.
ALTER TABLE sessions ADD COLUMN IF NOT EXISTS group_categories jsonb;
ALTER TABLE participants ADD COLUMN IF NOT EXISTS group_category text;

-- p_categories: array of {"id"?, "label"}. 0 categories turns the feature off,
-- otherwise 2 to 8. A new row gets an id here; an existing id keeps its people
-- (a rename). Dropping a category that someone holds is refused.
CREATE OR REPLACE FUNCTION public.set_group_categories(p_session_id uuid, p_categories jsonb)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_item jsonb;
  v_label text;
  v_id text;
  v_out jsonb := '[]'::jsonb;
BEGIN
  PERFORM public.owned_groups_session(p_session_id);
  IF p_categories IS NULL OR jsonb_typeof(p_categories) <> 'array' THEN
    RAISE EXCEPTION 'Categories must be a list';
  END IF;
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_categories) LOOP
    v_label := left(btrim(coalesce(v_item->>'label', '')), 30);
    IF v_label = '' THEN
      RAISE EXCEPTION 'A category needs a name';
    END IF;
    v_id := v_item->>'id';
    IF v_id IS NULL OR v_id !~ '^[a-z0-9]{1,16}$' THEN
      v_id := substr(replace(gen_random_uuid()::text, '-', ''), 1, 8);
    END IF;
    v_out := v_out || jsonb_build_object('id', v_id, 'label', v_label);
  END LOOP;

  IF jsonb_array_length(v_out) NOT BETWEEN 2 AND 8 AND jsonb_array_length(v_out) <> 0 THEN
    RAISE EXCEPTION 'Use between 2 and 8 categories, or none';
  END IF;
  IF (SELECT count(DISTINCT lower(c->>'label')) FROM jsonb_array_elements(v_out) c) <> jsonb_array_length(v_out)
     OR (SELECT count(DISTINCT c->>'id') FROM jsonb_array_elements(v_out) c) <> jsonb_array_length(v_out) THEN
    RAISE EXCEPTION 'Category names must be different';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.participants p
     WHERE p.session_id = p_session_id AND p.group_category IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_out) c WHERE c->>'id' = p.group_category)
  ) THEN
    RAISE EXCEPTION 'A category that people have picked cannot be removed';
  END IF;

  UPDATE public.sessions
     SET group_categories = CASE WHEN jsonb_array_length(v_out) = 0 THEN NULL ELSE v_out END
   WHERE id = p_session_id;
END;
$$;
REVOKE ALL ON FUNCTION public.set_group_categories(uuid, jsonb) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.set_group_categories(uuid, jsonb) TO authenticated;

-- ---- as before, plus the category picked on the join form ---------------------
DROP FUNCTION IF EXISTS public.join_session(uuid, text, text, text);
CREATE OR REPLACE FUNCTION public.join_session(
  p_session_id uuid,
  p_name text,
  p_external_id text,
  p_join_token text,
  p_category text DEFAULT NULL
)
RETURNS TABLE (participant_id uuid, participant_name text, participant_external_id text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.sessions%ROWTYPE;
  v_name text := nullif(btrim(coalesce(p_name, '')), '');
  v_external text := nullif(btrim(coalesce(p_external_id, '')), '');
  v_category text := nullif(btrim(coalesce(p_category, '')), '');
  v_id uuid;
  v_known boolean;
BEGIN
  SELECT * INTO v_session FROM public.sessions
   WHERE id = p_session_id AND is_active = true
   FOR UPDATE;

  IF NOT FOUND OR v_session.participation_mode <> 'identified' THEN
    RAISE EXCEPTION 'This session is not accepting identified participants';
  END IF;
  IF NOT public.owner_has_access(v_session.owner_id) THEN
    RAISE EXCEPTION 'This session is closed';
  END IF;
  IF v_session.identity_requires_name AND v_name IS NULL THEN
    RAISE EXCEPTION 'A name is required to join';
  END IF;
  IF v_session.identity_requires_id AND v_external IS NULL THEN
    RAISE EXCEPTION 'An ID is required to join';
  END IF;
  IF p_join_token IS NULL OR btrim(p_join_token) = '' THEN
    RAISE EXCEPTION 'A join token is required';
  END IF;

  -- Only a Team Split with categories asks for one; anywhere else it is ignored.
  IF v_session.session_type = 'groups' AND v_session.group_categories IS NOT NULL THEN
    IF v_category IS NULL OR NOT EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_session.group_categories) c WHERE c->>'id' = v_category
    ) THEN
      RAISE EXCEPTION 'Choose a category to join';
    END IF;
  ELSE
    v_category := NULL;
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.participants
     WHERE session_id = p_session_id AND join_token = p_join_token
  ) INTO v_known;

  IF v_session.entries_closed AND NOT v_known THEN
    RAISE EXCEPTION 'Entries are closed for this session';
  END IF;

  IF v_session.max_participants IS NOT NULL AND
     (SELECT count(*) FROM public.participants WHERE session_id = p_session_id)
       >= v_session.max_participants THEN
    RAISE EXCEPTION 'This session is full';
  END IF;

  IF v_external IS NOT NULL THEN
    -- Same-token rule as before: a rejoin with the same external_id must also
    -- present the same join_token, so knowing an ID alone cannot steal it.
    INSERT INTO public.participants (session_id, name, external_id, join_token, group_category)
    VALUES (p_session_id, v_name, v_external, p_join_token, v_category)
    ON CONFLICT (session_id, external_id) WHERE external_id IS NOT NULL
    DO UPDATE SET name = EXCLUDED.name
      WHERE public.participants.join_token = EXCLUDED.join_token
    RETURNING id INTO v_id;

    IF v_id IS NULL THEN
      RAISE EXCEPTION 'This ID has already joined this session from a different device';
    END IF;
  ELSE
    INSERT INTO public.participants (session_id, name, external_id, join_token, group_category)
    VALUES (p_session_id, v_name, NULL, p_join_token, v_category)
    RETURNING id INTO v_id;
  END IF;

  RETURN QUERY
    SELECT p.id, p.name, p.external_id FROM public.participants p WHERE p.id = v_id;
END;
$$;
REVOKE ALL ON FUNCTION public.join_session(uuid, text, text, text, text) FROM public;
GRANT EXECUTE ON FUNCTION public.join_session(uuid, text, text, text, text) TO anon, authenticated;

-- ---- as before, plus: a late joiner goes where their category is thinnest -----
CREATE OR REPLACE FUNCTION public.assign_late_joiner_group()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_count integer;
BEGIN
  -- Session row lock: serialises with split_groups and other joins.
  SELECT s.group_count INTO v_count FROM public.sessions s
   WHERE s.id = NEW.session_id AND s.session_type = 'groups'
   FOR UPDATE;
  NEW.group_index := NULL;
  IF v_count IS NOT NULL THEN
    -- Fewest of their own category first, then the smallest group, then the lowest index.
    SELECT g INTO NEW.group_index
      FROM generate_series(0, v_count - 1) g
      LEFT JOIN public.participants p ON p.session_id = NEW.session_id AND p.group_index = g
     GROUP BY g
     ORDER BY count(p.id) FILTER (WHERE p.group_category IS NOT DISTINCT FROM NEW.group_category),
              count(p.id), g
     LIMIT 1;
  END IF;
  RETURN NEW;
END;
$$;

-- ---- as before, but each category is dealt evenly across the groups -----------
-- Shuffle inside each category, line the categories up, then deal round-robin:
-- totals differ by at most one, and so does each category's count per group.
-- A random starting group stops the first category always favouring group 1.
CREATE OR REPLACE FUNCTION public.split_groups(p_session_id uuid, p_count integer)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_offset integer := 0;
BEGIN
  PERFORM public.owned_groups_session(p_session_id);
  -- Without categories the deal is exactly as before (extras go to the first groups).
  IF (SELECT group_categories FROM public.sessions WHERE id = p_session_id) IS NOT NULL THEN
    v_offset := floor(random() * greatest(coalesce(p_count, 1), 1))::integer;
  END IF;
  IF p_count IS NULL OR p_count < 2 OR p_count > 8 THEN
    RAISE EXCEPTION 'Choose between 2 and 8 groups';
  END IF;
  IF (SELECT count(*) FROM public.participants WHERE session_id = p_session_id) < p_count THEN
    RAISE EXCEPTION 'There are not enough participants for % groups', p_count;
  END IF;
  UPDATE public.sessions SET group_count = p_count WHERE id = p_session_id;
  UPDATE public.participants p SET group_index = (d.n - 1 + v_offset) % p_count
    FROM (SELECT id, row_number() OVER (ORDER BY group_category NULLS LAST, random()) AS n
            FROM public.participants WHERE session_id = p_session_id) d
   WHERE p.id = d.id;
END;
$$;
REVOKE ALL ON FUNCTION public.split_groups(uuid, integer) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.split_groups(uuid, integer) TO authenticated;

-- ---- as before, plus the participant's category name -------------------------
DROP FUNCTION IF EXISTS public.get_my_group(text);
CREATE FUNCTION public.get_my_group(p_join_token text)
RETURNS TABLE (group_index integer, group_name text, group_color text, group_category text)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
STABLE
AS $$
  SELECT p.group_index, s.group_names[p.group_index + 1], s.group_colors[p.group_index + 1],
         (SELECT c->>'label' FROM jsonb_array_elements(coalesce(s.group_categories, '[]'::jsonb)) c
           WHERE c->>'id' = p.group_category)
    FROM public.participants p
    JOIN public.sessions s ON s.id = p.session_id
   WHERE p.join_token = p_join_token AND s.session_type = 'groups';
$$;
REVOKE ALL ON FUNCTION public.get_my_group(text) FROM public;
GRANT EXECUTE ON FUNCTION public.get_my_group(text) TO anon, authenticated;
