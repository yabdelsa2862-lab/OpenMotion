enum RemotePage {
    static let html = #"""
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Osmo AI Director — Studio Remote</title>
<style>
:root{color-scheme:dark;--bg:#090a0f;--card:#151720;--card2:#1d202c;--line:#2a2e3d;--txt:#f2f4fa;--dim:#969cb0;--green:#30d158;--red:#ff453a;--yel:#ffd60a;--cyan:#32ade6}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--txt);font:14px -apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif}
.wrap{max-width:1280px;margin:0 auto;padding:14px}
header{display:flex;align-items:center;justify-content:space-between;margin-bottom:12px;gap:10px;flex-wrap:wrap}
h1{font-size:18px;margin:0;display:flex;align-items:center;gap:8px}
.badge{background:var(--card2);border:1px solid var(--line);border-radius:999px;padding:4px 10px;font-size:12px;color:var(--dim);font-family:ui-monospace,monospace}
.card{background:var(--card);border:1px solid var(--line);border-radius:16px;padding:14px}
button{background:var(--card2);color:var(--txt);border:1px solid var(--line);border-radius:10px;padding:9px 13px;font-size:13px;font-weight:600;cursor:pointer;transition:0.12s}
button:hover{background:#292d3e}button.on{background:var(--green);color:#000;border-color:var(--green)}
button.rec{background:var(--red);color:#fff;border-color:var(--red)}
button.gold{background:var(--yel);color:#000;border-color:var(--yel)}
button.cyan{background:rgba(50,173,230,0.18);color:var(--cyan);border-color:rgba(50,173,230,0.4)}
input[type=text],input[type=number],#pin{background:#0e1017;color:var(--txt);border:1px solid var(--line);border-radius:12px;padding:12px;font-size:22px;letter-spacing:6px;text-align:center;width:210px}
input[type=range]{width:100%;accent-color:var(--yel)}
.grid{display:grid;grid-template-columns:1.65fr 1fr;gap:14px;align-items:start}@media(max-width:860px){.grid{grid-template-columns:1fr}}
.row{display:flex;flex-wrap:wrap;gap:7px;margin-top:8px;align-items:center}
.sect{font-size:11px;font-weight:700;text-transform:uppercase;letter-spacing:0.06em;color:var(--dim);margin-top:14px;margin-bottom:4px}
.stage-wrap{position:relative;width:100%;background:#000;border-radius:12px;overflow:hidden;display:flex;align-items:center;justify-content:center;min-height:420px;max-height:78vh}
#view{display:block;max-width:100%;max-height:78vh;width:auto;height:auto;object-fit:contain;user-select:none}
#hud{position:absolute;inset:0;width:100%;height:100%;cursor:crosshair}
.hud-top{position:absolute;top:10px;left:10px;right:10px;display:flex;justify-content:space-between;pointer-events:none;gap:8px;flex-wrap:wrap}
.pill{background:rgba(10,12,18,0.78);backdrop-filter:blur(8px);border:1px solid rgba(255,255,255,0.14);border-radius:999px;padding:5px 11px;font-size:12px;font-weight:600;display:inline-flex;align-items:center;gap:6px}
#pad{width:176px;height:176px;border-radius:50%;background:radial-gradient(#242838,#13151f);border:2px solid var(--line);margin:8px auto;position:relative;touch-action:none;user-select:none}
#knob{width:58px;height:58px;border-radius:50%;background:#e0e4f0;box-shadow:0 4px 14px rgba(0,0,0,0.5);position:absolute;left:59px;top:59px;pointer-events:none}
.dim{color:var(--dim);font-size:12px}.center{text-align:center}
.dot{display:inline-block;width:9px;height:9px;border-radius:50%;background:var(--dim)}
</style></head><body><div class="wrap">
<header>
  <h1><span>Osmo AI Director</span><span class="badge" id="resBadge">HD Stream</span></h1>
  <div id="topRight" style="display:none;align-items:center;gap:8px">
    <span class="badge" id="angleBadge">Yaw 0° · Pitch 0°</span>
    <button id="out" style="padding:6px 11px">Disconnect</button>
  </div>
</header>

<div id="login" class="card center" style="max-width:440px;margin:40px auto">
  <h2 style="margin-top:0">Connect to iPhone</h2>
  <p class="dim">Open Settings → Control from a PC / iPad on your phone and enter the 6-digit code:</p>
  <input id="pin" inputmode="numeric" maxlength="6" autocomplete="off" placeholder="••••••">
  <div class="row" style="justify-content:center;margin-top:14px"><button id="go" class="on" style="padding:11px 24px;font-size:15px">Connect</button></div>
  <p id="msg" class="dim" style="margin-top:12px"></p>
</div>

<div id="app" style="display:none">
  <div class="grid">
    <div class="card" style="padding:10px">
      <div class="stage-wrap" id="stage">
        <img id="view" alt="Live camera stream">
        <canvas id="hud"></canvas>
        <div class="hud-top">
          <div class="pill"><span class="dot" id="dot"></span><span id="status">Connecting…</span></div>
          <div class="pill" id="recPill" style="display:none;background:rgba(255,69,58,0.88);color:#fff"><span class="dot" style="background:#fff"></span><span id="recTime">00:00</span></div>
        </div>
      </div>
      <div class="row" style="justify-content:space-between;margin-top:10px">
        <span class="dim">Click anywhere on the video to lock onto a person or object</span>
        <div class="row" style="margin-top:0">
          <span class="dim">Stream Quality:</span>
          <button data-q="540p">540p Fast</button>
          <button data-q="720p" class="on">720p HD</button>
          <button data-q="1080p">1080p Full HD</button>
        </div>
      </div>
    </div>

    <div class="card">
      <div class="row" style="margin-top:0">
        <button id="rec" style="flex:1;padding:12px">● Record</button>
        <button id="trk" style="flex:1;padding:12px">Tracking</button>
      </div>

      <div class="sect">Joystick — Drag or WASD / Arrow Keys (Shift = slow)</div>
      <div id="pad"><div id="knob"></div></div>
      <div class="row" style="justify-content:center">
        <button data-c="center">Center</button>
        <button data-c="flip180">Flip 180°</button>
        <button data-c="camera">Flip Cam</button>
        <button data-c="calibrate">Calibrate</button>
      </div>

      <div class="sect">Target Mode</div>
      <div class="row">
        <button data-c="ai" id="btn-ai">✨ AI Director</button>
        <button data-c="auto" id="btn-auto">Person</button>
        <button data-c="group" id="btn-group">Everyone</button>
        <button data-c="face" id="btn-face">Face</button>
        <button data-c="car" id="btn-car">Vehicle</button>
      </div>

      <div class="sect">People in Frame</div>
      <div class="row" id="peopleRow"><span class="dim">No people detected yet</span></div>

      <div class="sect">Optical / Smooth Zoom (<span id="zoomVal">1.0x</span>)</div>
      <input type="range" id="zoomSlider" min="0.5" max="6" step="0.1" value="1">
      <div class="row">
        <button data-z="0.5">0.5x</button><button data-z="1">1x</button><button data-z="2">2x</button><button data-z="3">3x</button><button data-z="5">5x</button>
      </div>

      <div class="sect">Cinematic Moves</div>
      <div class="row">
        <button class="cyan" data-m="Orbit Sweep">Orbit</button>
        <button class="cyan" data-m="Slow Pan Left">Pan Left</button>
        <button class="cyan" data-m="Slow Pan Right">Pan Right</button>
        <button class="cyan" data-m="Crane Up Reveal">Crane Up</button>
        <button data-m="stop">Stop Move</button>
      </div>
    </div>
  </div>
</div>
</div>
<script>
const $=id=>document.getElementById(id);
function sha256(m){const p=[];for(let n=2;p.length<64;n++){let ok=true;for(let d=2;d*d<=n;d++)if(n%d==0){ok=false;break}if(ok)p.push(n)}
 const f=x=>Math.floor((x-Math.floor(x))*4294967296);const K=p.map(x=>f(Math.cbrt(x)));let H=p.slice(0,8).map(x=>f(Math.sqrt(x)));
 const l=m.length,w=new Uint32Array(((l+9+63)>>6)<<4);for(let i=0;i<l;i++)w[i>>2]|=m[i]<<(24-8*(i&3));w[l>>2]|=0x80<<(24-8*(l&3));w[w.length-1]=l*8;
 const rr=(x,n)=>(x>>>n)|(x<<(32-n));
 for(let o=0;o<w.length;o+=16){const s=new Uint32Array(64);for(let i=0;i<16;i++)s[i]=w[o+i];
  for(let i=16;i<64;i++){const a=s[i-15],b=s[i-2];s[i]=(s[i-16]+(rr(a,7)^rr(a,18)^(a>>>3))+s[i-7]+(rr(b,17)^rr(b,19)^(b>>>10)))>>>0}
  let [a,b,c,d,e,f2,g,h]=H;
  for(let i=0;i<64;i++){const t1=(h+(rr(e,6)^rr(e,11)^rr(e,25))+((e&f2)^(~e&g))+K[i]+s[i])>>>0;const t2=((rr(a,2)^rr(a,13)^rr(a,22))+((a&b)^(a&c)^(b&c)))>>>0;
   h=g;g=f2;f2=e;e=(d+t1)>>>0;d=c;c=b;b=a;a=(t1+t2)>>>0}
  H=[a,b,c,d,e,f2,g,h].map((v,i)=>(H[i]+v)>>>0)}
 const r=new Uint8Array(32);H.forEach((v,i)=>{r[4*i]=v>>>24;r[4*i+1]=v>>>16&255;r[4*i+2]=v>>>8&255;r[4*i+3]=v&255});return r}
function hmac(key,msg){if(key.length>64)key=sha256(key);const k=new Uint8Array(64);k.set(key);
 const i=new Uint8Array(64+msg.length),o=new Uint8Array(96);for(let n=0;n<64;n++){i[n]=k[n]^0x36;o[n]=k[n]^0x5c}i.set(msg,64);o.set(sha256(i),64);return sha256(o)}
const enc=s=>new TextEncoder().encode(s),hex=a=>[...a].map(b=>b.toString(16).padStart(2,'0')).join('');

let sid='',skey=null,seq=0,token=false,latestState=null,usingMJPEG=true;
function signPath(method,path,body=''){seq++;const sig=hex(hmac(skey,enc(method+'\n'+path+'\n'+seq+'\n'+body)));return {seq,sig}}
async function api(path,opt={}){const method=opt.method||'GET',body=opt.body||'';const {seq:sq,sig}=signPath(method,path,body);
 const h=Object.assign({},opt.headers||{});if(sid){h['X-Sid']=sid;h['X-Seq']=String(sq);h['X-Sig']=sig}
 return fetch(path,Object.assign({},opt,{headers:h,cache:'no-store'}))}
async function post(path,obj){return api(path,{method:'POST',body:JSON.stringify(obj),headers:{'Content-Type':'application/json'}})}

$('go').onclick=async()=>{const pin=$('pin').value.trim();if(pin.length!=6){$('msg').textContent='Enter all 6 digits';return}
 $('msg').textContent='Checking…';
 try{const c=await (await fetch('/api/challenge',{cache:'no-store'})).json();
  const r=await fetch('/api/login',{method:'POST',cache:'no-store',body:JSON.stringify({nonce:c.nonce,response:hex(hmac(enc(pin),enc(c.nonce)))})});
  if(r.status==429){$('msg').textContent='Too many wrong codes. Turn PC control off and on again on the phone.';return}
  if(!r.ok){$('msg').textContent='Wrong code';return}
  sid=(await r.json()).sid;skey=hmac(enc(pin),enc('session:'+c.nonce));seq=0;
  $('msg').textContent='Tap Allow on your phone…';wait()}catch(e){$('msg').textContent='Could not reach the phone'}};
$('pin').addEventListener('keydown',e=>{if(e.key=='Enter')$('go').click()});
async function wait(){for(;;){await new Promise(r=>setTimeout(r,700));
 const r=await api('/api/session');if(r.status==403){$('msg').textContent='Denied on phone.';sid='';return}
 if(r.ok&&(await r.json()).status=='active'){token=true;start();return}}}

function startStream(){
 if(!token)return;
 const {seq:sq,sig}=signPath('GET','/api/stream');
 const img=$('view');
 img.onerror=()=>{usingMJPEG=false;fastSnapLoop()};
 img.src=`/api/stream?sid=${encodeURIComponent(sid)}&seq=${sq}&sig=${sig}&t=${Date.now()}`;
}

let lastUrl='',snapRunning=false;
async function fastSnapLoop(){
 if(snapRunning||usingMJPEG||!token)return;
 snapRunning=true;
 while(token&&!usingMJPEG){
  try{const r=await api('/snap');if(r.ok&&r.status==200){const b=await r.blob();if(b.size){const u=URL.createObjectURL(b);$('view').src=u;if(lastUrl)URL.revokeObjectURL(lastUrl);lastUrl=u}}}catch(e){}
  await new Promise(r=>setTimeout(r,38));
 }
 snapRunning=false;
}

function fmtTime(s){return String(Math.floor(s/60)).padStart(2,'0')+':'+String(s%60).padStart(2,'0')}

function start(){
 $('login').style.display='none';$('app').style.display='block';$('topRight').style.display='flex';
 startStream();poll();requestAnimationFrame(drawHUD);
}

async function poll(){
 if(!token)return;
 try{
  const r=await api('/api/state');if(!r.ok)throw 0;
  const s=await r.json();latestState=s;
  $('dot').style.background=s.gimbal?'var(--green)':'var(--yel)';
  $('status').textContent=(s.gimbal?'Gimbal linked':'No gimbal')+' · '+s.line;
  $('rec').textContent=s.recording?'■ Stop Recording':'● Record';
  $('rec').className=s.recording?'rec':'';
  $('recPill').style.display=s.recording?'inline-flex':'none';
  $('recTime').textContent=fmtTime(s.seconds||0);
  $('trk').className=s.tracking?'on':'';
  $('trk').textContent=s.tracking?'Tracking: ON':'Tracking: OFF';
  ['ai','auto','group','face','car'].forEach(m=>{const b=$('btn-'+m);if(b)b.className=(s.mode===m)?'on':''});
  document.querySelectorAll('[data-q]').forEach(b=>b.className=(b.dataset.q===s.quality)?'on':'');
  if(s.w&&s.h)$('resBadge').textContent=`${s.w}×${s.h} · ${s.quality}`;
  $('angleBadge').textContent=`Yaw ${(s.yaw||0).toFixed(0)}° · Pitch ${(s.pitch||0).toFixed(0)}°`;
  if(Math.abs($('zoomSlider').value-s.zoom)>0.15&&document.activeElement!==$('zoomSlider'))$('zoomSlider').value=s.zoom;
  $('zoomVal').textContent=(s.zoom||1).toFixed(1)+'x';
  renderPeopleRow(s.people||[]);
 }catch(e){$('status').textContent='Disconnected';$('dot').style.background='var(--red)'}
 setTimeout(poll,250);
}

function renderPeopleRow(ppl){
 const row=$('peopleRow');
 if(!ppl.length){row.innerHTML='<span class="dim">No people in view</span>';return}
 row.innerHTML='';
 ppl.forEach(p=>{
  const b=document.createElement('button');
  b.textContent='#'+p.rank;
  if(p.selected)b.className='on';
  b.onclick=()=>post('/api/cmd',{cmd:'person',value:p.rank});
  row.appendChild(b);
 });
}

function drawHUD(){
 const img=$('view'),c=$('hud'),ctx=c.getContext('2d');
 const r=img.getBoundingClientRect(),sr=$('stage').getBoundingClientRect();
 if(c.width!==sr.width||c.height!==sr.height){c.width=sr.width;c.height=sr.height}
 ctx.clearRect(0,0,c.width,c.height);
 if(r.width>10&&r.height>10){
  const ox=r.left-sr.left,oy=r.top-sr.top,w=r.width,h=r.height;
  ctx.strokeStyle='rgba(255,255,255,0.12)';ctx.lineWidth=1;
  for(const f of [1/3,2/3]){
   ctx.beginPath();ctx.moveTo(ox+w*f,oy);ctx.lineTo(ox+w*f,oy+h);ctx.stroke();
   ctx.beginPath();ctx.moveTo(ox,oy+h*f);ctx.lineTo(ox+w,oy+h*f);ctx.stroke();
  }
  if(latestState){
   for(const p of (latestState.people||[])){
    if(!p.box||p.box.length<4)continue;
    const [bx,by,bw,bh]=p.box;
    const x=ox+bx*w,y=oy+by*h,pw=bw*w,ph=bh*h;
    ctx.strokeStyle=p.selected?'#30d158':'rgba(255,255,255,0.75)';
    ctx.lineWidth=p.selected?3:1.5;
    ctx.strokeRect(x,y,pw,ph);
    ctx.fillStyle=p.selected?'#30d158':'rgba(0,0,0,0.75)';
    ctx.beginPath();ctx.arc(x+14,Math.max(oy+14,y-6),11,0,Math.PI*2);ctx.fill();
    ctx.fillStyle=p.selected?'#000':'#fff';ctx.font='bold 12px -apple-system,sans-serif';ctx.textAlign='center';ctx.textBaseline='middle';
    ctx.fillText(String(p.rank),x+14,Math.max(oy+14,y-6));
   }
   if(latestState.box&&latestState.box.length===4){
    const [bx,by,bw,bh]=latestState.box;
    const x=ox+bx*w,y=oy+by*h,pw=bw*w,ph=bh*h;
    ctx.strokeStyle='#30d158';ctx.lineWidth=2.5;
    ctx.strokeRect(x,y,pw,ph);
   }
  }
 }
 if(token)requestAnimationFrame(drawHUD);
}

$('hud').onclick=e=>{
 const r=$('view').getBoundingClientRect();
 if(e.clientX<r.left||e.clientX>r.right||e.clientY<r.top||e.clientY>r.bottom)return;
 const nx=(e.clientX-r.left)/Math.max(1,r.width),ny=(e.clientY-r.top)/Math.max(1,r.height);
 post('/api/cmd',{cmd:'tap',x:nx,y:ny});
};

document.querySelectorAll('[data-c]').forEach(b=>b.onclick=()=>post('/api/cmd',{cmd:b.dataset.c}));
document.querySelectorAll('[data-z]').forEach(b=>b.onclick=()=>{
 $('zoomSlider').value=b.dataset.z;$('zoomVal').textContent=(+b.dataset.z).toFixed(1)+'x';
 post('/api/cmd',{cmd:'zoom',value:+b.dataset.z});
});
document.querySelectorAll('[data-q]').forEach(b=>b.onclick=async()=>{
 await post('/api/cmd',{cmd:'quality',mode:b.dataset.q});
 if(usingMJPEG)startStream();
});
document.querySelectorAll('[data-m]').forEach(b=>b.onclick=()=>post('/api/cmd',{cmd:'move',name:b.dataset.m}));
$('zoomSlider').oninput=e=>{
 const z=+e.target.value;$('zoomVal').textContent=z.toFixed(1)+'x';
 post('/api/cmd',{cmd:'zoom',value:z});
};
$('rec').onclick=()=>post('/api/cmd',{cmd:'record'});
$('trk').onclick=()=>post('/api/cmd',{cmd:'track'});
$('out').onclick=async()=>{await post('/api/logout',{});token=false;location.reload()};

let jx=0,jy=0,joyTimer=null;
function sendJoy(){post('/api/joy',{x:jx,y:jy})}
function setJoy(x,y){jx=x;jy=y;$('knob').style.left=(59+x*59)+'px';$('knob').style.top=(59+y*59)+'px';
 if((x||y)&&!joyTimer){sendJoy();joyTimer=setInterval(sendJoy,65)}
 if(!x&&!y&&joyTimer){clearInterval(joyTimer);joyTimer=null;sendJoy()}}
const pad=$('pad');let dragging=false;
function move(e){const r=pad.getBoundingClientRect();let x=(e.clientX-r.left-r.width/2)/(r.width/2),y=(e.clientY-r.top-r.height/2)/(r.height/2);
 const m=Math.hypot(x,y);if(m>1){x/=m;y/=m}setJoy(x,y)}
pad.onpointerdown=e=>{dragging=true;pad.setPointerCapture(e.pointerId);move(e)};
pad.onpointermove=e=>{if(dragging)move(e)};
pad.onpointerup=pad.onpointercancel=()=>{dragging=false;setJoy(0,0)};
const keys={};function keyJoy(){const s=keys['Shift']?0.35:0.75;
 setJoy(((keys['ArrowRight']||keys['d'])?s:0)-((keys['ArrowLeft']||keys['a'])?s:0),((keys['ArrowDown']||keys['s'])?s:0)-((keys['ArrowUp']||keys['w'])?s:0))}
addEventListener('keydown',e=>{if(!token||e.target.tagName=='INPUT')return;keys[e.key.length==1?e.key.toLowerCase():e.key]=true;keyJoy();if(e.key.startsWith('Arrow'))e.preventDefault()});
addEventListener('keyup',e=>{keys[e.key.length==1?e.key.toLowerCase():e.key]=false;keyJoy()});
addEventListener('blur',()=>{for(const k in keys)keys[k]=false;setJoy(0,0)});
</script></body></html>
"""#
}
