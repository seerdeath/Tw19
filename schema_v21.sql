CREATE TABLE IF NOT EXISTS public.friendships (
 sender uuid NOT NULL REFERENCES public.players(id) ON DELETE CASCADE,
 recipient uuid NOT NULL REFERENCES public.players(id) ON DELETE CASCADE,
 accepted boolean NOT NULL DEFAULT false,
 CHECK(sender <> recipient), PRIMARY KEY(sender,recipient)
);
CREATE UNIQUE INDEX IF NOT EXISTS friendships_pair ON public.friendships (LEAST(sender,recipient),GREATEST(sender,recipient));
ALTER TABLE public.friendships ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.friendships FROM anon,authenticated;
