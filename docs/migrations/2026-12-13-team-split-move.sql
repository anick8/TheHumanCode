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
