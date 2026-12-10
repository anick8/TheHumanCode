-- Fixtures shared by the scenario scripts. Everything lives in pg_temp, so it
-- disappears with the transaction each scenario rolls back.

-- A scored quiz owned by a fresh organizer (a never-expiring Grant), with p_questions questions that
-- each have two options; option 0 is the correct answer. Returns the session id.
CREATE FUNCTION pg_temp.make_quiz(p_questions integer DEFAULT 2) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
  v_owner uuid := gen_random_uuid();
  v_session uuid := gen_random_uuid();
  v_question uuid;
  v_option uuid;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_owner, v_owner || '@test.local');
  PERFORM pg_temp.grant_to(v_owner, now() - interval '1 day', NULL);
  INSERT INTO public.sessions (id, owner_id, title, slug, session_type, participation_mode, is_scored, current_question_index)
  VALUES (v_session, v_owner, 'Scenario quiz', 'scn-' || v_session, 'quiz', 'identified', true, -1);
  FOR i IN 0..p_questions - 1 LOOP
    v_question := gen_random_uuid();
    INSERT INTO public.questions (id, session_id, text, order_index) VALUES (v_question, v_session, 'Q' || i, i);
    v_option := gen_random_uuid();
    INSERT INTO public.options (id, question_id, text, order_index) VALUES (v_option, v_question, 'right', 0);
    INSERT INTO public.options (question_id, text, order_index) VALUES (v_question, 'wrong', 1);
    INSERT INTO public.question_keys (question_id, option_id) VALUES (v_question, v_option);
  END LOOP;
  RETURN v_session;
END $$;

-- Joins a participant through the public RPC and returns their join token.
CREATE FUNCTION pg_temp.join_as(p_session uuid, p_name text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_token text := 'tok-' || gen_random_uuid();
BEGIN
  PERFORM public.join_session(p_session, p_name, NULL, v_token);
  RETURN v_token;
END $$;

-- The id of the question at a given position of a session.
CREATE FUNCTION pg_temp.question_at(p_session uuid, p_index integer) RETURNS uuid
LANGUAGE sql AS $$
  SELECT id FROM public.questions WHERE session_id = p_session AND order_index = p_index
$$;

-- Option id of the right (0) or wrong (1) choice of a question.
CREATE FUNCTION pg_temp.option_of(p_question uuid, p_order integer) RETURNS uuid
LANGUAGE sql AS $$
  SELECT id FROM public.options WHERE question_id = p_question AND order_index = p_order
$$;

-- Acts as the session's organizer for auth.uid()-guarded RPCs.
CREATE FUNCTION pg_temp.act_as_owner(p_session uuid) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_owner uuid;
BEGIN
  SELECT owner_id INTO v_owner FROM public.sessions WHERE id = p_session;
  PERFORM set_config('request.jwt.claim.sub', v_owner::text, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner)::text, true);
END $$;

-- Opens the question at p_index with the given Time limit, then back-dates its
-- open time so p_elapsed_s seconds have already passed (now() is frozen inside
-- a transaction, so elapsed time can only be simulated).
CREATE FUNCTION pg_temp.open_question(p_session uuid, p_index integer, p_limit_s integer, p_elapsed_s integer)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_question uuid := pg_temp.question_at(p_session, p_index);
BEGIN
  UPDATE public.questions SET time_limit_seconds = p_limit_s WHERE id = v_question;
  UPDATE public.sessions SET current_question_index = p_index, results_revealed = false WHERE id = p_session;
  UPDATE public.questions SET opened_at = now() - make_interval(secs => p_elapsed_s) WHERE id = v_question;
END $$;

-- Locks through the public RPC (option 0 = right, 1 = wrong), then back-dates
-- the stored Lock so it landed p_ms milliseconds after the question opened.
CREATE FUNCTION pg_temp.lock_at(p_token text, p_question uuid, p_option_order integer, p_ms integer)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.submit_identified_vote(p_token, p_question, pg_temp.option_of(p_question, p_option_order));
  UPDATE public.votes v
     SET created_at = (SELECT q.opened_at FROM public.questions q WHERE q.id = p_question)
                      + make_interval(secs => p_ms / 1000.0)
   WHERE v.question_id = p_question
     AND v.participant_id = (SELECT id FROM public.participants WHERE join_token = p_token);
END $$;


-- ============================================================================
-- Wheel of Fortune fixtures
-- ============================================================================

-- An active Wheel of Fortune session owned by a fresh organizer (identified,
-- name required, never scored). Returns the session id.
CREATE FUNCTION pg_temp.make_wheel(p_active boolean DEFAULT true) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
  v_owner uuid := gen_random_uuid();
  v_session uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_owner, v_owner || '@test.local');
  PERFORM pg_temp.grant_to(v_owner, now() - interval '1 day', NULL);
  INSERT INTO public.sessions (id, owner_id, title, slug, session_type, participation_mode,
                               identity_requires_name, identity_requires_id, is_scored, is_active)
  VALUES (v_session, v_owner, 'Scenario wheel', 'scn-' || v_session, 'wheel', 'identified',
          true, false, false, p_active);
  RETURN v_session;
