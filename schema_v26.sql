CREATE TABLE IF NOT EXISTS public.support_tickets (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 reporter uuid NOT NULL REFERENCES public.players(id),
 kind text NOT NULL CHECK (kind IN ('report','bug')),
 reason text NOT NULL DEFAULT '', body text NOT NULL DEFAULT '',
 match_id uuid, target uuid REFERENCES public.players(id),
 metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
 status text NOT NULL DEFAULT 'new', created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS support_one_report ON public.support_tickets(reporter,match_id) WHERE kind='report';
CREATE INDEX IF NOT EXISTS support_reporter_time ON public.support_tickets(reporter,created_at);
ALTER TABLE public.support_tickets ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.support_tickets FROM anon, authenticated;
