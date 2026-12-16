-- ============================================================================
-- Client review round 2 (2026-12-09)
--   1. medical_records: let a signed-in user add their own post-visit update.
--      Previously only admins could write and users could only SELECT, so the
--      app's insert failed.
--   2. article_feedback: store the "Was this helpful?" Yes/No answers.
-- Idempotent: safe to run more than once.
-- ============================================================================

-- 1. medical_records ---------------------------------------------------------
ALTER TABLE public.medical_records ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "records_insert_own" ON public.medical_records;
CREATE POLICY "records_insert_own" ON public.medical_records
  FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = user_id);

-- 2. article_feedback --------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.article_feedback (
  id          uuid DEFAULT gen_random_uuid() PRIMARY KEY,
  article_id  text NOT NULL,
  user_id     uuid NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  helpful     boolean NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (article_id, user_id)
);

ALTER TABLE public.article_feedback ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "article_feedback_own_all" ON public.article_feedback;
CREATE POLICY "article_feedback_own_all" ON public.article_feedback
  FOR ALL TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "article_feedback_admin_read" ON public.article_feedback;
CREATE POLICY "article_feedback_admin_read" ON public.article_feedback
  FOR SELECT TO authenticated
  USING (public.check_is_admin());

-- 3. appointments: let a user add and edit their own calendar entries ---------
ALTER TABLE public.appointments ADD COLUMN IF NOT EXISTS participants TEXT[];
ALTER TABLE public.appointments ADD COLUMN IF NOT EXISTS time TEXT;

DROP POLICY IF EXISTS "appointments_insert_own" ON public.appointments;
CREATE POLICY "appointments_insert_own" ON public.appointments
  FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "appointments_update_own" ON public.appointments;
CREATE POLICY "appointments_update_own" ON public.appointments
  FOR UPDATE TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "appointments_delete_own" ON public.appointments;
CREATE POLICY "appointments_delete_own" ON public.appointments
  FOR DELETE TO authenticated
  USING (auth.uid() = user_id);

-- 4. Messaging: let any signed-in user find the agency admin's id ---------------
-- (users RLS hides the Admin row from Parents/Surrogates, so the app's
--  "New message" list was empty.) Returns only the id and display name.
CREATE OR REPLACE FUNCTION public.get_agency_admin()
RETURNS TABLE (id uuid, first_name text, last_name text, full_name text, profile_image_url text)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
  SELECT u.id, u.first_name, u.last_name, u.full_name, u.profile_image_url
  FROM public.users u
  WHERE u.role = 'Admin'
  ORDER BY u.created_at NULLS LAST
  LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_agency_admin() FROM public;
GRANT EXECUTE ON FUNCTION public.get_agency_admin() TO authenticated;

-- 5. Messaging: create (or reuse) a 1:1 conversation without depending on the
--    client's RLS on conversations / conversation_participants. -----------------
CREATE OR REPLACE FUNCTION public.start_conversation(p_other uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  me uuid := auth.uid();
  conv uuid;
  names jsonb;
BEGIN
  IF me IS NULL THEN RAISE EXCEPTION 'not signed in'; END IF;
  IF p_other IS NULL OR p_other = me THEN RAISE EXCEPTION 'invalid participant'; END IF;

  -- Reuse an existing 1:1 thread (set comparison, tolerant of duplicate ids)
  SELECT c.id INTO conv
  FROM public.conversations c
  WHERE c.participants @> ARRAY[me, p_other]
    AND NOT EXISTS (
      SELECT 1 FROM unnest(c.participants) x WHERE x NOT IN (me, p_other)
    )
  LIMIT 1;
  IF conv IS NOT NULL THEN RETURN conv; END IF;

  SELECT COALESCE(jsonb_object_agg(u.id::text,
           COALESCE(NULLIF(u.full_name, ''),
                    NULLIF(trim(COALESCE(u.first_name,'') || ' ' || COALESCE(u.last_name,'')), ''),
                    'Member')), '{}'::jsonb)
    INTO names
  FROM public.users u WHERE u.id IN (me, p_other);

  INSERT INTO public.conversations (participants, participant_names, last_message, last_message_time)
  VALUES (ARRAY[me, p_other], names, 'New conversation started', now())
  RETURNING id INTO conv;

  INSERT INTO public.conversation_participants (conversation_id, user_id, role)
  VALUES (conv, me, 'user'), (conv, p_other, 'member')
  ON CONFLICT DO NOTHING;

  RETURN conv;
END;
$$;

REVOKE ALL ON FUNCTION public.start_conversation(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.start_conversation(uuid) TO authenticated;