END $$;

-- Acts as some other signed-in user who owns nothing.
CREATE FUNCTION pg_temp.act_as_stranger() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_user uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('request.jwt.claim.sub', v_user::text, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_user)::text, true);
END $$;

-- Runs a statement and returns the error message it raised, or NULL if it
-- succeeded. Lets a scenario assert that something is refused.
CREATE FUNCTION pg_temp.error_of(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN NULL;
EXCEPTION WHEN OTHERS THEN
  RETURN SQLERRM;
END $$;

-- The active Entries of a wheel, as labels in a stable order.
CREATE FUNCTION pg_temp.active_labels(p_session uuid) RETURNS text[]
LANGUAGE plpgsql AS $$
BEGIN
  RETURN (SELECT coalesce(array_agg(label ORDER BY label), '{}') FROM public.wheel_entries
           WHERE session_id = p_session AND removed_at IS NULL);
END $$;


-- ============================================================================
-- Rentals access fixtures
-- ============================================================================

-- A fresh account with a unique email. Returns the user id.
CREATE FUNCTION pg_temp.make_user(p_label text DEFAULT 'user') RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE v_user uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_user, p_label || '-' || v_user || '@test.local');
  RETURN v_user;
END $$;

-- Acts as the given account for auth.uid()-based predicates and RPCs.
CREATE FUNCTION pg_temp.act_as_user(p_user uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', p_user::text, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_user)::text, true);
END $$;

-- A fresh Super admin account, already acted as. Returns the user id.
CREATE FUNCTION pg_temp.act_as_super_admin() RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE v_user uuid := pg_temp.make_user('admin');
BEGIN
  INSERT INTO public.super_admins (email) SELECT lower(email) FROM auth.users WHERE id = v_user;
  PERFORM pg_temp.act_as_user(v_user);
  RETURN v_user;
END $$;

-- Gives an account a Grant with explicit dates (null end = never expires,
-- null allowance = unlimited). Replaces any Grant the account already has.
CREATE FUNCTION pg_temp.grant_to(
  p_user uuid, p_starts timestamptz, p_expires timestamptz,
  p_revoked timestamptz DEFAULT NULL, p_allowance integer DEFAULT NULL
) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_email text;
BEGIN
  SELECT lower(email) INTO v_email FROM auth.users WHERE id = p_user;
  DELETE FROM public.allowed_emails WHERE email = v_email;
  INSERT INTO public.allowed_emails (email, starts_at, expires_at, revoked_at, ai_allowance)
  VALUES (v_email, p_starts, p_expires, p_revoked, p_allowance);
END $$;

-- is_organizer() as seen by the given account.
CREATE FUNCTION pg_temp.organizer_as(p_user uuid) RETURNS boolean
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.act_as_user(p_user);
  RETURN public.is_organizer();
END $$;

-- organizer_access_status().state as seen by the given account.
CREATE FUNCTION pg_temp.access_state_as(p_user uuid) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.act_as_user(p_user);
  RETURN (SELECT state FROM public.organizer_access_status());
END $$;

-- ============================================================================
-- Soft lock fixtures
-- ============================================================================

-- Moves a session owner's Grant into a state: 'active', 'grace' (ended one
-- hour ago), 'expired' (ended 7 hours ago), 'revoked' or 'upcoming'.
CREATE FUNCTION pg_temp.set_owner_state(p_session uuid, p_state text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_owner uuid;
BEGIN
  SELECT owner_id INTO v_owner FROM public.sessions WHERE id = p_session;
  IF p_state = 'active' THEN
    PERFORM pg_temp.grant_to(v_owner, now() - interval '5 days', now() + interval '1 day');
  ELSIF p_state = 'grace' THEN
    PERFORM pg_temp.grant_to(v_owner, now() - interval '5 days', now() - interval '1 hour');
  ELSIF p_state = 'expired' THEN
    PERFORM pg_temp.grant_to(v_owner, now() - interval '5 days', now() - interval '7 hours');
  ELSIF p_state = 'revoked' THEN
    PERFORM pg_temp.grant_to(v_owner, now() - interval '5 days', now() + interval '1 day', now() - interval '1 minute');
  ELSIF p_state = 'upcoming' THEN
    PERFORM pg_temp.grant_to(v_owner, now() + interval '1 day', now() + interval '8 days');
  ELSE
    RAISE EXCEPTION 'unknown state %', p_state;
  END IF;
END $$;


-- ============================================================================
-- Pictionary fixtures
-- ============================================================================

-- A Pictionary session owned by a fresh organizer, with its Word list set
-- through the public function (the caller is left acting as the owner).
-- Returns the session id.
CREATE FUNCTION pg_temp.make_pictionary(p_words text DEFAULT E'cat\ndog\nfish\nbird\nhorse')
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE
  v_owner uuid := gen_random_uuid();
  v_session uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_owner, v_owner || '@test.local');
  PERFORM pg_temp.grant_to(v_owner, now() - interval '1 day', NULL);
  INSERT INTO public.sessions (id, owner_id, title, slug, session_type, participation_mode,
                               identity_requires_name, identity_requires_id, is_scored)
  VALUES (v_session, v_owner, 'Scenario pictionary', 'scn-' || v_session, 'pictionary', 'identified',
          true, false, true);
  PERFORM pg_temp.act_as_owner(v_session);
  PERFORM public.set_pictionary_words(v_session, p_words);
  RETURN v_session;
