import os,json,re,hashlib,uuid
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
import psycopg2
from psycopg2.extras import Json as Jsonb
from contextlib import closing
from pathlib import Path
MODES=['duel','classic','hardcore','madness','pure']
CARDS=set(re.findall(r'"id": "([a-z0-9_]+)"',(Path(__file__).resolve().parent / 'scripts/card_catalog.gd').read_text()))
def key(token):
    if not isinstance(token,str) or not re.fullmatch('[a-f0-9]{64}',token): raise ValueError('invalid recovery key')
    return hashlib.sha256(token.encode()).hexdigest()
def achievements(s,c):
    a=[]
    for field, thresholds, prefix in [('wins',[1,5,10,25,50,100,250,500],'wins'),('matches',[1,5,10,25,50,100,500],'matches'),('best_streak',[2,3,5,10],'streak')]:
        a += [f'{prefix}_{n}' for n in thresholds if s.get(field,0)>=n]
    a += [f'cards_{n}' for n in [1,5,10,19,30,38] if len(c)>=n]
    a += [f'mode_{m}' for m in MODES if s.get('mode_wins',{}).get(m,0)>0]
    return a # 30 total

def profile(cur,k):
    cur.execute('SELECT id,name,title,stats,cards FROM players WHERE secret_hash=%s',(k,)); r=cur.fetchone()
    if not r: raise ValueError('profile not found')
    return dict(id=str(r[0]),name=r[1],title=r[2],stats=r[3],cards=r[4],achievements=achievements(r[3],r[4]))
def handle(data):
    with closing(psycopg2.connect(os.environ['DATABASE_URL'],sslmode='require',connect_timeout=8)) as conn, conn:
        with conn.cursor() as cur:
            op=data['op']
            if op=='profile':
                k=key(data['token']); name=str(data.get('name','')).strip()[:24]
                if data.get('create'):
                    cur.execute('INSERT INTO players(secret_hash,name) VALUES (%s,%s) ON CONFLICT DO NOTHING',(k,name or 'Player'))
                p=profile(cur,k)
                if name: cur.execute('UPDATE players SET name=%s WHERE secret_hash=%s',(name,k))
                if 'title' in data:
                    title=data['title'];
                    if title and title not in p['achievements']: raise ValueError('title locked')
                    cur.execute('UPDATE players SET title=%s WHERE secret_hash=%s',(title,k))
                return profile(cur,k)
            if op=='result':
                mid=uuid.UUID(data['match_id']); mode=data['mode']; winner=int(data['winner'])
                if mode not in MODES or winner not in [-1,0,1]: raise ValueError('invalid result')
                seats=data['seats']; keys=[key(x['token']) if x.get('token') else None for x in seats]
                if keys[0] and keys[0]==keys[1]: return {'ok':True}
                for i,k in sorted(enumerate(keys),key=lambda x:x[1] or ''):
                    if not k: continue
                    cur.execute('SELECT stats,cards FROM players WHERE secret_hash=%s FOR UPDATE',(k,)); r=cur.fetchone()
                    if not r: continue
                    cur.execute('INSERT INTO recorded_matches(match_id,secret_hash) VALUES (%s,%s) ON CONFLICT DO NOTHING RETURNING match_id',(str(mid),k))
                    if not cur.fetchone(): continue
                    s,c=r; s['matches']=s.get('matches',0)+1
                    field='wins' if winner==i else 'draws' if winner==-1 else 'losses'; s[field]=s.get(field,0)+1
                    s['streak']=s.get('streak',0)+1 if winner==i else 0
                    s['best_streak']=max(s.get('best_streak',0),s['streak'])
                    if winner==i:
                        mw=s.setdefault('mode_wins',{}); mw[mode]=mw.get(mode,0)+1
                    c=sorted(set(c)| (set(seats[i]['cards']) & CARDS))
                    cur.execute('UPDATE players SET stats=%s,cards=%s WHERE secret_hash=%s',(Jsonb(s),Jsonb(c),k))
                return {'ok':True}
            raise ValueError('unknown operation')
class Handler(BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def do_POST(self):
        try:
            n=int(self.headers.get('Content-Length','0'))
            if not 0<n<=65536: raise ValueError('invalid length')
            result=handle(json.loads(self.rfile.read(n))); status=200
        except ValueError as e: result={'error':str(e)}; status=400
        except Exception: result={'error':'database unavailable'}; status=503
        body=json.dumps(result).encode(); self.send_response(status); self.send_header('Content-Type','application/json'); self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body)
if __name__=='__main__': ThreadingHTTPServer(('127.0.0.1',8765),Handler).serve_forever()
