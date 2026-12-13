-- Team Split: random balanced groups, late joiners, owner-only controls.
\ir ../helpers.sql
BEGIN;

DO $$
DECLARE
  v_session uuid := pg_temp.make_groups();
  v_token text;
  v_late text;
  v_err text;
  v_pid uuid;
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

  -- Names are by colour slot, trimmed, and a blank one reverts to the colour.
  v_token := pg_temp.join_as(v_session, 'Q1');
  PERFORM pg_temp.join_as(v_session, 'Q2');
  PERFORM public.split_groups(v_session, 2);
  PERFORM public.rename_group(v_session, 1, '  Tigers ');
  IF (SELECT g.group_name FROM public.get_my_group(v_token) g)
     IS DISTINCT FROM (CASE WHEN (SELECT group_index FROM public.participants WHERE join_token = v_token) = 1 THEN 'Tigers' END) THEN
    RAISE EXCEPTION 'rename did not reach get_my_group';
  END IF;
  PERFORM public.split_groups(v_session, 2);
  IF (SELECT group_names[2] FROM public.sessions WHERE id = v_session) <> 'Tigers' THEN
    RAISE EXCEPTION 'a shuffle lost the team name';
  END IF;
  PERFORM public.rename_group(v_session, 1, '   ');
  IF (SELECT group_names[2] FROM public.sessions WHERE id = v_session) IS NOT NULL THEN
    RAISE EXCEPTION 'a blank name did not revert to the colour';
  END IF;
  IF pg_temp.error_of(format('SELECT public.rename_group(%L, 8, %L)', v_session, 'X')) IS NULL THEN
    RAISE EXCEPTION 'an out-of-range group was renamed';
  END IF;

  -- Colours are by slot too: they reach the phone, survive a shuffle, and blank resets.
  PERFORM public.recolor_group(v_session, 1, ' #AABBCC ');
  IF (SELECT g.group_color FROM public.get_my_group(v_token) g)
     IS DISTINCT FROM (CASE WHEN (SELECT group_index FROM public.participants WHERE join_token = v_token) = 1 THEN '#aabbcc' END) THEN
    RAISE EXCEPTION 'recolour did not reach get_my_group';
  END IF;
  PERFORM public.split_groups(v_session, 2);
  IF (SELECT group_colors[2] FROM public.sessions WHERE id = v_session) <> '#aabbcc' THEN
    RAISE EXCEPTION 'a shuffle lost the team colour';
  END IF;
  PERFORM public.recolor_group(v_session, 1, '');
  IF (SELECT group_colors[2] FROM public.sessions WHERE id = v_session) IS NOT NULL THEN
    RAISE EXCEPTION 'a blank colour did not revert to the default';
  END IF;
  IF pg_temp.error_of(format('SELECT public.recolor_group(%L, 0, %L)', v_session, 'red')) IS NULL THEN
    RAISE EXCEPTION 'a non-hex colour was accepted';
  END IF;
  IF pg_temp.error_of(format('SELECT public.recolor_group(%L, 8, %L)', v_session, '#aabbcc')) IS NULL THEN
    RAISE EXCEPTION 'an out-of-range group was recoloured';
  END IF;

  -- Moving: lands in the chosen group; the lobby and out-of-range groups are refused.
  PERFORM public.move_to_group((SELECT id FROM public.participants WHERE join_token = v_token), 0);
  IF (SELECT group_index FROM public.participants WHERE join_token = v_token) <> 0 THEN
    RAISE EXCEPTION 'move_to_group did not move';
  END IF;
  IF pg_temp.error_of(format('SELECT public.move_to_group(%L, 2)', (SELECT id FROM public.participants WHERE join_token = v_token))) IS NULL THEN
    RAISE EXCEPTION 'moved into a group that does not exist';
  END IF;
  v_pid := (SELECT id FROM public.participants WHERE join_token = v_token);
  PERFORM public.reset_groups(v_session);
  IF pg_temp.error_of(format('SELECT public.move_to_group(%L, 0)', v_pid)) IS NULL THEN
    RAISE EXCEPTION 'moved someone in the lobby';
  END IF;
  PERFORM public.split_groups(v_session, 2);

  PERFORM pg_temp.act_as_stranger();
  v_err := pg_temp.error_of(format('SELECT public.rename_group(%L, 0, %L)', v_session, 'Mine'));
  IF v_err IS NULL THEN RAISE EXCEPTION 'a stranger renamed a group'; END IF;
  v_err := pg_temp.error_of(format('SELECT public.move_to_group(%L, 1)', v_pid));
  IF v_err IS NULL THEN RAISE EXCEPTION 'a stranger moved someone'; END IF;
  v_err := pg_temp.error_of(format('SELECT public.split_groups(%L, 2)', v_session));
  IF v_err IS NULL THEN RAISE EXCEPTION 'a stranger split the room'; END IF;
  v_err := pg_temp.error_of(format('SELECT public.reset_groups(%L)', v_session));
  IF v_err IS NULL THEN RAISE EXCEPTION 'a stranger reset the room'; END IF;
END $$;

ROLLBACK;
