-- Team Split: random balanced groups, late joiners, owner-only controls.
\ir ../helpers.sql
BEGIN;

DO $$
DECLARE
  v_session uuid := pg_temp.make_groups();
  v_token text;
  v_late text;
  v_err text;
BEGIN
  v_token := pg_temp.join_as(v_session, 'P1');
  FOR i IN 2..7 LOOP PERFORM pg_temp.join_as(v_session, 'P' || i); END LOOP;
  IF (SELECT g.group_index FROM public.get_my_group(v_token) g) IS NOT NULL THEN
    RAISE EXCEPTION 'grouped before the split';
  END IF;

  FOREACH v_err IN ARRAY ARRAY[
    pg_temp.error_of(format('SELECT public.split_groups(%L, 1)', v_session)),
    pg_temp.error_of(format('SELECT public.split_groups(%L, 9)', v_session)),
    pg_temp.error_of(format('SELECT public.split_groups(%L, 8)', v_session))
  ] LOOP
    IF v_err IS NULL THEN RAISE EXCEPTION 'a bad group count was accepted'; END IF;
  END LOOP;

  PERFORM public.split_groups(v_session, 3);
  IF pg_temp.group_sizes(v_session) <> '{3,2,2}' THEN
    RAISE EXCEPTION 'unbalanced split: %', pg_temp.group_sizes(v_session);
  END IF;
  IF (SELECT g.group_index FROM public.get_my_group(v_token) g)
     IS DISTINCT FROM (SELECT group_index FROM public.participants WHERE join_token = v_token) THEN
    RAISE EXCEPTION 'get_my_group does not match the stored group';
  END IF;

  v_late := pg_temp.join_as(v_session, 'Late');
  IF (SELECT group_index FROM public.participants WHERE join_token = v_late) <> 1 THEN
    RAISE EXCEPTION 'late joiner did not go to the smallest, lowest group';
  END IF;

  v_err := pg_temp.error_of(format('UPDATE public.sessions SET session_type = %L WHERE id = %L', 'comments', v_session));
  IF v_err IS NULL OR v_err NOT LIKE '%split into groups%' THEN RAISE EXCEPTION 'type changed while split: %', v_err; END IF;

  PERFORM public.split_groups(v_session, 2);
  IF pg_temp.group_sizes(v_session) <> '{4,4}' THEN
    RAISE EXCEPTION 'unbalanced shuffle: %', pg_temp.group_sizes(v_session);
  END IF;

  PERFORM public.remove_participant((SELECT id FROM public.participants WHERE join_token = v_late));
  IF EXISTS (SELECT 1 FROM public.participants WHERE join_token = v_late) THEN RAISE EXCEPTION 'not removed'; END IF;

  PERFORM public.reset_groups(v_session);
  IF EXISTS (SELECT 1 FROM public.participants WHERE session_id = v_session AND group_index IS NOT NULL)
     OR (SELECT group_count FROM public.sessions WHERE id = v_session) IS NOT NULL THEN
    RAISE EXCEPTION 'reset left groups behind';
  END IF;

  PERFORM public.split_groups(v_session, 2);
  PERFORM public.clear_session_responses(v_session);
  IF (SELECT group_count FROM public.sessions WHERE id = v_session) IS NOT NULL THEN
    RAISE EXCEPTION 'Clear left the room split';
  END IF;

  PERFORM pg_temp.act_as_stranger();
  v_err := pg_temp.error_of(format('SELECT public.split_groups(%L, 2)', v_session));
  IF v_err IS NULL THEN RAISE EXCEPTION 'a stranger split the room'; END IF;
  v_err := pg_temp.error_of(format('SELECT public.reset_groups(%L)', v_session));
  IF v_err IS NULL THEN RAISE EXCEPTION 'a stranger reset the room'; END IF;
END $$;

ROLLBACK;
