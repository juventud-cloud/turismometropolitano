import { createClient } from 'npm:@supabase/supabase-js@2.120.0';
const url=Deno.env.get('SUPABASE_URL')!;
const keys=JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS')||'{}');
const admin=createClient(url,keys.default||Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,{auth:{persistSession:false,autoRefreshToken:false}});
const cors={'Access-Control-Allow-Origin':'*','Access-Control-Allow-Headers':'authorization, x-client-info, apikey, content-type','Access-Control-Allow-Methods':'POST, OPTIONS'};
const reply=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers:{...cors,'Content-Type':'application/json'}});
Deno.serve(async req=>{
 if(req.method==='OPTIONS')return new Response('ok',{headers:cors});
 if(req.method!=='POST')return reply({error:'Método no permitido'},405);
 try{
  const token=req.headers.get('Authorization')?.match(/^Bearer (.+)$/i)?.[1];
  if(!token)return reply({error:'Sesión requerida'},401);
  const {data:auth,error:authError}=await admin.auth.getUser(token);
  if(authError||!auth.user)return reply({error:'Sesión inválida'},401);
  const {data:caller,error:profileError}=await admin.from('tourism_profiles').select('*').eq('id',auth.user.id).single();
  if(profileError||!caller?.active||!['superadmin','ente_admin'].includes(caller.role))return reply({error:'Acceso denegado'},403);
  const required=await admin.rpc('tourism_admin_mfa_required');
  if(required.error)return reply({error:'No se pudo verificar la configuración de seguridad'},503);
  // The JWT was verified by getUser above; decode only its verified AAL claim.
  const jwtPayload=token.split('.')[1];
  const normalized=jwtPayload.replace(/-/g,'+').replace(/_/g,'/');
  const claims=JSON.parse(atob(normalized.padEnd(Math.ceil(normalized.length/4)*4,'=')));
  if(required.data===true&&claims.aal!=='aal2')return reply({error:'Se requiere verificación en dos pasos'},403);
  const body=await req.json(),superAdmin=caller.role==='superadmin';
  const mutate=async(action:string,target:string,data:Record<string,unknown>={})=>admin.rpc('tourism_user_mutation',{p_actor:auth.user.id,p_target:target,p_action:action,p_data:data});
  if(body.action==='list'){
   let q=admin.from('tourism_profiles').select('*').order('display_name');if(!superAdmin)q=q.eq('role','municipal');
   const {data,error}=await q;return error?reply({error:'Error al consultar usuarios'},500):reply({users:data});
  }
  if(body.action==='create'){
   const role=body.role,username=String(body.username||'').trim().toLowerCase(),display_name=String(body.display_name||'').trim(),password=body.password;
   if(!['ente_admin','municipal'].includes(role)||(!superAdmin&&role!=='municipal'))return reply({error:'Rol no autorizado'},403);
   if(!/^[a-z0-9][a-z0-9._-]{2,39}$/.test(username)||!display_name||display_name.length>120)return reply({error:'Nombre o usuario inválido'},400);
   if(typeof password!=='string'||password.length<12||new TextEncoder().encode(password).length>72)return reply({error:'Contraseña de 12 a 72 caracteres requerida'},400);
   let municipality_id:string|null=null;
   if(role==='municipal'){
    const {data,error}=await admin.from('tourism_municipalities').select('id').eq('id',String(body.municipality_id||'')).maybeSingle();if(error||!data)return reply({error:'Localidad inválida'},400);municipality_id=data.id;
   }
   const {data:created,error}=await admin.auth.admin.createUser({email:username+'@turismo.example',password,email_confirm:true});
   if(error||!created.user)return reply({error:'No se pudo crear la cuenta'},400);
   const r=await mutate('create',created.user.id,{role,username,display_name,municipality_id,can_publish:role==='municipal'&&body.can_publish===true});
   if(r.error){const rollback=await admin.auth.admin.deleteUser(created.user.id);return reply({error:rollback.error?'Cuenta incompleta: revisar Authentication':'No se pudo registrar el perfil y su auditoría'},500)}
   return reply({success:true,id:created.user.id,username},201);
  }
  if(!['reset_password','set_active','set_publish'].includes(body.action))return reply({error:'Acción desconocida'},400);
  const {data:target,error}=await admin.from('tourism_profiles').select('*').eq('id',String(body.user_id||'')).single();
  if(error||!target)return reply({error:'Usuario no encontrado'},404);
  if(target.role==='superadmin'||(!superAdmin&&target.role!=='municipal'))return reply({error:'Operación no autorizada'},403);
  if(body.action==='reset_password'){
   if(typeof body.password!=='string'||body.password.length<12||new TextEncoder().encode(body.password).length>72)return reply({error:'Contraseña inválida'},400);
   const operation_id=crypto.randomUUID();
   const intent=await mutate('reset_password_requested',target.id,{operation_id});
   if(intent.error)return reply({error:'Operación cancelada: no se pudo registrar la solicitud'},500);
   const r=await admin.auth.admin.updateUserById(target.id,{password:body.password});
   if(r.error){await mutate('reset_password_failed',target.id,{operation_id});return reply({error:'No se pudo restablecer la contraseña. Referencia: '+operation_id},500)}
   const a=await mutate('reset_password',target.id,{operation_id});if(a.error)return reply({error:'Contraseña cambiada; resultado pendiente de auditoría. Referencia: '+operation_id},500);
   return reply({success:true});
  }
  if(body.action==='set_active'&&typeof body.active!=='boolean')return reply({error:'Estado inválido'},400);
  if(body.action==='set_publish'&&(target.role!=='municipal'||typeof body.can_publish!=='boolean'))return reply({error:'Permiso inválido'},400);
  const r=await mutate(body.action,target.id,body.action==='set_active'?{active:body.active}:{can_publish:body.can_publish});
  return r.error?reply({error:'No se pudo guardar el cambio y su auditoría'},500):reply({success:true});
 }catch{return reply({error:'Error al procesar la solicitud'},500)}
});
