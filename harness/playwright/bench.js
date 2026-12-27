const {webkit,chromium}=require(process.env.S+'/webkit-benchmark/node_modules/playwright');
const {execFileSync}=require('child_process');
const fs=require('fs');
const ROOT=process.env.PLAYWRIGHT_BROWSERS_PATH;
const LIVE_PAGES=['https://www.bbc.com/news','https://github.com/microsoft/playwright','https://en.wikipedia.org/wiki/Apple_Inc.','https://react.dev/learn','https://developer.mozilla.org/en-US/docs/Web/JavaScript'];
// Offstage change: OFFSTAGE_PAGES_FILE (a JSON array of 5 URLs) replaces the live pages with the local corpus.
const PAGES=process.env.OFFSTAGE_PAGES_FILE?JSON.parse(fs.readFileSync(process.env.OFFSTAGE_PAGES_FILE,'utf8')):LIVE_PAGES;
const IDLE=+process.env.IDLE_MS||120000;
const sleep=ms=>new Promise(r=>setTimeout(r,ms));
const MODES={
 'webkit':{type:webkit,opts:{headless:true},dir:'webkit-2405'},
 'chromium-shell':{type:chromium,opts:{headless:true},dir:'chromium_headless_shell-1259'},
 'chromium-newheadless':{type:chromium,opts:{headless:true,channel:'chromium'},dir:'chromium-1259'},
};
const pt=s=>{const m=s.match(/^(?:(\d+)-)?(?:(\d+):)?(\d+):([\d.]+)$/)||s.match(/^(\d+):([\d.]+)$/);if(!m)return 0;
  if(m.length==3)return +m[1]*60+ +m[2];return (+(m[2]||0))*3600+ +m[3]*60+ +m[4];};
function procs(prefix){
  const out=execFileSync('ps',['-axo','pid=,rss=,time=,command='],{maxBuffer:1<<26}).toString().split('\n');
  const r=[];for(const l of out){const m=l.trim().match(/^(\d+)\s+(\d+)\s+(\S+)\s+(.*)$/);if(m&&m[4].includes(prefix))r.push({pid:+m[1],rss:+m[2],t:pt(m[3])});}return r;}
function measure(prefix,label){
  const ps=procs(prefix);if(!ps.length)return {label,n:0,fpMB:0,rssMB:0};
  const args=['-f','bytes','-j','/dev/stdout'];ps.forEach(p=>args.push('-p',String(p.pid)));
  // Offstage change: footprint can hang when the OS stops answering task-port requests, so it gets a
  // timeout and a labelled fallback (see harness/lib/rusage_footprint.py).
  let fp=NaN,fpSource='footprint';try{if(global.footprintWedged)throw new Error('wedged');const o=execFileSync('footprint',args,{maxBuffer:1<<28,stdio:['ignore','pipe','ignore'],timeout:12000,killSignal:'SIGKILL'}).toString();
    const j=JSON.parse(o.slice(o.indexOf('{')));fp=j['total footprint']/1048576;}catch(e){global.footprintWedged=true;
    try{fp=+execFileSync('python3',['-I',process.env.OFFSTAGE_RUSAGE_TOOL,...ps.map(p=>String(p.pid))],{timeout:15000}).toString();fpSource='rusage'}catch(e2){}}
  return {label,n:ps.length,fpMB:fp,fpSource,rssMB:ps.reduce((a,b)=>a+b.rss,0)/1024,cpuSec:ps.reduce((a,b)=>a+b.t,0),pids:Object.fromEntries(ps.map(p=>[p.pid,p.t]))};
}
function topPower(prefix,secs){ // average energy-impact score over `secs`, summed over tree
  const pids=new Set(procs(prefix).map(p=>p.pid));
  const o=execFileSync('top',['-l','2','-s',String(secs),'-n','3000','-stats','pid,power,cpu'],{maxBuffer:1<<26}).toString();
  const last=o.slice(o.lastIndexOf('PID'));let pw=0,cpu=0;
  for(const l of last.split('\n').slice(1)){const m=l.trim().match(/^(\d+)\s+([\d.]+)\s+([\d.]+)/);if(m&&pids.has(+m[1])){pw+=+m[2];cpu+=+m[3];}}
  return {power:pw,pctCpu:cpu};}
function foreign(prefix){const o=execFileSync('ps',['-axo','command=']).toString().split('\n');
  return o.filter(c=>/\/browsers\/(webkit|chromium)/.test(c)&&!c.includes(prefix)).length;}
async function launch(M){return M.type.launch(M.opts);}
async function load(p,u,res){try{await p.goto(u,{waitUntil:'load',timeout:45000})}catch(e){res.errors.push(u+': '+e.message.split('\n')[0])}}
async function scenario(name,sc){
  const M=MODES[name];const prefix=ROOT+'/'+M.dir+'/';const res={engine:name,scenario:sc,errors:[],steps:[]};
  res.foreignBefore=foreign(prefix);res.load=execFileSync('sh',['-c',"sysctl -n vm.loadavg"]).toString().trim();
  const t0=Date.now();const b=await launch(M);res.launchMs=Date.now()-t0;await sleep(3000);
  const step=async l=>{await sleep(2000);const m=measure(prefix,l);res.steps.push(m);return m;};
  if(sc==='cold'){await step('cold');}
  else if(sc==='one'){const c=await b.newContext();const p=await c.newPage();await load(p,PAGES[0],res);await step('1page');}
  else if(sc==='five_idle'){const c=await b.newContext();for(const u of PAGES){const p=await c.newPage();await load(p,u,res);await sleep(1000);}
    await step('5tabs');const a=measure(prefix,'idle_start');res.steps.push(a);
    res.idlePower=topPower(prefix,Math.min(30,IDLE/1000/2));
    await sleep(Math.max(0,IDLE-Math.min(30,IDLE/1000/2)*1000));
    const z=measure(prefix,'idle_end');res.steps.push(z);
    let d=0;for(const pid in z.pids)if(a.pids[pid]!==undefined)d+=z.pids[pid]-a.pids[pid];res.idleCpuSec=d;res.idleSecs=IDLE/1000;}
  else if(sc==='three_ctx'){const ctxs=[];for(let i=0;i<3;i++){const c=await b.newContext();ctxs.push(c);
      for(let k=0;k<2;k++){const p=await c.newPage();await load(p,PAGES[(i+k*2)%5],res);await sleep(500);}}
    await step('3ctx_x2');
    for(const c of ctxs)await c.close();await step('after_ctx_close');
    // re-measure after longer settle to see delayed release
    await sleep(8000);res.steps.push(measure(prefix,'after_ctx_close+8s'));}
  const pre=measure(prefix,'pre_close');res.steps.push(pre);
  await b.close();await sleep(2500);const left=procs(prefix);res.leftover=left.length;res.leftoverPids=left.map(p=>p.pid);
  for(const p of left){try{process.kill(p.pid,'SIGKILL')}catch(e){}}
  for(const s of res.steps)delete s.pids;
  return res;}
(async()=>{const [name,sc,rep]=process.argv.slice(2);
 try{const r=await scenario(name,sc);r.rep=+rep;fs.appendFileSync('results.jsonl',JSON.stringify(r)+'\n');
  console.log(name,sc,rep,r.steps.map(s=>s.label+':'+s.fpMB?.toFixed(0)+'/'+s.rssMB.toFixed(0)).join(' '),'left',r.leftover,'foreign',r.foreignBefore);}
 catch(e){console.log(name,sc,rep,'FAIL',e.message.slice(0,300));}})();
