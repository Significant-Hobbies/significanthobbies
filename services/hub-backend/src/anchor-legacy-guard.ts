import { HttpError, type Domain } from "./contracts";
const leaseLifetime=120_000;
function fencedError(){return new HttpError(409,"hosted_authority_selected","Anchor now uses its explicitly selected hosted journal. Open the current native app.");}

function unavailable(){return new HttpError(503,"legacy_fence_unavailable","the Anchor authority could not be verified");}
export async function isLegacyAnchorFenced(env:Env,userId:string) {
  try{return Boolean(await env.DB.prepare("SELECT 1 FROM anchor_legacy_hosted_fences WHERE user_id=?").bind(userId).first());}
  catch{throw unavailable();}
}
export async function requireLegacyAnchorAvailable(env:Env,userId:string,domain:Domain|string) {
  if(domain==="anchor"&&await isLegacyAnchorFenced(env,userId))throw fencedError();
}

/** Existing legacy mutations remain atomic. A bounded live lease drains
 * in-flight old requests before the fence is selected; SQL triggers also
 * reject any late write from an expired lease or a stale Worker version. */
export async function withLegacyAnchorWrite<T>(env:Env,userId:string,domain:Domain,operation:()=>Promise<T>):Promise<T> {
  if(domain!=="anchor")return operation();
  const leaseId=crypto.randomUUID(),now=Date.now();
  let admitted:D1Result;
  try {
    await env.DB.prepare("DELETE FROM anchor_legacy_write_leases WHERE user_id=? AND expires_at<=?").bind(userId,now).run();
    admitted=await env.DB.prepare(`INSERT INTO anchor_legacy_write_leases(user_id,lease_id,expires_at)
      SELECT ?,?,? WHERE NOT EXISTS(SELECT 1 FROM anchor_legacy_hosted_fences WHERE user_id=?)`)
      .bind(userId,leaseId,now+leaseLifetime,userId).run();
  }catch{throw unavailable();}
  if(admitted.meta.changes!==1)throw fencedError();
  try {
    const result=await operation();
    await requireLegacyAnchorAvailable(env,userId,domain);
    return result;
  } catch(error) {
    await requireLegacyAnchorAvailable(env,userId,domain);
    throw error;
  } finally {
    try{await env.DB.prepare("DELETE FROM anchor_legacy_write_leases WHERE user_id=? AND lease_id=?").bind(userId,leaseId).run();}
    catch{throw unavailable();}
  }
}

