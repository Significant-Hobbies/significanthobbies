import { env } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import worker from "../src/index";
import { LegacyAnchorFence } from "../src/anchor-legacy-fence";
import { withLegacyAnchorWrite } from "../src/anchor-legacy-guard";
import { getToday, getActivity } from "../src/domains";
import { getLifeEvents } from "../src/reads";
const now="2026-12-23T10:00:00Z";
const issuer="google-oauth2|synthetic-legacy-owner";
const bearer="Bearer synthetic."+btoa(JSON.stringify({sub:issuer})).replaceAll("=","").replaceAll("+","-").replaceAll("/","_")+".fixture";
const subjectFingerprint=async(subject=issuer)=>Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256",new TextEncoder().encode(subject))),v=>v.toString(16).padStart(2,"0")).join("");
const goal=(id:string)=>({recordType:"goal",id,title:"Synthetic goal",notes:"",createdAt:now,symbolName:"flag",tintIndex:1,keywords:[]});
function fixture(userId:string):Env {
  return {...env,AUTH_SERVICE:{fetch:async(input:RequestInfo|URL,init?:RequestInit)=>{
    const url=new URL(String(input)),headers=new Headers(init?.headers),scope=headers.get("X-Personal-MCP-Scope");
    const token=headers.get("Authorization");
    if(token!==bearer&&token!=="Bearer native-fixture")return new Response(null,{status:401});
    if(url.searchParams.has("mcpProduct")){
      expect(url.searchParams.get("mcpProduct")).toBe("anchor");
      expect(token).toBe(bearer);
      expect(["anchor.read","anchor.write"]).toContain(scope);
      return Response.json({userId,mcpProduct:"anchor",scope,audience:"https://mcp.significanthobbies.com/anchor/mcp",authorizationVersion:1});
    }
    return Response.json({userId});
  },connect(){throw Error("fixture does not open sockets");}}};
}
function rpc(e:Env,name:string,args:object={}) {
  return worker.fetch(new Request("https://personal-platform.test/anchor/mcp",{method:"POST",
    headers:{Authorization:bearer,"Content-Type":"application/json"},body:JSON.stringify({jsonrpc:"2.0",id:1,method:"tools/call",params:{name,arguments:args}})}),e);
}
function local(e:Env,path:string,body?:object) {
  return worker.fetch(new Request("https://personal-platform.test"+path,{method:body?"POST":"GET",
    headers:{Authorization:"Bearer native-fixture",...(body?{"Content-Type":"application/json"}:{})},...(body?{body:JSON.stringify(body)}:{})}),e);
}

