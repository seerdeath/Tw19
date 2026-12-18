CREATE TABLE IF NOT EXISTS public.admin_audit (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, action text NOT NULL, target uuid NOT NULL, detail jsonb NOT NULL, created_at timestamptz NOT NULL DEFAULT now());
ALTER TABLE public.admin_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.admin_audit FROM anon, authenticated;
