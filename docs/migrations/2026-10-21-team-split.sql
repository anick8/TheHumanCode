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