describe("legacy Anchor authority fence",()=>{
  it("resolves the original read bearer to an exact legacy tenant and rejects mismatched subjects and intent reuse",async()=>{
    const a=fixture("opaque-a"),b=fixture("opaque-b"),fence=new LegacyAnchorFence(a),intentId="1".repeat(64);
    const fingerprint=await subjectFingerprint();
    await expect(fence.reserve({authorization:bearer,intentId,subjectFingerprint:"f".repeat(64)})).rejects.toMatchObject({code:"account_mismatch"});
    await expect(fence.reserve({authorization:"Bearer invalid",intentId,subjectFingerprint:fingerprint})).rejects.toMatchObject({status:401});
    expect(await fence.reserve({authorization:bearer,intentId,subjectFingerprint:fingerprint})).toEqual({intentId});
    expect(await fence.reserve({authorization:bearer,intentId,subjectFingerprint:fingerprint})).toEqual({intentId});
    await expect(new LegacyAnchorFence(b).reserve({authorization:bearer,intentId,subjectFingerprint:fingerprint})).rejects.toMatchObject({code:"conflict"});
    expect(await env.DB.prepare("SELECT COUNT(*) AS count FROM anchor_legacy_hosted_fences").first("count")).toBe(0);
    await expect(fence.commit({intentId,subjectFingerprint:"f".repeat(64)})).rejects.toMatchObject({code:"account_mismatch"});
    await expect(fence.discard({intentId,subjectFingerprint:"f".repeat(64)})).rejects.toMatchObject({code:"conflict"});
    expect(await fence.discard({intentId,subjectFingerprint:fingerprint})).toEqual({discarded:true});
    await expect(fence.commit({intentId,subjectFingerprint:fingerprint})).rejects.toMatchObject({code:"conflict"});
    const late={intentId:"a".repeat(64),subjectFingerprint:fingerprint};
    expect(await fence.discard(late)).toEqual({discarded:true});
    await expect(fence.reserve({...late,authorization:bearer})).rejects.toMatchObject({code:"account_mismatch"});
  });

  it("drains old mutation leases and permanently fences exact legacy Anchor writes and reads without changing other domains or tenants",async()=>{
    const e=fixture("legacy-owner"),other=fixture("other-owner"),fence=new LegacyAnchorFence(e);
    const id=crypto.randomUUID(),otherId=crypto.randomUUID(),wire="goal-"+id;
    const created=await rpc(e,"anchor_create_record",{recordType:"goal",record:goal(id),requestId:"legacy-create"});
    expect(created.status).toBe(200);
    const repeated=await rpc(e,"anchor_create_record",{recordType:"goal",record:goal(id),requestId:"legacy-create"});
    const actionBody=await repeated.json() as {result:{structuredContent:{actionId:string}}};
    expect(typeof actionBody.result.structuredContent.actionId).toBe("string");
    expect((await rpc(other,"anchor_create_record",{recordType:"goal",record:goal(otherId),requestId:"other-create"})).status).toBe(200);
    const journal={domain:"journal",deviceId:"fixture",mutations:[{id:"journal-1",idempotencyKey:"journal-create",operation:"upsert",baseVersion:0,
      occurredAt:now,record:{body:"Other domain retained",occurredOn:now}}]};
    expect((await local(e,"/v1/sync/push",journal)).status).toBe(200);
    const legacyActionKey="legacy-anchor-session-action";
    const legacyAction={idempotencyKey:legacyActionKey,deviceId:"fixture",originalInstruction:"Synthetic session",
      input:{title:"Synthetic focus",startedAt:"2026-08-21T09:00:00Z",endedAt:"2026-08-21T09:30:00Z",durationSeconds:1800,interruptionCount:0}};
    expect((await local(e,"/v1/domains/anchor/actions/record_session",legacyAction)).status).toBe(200);
    const args={intentId:"2".repeat(64),subjectFingerprint:await subjectFingerprint()};
    expect(await fence.reserve({...args,authorization:bearer})).toEqual({intentId:args.intentId});
    expect((await rpc(e,"anchor_get_record",{recordType:"goal",id})).status).toBe(200);
    let started!:()=>void,release!:()=>void;
    const start=new Promise<void>(resolve=>{started=resolve;});
    const gate=new Promise<void>(resolve=>{release=resolve;});
    const pending=withLegacyAnchorWrite(e,"legacy-owner","anchor",async()=>{started();await gate;return true;});
    await start;
    try {await expect(fence.commit(args)).rejects.toMatchObject({code:"busy"});}
    finally{release();await pending;}
    expect(await fence.commit(args)).toEqual({fenced:true});
    expect(await fence.commit(args)).toEqual({fenced:true});
    await expect(fence.discard(args)).rejects.toMatchObject({code:"conflict"});
    for(const path of ["/v1/sync/pull?domain=anchor&cursor=0","/v1/domains/anchor/records","/v1/domains/anchor/summary","/v1/domains/anchor/actions"]) {
      const result=await local(e,path);expect(result.status).toBe(409);expect(await result.json()).toMatchObject({error:{code:"hosted_authority_selected"}});
    }
    expect((await rpc(e,"anchor_get_record",{recordType:"goal",id})).status).toBe(409);
    expect((await rpc(e,"anchor_create_record",{recordType:"goal",record:goal(crypto.randomUUID()),requestId:"post-fence"})).status).toBe(409);
    expect((await local(e,"/v1/sync/push",{domain:"anchor",deviceId:"fixture",mutations:[{id:wire,idempotencyKey:"after-fence",operation:"delete",baseVersion:1,occurredAt:now}]})).status).toBe(409);
    expect((await local(e,"/v1/actions/"+actionBody.result.structuredContent.actionId+"/undo",{})).status).toBe(409);
    await expect(env.DB.prepare("UPDATE anchor_records SET version=version+1 WHERE user_id=? AND id=?").bind("legacy-owner",wire).run()).rejects.toThrow();
    await expect(env.DB.prepare("INSERT INTO sync_changes(change_id,user_id,domain,record_id,operation,version,occurred_at,recorded_at,origin_device_id,payload_json,idempotency_key) VALUES(?,?,?,?,?,?,?,?,?,?,?)")
      .bind(crypto.randomUUID(),"legacy-owner","anchor",wire,"delete",2,now,now,"fixture","{}","stale-version").run()).rejects.toThrow();
    expect(await env.DB.prepare("SELECT version FROM anchor_records WHERE user_id=? AND id=?").bind("legacy-owner",wire).first("version")).toBe(1);
    await expect(env.DB.prepare("DELETE FROM anchor_records WHERE user_id=? AND id=?").bind("legacy-owner",wire).run()).rejects.toThrow();
    const journalAfter={...journal,mutations:[{...journal.mutations[0]!,id:"journal-2",idempotencyKey:"journal-after-fence"}]};
    expect((await local(e,"/v1/sync/push",journalAfter)).status).toBe(200);
    expect((await local(e,"/v1/sync/pull?domain=journal&cursor=0")).status).toBe(200);
    const crossSync=await local(e,"/v1/sync/push",{...journal,mutations:[{...journal.mutations[0]!,id:"journal-reused",idempotencyKey:legacyActionKey}]});
    expect(crossSync.status).toBe(409);
    expect(await crossSync.json()).toMatchObject({error:{code:"idempotency_key_reused"}});
    const crossAction=await local(e,"/v1/domains/journal/actions/add_entry",{...legacyAction,input:{body:"Other domain",occurredOn:now}});
    expect(crossAction.status).toBe(409);
    expect(await crossAction.json()).toMatchObject({error:{code:"idempotency_key_reused"}});
    expect((await rpc(other,"anchor_get_record",{recordType:"goal",id:otherId})).status).toBe(200);
    expect((await getToday(e,"legacy-owner")).summaries.some(value=>value.domain==="anchor")).toBe(false);
    expect((await getToday(e,"other-owner")).summaries.some(value=>value.domain==="anchor")).toBe(true);
    expect(await getActivity(e,"legacy-owner")).toEqual([]);
    const events=await getLifeEvents(e,"legacy-owner",new URL("https://local.test/v1/life/events")) as {items:{domain:string}[]};
    expect(events.items.map(item=>item.domain)).toEqual(["journal","journal"]);
    expect((await local(e,"/v1/life/events?domain=anchor")).status).toBe(409);
    // The legacy copy remains available only if staging is explicitly cancelled.
    expect(await fence.abort(args)).toEqual({released:true});
    expect(await fence.abort(args)).toEqual({released:true});
    await expect(fence.commit(args)).rejects.toMatchObject({code:"conflict"});
    expect((await rpc(e,"anchor_get_record",{recordType:"goal",id})).status).toBe(200);
    const next={...args,intentId:"3".repeat(64)};
    await fence.reserve({...next,authorization:bearer});
    await fence.commit(next);
    await fence.abort(args);
    expect((await rpc(e,"anchor_get_record",{recordType:"goal",id})).status).toBe(409);
    expect(await env.DB.prepare("SELECT version FROM anchor_records WHERE user_id=? AND id=?").bind("legacy-owner",wire).first("version")).toBe(1);
    // Existing whole-account D1 cascade remains available; the authority
    // tombstone is independent so recreating the old tenant cannot revive it.
    await env.DB.prepare("DELETE FROM users WHERE id=?").bind("legacy-owner").run();
    expect(await env.DB.prepare("SELECT COUNT(*) AS count FROM anchor_records WHERE user_id=?").bind("legacy-owner").first("count")).toBe(0);
    expect(await env.DB.prepare("SELECT COUNT(*) AS count FROM anchor_legacy_hosted_fences WHERE user_id=?").bind("legacy-owner").first("count")).toBe(1);
  });
});
