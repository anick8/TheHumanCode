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
