// Isolated protocol fixture, never a production NStack service. No user keys or data.
// Run: bun family-server.ts <cert.pem> <key.pem> [port=18443] [nostr-tools-package-path]
import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
const require = createRequire(import.meta.url);
const packageRoot = process.argv[5] || process.env.NOSTR_TOOLS_PATH || 'nostr-tools';
const { finalizeEvent, verifyEvent, generateSecretKey, getPublicKey, getEventHash, nip19 } = require(packageRoot);
const { v2: nip44 } = require(join(dirname(require.resolve(packageRoot)), 'nip44.js'));
const port = Number(process.argv[4] || 18443), origin = `https://localhost:${port}`, relayURL = `wss://localhost:${port}`;
const events: any[] = [], objects = new Map<string, any>(), rows = new Map<string, any>();
let members = new Set<string>(); const signerSecret = generateSecretKey(), signerPub = getPublicKey(signerSecret);
const userSecret = generateSecretKey(), userPub = getPublicKey(userSecret);
let signerFault = false;
const signerClients = new Set<string>(); const workspace = '11111111-1111-4111-8111-111111111111';
function matches(e: any, f: any) { return (!f.kinds || f.kinds.includes(e.kind)) && (!f.authors || f.authors.includes(e.pubkey)) && (!f.ids || f.ids.includes(e.id)) && (!f.since || e.created_at >= f.since) && Object.keys(f).filter(k=>k.startsWith('#')).every(k=>e.tags.some((t:any)=>t[0]===k.slice(1)&&f[k].includes(t[1]))); }
function response(body: any, status=200) { return Response.json(body,{status}); }
function auth(req: Request, body: string) { try { const a = req.headers.get('authorization'); if (!a?.startsWith('Nostr ')) return null; const e = JSON.parse(Buffer.from(a.slice(6),'base64').toString()); if (!verifyEvent(e)||e.kind!==27235||Math.abs(e.created_at-Date.now()/1000)>120) return null; if (!e.tags.some((t:any)=>t[0]==='u'&&t[1]===req.url)||!e.tags.some((t:any)=>t[0]==='method'&&t[1]===req.method)) return null; if(body&&!e.tags.some((t:any)=>t[0]==='payload'&&t[1]===new Bun.CryptoHasher('sha256').update(body).digest('hex'))) return null; return e.pubkey; } catch { return null; } }
async function signer(event:any, ws:any) { if(event.kind!==24133||!event.tags.some((t:any)=>t[0]==='p'&&t[1]===signerPub))return;
  try { const ck=nip44.utils.getConversationKey(signerSecret,event.pubkey);const request=JSON.parse(nip44.decrypt(event.content,ck)); let result:string; const p=request.params;
    if(request.method==='connect'){signerClients.add(event.pubkey);result='ack';}
    else if(!signerClients.has(event.pubkey))throw Error('not connected');
    else if(request.method==='get_public_key')result=userPub;
    else if(request.method==='ping')result='pong';
    else if(request.method==='switch_relays')result=JSON.stringify([relayURL]);
    else if(request.method==='sign_event'){const template=JSON.parse(p[0]);if(signerFault){template.content+=' tampered';signerFault=false;}result=JSON.stringify(finalizeEvent(template,userSecret));}
    else if(request.method==='nip44_encrypt')result=nip44.encrypt(p[1],nip44.utils.getConversationKey(userSecret,p[0]));
    else if(request.method==='nip44_decrypt')result=nip44.decrypt(p[1],nip44.utils.getConversationKey(userSecret,p[0]));
    else throw Error('unsupported method');
    const reply=finalizeEvent({kind:24133,created_at:Math.floor(Date.now()/1000),tags:[['p',event.pubkey]],content:nip44.encrypt(JSON.stringify({id:request.id,result}),ck)},signerSecret); events.push(reply);
  }catch{}
}
const server=Bun.serve({port,hostname:'127.0.0.1',tls:{cert:Bun.file(process.argv[2]),key:Bun.file(process.argv[3])},
 async fetch(req,server){const u=new URL(req.url);if(req.headers.get('upgrade')==='websocket'){if(server.upgrade(req))return;return new Response(null,{status:400});}
 if(u.pathname==='/fixture/health')return response({fixture:true,workspace,bunker:`bunker://${signerPub}?relay=${encodeURIComponent(relayURL)}`});
 const body=await req.text();
 if(u.pathname==='/fixture/setup'&&req.method==='POST'){const b=JSON.parse(body);members=new Set(b.members);return response({ok:true});}
 const blob=u.pathname.match(/^\/([a-f0-9]{64})(?:\.bin)?$/);if(blob){const obj=[...objects.values()].find(o=>o.hash===blob[1]&&o.public);return obj?new Response(obj.bytes):new Response(null,{status:404});}
 if(u.pathname==='/fixture/unwrap'&&req.method==='POST'){try{const w=JSON.parse(body).wrap;if(w.kind!==1059||!verifyEvent(w)||w.tags.filter((t:any)=>t[0]==='p').map((t:any)=>t[1]).join(',')!==userPub)throw Error('wrap');const seal=JSON.parse(nip44.decrypt(w.content,nip44.utils.getConversationKey(userSecret,w.pubkey)));if(seal.kind!==13||!verifyEvent(seal))throw Error('seal');const rumor=JSON.parse(nip44.decrypt(seal.content,nip44.utils.getConversationKey(userSecret,seal.pubkey)));if(rumor.sig||rumor.pubkey!==seal.pubkey||getEventHash(rumor)!==rumor.id)throw Error('rumor');return response({rumor});}catch{return response({error:'invalid wrap'},400);}}
 if(u.pathname==='/fixture/signer-fault'&&req.method==='POST'){signerFault=true;return response({ok:true});}
 const pub=auth(req,body);if(!pub||!members.has(pub))return response({error:'denied'},403);
 const b=body?JSON.parse(body):{};const path=u.pathname;
 if(path.endsWith('/storage/prepare')){const id=crypto.randomUUID();objects.set(id,{owner:pub,public:false});return response({object_id:id,upload_url:origin+'/api/v4/storage/'+id,is_public:false});}
 const sm=path.match(/\/api\/v4\/storage\/([^/]+)(\/complete)?$/);if(sm){const o=objects.get(sm[1]);if(!o||o.owner!==pub)return response({error:'denied'},403);if(req.method==='PUT'){o.bytes=Buffer.from(b.base64_data,'base64');return response({ok:true});}if(sm[2]){o.hash=new Bun.CryptoHasher('sha256').update(o.bytes).digest('hex');o.size=o.bytes.length;return response({ok:true});}return response({sha256_hex:o.hash,size_bytes:o.size,completed_at:new Date().toISOString()});}
 const bm=path.match(/\/storage\/([^/]+)\/blossom$/);if(bm){const o=objects.get(bm[1]);if(!o||o.owner!==pub)return response({error:'denied'},403);if(req.method==='DELETE'){o.public=false;return response({ok:true});}if(b.expected_sha256!==o.hash)return response({error:'hash'},409);o.public=true;return response({storage_object_id:bm[1],sha256_hex:o.hash,public:true,blossom_url:origin+'/'+o.hash+'.bin'});}
 const rm=path.match(/\/db\/([^/]+)\/rows(?:\/([^/]+))?$/);if(rm){const collection=rm[1],id=rm[2]||b.row_id;if(req.method==='GET')return response({rows:[...rows.values()].filter(r=>r.collection===collection&&r.owner===pub).map(r=>r.row)});if(!id?.startsWith(pub+'.'))return response({error:'private owner'},403);const key=collection+':'+id;if(req.method==='PATCH'&&!rows.has(key))return response({error:'missing'},404);rows.set(key,{collection,owner:pub,row:{row_id:id,visibility:'private',owner_npub:nip19.npubEncode(pub),data:b.data}});return response({ok:true});}
 return response({error:'unimplemented fixture route'},404);
 },websocket:{message(ws,message){try{const a=JSON.parse(String(message));if(a[0]==='EVENT'){const e=a[1];if(!verifyEvent(e)){ws.send(JSON.stringify(['OK',e.id,false,'invalid']));return;}if(!events.some(x=>x.id===e.id))events.push(e);ws.send(JSON.stringify(['OK',e.id,true,'']));void signer(e,ws);}else if(a[0]==='REQ'){for(const e of events.filter(e=>matches(e,a[2])).slice(-(a[2].limit||500)))ws.send(JSON.stringify(['EVENT',a[1],e]));ws.send(JSON.stringify(['EOSE',a[1]]));}}catch{}}}});
console.log(JSON.stringify({fixture:true,origin,relay:relayURL,workspace}));
