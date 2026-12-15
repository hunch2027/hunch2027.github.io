"""Port the claude.ai Hunch page to the standalone Supabase version.
usage: python3 port.py orig.html out.html SB_URL SB_KEY"""
import re, sys

src, dst, sb_url, sb_key = sys.argv[1:5]
h = open(src, encoding="utf-8").read()
n_changes = 0

def sub(old, new, count=1, regex=False, groups=False):
    global h, n_changes
    if regex:
        h2, k = re.subn(old, new if groups else (lambda m: new), h, count=count, flags=re.S)
    else:
        k = h.count(old)
        h2 = h.replace(old, new, count)
    if k == 0:
        raise SystemExit("pattern not found: " + old[:80])
    h = h2
    n_changes += 1

# --- head: description, share preview, icon
FAV = ("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 64 64'%3E"
       "%3Crect width='64' height='64' rx='16' fill='%231d3fd8'/%3E"
       "%3Ctext x='29' y='46' font-family='Arial Black,Arial' font-weight='900' font-size='38' text-anchor='middle' fill='%23fdf9f0'%3EH%3C/text%3E"
       "%3Ccircle cx='50' cy='44' r='5' fill='%23ffd23f'/%3E%3C/svg%3E")
DESC = "Five quick calls a day plus a trivia bonus. Pick, say how sure you are, beat your friends (and Claude). Locks at 1 PM ET."
sub(r'<meta name="claude:search"[^>]*>',
    f'<meta name="description" content="{DESC}">\n'
    f'<meta property="og:title" content="Hunch">\n<meta property="og:description" content="{DESC}">\n'
    '<meta property="og:type" content="website">\n<meta name="theme-color" content="#1d3fd8">\n<meta property="og:url" content="https://hunch2027.github.io/">\n<meta property="og:image" content="https://hunch2027.github.io/og.png">\n<meta property="og:image:width" content="1200">\n<meta property="og:image:height" content="630">\n<meta property="og:image:alt" content="Hunch: 5 quick calls a day. Say how sure you are. Beat your friends.">\n<meta name="twitter:card" content="summary_large_image">\n<meta name="twitter:image" content="https://hunch2027.github.io/og.png">\n<link rel="apple-touch-icon" href="og-icon.png">\n'
    f'<link rel="icon" href="{FAV}">', regex=True)

# --- signup form: a second input for the PIN, and a link-style button
sub('.signup input{flex:1 1 200px;',
    '.signup input{flex:1 1 160px;')
sub('.signup{display:flex;flex-wrap:wrap;gap:10px}',
    '.signup{display:flex;flex-wrap:wrap;gap:10px}\n'
    '.linkish{background:none;border:0;padding:0;min-height:0;color:var(--blue);font-weight:700;text-decoration:underline;text-underline-offset:3px}\n'
    '.acct{display:flex;flex-wrap:wrap;align-items:center;gap:10px 16px;justify-content:space-between}\n'
    'a.who{text-decoration:none}')

# --- header name chip links to the account box on the Rules tab
sub('<div class="who" id="me">…</div>', '<a class="who" id="me" href="#rules">…</a>')

# --- account box at the bottom of the Rules tab
sub('      <div class="card rcard" id="example"></div>\n    </div>',
    '      <div class="card rcard" id="example"></div>\n    </div>\n    <div class="note acct" id="acct" style="max-width:none;margin-top:16px"></div>')

# --- friends locked in: comes from the server's "locked" list (picks stay hidden until the cutoff)
sub("function pulseHTML(k){const n=Object.keys(S.players).filter(id=>id!==S.uid&&played(id,k)).length;",
    "function pulseHTML(k){const n=(S.locked[k]||[]).filter(id=>id!==S.uid&&S.players[id]).length;")

