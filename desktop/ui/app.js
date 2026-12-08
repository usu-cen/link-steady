'use strict';
const $=s=>document.querySelector(s), $$=s=>[...document.querySelectorAll(s)];
const token=new URLSearchParams(location.hash.slice(1)).get('token')||sessionStorage.deskToken;
if(token){sessionStorage.deskToken=token;history.replaceState(null,'',location.pathname)}
let state={},points=[],minutes=2,tab='monitor',dirty=false,busy=false,ending=false,appliedForm='',lastNet='',raf=0;
const segments={},fmt=(v,p=0)=>Number.isFinite(v)?v.toFixed(p):'—',time=t=>new Date(t).toLocaleTimeString('zh-CN',{hour12:false});
function el(tag,c,t){const n=document.createElement(tag);if(c)n.className=c;if(t!=null)n.textContent=t;return n}
function note(msg){$('#notice').hidden=!msg;$('#notice').textContent=msg;if($('#settingsDialog').open)$('#settingsNotice').textContent=msg;if($('#routeDirectory').open)$('#directoryNotice').textContent=msg}
function ask(title,text){const d=$('#confirm');$('#dialogTitle').textContent=title;$('#dialogText').textContent=text;d.showModal();return new Promise(resolve=>{function finish(v){d.close();d.oncancel=null;resolve(v)}$('#yes').onclick=()=>finish(true);$('#cancel').onclick=()=>finish(false);d.oncancel=e=>{e.preventDefault();finish(false)}})}
async function request(path,body){const h={Authorization:'Bearer '+token};const opts={headers:h,cache:'no-store'};if(body){h['Content-Type']='application/json';opts.method='POST';opts.body=JSON.stringify(body)}const r=await fetch(path,opts);if(!r.ok){const e=new Error(await r.text());e.code=r.status;throw e}return r}
async function action(op,params={}){
 if(busy)return false;busy=true;render();try{
  let res;
  try{res=await (await request('/api/action',{op,...params})).json()}catch(e){if(e.code!==409||!await ask('会话保护',e.message))throw e;res=await (await request('/api/action',{op,...params,confirmed:true})).json()}
  if(op==='exit'){ending=true;document.body.replaceChildren(el('main',null,'LinkSteady 已安全退出，可以关闭此窗口。'));window.close();return true}
  if(op==='config'){dirty=false;appliedForm='';note(state.owned?'已保存，下次重启隧道生效。':'配置已保存。')}
  else if(op==='add'||op==='delete'){note('网段文件已更新，下次启动按新列表加载；运行中可点“立即热生效”下发新增网段。')}
  else if(op==='apply'){const n=Number(res?.count||0);note(n>0?`已手动热生效 ${n} 个网段。`:'当前没有待生效的网段。')}
  else note('');await initial();return true
 }catch(e){note(e.message);return false}finally{busy=false;if(!ending)render()}
}
function merge(s){state=s;for(const p of s.points||[]){if(!points.length||p.id>points.at(-1).id)points.push(p)}const cutoff=Date.now()-1800000;points=points.filter(p=>p.t>=cutoff).slice(-800);render()}
async function initial(){const r=await request('/api/state');merge(await r.json())}
async function subscribe(){while(!ending){try{
 const r=await request('/api/events');const reader=r.body.getReader(),dec=new TextDecoder();let buf='';
 for(;;){const {value,done}=await reader.read();if(done)break;buf+=dec.decode(value,{stream:true});let idx;while((idx=buf.indexOf('\n\n'))>=0){const block=buf.slice(0,idx);buf=buf.slice(idx+2);if(block.startsWith('data: '))merge(JSON.parse(block.slice(6)))}}
 }catch(e){if(!ending)note('本地服务连接中断 · '+e.message)}if(!ending)await new Promise(r=>setTimeout(r,1500))}}
