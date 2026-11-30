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
 const {code,mode}=await req.json();if(typeof code!=="string"||!/^[A-F0-9]{10}$/i.test(code))return response({error:"Invalid room code"},400);
 if(mode!==undefined&&mode!=="wishlist_update")return response({error:"Invalid mode"},400);
 const updateOnly=mode==="wishlist_update";
 const admin=createClient(url,service,{auth:{persistSession:false,autoRefreshToken:false}});
 const {data:jobs,error}=await admin.rpc("santa_email_jobs",{room_code:code,caller:user.user.id,update_only:updateOnly});
 if(error)return response({error:"Not authorized or database upgrade required"},403);
 if(!jobs?.length)return response({sent:0,failed:[],pending:false});
 const api=Deno.env.get("RESEND_API_KEY"),from=Deno.env.get("SANTA_FROM_EMAIL");
 if(!api||!from)return response({error:"Email service not configured"},503);
 let sent=0;const failed:string[]=[];
 for(const p of jobs){
 if(!p.email){failed.push(updateOnly?"Notification pending":p.name+": missing email");continue;}
 const body:any={from,to:[p.email],subject:p.is_update?"Secret Santa — Updated Wishlist":"Your private Secret Santa assignment",text:["Hi "+p.name+",","",p.is_update?"Your assigned gift recipient, "+p.recipient+", has updated their wishlist.":"You are the Secret Santa for: "+p.recipient,"Event: "+p.title,"Gift budget: "+p.budget,"Gift choices (choose one):",""+(p.recipient_wish||"No wishlist provided"),p.recipient_photo?"A reference picture is attached.":"",p.is_update?"Your original Secret Santa assignment remains unchanged. Please refer to this latest wishlist.":"","Please keep your assignment confidential. Happy gifting!"].join("\n")};
 if(p.recipient_photo?.startsWith("data:image/jpeg;base64,"))body.attachments=[{filename:"gift-wishlist.jpg",content:p.recipient_photo.split(",")[1]}];
 try{
 const key=p.is_update?"santa-update/"+code.toUpperCase()+"/"+p.uid+"/"+p.version:"santa/"+code.toUpperCase()+"/"+p.uid;
 const result=await fetch("https://api.resend.com/emails",{method:"POST",headers:{Authorization:"Bearer "+api,"Content-Type":"application/json","Idempotency-Key":key},body:JSON.stringify(body)});
 if(!result.ok){failed.push(updateOnly?"Notification pending":p.name+": email provider rejected request ("+result.status+")");continue;}
 const marked=await admin.rpc("santa_email_ack",{room_code:code,giver:p.uid,revision:p.version,was_update:p.is_update});
 if(marked.error){failed.push(updateOnly?"Notification status pending":p.name+": accepted by email provider; check logs before retrying.");continue;}
 sent++;
 }catch{failed.push(updateOnly?"Notification pending":p.name+": email request failed; check provider logs before retrying");}
 finally{await new Promise(r=>setTimeout(r,550));}
 }
 return response({sent,failed,pending:failed.length>0});
 }catch{return response({error:"Unable to process email request"},500)}
});
