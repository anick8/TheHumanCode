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
