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