# --- sign-up / sign-in view
sub(r"function signupView\(\)\{.*?\n", r'''function signupView(){const inn=S.mode==='in';
  return `<div class="stage"><div class="big">${inn?'Welcome back.':'Pick a name.'}</div><p class="lede">${inn?'Your name and PIN bring back all your picks and history, on any phone or computer.':"It's how you'll show up on the board, and it sticks. Your PIN gets you back in on a new phone."}</p>
  <div class="deck"><div class="card"><form class="signup" id="signup"><input id="uname" maxlength="16" autocomplete="username" autocapitalize="off" spellcheck="false" placeholder="${inn?'Your name':'BigCallBen'}" aria-label="Username"><input id="upin" type="password" inputmode="numeric" pattern="[0-9]*" maxlength="6" autocomplete="${inn?'current-password':'new-password'}" placeholder="${inn?'Your PIN':'Pick a 4-digit PIN'}" aria-label="PIN, 4 to 6 digits"><button class="go" style="flex:0 0 auto;width:auto;padding:0 24px">${inn?'Sign in':"I'm in"}</button></form>
  <p class="hint">${inn?'Forgot your PIN? Ask Kye to reset it.':'Name: 3 to 16 letters, numbers or underscores. PIN: 4 to 6 digits, so remember it.'}</p>
  <p class="hint"><button type="button" class="linkish" id="mode">${inn?'New here? Pick a name':'Already playing? Sign in'}</button></p></div></div></div>`}
''', regex=True)

# --- signed-out visitors see the sign-up card (before, Claude handled identity)
sub("if(S.uid&&!me&&S.ready.players){H(signupView());return}",
    "if(!me&&S.ready.players){H(signupView());return}")

# --- header chip + account box
sub("$('#me').textContent=me?me.name+(sk>=2?` · ${sk}-day streak`:''):(S.db?'New player':'Signed out');",
    "$('#me').textContent=me?me.name+(sk>=2?` · ${sk}-day streak`:''):'Sign in';"
    "setHTML($('#acct'),me?`<span>Signed in as <b>${esc(me.name)}</b>. Your name and PIN get you back in on any device.</span><button class=\"ghost\" id=\"signout\" style=\"color:var(--ink)\">Sign out</button>`:`<span>Not signed in.</span><a class=\"linkish\" href=\"#play\">Pick a name or sign in</a>`);")

# --- saving a pick
sub(r"  try\{const ref=S\.db\.doc\('picks/'\+S\.uid\);.*?\n  catch\(e\)\{(.*?)return toast\(\"Couldn't save\. You may need contributor access\.\"\)\}\n",
    r'''  try{const r=await rpc('hunch_save_pick',{p_token:S.token,p_date:k,p_qid:qid,p_pick:p});if(r.error&&r.error!=='Already locked.')throw r.error}
  catch(e){\1if(e==='signin'){signOutLocal();render();return toast('Please sign in again.')}return toast(typeof e==='string'?e:"Couldn't save. Check your connection and try again.")}
  if(qid==='bonus')await load(true);
''', regex=True, groups=True)

# --- sign-up / sign-in action
sub(r"async function signup\(e\)\{.*?\n\}\n", r'''async function signup(e){
  e.preventDefault();const isNew=S.mode!=='in',n=$('#uname').value.trim(),pin=$('#upin').value.trim();
  if(!/^[A-Za-z0-9_]{3,16}$/.test(n))return toast('Name: 3 to 16 letters, numbers or underscores.');
  if(!/^\d{4,6}$/.test(pin))return toast('PIN is 4 to 6 digits.');
  if(isNew&&n.toLowerCase()==='claude')return toast('That name is taken.');
  if(S.joining)return;S.joining=true;
  try{const r=await rpc(isNew?'hunch_signup':'hunch_login',{p_name:n,p_pin:pin});if(r.error)return toast(r.error);
    S.token=r.token;localStorage.setItem(TK,r.token);S.uid=r.id;S.players[r.id]={...(S.players[r.id]||{}),name:r.name};S.ver=null;
    document.activeElement?.blur?.();toast((isNew?'Welcome, ':'Welcome back, ')+r.name+'.');await load(true)}
  catch(err){toast("Couldn't reach the game. Try again.")}
  finally{S.joining=false}
}
function signOutLocal(){S.token=null;localStorage.removeItem(TK);S.uid=null;S.ver=null;S.started=false}
async function signOut(){const t=S.token;signOutLocal();try{if(t)await rpc('hunch_logout',{p_token:t})}catch(e){}location.hash='#play';S.mode='in';await load(true);toast('Signed out.')}
document.addEventListener('click',e=>{if(e.target.id==='signout')signOut()});
''', regex=True)