const specs=[
 {title:'往返延迟与抖动',series:[['r0','主链路 RTT','#0071e3'],['r1','副链路 RTT','#1d1d1f',true],['jitter','采样间抖动','#a6a6ab']],unit:'ms'},
 {title:'冗余去重与抢先交付',series:[['dup','去重 / 秒','#0071e3'],['rescue','副本先到 / 周期','#b64400']],unit:'包'},
 {title:'外层与内层缺口',series:[['outer','主包外层','#707070',true],['inner','合并后内层','#b64400']],unit:'包 / 周期'},
 {title:'Wi-Fi 无线质量',series:[['signal','信号强度 / %','#0071e3'],['rssi','RSSI / dBm','#474747',true]],unit:'%'}
];
let activeChart=0;
const plots=specs.map((spec,i)=>{
 const card=el('article','card chart'),head=el('div','section-head'),read=el('span','readout'),legend=el('div','legend'),wrap=el('div','plot'),canvas=el('canvas'),tip=el('div','tip'),sub=el('div','axis-info');
 head.append(el('h2',null,spec.title),read);for(const [,label,color,dash]of spec.series){const item=el('span'),swatch=el('i');swatch.style.borderColor=color;if(dash)swatch.style.borderTopStyle='dashed';item.append(swatch,document.createTextNode(label));legend.append(item)}
 canvas.setAttribute('aria-label',spec.title);canvas.setAttribute('role','img');tip.hidden=true;wrap.append(canvas,tip);card.append(head,legend,wrap,sub);$('#charts').append(card);
 const obj={card,canvas,read,tip,sub,spec,hoverX:null};
 canvas.onpointermove=e=>{obj.hoverX=e.clientX-canvas.getBoundingClientRect().left;drawAll()};
 canvas.onpointerleave=canvas.onpointercancel=()=>{obj.hoverX=null;tip.hidden=true;drawAll()};
 return obj});
