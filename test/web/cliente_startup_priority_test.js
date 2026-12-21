const {test}=require('node:test');
const assert=require('node:assert/strict');
const vm=require('node:vm');
const fs=require('node:fs');
const html=fs.readFileSync('web/index.html','utf8');
const unified=html.match(/<!-- TUKTUK_UNIFIED_ENTRY_BEGIN -->\s*<script>([\s\S]*?)<\/script>/)[1];
const startup=html.match(/<!-- TUKTUK_STARTUP_SCRIPT_BEGIN -->\s*<script>([\s\S]*?)<\/script>/)[1];
const sw=html.match(/<script>\s*(\/\/ The Cliente service worker[\s\S]*?)<\/script>/)[1];
function run(search='', connection, idle=true) {
 const events={},timers=new Map(),scheduled=[], redirects=[],preload=[],register=[];
 const elem=()=>({hidden:true,addEventListener(){},classList:{add(){}},remove(){}});
 const el=Object.fromEntries(['tuktuk-startup','tuktuk-startup-message','tuktuk-startup-retry','tuktuk-startup-lite'].map(id=>[id,elem()]));
 const navigator={connection,serviceWorker:{register:(...args)=>{register.push(args);return Promise.resolve();}}};
 const document={baseURI:'https://example.com/cliente/tuk/',createElement:()=>({setAttribute(){}}),head:{appendChild(x){preload.push(x.href);}},getElementById:id=>el[id]};
 const window={location:{search,replace:x=>redirects.push(x),reload(){}},addEventListener:(e,fn)=>(events[e]??=[]).push(fn),setTimeout:(fn,t)=>{timers.set(t,fn);return t;},clearTimeout:t=>timers.delete(t),requestAnimationFrame:fn=>fn(),...(idle?{requestIdleCallback:fn=>scheduled.push(fn)}:{})};
 for(const code of [unified,sw,startup])vm.runInNewContext(code,{window,document,navigator,URL,URLSearchParams});
 return {window,events,timers,scheduled,redirects,preload,register,lite:el['tuktuk-startup-lite'],fire:e=>(events[e]??[]).forEach(f=>f())};
}
test('slow network still chooses Lite before preloading Flutter',()=>{
 const x=run('?utm_source=whatsapp_private&phone=12345678',{downlink:1.2});
 assert.deepEqual(x.preload,[]); assert.match(x.redirects[0],/lite\/\?utm_source=whatsapp_private$/);
});
test('fast or unreported network starts Flutter but reveals sanitized fallback after 5s',()=>{
 for(const connection of [{downlink:8},undefined]){
  const x=run('?utm_source=qr&utm_campaign=cartel&phone=12345678',connection);
  assert.deepEqual(x.preload,['main.dart.js']);assert.equal(x.lite.hidden,true);
  x.timers.get(5000)();assert.equal(x.lite.hidden,false);assert.match(x.lite.href,/lite\/\?utm_source=qr&utm_campaign=cartel$/);
 }
});
test('referrals, manually forced complete and Lite returns cannot offer a looping fallback',()=>{
 for(const search of ['?conductor=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','?aliado=grupo-centro','?mode=full','?lite=unavailable']){
  const x=run(search,{saveData:true});x.timers.get(5000)();
  assert.deepEqual(x.preload,['main.dart.js']);assert.deepEqual(x.redirects,[]);assert.equal(x.lite.hidden,true);
 }
});
test('worker is not registered at load; registration follows first frame and idle',()=>{
 const x=run();x.fire('load');assert.deepEqual(x.register,[]);
 x.fire('flutter-first-frame');assert.equal(x.timers.has(5000),false);assert.deepEqual(x.register,[]);
 x.scheduled[0]();assert.equal(x.register[0][0],'firebase-messaging-sw.js');assert.equal(x.register[0][1].scope,'./');
 const fallback=run('',undefined,false);fallback.fire('flutter-first-frame');assert.deepEqual(fallback.register,[]);
 fallback.timers.get(1000)();assert.equal(fallback.register.length,1);
});
