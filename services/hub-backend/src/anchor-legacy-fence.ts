import { WorkerEntrypoint } from "cloudflare:workers";
import { HttpError } from "./contracts";
import { authenticateProductMcp } from "./product-mcp";

const anchorAudience = "https://mcp.significanthobbies.com/anchor/mcp";
const hex64 = /^[a-f0-9]{64}$/u;
const encoder = new TextEncoder();
type Intent = { user_id:string; subject_fingerprint:string; state:"reserved"|"fenced"|"cancelled" };
type IntentRequest = { intentId:string; subjectFingerprint:string };
type ReserveRequest = IntentRequest & { authorization:string };

function input(value:unknown,reserve:false):IntentRequest;
function input(value:unknown,reserve:true):ReserveRequest;
function input(value:unknown,reserve:boolean):IntentRequest|ReserveRequest {
  if(!value||typeof value!=="object"||Array.isArray(value))throw new HttpError(400,"invalid_input","invalid legacy Anchor fence request");
  const fields=value as Record<string,unknown>;
  const expected=reserve?["intentId","subjectFingerprint","authorization"]:["intentId","subjectFingerprint"];
  if(Object.keys(fields).length!==expected.length||expected.some(key=>!Object.hasOwn(fields,key))||
    typeof fields.intentId!=="string"||!hex64.test(fields.intentId)||typeof fields.subjectFingerprint!=="string"||!hex64.test(fields.subjectFingerprint)||
    reserve&&(typeof fields.authorization!=="string"||!fields.authorization.startsWith("Bearer ")||fields.authorization.length>16_384))
    throw new HttpError(400,"invalid_input","invalid legacy Anchor fence request");
  return fields as unknown as IntentRequest|ReserveRequest;
}
async function subjectFingerprint(authorization:string) {
  // The identity authority must verify this exact bearer first. Decoding its
  // authenticated payload binds the opaque migration to the same Google subject.
  try {
    const parts=authorization.slice("Bearer ".length).split(".");
    if(parts.length!==3||!parts[1])throw new Error();
    const value=parts[1].replaceAll("-","+").replaceAll("_","/");
    const bytes=Uint8Array.from(atob(value.padEnd(Math.ceil(value.length/4)*4,"=")),character=>character.charCodeAt(0));
    const claims=JSON.parse(new TextDecoder().decode(bytes)) as {sub?:unknown};
    if(typeof claims.sub!=="string"||!claims.sub.startsWith("google-oauth2|"))throw new Error();
    const digest=await crypto.subtle.digest("SHA-256",encoder.encode(claims.sub));
    return Array.from(new Uint8Array(digest),byte=>byte.toString(16).padStart(2,"0")).join("");
  } catch {throw new HttpError(403,"account_mismatch","the legacy Anchor account could not be verified");}
}
function conflict() {return new HttpError(409,"conflict","the legacy Anchor authority or migration intent changed");}

export class LegacyAnchorFence {
  constructor(private readonly env:Env){}
  private intent(raw:IntentRequest){
    return this.env.DB.prepare("SELECT user_id,subject_fingerprint,state FROM anchor_legacy_hosted_intents WHERE intent_id=?")
      .bind(raw.intentId).first<Intent>();
  }
  private async verifiedIntent(raw:IntentRequest) {
    const row=await this.intent(raw);
    if(!row||row.subject_fingerprint!==raw.subjectFingerprint)throw new HttpError(403,"account_mismatch","the legacy Anchor intent could not be verified");
    return row;
  }

  async reserve(raw:unknown) {
    const args=input(raw,true);
    const request=new Request("https://personal-platform.internal/anchor/mcp",{headers:{Authorization:args.authorization}});
    const user=await authenticateProductMcp(request,this.env,"anchor",anchorAudience);
    if(await subjectFingerprint(args.authorization)!==args.subjectFingerprint)
      throw new HttpError(403,"account_mismatch","the legacy Anchor account could not be verified");
    await this.env.DB.prepare(`INSERT INTO anchor_legacy_hosted_intents(intent_id,user_id,subject_fingerprint,state,created_at)
      SELECT ?,?,?,'reserved',? WHERE NOT EXISTS(SELECT 1 FROM anchor_legacy_hosted_discarded WHERE intent_id=? AND subject_fingerprint=?)
      ON CONFLICT(intent_id) DO NOTHING`)
      .bind(args.intentId,user.id,args.subjectFingerprint,Date.now(),args.intentId,args.subjectFingerprint).run();
    const row=await this.verifiedIntent(args);
    if(row.user_id!==user.id||row.state==="cancelled")throw conflict();
    return {intentId:args.intentId};
  }