const chartLabels=['延迟与抖动','冗余流量','丢包缺口','无线质量'];
function selectChart(index){
 activeChart=index;
 plots.forEach(({card,tip},i)=>{
  const depth=(i-index+plots.length)%plots.length;
  card.dataset.depth=depth;
  card.setAttribute('aria-hidden',String(depth!==0));
  plots[i].hoverX=null;
  tip.hidden=true;
  $('#chartChoices').children[i].setAttribute('aria-pressed',String(depth===0));
 });
 drawAll();
}
plots.forEach(({card,spec},i)=>{
 const button=el('button',null,chartLabels[i]);
 card.id='monitor-chart-'+i;
 card.onclick=()=>{if(activeChart!==i)selectChart(i)};
 button.type='button';
 button.title=spec.title;
 button.setAttribute('aria-controls',card.id);
 button.onclick=()=>selectChart(i);
 $('#chartChoices').append(button);
});
selectChart(0);
function visible(){const after=Date.now()-minutes*60000;return points.filter(p=>p.t>=after)}
function chartStart(now,data){return Math.max(now-minutes*60000,Math.min(now-30000,data[0]?.t??now))}
function drawAll(){if(document.hidden||tab!=='monitor'||raf)return;raf=requestAnimationFrame(()=>{raf=0;if(document.hidden||tab!=='monitor')return;const data=visible();draw(plots[activeChart],activeChart,data)})}
function strokeSmooth(c,pts){
 const n=pts.length;if(n<2)return;
 c.moveTo(pts[0][0],pts[0][1]);
 if(n===2){c.lineTo(pts[1][0],pts[1][1]);return}
 const dx=new Array(n-1),d=new Array(n-1),m=new Array(n);
 for(let i=0;i<n-1;i++){dx[i]=pts[i+1][0]-pts[i][0];d[i]=dx[i]>1e-6?(pts[i+1][1]-pts[i][1])/dx[i]:0}
 m[0]=d[0];m[n-1]=d[n-2];
 for(let i=1;i<n-1;i++){m[i]=d[i-1]*d[i]<=0?0:(d[i-1]+d[i])/2}
 for(let i=0;i<n-1;i++){
  if(Math.abs(d[i])<1e-9){m[i]=0;m[i+1]=0;continue}
  const a=m[i]/d[i],b=m[i+1]/d[i],s=a*a+b*b;
  if(s>9){const t=3/Math.sqrt(s);m[i]=t*a*d[i];m[i+1]=t*b*d[i]}
 }
 for(let i=0;i<n-1;i++){
  const h=dx[i]/3;
  c.bezierCurveTo(pts[i][0]+h,pts[i][1]+m[i]*h,pts[i+1][0]-h,pts[i+1][1]-m[i+1]*h,pts[i+1][0],pts[i+1][1]);
 }
}
function draw({canvas,read,spec,sub,tip,hoverX},idx,data){
 const w=canvas.clientWidth,h=canvas.clientHeight;if(w<70||h<40)return;const dpr=devicePixelRatio||1;
 if(canvas.width!==Math.round(w*dpr)||canvas.height!==Math.round(h*dpr)){canvas.width=Math.round(w*dpr);canvas.height=Math.round(h*dpr)}
 const c=canvas.getContext('2d');c.setTransform(dpr,0,0,dpr,0,0);c.clearRect(0,0,w,h);c.font='10px "Segoe UI","Microsoft YaHei UI",sans-serif';
 const l=32,r=idx===3?36:12,top=9,bot=h-20,end=Date.now(),start=chartStart(end,data);
 const nums=data.flatMap(p=>spec.series.map(([k])=>p.v[k]).filter(Number.isFinite));
 const upper=idx===3?100:Math.max(2,Math.ceil(Math.max(0,...nums)/2)*2);const lower=idx===3?0:Math.min(0,Math.floor(Math.min(0,...nums)));
 const y=v=>bot-(v-lower)/(upper-lower)*(bot-top),x=t=>l+(t-start)/(end-start)*(w-l-r);
 const seriesY=(key,value)=>y(key==='rssi'?Math.max(0,Math.min(100,value+100)):value);
 c.lineWidth=1;c.setLineDash([]);for(let i=0;i<=2;i++){const v=lower+(upper-lower)*i/2,yy=y(v);c.strokeStyle='#dedee1';c.beginPath();c.moveTo(l,yy);c.lineTo(w-r,yy);c.stroke();c.fillStyle='#707070';c.textAlign='right';c.fillText(fmt(v,Number.isInteger(v)?0:1),l-5,yy+3);if(idx===3){c.textAlign='left';c.fillText(String(v-100),w-r+4,yy+3)}}
 c.textAlign='left';c.fillText((end-start<120000?time(start):time(start).slice(0,5)),l,h-3);c.textAlign='right';c.fillText((end-start<120000?time(end):time(end).slice(0,5)),w-r,h-3);
 c.lineJoin='round';c.lineCap='round';
 for(const [key,,color,dash]of spec.series){
  c.beginPath();c.strokeStyle=color;c.fillStyle=color;c.lineWidth=key==='jitter'?1.2:1.8;c.setLineDash(dash?[5,4]:[]);
  const segs=[];let cur=[],last=0,lastPt=null;
  for(const p of data){
   if(p.v.break&&idx!==3){if(cur.length){segs.push(cur);cur=[]}last=0;continue}
   const val=p.v[key];if(!Number.isFinite(val))continue;
   const pt=[x(p.t),seriesY(key,val)];
   if(last&&p.t-last>18000&&cur.length){segs.push(cur);cur=[]}
   cur.push(pt);last=p.t;lastPt=pt;
  }
  if(cur.length)segs.push(cur);
  for(const seg of segs)strokeSmooth(c,seg);
  c.stroke();
  if(lastPt){c.beginPath();c.arc(lastPt[0],lastPt[1],2.4,0,Math.PI*2);c.fill()}
 }
 c.setLineDash([]);if(!nums.length){c.textAlign='center';c.fillStyle='#707070';c.fillText(idx===3?'等待无线采样':'等待隧道采样',(l+w-r)/2,(top+bot)/2-6)}
 tip.hidden=true;
 if(hoverX!==null){
  let nearest=null,distance=Infinity;
  for(const p of data){
   if((idx!==3&&p.v.break)||!spec.series.some(([key])=>Number.isFinite(p.v[key])))continue;
   const delta=Math.abs(x(p.t)-hoverX);
   if(delta<distance){nearest=p;distance=delta}
  }
  if(nearest){
   const px=x(nearest.t),lines=[time(nearest.t)];
   c.save();c.lineWidth=1;c.strokeStyle='#797982';c.setLineDash([3,3]);
   c.beginPath();c.moveTo(px,top);c.lineTo(px,bot);c.stroke();c.setLineDash([]);
   for(const [key,label,color] of spec.series){
    const value=nearest.v[key];if(!Number.isFinite(value))continue;
    c.beginPath();c.arc(px,seriesY(key,value),4,0,2*Math.PI);
    c.fillStyle=color;c.fill();c.strokeStyle='#fff';c.lineWidth=1.5;c.stroke();
    lines.push(label+'  '+fmt(value,1));
   }
   c.restore();tip.textContent=lines.join('\n');tip.hidden=false;
   const width=tip.offsetWidth;
   tip.style.left=Math.max(0,px+10+width<=w?px+10:px-width-10)+'px';
  }
 }
 const m=state.metric,wire=state.system?.wifi||{},rt=data.map(p=>p.v.r0).filter(Number.isFinite).sort((a,b)=>a-b);
 if(idx===0){read.textContent=fmt(m&&m.Active?m.RTT[0]:null,1)+' ms';sub.textContent='主链路 P95  '+fmt(rt[Math.ceil(.95*rt.length)-1],1)+' ms'}
 if(idx===1){read.textContent=fmt(m?.Rescue)+' 次先到';sub.textContent=''}
 if(idx===2){read.textContent='内层累计 '+fmt(m?.Inner);sub.textContent='队列丢弃 '+fmt(m?.Queue)+'　发送失败 '+fmt(m?.Fail)}
 if(idx===3){read.textContent=fmt(wire.signal)+'% · '+fmt(wire.rssi)+' dBm';sub.textContent=(wire.ssid||'无无线连接')+'　'+(wire.channel?'CH '+wire.channel+'　':'')+(wire.bssid||'')+(wire.rx?'　↓ '+wire.rx+' / ↑ '+wire.tx+' Mbps':'')}
}
function setConfig(s){const f=$('#config'),cfg=s.config||{};const stamp=JSON.stringify([cfg,s.adapters]);if(dirty||stamp===appliedForm)return;appliedForm=stamp;
 for(const key of ['wifi','usb']){const sel=f.elements[key];sel.replaceChildren();if(key==='usb'){sel.add(new Option('自动识别 iPhone USB 共享','@iphone'));sel.add(new Option('不启用 · 单链路模式',''))}for(const v of new Set([...(s.adapters||[]),cfg[key]].filter(v=>v&&v!=='@iphone')))sel.add(new Option(v,v));sel.value=cfg[key]||''}
 for(const k of ['remote','stagger_ms','quiet_seconds','target_process_regex'])f.elements[k].value=cfg[k]??'';
 f.elements.conflict_adapters.value=(cfg.conflict_adapters||[]).join(', ');
 f.elements.auto_learn.checked=cfg.auto_learn===true;
 for(const k of ['dup_count','auto_apply_mode'])segments[k]=String(cfg[k]??'');paintSegments()}