END $$;

-- The newest Round of a session.
CREATE FUNCTION pg_temp.latest_round(p_session uuid) RETURNS public.pictionary_rounds
LANGUAGE sql AS $$
  SELECT r FROM public.pictionary_rounds r WHERE r.session_id = p_session ORDER BY r.round_number DESC LIMIT 1
$$;

-- Join token of the newest Round's Drawer.
CREATE FUNCTION pg_temp.drawer_token(p_session uuid) RETURNS text
LANGUAGE sql AS $$
  SELECT p.join_token FROM public.participants p WHERE p.id = (pg_temp.latest_round(p_session)).drawer_id
$$;

-- A Pictionary game with Ann, Ben and Cy joined and a Round in Drawing whose
-- secret Word is p_word (the Drawer picks it from the offered choices). Leaves
-- the caller acting as the owner. Returns the session id.
CREATE FUNCTION pg_temp.drawing_round(p_word text) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
  v_session uuid := pg_temp.make_pictionary(p_word || E'\nfiller one\nfiller two');
  v_word uuid;
BEGIN
  PERFORM pg_temp.join_as(v_session, 'Ann');
  PERFORM pg_temp.join_as(v_session, 'Ben');
  PERFORM pg_temp.join_as(v_session, 'Cy');
  PERFORM public.start_pictionary_round(v_session);
  SELECT c.word_id INTO v_word FROM public.get_pictionary_choices(pg_temp.drawer_token(v_session)) c WHERE c.word = p_word;
  PERFORM public.choose_pictionary_word(pg_temp.drawer_token(v_session), v_word);
  RETURN v_session;
END $$;

-- Join tokens of the Participants who are not the newest Round's Drawer, by name.
CREATE FUNCTION pg_temp.guesser_tokens(p_session uuid) RETURNS text[]
LANGUAGE sql AS $$
  SELECT array_agg(p.join_token ORDER BY p.name) FROM public.participants p
   WHERE p.session_id = p_session AND p.id IS DISTINCT FROM (pg_temp.latest_round(p_session)).drawer_id
$$;

-- Moves a Participant's earlier Guesses p_seconds into the past, so the rate
-- limit has (or has not) elapsed (now() is frozen inside a transaction).
CREATE FUNCTION pg_temp.age_guesses(p_token text, p_seconds integer) RETURNS void
LANGUAGE sql AS $$
  UPDATE public.comments SET created_at = created_at - make_interval(secs => p_seconds)
   WHERE participant_id = (SELECT id FROM public.participants WHERE join_token = p_token)
$$;

-- Submits a Guess for the Word p_word in a fresh Round; true when it won.
CREATE FUNCTION pg_temp.matches(p_word text, p_guess text) RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE v_session uuid := pg_temp.drawing_round(p_word);
BEGIN
  RETURN (SELECT g.won FROM public.submit_pictionary_guess((pg_temp.guesser_tokens(v_session))[1], p_guess) g);
END $$;


-- ============================================================================
-- Team Split fixtures
-- ============================================================================

-- An active Team Split owned by a fresh organizer, who is left acting.
CREATE FUNCTION pg_temp.make_groups() RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
  v_owner uuid := gen_random_uuid();
  v_session uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (v_owner, v_owner || '@test.local');
  PERFORM pg_temp.grant_to(v_owner, now() - interval '1 day', NULL);
  INSERT INTO public.sessions (id, owner_id, title, slug, session_type, participation_mode,
                               identity_requires_name, identity_requires_id, is_scored, is_active)
  VALUES (v_session, v_owner, 'Scenario split', 'scn-' || v_session, 'groups', 'identified',
          true, false, false, true);
  PERFORM pg_temp.act_as_owner(v_session);
  RETURN v_session;
END $$;

-- Group sizes in group order, e.g. '{3,2}'.
CREATE FUNCTION pg_temp.group_sizes(p_session uuid) RETURNS bigint[]
LANGUAGE sql AS $$
  SELECT array_agg(n ORDER BY group_index) FROM (
    SELECT group_index, count(*) AS n FROM public.participants
     WHERE session_id = p_session GROUP BY group_index) t
$$;