# --- toggle between "new" and "sign in"
sub("  if(e.target.id==='start'){S.started=true;render();return}",
    "  if(e.target.id==='start'){S.started=true;render();return}\n  if(e.target.id==='mode'){S.mode=S.mode==='in'?'new':'in';render();$('#uname')?.focus();return}")

# --- data layer: Supabase instead of claude.use('db')
sub(r"/\* data \*/.*?\nboot\(\);\n", r'''/* data (Supabase; every read/write goes through the hunch_* database functions) */
function status(h,warn){$('#status').innerHTML=h?`<div class="note"${warn?' style="box-shadow:inset 0 0 0 3px var(--hot)"':''}>${h}</div>`:''}
async function rpc(fn,args){const hd={'Content-Type':'application/json',apikey:SB_KEY};if(SB_KEY.startsWith('eyJ'))hd.Authorization='Bearer '+SB_KEY;
  const r=await fetch(SB_URL+'/rest/v1/rpc/'+fn,{method:'POST',headers:hd,body:JSON.stringify(args||{})});if(!r.ok)throw new Error(fn+' '+r.status);return r.json()}
async function load(force){
  if(S.loading&&!force)return;S.loading=true;
  try{const s=await rpc('hunch_state',{p_token:S.token||null,p_ver:force?null:S.ver});
    if(!s.same){if(S.token&&!s.me)signOutLocal();
      S.ver=s.ver;S.skew=Date.now()-(s.now||Date.now());S.uid=s.me||null;S.days=s.days||{};S.players=s.players||{};S.picks=s.picks||{};S.locked=s.locked||{};
      S.ready={days:1,players:1,picks:1};S.db=true;status('');render()}
    S.fails=0}
  catch(e){S.fails=(S.fails||0)+1;if(!S.db||S.fails>2)status("Can't reach the game right now. Check your connection. It keeps retrying on its own.",true)}
  finally{S.loading=false}
}
function boot(){
  S.token=localStorage.getItem(TK);S.locked={};S.mode=S.token?'new':'new';
  status('Shuffling the deck…');load(true);
  setInterval(()=>{if(!document.hidden)load()},20000);
  document.addEventListener('visibilitychange',()=>{if(!document.hidden){load();checkUpdate()}});
  setInterval(()=>{if(!document.hidden)checkUpdate()},180000);
}
// Pick up a new deploy without a manual refresh (skip while a call is open, so a half-made pick isn't lost).
async function checkUpdate(){
  if(BUILD==='__BUILD__'||document.querySelector('#qcard'))return;
  try{const t=await(await fetch(location.pathname+'?v='+Date.now(),{cache:'no-store'})).text(),m=t.match(/,BUILD='([0-9a-f]{8,})'/);
    if(m&&m[1]!==BUILD)location.reload()}catch(e){}
}
boot();
''', regex=True)

# --- config at the top of the script
sub("const ET='America/New_York',CLAUDE='claude',K=200,EDGE=.10;",
    f"const SB_URL='{sb_url}',SB_KEY='{sb_key}',TK='hunch.token',BUILD='__BUILD__';\n"
    "const ET='America/New_York',CLAUDE='claude',K=200,EDGE=.10;")

for bad in ["claude.use", "S.db.doc", "S.db.collection", "contributor"]:
    if bad in h:
        raise SystemExit("leftover: " + bad)
import hashlib
h = h.replace("BUILD='__BUILD__'", "BUILD='" + hashlib.md5(h.encode()).hexdigest()[:12] + "'", 1)
open(dst, "w", encoding="utf-8").write(h)
print("ok", n_changes, "changes")