function paintSegments(){for(const b of $$('[data-field] button'))b.setAttribute('aria-pressed',String(b.dataset.value===segments[b.parentElement.dataset.field]))}
function processLabel(processName){
 return String(processName).trim().split(/[\\/]/).pop().replace(/\.exe$/i,'');
}
function render(){if(ending)return;const s=state.system||{},m=state.metric,cfg=state.live||s.config||{},running=!!(state.owned||s.external);
 const relayEl=$('#relayAddr');if(relayEl)relayEl.textContent=cfg.remote?('中继 · '+cfg.remote):'未配置中继地址';
 const stat=s.conflict?'TUN 冲突':state.owned?(m?(m.Active?'运行中':'等待路径'):'启动中'):s.external?'命令行运行中':'待机';
 $('#pill').className='status-pill '+(s.conflict?'warn':running?'online':'');$('#pill span').textContent=stat;$('#hstatus').textContent=m?m.Active+' 条路径在线':stat;
 $('#hmode').textContent=m?.Active===2?'双物理网卡并发':s.external&&!state.owned?'外部命令行':cfg.dup_count?'单链路 '+cfg.dup_count+' 份错峰':'—';
 $('#modeNote').textContent=cfg.usb==='@iphone'?(m?.Active===2?'iPhone USB 共享已加入':'自动识别 iPhone USB 共享'):cfg.usb?'副网卡 · '+cfg.usb:'单链路冗余';$('#hrtt').textContent=m?.Active?fmt(m.RTT[0]||m.RTT[1],1)+' ms':'— ms';
 $('#hcounts').textContent=fmt(m?.Dup)+' / '+fmt(m?.Rescue);$('#coverage').textContent=(s.routes||[]).filter(r=>r.active).length+' 个生效网段';$('#targets').textContent=[...new Set((s.targets||[]).map(processLabel))].join('、')||'未检测到';
 const lh=state.lastHit,hitNote=$('#hitNote');
 if(hitNote){hitNote.textContent=lh?`命中缓存 ${lh.prefix} · ${time(lh.time)}`:(running?'等待流量命中路由':'');hitNote.className=lh?'hit-note':'';hitNote.title=lh?`${processLabel(lh.process)} (${lh.addr}) 命中${lh.active?'已生效':'待生效'}网段 ${lh.prefix}`:''}
 const toggle=$('#playback');
 toggle.classList.toggle('running',running);
 const label=running?'暂停隧道（安全停止）':'启动隧道';
 toggle.setAttribute('aria-label',label);
 toggle.title=running&&!state.owned?'请在命令行窗口管理隧道':!running&&s.targets?.length?(cfg.auto_apply_mode==='immediate'?'启动隧道（运行中可直接启动，切换路由可能短暂重连）':'启动隧道（检测到目标进程运行中，确认后可直接启动）'):label;
 toggle.disabled=busy||!state.system||(running?!state.owned:!!(s.conflict||s.tun));
 $('#clean').disabled=busy||running;
 const pendingCount=(s.routes||[]).filter(r=>!r.active&&!r.removed).length;
 const applyBtn=$('#applyRoutes');
 if(applyBtn){applyBtn.textContent=pendingCount?'立即热生效 ('+pendingCount+')':'立即热生效';applyBtn.disabled=busy||!running||!pendingCount;applyBtn.title=!running?'请先启动隧道':!pendingCount?'当前所有网段均已生效':'将 '+pendingCount+' 个待生效网段立刻写入路由表'}
 $('#sampleTime').textContent=m?'隧道采样 '+time(m.Time):s.external?'命令行实例由原窗口管理':'隧道每 5 秒采样';$('#clock').textContent=points.length?'最近更新 '+time(points.at(-1).t):'等待本机状态';
 setConfig(s);if(tab==='monitor'){const key=JSON.stringify([s.routes,state.events,state.hits]);if(key!==lastNet){lastNet=key;const list=$('#routes');list.replaceChildren();$('#routeCount').textContent=(s.routes||[]).length+' 个';
 for(const r of s.routes||[]){const row=el('div','route'),info=el('div','route-info');info.append(el('b',null,r.cidr),el('small',null,r.source+' '+r.date));const del=el('button','ghost-button','删除');del.onclick=async()=>{if(await ask('删除网段',r.cidr+' 将从持久列表删除，已生效路由保留到隧道停止。'))await action('delete',{cidr:r.cidr})};
 del.disabled=!!r.removed;const pending=running&&r.source!=='手动'?(cfg.auto_apply_mode==='after_session'?'待会话结束':cfg.auto_apply_mode==='immediate'?'即将热生效':'下次启动'):'下次启动';const hit=state.hits?.[r.cidr];const badges=[el('span','badge',r.removed?'下次启动移除':r.active?'已生效':pending)];if(hit){const hb=el('span','badge hit','已命中 '+time(hit.time));hb.title=`${hit.process} (${hit.addr})`;badges.unshift(hb)}row.append(info,...badges,del);list.append(row)}
 const ev=$('#events');ev.replaceChildren();for(const v of [...(state.events||[])].reverse()){const row=el('div','event');row.append(el('time',null,time(v.time)),el('span',v.kind==='命中'?'badge hit':'badge',v.kind),el('span',null,v.text));ev.append(row)}if(!ev.children.length)ev.append(el('p','empty','暂无运行事件。'))}}
 drawAll()}

