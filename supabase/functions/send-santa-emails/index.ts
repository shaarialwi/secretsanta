import { createClient } from "npm:@supabase/supabase-js@2";
const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type","Access-Control-Allow-Methods":"POST, OPTIONS"};
function response(data:unknown,status=200){return new Response(JSON.stringify(data),{status,headers:{...cors,"Content-Type":"application/json"}})}
Deno.serve(async(req)=>{
 if(req.method==="OPTIONS")return new Response("ok",{headers:cors});
 if(req.method!=="POST")return response({error:"Method not allowed"},405);
 try{
 const token=req.headers.get("Authorization");if(!token?.startsWith("Bearer "))return response({error:"Sign in first"},401);
 const url=Deno.env.get("SUPABASE_URL")!,anon=Deno.env.get("SUPABASE_ANON_KEY")!,service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
 const db=createClient(url,anon,{global:{headers:{Authorization:token}},auth:{persistSession:false}});
 const {data:user,error:authError}=await db.auth.getUser(token.slice(7));if(authError||!user.user)return response({error:"Invalid session"},401);
 const {code,mode,email,giver_uid,request_id}=await req.json();if(typeof code!=="string"||!/^[A-F0-9]{10}$/i.test(code))return response({error:"Invalid room code"},400);
 if(mode!==undefined&&mode!=="wishlist_update"&&mode!=="recover"&&mode!=="resend_assignment")return response({error:"Invalid mode"},400);
 const updateOnly=mode==="wishlist_update";
 const admin=createClient(url,service,{auth:{persistSession:false,autoRefreshToken:false}});
 if(mode==="recover"){
 if(typeof email!=="string"||email.length>254||!email.includes("@"))return response({error:"Enter your registered email"},400);
 const api=Deno.env.get("RESEND_API_KEY"),from=Deno.env.get("SANTA_FROM_EMAIL");
 if(!api||!from)return response({error:"Email service not configured"},503);
 const {data:recovery,error:recError}=await admin.rpc("santa_recovery_request",{room_code:code,email_address:email,caller:user.user.id});
 if(recError)return response({error:"Recovery service unavailable"},503);
 if(recovery){
 const link="https://secretsanta.shaarialwi.com/?room="+encodeURIComponent(code.toUpperCase())+"#recover="+encodeURIComponent(recovery.token);
 const result=await fetch("https://api.resend.com/emails",{method:"POST",headers:{Authorization:"Bearer "+api,"Content-Type":"application/json"},body:JSON.stringify({from,to:[recovery.email],subject:"Secret Santa — Recover your wishlist",text:"Open this private link to recover your registration and edit your wishlist. It expires in 15 minutes and can only be used once.\n\n"+link+"\n\nIf you did not request this, ignore this email."})});
 if(!result.ok)console.error("Recovery provider rejected request",result.status);
 }
 return response({ok:true});
 }
 const resend=mode==="resend_assignment";
 const uuid=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
 if(resend&&(typeof giver_uid!=="string"||!uuid.test(giver_uid)||typeof request_id!=="string"||!uuid.test(request_id)))return response({error:"Invalid resend request"},400);
 const jobResult=resend?await admin.rpc("santa_resend_job",{room_code:code,caller:user.user.id,selected_giver:giver_uid}):await admin.rpc("santa_email_jobs",{room_code:code,caller:user.user.id,update_only:updateOnly});
 const error=jobResult.error;
 const jobs=resend?(jobResult.data?[jobResult.data]:[]):jobResult.data;
 if(error)return response({error:"Not authorized or database upgrade required"},403);
 if(!jobs?.length)return response({sent:0,failed:[],pending:false});
 const api=Deno.env.get("RESEND_API_KEY"),from=Deno.env.get("SANTA_FROM_EMAIL");
 if(!api||!from)return response({error:"Email service not configured"},503);
 let sent=0;const failed:string[]=[];
 for(const p of jobs){
 if(!p.email){failed.push(updateOnly?"Notification pending":p.name+": missing email");continue;}
 const body:any={from,to:[p.email],subject:resend?"Secret Santa — Your assignment (resent)":p.is_update?"Secret Santa — Updated Wishlist":"Your private Secret Santa assignment",text:["Hi "+p.name+",","",p.is_update?"Your assigned gift recipient, "+p.recipient+", has updated their wishlist.":"You are the Secret Santa for: "+p.recipient,"Event: "+p.title,"Gift budget: "+p.budget,"Gift choices (choose one):",""+(p.recipient_wish||"No wishlist provided"),p.recipient_photo?"A reference picture is attached.":"",p.is_update?"Your original Secret Santa assignment remains unchanged. Please refer to this latest wishlist.":"","Please keep your assignment confidential. Happy gifting!"].join("\n")};
 if(p.recipient_photo?.startsWith("data:image/jpeg;base64,"))body.attachments=[{filename:"gift-wishlist.jpg",content:p.recipient_photo.split(",")[1]}];
 try{
 const key=resend?"santa-resend/"+code.toUpperCase()+"/"+p.uid+"/"+request_id:p.is_update?"santa-update/"+code.toUpperCase()+"/"+p.uid+"/"+p.version:"santa/"+code.toUpperCase()+"/"+p.uid;
 const result=await fetch("https://api.resend.com/emails",{method:"POST",headers:{Authorization:"Bearer "+api,"Content-Type":"application/json","Idempotency-Key":key},body:JSON.stringify(body)});
 if(!result.ok){failed.push(updateOnly?"Notification pending":p.name+": email provider rejected request ("+result.status+")");continue;}
 const marked=resend?await admin.rpc("santa_resend_ack",{room_code:code,giver:p.uid,revision:p.version}):await admin.rpc("santa_email_ack",{room_code:code,giver:p.uid,revision:p.version,was_update:p.is_update});
 if(marked.error){failed.push(updateOnly?"Notification status pending":p.name+": accepted by email provider; check logs before retrying.");continue;}
 sent++;
 }catch{failed.push(updateOnly?"Notification pending":p.name+": email request failed; check provider logs before retrying");}
 finally{await new Promise(r=>setTimeout(r,550));}
 }
 return response({sent,failed,pending:failed.length>0});
 }catch{return response({error:"Unable to process email request"},500)}
});
