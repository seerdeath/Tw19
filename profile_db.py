import os,json,re,hashlib,uuid,hmac
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
import psycopg2
from psycopg2.extras import Json as Jsonb
from contextlib import closing
from pathlib import Path
SKIN_PRICES={'faceless':500,'survivor':1200,'ghost':2500,'executioner':5000}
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
    return dict(id=str(r[0]),name=r[1],title=r[2],stats=r[3],cards=r[4],achievements=achievements(r[3],r[4]),tokens=r[3].get("tokens",0),owned_skins=r[3].get("owned_skins",["original"]),active_skin=r[3].get("active_skin","original"))
def active_ban(cur, target):
    cur.execute("SELECT reason, expires_at FROM player_bans WHERE player_id=%s AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at>now()) ORDER BY created_at DESC LIMIT 1",(target,))
    r=cur.fetchone()
    return dict(reason=r[0], expires_at=r[1].isoformat() if r[1] else None) if r else None

def admin_integer(value):
    # Godot JSON round-trip represents integral numbers as floats.
    if type(value) not in (int, float) or not 0 <= value <= 1000000 or int(value) != value:
        raise ValueError('invalid value')
    return int(value)

def handle(data):
    with closing(psycopg2.connect(os.environ['DATABASE_URL'],sslmode='require',connect_timeout=8)) as conn, conn:
        with conn.cursor() as cur:
            op=data['op']
            if op=='online_access':
                p=profile(cur,key(data['token']))
                return {'ok':True,'ban':active_ban(cur,p['id'])}
            if op=='admin':
                secret=os.environ.get('ADMIN_API_KEY','')
                if len(secret)<32 or not hmac.compare_digest(secret,str(data.get('key',''))): raise ValueError('unauthorized')
                action=data.get('action')
                if action=='overview':
                    cur.execute("SELECT count(*) FROM players"); total=cur.fetchone()[0]
                    cur.execute("SELECT count(*) FROM support_tickets WHERE status='new'"); tickets=cur.fetchone()[0]
                    return {'players':total,'new_tickets':tickets}
                if action=='players':
                    q=str(data.get('query',''))[:80]
                    cur.execute("SELECT id,name,stats FROM players WHERE name ILIKE %s OR id::text=%s ORDER BY name,id LIMIT 100",('%'+q+'%',q))
                    return {'rows':[dict(id=str(i),name=n,rating=s.get('rating',1000),tokens=s.get('tokens',0),ban=active_ban(cur,str(i))) for i,n,s in cur.fetchall()]}
                if action=='tickets':
                    cur.execute("SELECT id,kind,reason,body,status,created_at FROM support_tickets ORDER BY created_at DESC LIMIT 100")
                    return {'rows':[dict(id=str(i),kind=k,reason=r,body=b,status=s,created=str(t)) for i,k,r,b,s,t in cur.fetchall()]}
                if action=='audit':
                    cur.execute("SELECT action,target,detail,created_at FROM admin_audit ORDER BY created_at DESC LIMIT 100")
                    return {'rows':[dict(action=x,target=str(y),detail=z,created=str(t)) for x,y,z,t in cur.fetchall()]}
                target=str(uuid.UUID(str(data.get('target',''))))
                reason=str(data.get('reason','')).strip()[:300]
                if not reason: raise ValueError('reason required')
                if action in ('ban','unban'):
                    cur.execute('SELECT id FROM players WHERE id=%s FOR UPDATE',(target,))
                    if not cur.fetchone(): raise ValueError('player not found')
                    cur.execute('UPDATE player_bans SET revoked_at=now(), revoke_reason=%s WHERE player_id=%s AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at>now())',(reason,target))
                    if action=='ban':
                        hours=admin_integer(data.get('hours'))
                        if type(hours) is not int or hours not in (0,1,24,168,720): raise ValueError('invalid duration')
                        cur.execute("INSERT INTO player_bans(player_id,reason,expires_at) VALUES (%s,%s,CASE WHEN %s=0 THEN NULL ELSE now()+%s*interval '1 hour' END)",(target,reason,hours,hours))
                    detail={'reason':reason,'hours':data.get('hours')}
                elif action=='economy':
                    field=data.get('field'); amount=admin_integer(data.get('value')); mode=data.get('mode','set')
                    if field not in ('tokens','rating') or mode not in ('set','add','subtract') or type(amount) is not int or not 0<=amount<=1000000: raise ValueError('invalid value')
                    cur.execute('SELECT stats FROM players WHERE id=%s FOR UPDATE',(target,)); row=cur.fetchone()
                    if not row: raise ValueError('player not found')
                    stats=row[0]; old=stats.get(field,1000 if field=='rating' else 0); 
                    if 'expected' in data and (admin_integer(data['expected'])!=old): raise ValueError('value changed; refresh player')
                    value=amount if mode=='set' else old+amount if mode=='add' else old-amount
                    if not 0<=value<=1000000: raise ValueError('result out of range')
                    stats[field]=value
                    if field=='rating':
                        stats['peak_rating']=max(value,stats.get('peak_rating',old)); stats['rating_history']=(stats.get('rating_history',[])+[value])[-51:]
                    cur.execute('UPDATE players SET stats=%s WHERE id=%s',(Jsonb(stats),target))
                    detail={'field':field,'old':old,'new':value,'reason':reason,'mode':mode,'amount':amount}
                elif action=='rename':
                    name=data.get('name')
                    if not isinstance(name,str) or not 1<=len(name.strip())<=24 or any(ord(c)<32 for c in name): raise ValueError('invalid name')
                    cur.execute('SELECT name FROM players WHERE id=%s FOR UPDATE',(target,)); row=cur.fetchone()
                    if not row: raise ValueError('player not found')
                    cur.execute('UPDATE players SET name=%s WHERE id=%s',(name.strip(),target))
                    detail={'old':row[0],'new':name.strip(),'reason':reason}
                elif action=='ticket_close':
                    cur.execute("UPDATE support_tickets SET status='closed' WHERE id=%s RETURNING id",(target,))
                    if not cur.fetchone(): raise ValueError('ticket not found')
                    detail={'reason':reason}
                else: raise ValueError('unknown admin action')
                cur.execute('INSERT INTO admin_audit(action,target,detail) VALUES (%s,%s,%s)',(action,target,Jsonb(detail)))
                return {'ok':True}
            if op=='health':
                cur.execute('SELECT 1')
                return {'ok':cur.fetchone()[0]==1}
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
            if op=='support':
                k=key(data['token']); me=profile(cur,k)['id']
                kind=data.get('kind'); reason=str(data.get('reason',''))
                body=str(data.get('body','')).strip()[:1000]
                mid=None; target=None; metadata={}
                if kind=='report':
                    if reason not in ['cheats','nickname','exploit','conduct','other']: raise ValueError('invalid reason')
                    mid=str(uuid.UUID(str(data.get('match_id',''))))
                    cur.execute('SELECT p.id FROM recorded_matches r JOIN players p ON p.secret_hash=r.secret_hash WHERE r.match_id=%s AND r.secret_hash<>%s AND EXISTS (SELECT 1 FROM recorded_matches WHERE match_id=%s AND secret_hash=%s)',(mid,k,mid,k))
                    rows=cur.fetchall()
                    if len(rows)!=1: raise ValueError('match not recorded or opponent has no account')
                    target=str(rows[0][0])
                elif kind=='bug':
                    if not body: raise ValueError('description required')
                    metadata={x:str(data.get(x,''))[:120] for x in ['version','os','os_version','device']}
                else: raise ValueError('invalid support type')
                if reason=='other' and not body: raise ValueError('description required')
                cur.execute('SELECT id FROM players WHERE id=%s FOR UPDATE',(me,))
                cur.execute("SELECT count(*) FROM support_tickets WHERE reporter=%s AND created_at>now()-interval '1 hour'",(me,))
                if cur.fetchone()[0]>=5: raise ValueError('support rate limit')
                cur.execute('INSERT INTO support_tickets(reporter,kind,reason,body,match_id,target,metadata) VALUES (%s,%s,%s,%s,%s,%s,%s) ON CONFLICT DO NOTHING RETURNING id',(me,kind,reason,body,mid,target,Jsonb(metadata)))
                row=cur.fetchone()
                if not row: raise ValueError('report already submitted')
                return {'ok':True,'ticket':str(row[0])}
            if op=='leaderboard':
                me=profile(cur,key(data['token']))['id']
                cur.execute("""WITH ranked AS (SELECT id,name,title,COALESCE((stats->>'rating')::int,1000) AS rating, row_number() OVER (ORDER BY COALESCE((stats->>'rating')::int,1000) DESC,id) AS place FROM players WHERE COALESCE((stats->>'ranked_matches')::int,0)>0) SELECT id,name,title,rating,place FROM ranked WHERE place<=100 OR id=%s ORDER BY place""",(me,))
                rows=[dict(id=str(r[0]),name=r[1],title=r[2],rating=r[3],place=r[4]) for r in cur.fetchall()]
                return {'leaders':[r for r in rows if r['place']<=100], 'own_place':next((r['place'] for r in rows if r['id']==me),0)}
            if op=='friends':
                me=profile(cur,key(data['token']))['id']
                action=data.get('action','list')
                if action!='list':
                    target=str(uuid.UUID(str(data.get('target',''))))
                    if target==me: raise ValueError('self request')
                    cur.execute('SELECT 1 FROM players WHERE id=%s',(target,))
                    if not cur.fetchone(): raise ValueError('player not found')
                    if action=='add':
                        cur.execute('INSERT INTO friendships(sender,recipient) VALUES (%s,%s) ON CONFLICT DO NOTHING',(me,target))
                    elif action=='accept':
                        cur.execute('UPDATE friendships SET accepted=true WHERE sender=%s AND recipient=%s',(target,me))
                    elif action=='remove':
                        cur.execute('DELETE FROM friendships WHERE (sender=%s AND recipient=%s) OR (sender=%s AND recipient=%s)',(me,target,target,me))
                    elif action=='view':
                        cur.execute('SELECT id,name,title,stats,cards FROM players WHERE id=%s',(target,)); r=cur.fetchone()
                        return {'public':dict(id=str(r[0]),name=r[1],title=r[2],stats=r[3],achievements=achievements(r[3],r[4]))}
                    else: raise ValueError('unknown action')
                cur.execute('SELECT p.id,p.name,p.title,p.stats,f.accepted,f.sender FROM friendships f JOIN players p ON p.id=CASE WHEN f.sender=%s THEN f.recipient ELSE f.sender END WHERE f.sender=%s OR f.recipient=%s ORDER BY p.name LIMIT 200',(me,me,me))
                return {'friends':[dict(id=str(r[0]),name=r[1],title=r[2],rating=r[3].get('rating',1000),state='friend' if r[4] else 'outgoing' if str(r[5])==me else 'incoming') for r in cur.fetchall()], 'id':me}
            if op=='result':
                mid=uuid.UUID(data['match_id']); mode=data['mode']; winner=int(data['winner'])
                if mode not in MODES or winner not in [-1,0,1]: raise ValueError('invalid result')
                seats=data['seats']; keys=[key(x['token']) if x.get('token') else None for x in seats]
                if keys[0] and keys[0]==keys[1]: return {'ok':True}
                ranked = data.get('ranked') is True and all(keys) and mode == 'duel'
                eligible = data.get('public_match') is True and all(keys)
                if eligible:
                    for k in sorted(keys):
                        cur.execute('SELECT 1 FROM players WHERE secret_hash=%s FOR UPDATE',(k,))
                        if not cur.fetchone(): eligible=False
                ratings = {}
                if ranked:
                    for k in sorted(keys):
                        cur.execute('SELECT stats FROM players WHERE secret_hash=%s FOR UPDATE',(k,))
                        row=cur.fetchone()
                        if not row: raise ValueError('ranked profile missing')
                        ratings[k]=int(row[0].get('rating',1000))
                    cur.execute('SELECT 1 FROM recorded_matches WHERE match_id=%s',(str(mid),))
                    if cur.fetchone(): return {'ok':True}
                for i,k in sorted(enumerate(keys),key=lambda x:x[1] or ''):
                    if not k: continue
                    cur.execute('SELECT stats,cards FROM players WHERE secret_hash=%s FOR UPDATE',(k,)); r=cur.fetchone()
                    if not r: continue
                    cur.execute('INSERT INTO recorded_matches(match_id,secret_hash) VALUES (%s,%s) ON CONFLICT DO NOTHING RETURNING match_id',(str(mid),k))
                    if not cur.fetchone(): continue
                    s,c=r
                    if ranked:
                        expected=1/(1+10**((ratings[keys[1-i]]-ratings[k])/400))
                        score=0.5 if winner==-1 else float(winner==i)
                        s['rating']=max(0,ratings[k]+round(32*(score-expected)))
                        history=s.get('rating_history',[]) or [ratings[k]]
                        s['rating_history']=(history+[s['rating']])[-51:]
                        s['peak_rating']=max(int(s.get('peak_rating',ratings[k])),ratings[k],s['rating'])
                        s['ranked_matches']=s.get('ranked_matches',0)+1
                    if eligible:
                        reward = (50 if ranked else 30) if winner==i else 15 if winner==-1 else 10
                        s['tokens']=int(s.get('tokens',0))+reward
                        s['tokens_earned']=int(s.get('tokens_earned',0))+reward
                    s['matches']=s.get('matches',0)+1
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