for(const b of $$('[data-min]'))b.onclick=()=>{minutes=+b.dataset.min;for(const n of $$('[data-min]'))n.setAttribute('aria-pressed',n===b);drawAll()};
for(const b of $$('[data-field] button'))b.onclick=()=>{dirty=true;segments[b.parentElement.dataset.field]=b.dataset.value;paintSegments()};
$('#config').oninput=()=>dirty=true;$('#config').onsubmit=async e=>{e.preventDefault();const f=e.target.elements;const conflicts=f.conflict_adapters.value.split(/[,，]/).map(s=>s.trim()).filter(Boolean);await action('config',{config:{remote:f.remote.value.trim(),wifi:f.wifi.value,usb:f.usb.value,stagger_ms:+f.stagger_ms.value,dup_count:+segments.dup_count,quiet_seconds:+f.quiet_seconds.value,auto_apply_mode:segments.auto_apply_mode,auto_learn:f.auto_learn.checked,target_process_regex:f.target_process_regex.value.trim(),conflict_adapters:conflicts}})};
$('#routeForm').onsubmit=async e=>{e.preventDefault();if(await action('add',{cidr:$('#prefix').value.trim()}))$('#prefix').value=''};
$('#playback').onclick=()=>action(state.owned?'stop':'start');
for(const [id,op]of Object.entries({clean:'cleanup',refresh:'refresh',adapters:'refresh',exit:'exit',applyRoutes:'apply'}))$('#'+id).onclick=()=>action(op);
document.addEventListener('visibilitychange',()=>{if(!document.hidden)drawAll()});window.addEventListener('resize',drawAll);
if(!token)note('请通过 LinkSteady 桌面启动入口打开。');else{initial().catch(e=>note(e.message));subscribe()}

const directory=$('#routeDirectory');
$('#folder').onclick=()=>{$('#directoryNotice').textContent='';directory.showModal()};
$('#closeDirectory').onclick=()=>directory.close();
directory.onclick=e=>{
 if(e.target!==directory)return;
 const r=directory.getBoundingClientRect();
 if(e.clientX<r.left||e.clientX>r.right||e.clientY<r.top||e.clientY>r.bottom)directory.close();
};

const settingsDialog=$('#settingsDialog');
$('#openSettings').onclick=()=>{$('#settingsNotice').textContent='';settingsDialog.showModal()};
$('#closeSettings').onclick=()=>settingsDialog.close();
settingsDialog.onclick=e=>{
 if(e.target!==settingsDialog)return;
 const r=settingsDialog.getBoundingClientRect();
 if(e.clientX<r.left||e.clientX>r.right||e.clientY<r.top||e.clientY>r.bottom)settingsDialog.close();
};