  async commit(raw:unknown) {
    const args=input(raw,false),row=await this.verifiedIntent(args);
    if(row.state==="cancelled")throw conflict();
    const db=this.env.DB,now=Date.now();
    await db.batch([
      db.prepare(`INSERT INTO anchor_legacy_hosted_fences(user_id,intent_id,subject_fingerprint,fenced_at)
        SELECT i.user_id,i.intent_id,i.subject_fingerprint,? FROM anchor_legacy_hosted_intents i
        WHERE i.intent_id=? AND i.subject_fingerprint=? AND i.state IN ('reserved','fenced')
          AND NOT EXISTS(SELECT 1 FROM anchor_legacy_write_leases l WHERE l.user_id=i.user_id AND l.expires_at>?)
        ON CONFLICT(user_id) DO NOTHING`).bind(now,args.intentId,args.subjectFingerprint,now),
      db.prepare(`UPDATE anchor_legacy_hosted_intents SET state='fenced' WHERE intent_id=? AND subject_fingerprint=?
        AND state IN ('reserved','fenced') AND EXISTS(SELECT 1 FROM anchor_legacy_hosted_fences f
          WHERE f.user_id=anchor_legacy_hosted_intents.user_id AND f.intent_id=anchor_legacy_hosted_intents.intent_id
            AND f.subject_fingerprint=anchor_legacy_hosted_intents.subject_fingerprint)`).bind(args.intentId,args.subjectFingerprint),
    ]);
    const accepted=await db.prepare(`SELECT 1 FROM anchor_legacy_hosted_fences f JOIN anchor_legacy_hosted_intents i
      ON f.intent_id=i.intent_id AND f.user_id=i.user_id AND f.subject_fingerprint=i.subject_fingerprint
      WHERE i.intent_id=? AND i.subject_fingerprint=? AND i.state='fenced'`).bind(args.intentId,args.subjectFingerprint).first();
    if(!accepted) {
      if(await db.prepare("SELECT 1 FROM anchor_legacy_write_leases WHERE user_id=? AND expires_at>?").bind(row.user_id,Date.now()).first())
        throw new HttpError(409,"busy","an old Anchor write is still in flight");
      throw conflict();
    }
    return {fenced:true as const};
  }

  /** A discarded enrollment ticket never selected authority. Record even a
   * not-yet-arrived reservation so delayed requests cannot recreate it. A
   * committed fence can only be released by the separate verified abort. */
  async discard(raw:unknown) {
    const args=input(raw,false),db=this.env.DB;
    await db.batch([
      db.prepare(`INSERT INTO anchor_legacy_hosted_discarded(intent_id,subject_fingerprint)
        SELECT ?,? WHERE NOT EXISTS(SELECT 1 FROM anchor_legacy_hosted_intents WHERE intent_id=? AND
          (subject_fingerprint!=? OR state='fenced')) ON CONFLICT(intent_id,subject_fingerprint) DO NOTHING`)
        .bind(args.intentId,args.subjectFingerprint,args.intentId,args.subjectFingerprint),
      db.prepare(`UPDATE anchor_legacy_hosted_intents SET state='cancelled' WHERE intent_id=? AND subject_fingerprint=? AND state='reserved'
        AND EXISTS(SELECT 1 FROM anchor_legacy_hosted_discarded d WHERE d.intent_id=anchor_legacy_hosted_intents.intent_id
          AND d.subject_fingerprint=anchor_legacy_hosted_intents.subject_fingerprint)`).bind(args.intentId,args.subjectFingerprint),
    ]);
    const receipt=await db.prepare(`SELECT 1 FROM anchor_legacy_hosted_discarded WHERE intent_id=? AND subject_fingerprint=?`)
      .bind(args.intentId,args.subjectFingerprint).first();
    if(!receipt)throw conflict();
    return {discarded:true as const};
  }

  /** Called only by the trusted companion after its product service confirms
   * the exact staging migration was cancelled. Cancelled intent IDs can
   * never select a new authority or release another migration's fence. */
  async abort(raw:unknown) {
    const args=input(raw,false);
    const row=await this.verifiedIntent(args);
    await this.env.DB.batch([
      this.env.DB.prepare("DELETE FROM anchor_legacy_hosted_fences WHERE user_id=? AND intent_id=? AND subject_fingerprint=?")
        .bind(row.user_id,args.intentId,args.subjectFingerprint),
      this.env.DB.prepare("UPDATE anchor_legacy_hosted_intents SET state='cancelled' WHERE intent_id=? AND user_id=? AND subject_fingerprint=?")
        .bind(args.intentId,row.user_id,args.subjectFingerprint),
    ]);
    const status=await this.verifiedIntent(args);
    if(status.state!=="cancelled")throw conflict();
    return {released:true as const};
  }
}

const safeCodes=new Set(["invalid_input","account_mismatch","conflict","busy","insufficient_scope","unauthorized","unavailable"]);
async function result<T>(operation:()=>Promise<T>) {
  try{return {ok:true as const,data:await operation()};}
  catch(error){
    const code=error instanceof HttpError&&safeCodes.has(error.code)?error.code:"unavailable";
    return {ok:false as const,error:{code,message:"The legacy Anchor authority could not be changed."}};
  }
}

/** Named private service binding only; no public HTTP route or user ID output. */
export class AnchorLegacyFenceEntrypoint extends WorkerEntrypoint<Env> {
  reserve(raw:unknown){return result(()=>new LegacyAnchorFence(this.env).reserve(raw));}
  commit(raw:unknown){return result(()=>new LegacyAnchorFence(this.env).commit(raw));}
  abort(raw:unknown){return result(()=>new LegacyAnchorFence(this.env).abort(raw));}
  discard(raw:unknown){return result(()=>new LegacyAnchorFence(this.env).discard(raw));}
}
