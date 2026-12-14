-- Team Split categories: mandatory pick, balanced deal, late joiner, delete guard.
\ir ../helpers.sql
BEGIN;

DO $$
DECLARE
  v_session uuid := pg_temp.make_groups();
  v_a text; v_b text; v_none text;
  v_late text;
  v_token text;
  v_err text;
  v_bad integer;
BEGIN
  -- Someone who joined before any category existed.
  v_none := pg_temp.join_as(v_session, 'Early');

  IF pg_temp.error_of(format('SELECT public.set_group_categories(%L, %L::jsonb)', v_session, '[{"label":"Solo"}]')) IS NULL THEN
    RAISE EXCEPTION 'one category was accepted';
  END IF;
  IF pg_temp.error_of(format('SELECT public.set_group_categories(%L, %L::jsonb)', v_session, '[{"label":"Eng"},{"label":" eng "}]')) IS NULL THEN
    RAISE EXCEPTION 'a duplicate label was accepted';
  END IF;
  PERFORM public.set_group_categories(v_session, '[{"label":"Eng"},{"label":"Design"}]'::jsonb);
  v_a := (SELECT c->>'id' FROM public.sessions s, jsonb_array_elements(s.group_categories) c WHERE s.id = v_session AND c->>'label' = 'Eng');
  v_b := (SELECT c->>'id' FROM public.sessions s, jsonb_array_elements(s.group_categories) c WHERE s.id = v_session AND c->>'label' = 'Design');

  -- Mandatory once categories exist; unknown ids refused.
  IF pg_temp.error_of(format('SELECT public.join_session(%L, %L, NULL, %L)', v_session, 'X', 'tok-x')) IS NULL THEN
    RAISE EXCEPTION 'joined without a category';
  END IF;
  IF pg_temp.error_of(format('SELECT public.join_session(%L, %L, NULL, %L, %L)', v_session, 'X', 'tok-y', 'nope')) IS NULL THEN
    RAISE EXCEPTION 'joined with an unknown category';
  END IF;

  -- 7 Eng + 5 Design (+ the uncategorised early joiner) into 3 groups.
  FOR i IN 1..7 LOOP
    PERFORM public.join_session(v_session, 'E' || i, NULL, 'tok-e' || i, v_a);
  END LOOP;
  FOR i IN 1..5 LOOP
    PERFORM public.join_session(v_session, 'D' || i, NULL, 'tok-d' || i, v_b);
  END LOOP;
  v_token := 'tok-e1';
  IF (SELECT g.group_category FROM public.get_my_group(v_token) g) <> 'Eng' THEN
    RAISE EXCEPTION 'get_my_group lost the category label';
  END IF;

  -- Balanced on both axes, on every shuffle.
  FOR i IN 1..20 LOOP
    PERFORM public.split_groups(v_session, 3);
    SELECT count(*) INTO v_bad FROM (
      SELECT group_category, max(n) - min(n) AS spread FROM (
        SELECT g, c, count(p.id) AS n
          FROM generate_series(0, 2) g
          CROSS JOIN (SELECT DISTINCT group_category AS c FROM public.participants WHERE session_id = v_session) cats
          LEFT JOIN public.participants p
            ON p.session_id = v_session AND p.group_index = g AND p.group_category IS NOT DISTINCT FROM cats.c
         GROUP BY g, c) t(g, group_category, n)
       GROUP BY group_category HAVING max(n) - min(n) > 1) w;
    IF v_bad > 0 THEN RAISE EXCEPTION 'a category is unbalanced on shuffle %', i; END IF;
    IF (SELECT max(n) - min(n) FROM unnest(pg_temp.group_sizes(v_session)) n) > 1 THEN
      RAISE EXCEPTION 'group totals are unbalanced: %', pg_temp.group_sizes(v_session);
    END IF;
  END LOOP;

  -- A late joiner goes where their own category is thinnest.
  v_late := 'tok-late';
  PERFORM public.join_session(v_session, 'Late', NULL, v_late, v_b);
  IF (SELECT group_index FROM public.participants WHERE join_token = v_late) <> (
    SELECT g FROM generate_series(0, 2) g
      LEFT JOIN public.participants p ON p.session_id = v_session AND p.group_index = g
        AND p.group_category = v_b AND p.join_token <> v_late
     GROUP BY g ORDER BY count(p.id), g LIMIT 1
  ) THEN
    -- Ties in the own-category count fall to the smallest group, so compare with that rule.
    IF NOT EXISTS (
      SELECT 1 FROM public.participants late WHERE late.join_token = v_late AND (
        SELECT count(*) FROM public.participants p WHERE p.session_id = v_session AND p.join_token <> v_late
           AND p.group_category = v_b AND p.group_index = late.group_index)
        = (SELECT min(n) FROM (SELECT count(p.id) AS n FROM generate_series(0, 2) g
             LEFT JOIN public.participants p ON p.session_id = v_session AND p.group_index = g
               AND p.group_category = v_b AND p.join_token <> v_late GROUP BY g) m))
    THEN RAISE EXCEPTION 'late joiner did not go to the group thinnest in their category'; END IF;
  END IF;

  -- Rename keeps people; removing a held category is refused; unheld ones can go.
  PERFORM public.set_group_categories(v_session,
    jsonb_build_array(jsonb_build_object('id', v_a, 'label', 'Engineers'), jsonb_build_object('id', v_b, 'label', 'Design')));
  IF (SELECT g.group_category FROM public.get_my_group(v_token) g) <> 'Engineers' THEN
    RAISE EXCEPTION 'a rename did not reach the phone';
  END IF;
  IF pg_temp.error_of(format('SELECT public.set_group_categories(%L, %L::jsonb)', v_session,
       jsonb_build_array(jsonb_build_object('id', v_a, 'label', 'Engineers'), jsonb_build_object('label', 'Sales')))) IS NULL THEN
    RAISE EXCEPTION 'a category people hold was removed';
  END IF;

  -- Reset and Clear keep the categories.
  PERFORM public.reset_groups(v_session);
  PERFORM public.clear_session_responses(v_session);
  IF (SELECT jsonb_array_length(group_categories) FROM public.sessions WHERE id = v_session) <> 2 THEN
    RAISE EXCEPTION 'Clear dropped the categories';
  END IF;
  PERFORM public.set_group_categories(v_session, '[]'::jsonb);
  IF (SELECT group_categories FROM public.sessions WHERE id = v_session) IS NOT NULL THEN
    RAISE EXCEPTION 'an empty list did not turn categories off';
  END IF;
  PERFORM pg_temp.join_as(v_session, 'Plain'); -- no category needed again

  PERFORM pg_temp.act_as_stranger();
  IF pg_temp.error_of(format('SELECT public.set_group_categories(%L, %L::jsonb)', v_session, '[{"label":"A"},{"label":"B"}]')) IS NULL THEN
    RAISE EXCEPTION 'a stranger set categories';
  END IF;
END $$;

ROLLBACK;
