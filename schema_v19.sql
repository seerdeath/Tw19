CREATE TABLE IF NOT EXISTS public.players (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), secret_hash text UNIQUE NOT NULL,
 name text NOT NULL, title text NOT NULL DEFAULT '', stats jsonb NOT NULL DEFAULT '{}', cards jsonb NOT NULL DEFAULT '[]'
);
CREATE TABLE IF NOT EXISTS public.recorded_matches (
 match_id uuid NOT NULL, secret_hash text NOT NULL REFERENCES public.players(secret_hash), PRIMARY KEY(match_id,secret_hash)
);
ALTER TABLE public.players ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.recorded_matches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.players,public.recorded_matches FROM anon,authenticated;
