BEGIN;

CREATE TABLE IF NOT EXISTS tourism_private.security_settings (id boolean PRIMARY KEY DEFAULT true CHECK(id), require_admin_mfa boolean NOT NULL DEFAULT false);

INSERT INTO tourism_private.security_settings(id) VALUES(true) ON CONFLICT (id) DO NOTHING;

REVOKE ALL ON tourism_private.security_settings FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.tourism_admin_mfa_required() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $f$ SELECT require_admin_mfa FROM tourism_private.security_settings WHERE id=true $f$;

REVOKE ALL ON FUNCTION public.tourism_admin_mfa_required() FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION public.tourism_admin_mfa_required() TO service_role;

CREATE OR REPLACE FUNCTION tourism_private.is_ente() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $f$ SELECT EXISTS (SELECT 1 FROM public.tourism_profiles p WHERE p.id=auth.uid() AND p.active AND p.role IN ('superadmin','ente_admin') AND (p.role='municipal' OR NOT (SELECT require_admin_mfa FROM tourism_private.security_settings WHERE id=true) OR coalesce(auth.jwt()->>'aal','')='aal2')) $f$;

CREATE OR REPLACE FUNCTION tourism_private.can_edit(town text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $f$ SELECT EXISTS (SELECT 1 FROM public.tourism_profiles p WHERE p.id=auth.uid() AND p.active AND (p.role IN ('superadmin','ente_admin') OR (p.role='municipal' AND p.municipality_id=town)) AND (p.role='municipal' OR NOT (SELECT require_admin_mfa FROM tourism_private.security_settings WHERE id=true) OR coalesce(auth.jwt()->>'aal','')='aal2')) $f$;

CREATE OR REPLACE FUNCTION tourism_private.can_publish(town text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $f$ SELECT EXISTS (SELECT 1 FROM public.tourism_profiles p WHERE p.id=auth.uid() AND p.active AND (p.role IN ('superadmin','ente_admin') OR (p.role='municipal' AND p.municipality_id=town AND p.can_publish)) AND (p.role='municipal' OR NOT (SELECT require_admin_mfa FROM tourism_private.security_settings WHERE id=true) OR coalesce(auth.jwt()->>'aal','')='aal2')) $f$;

CREATE TABLE IF NOT EXISTS public.tourism_content_internal (id text PRIMARY KEY REFERENCES public.tourism_content(id) ON DELETE CASCADE, note text NOT NULL DEFAULT '' CHECK(char_length(note)<=4000), updated_at timestamptz NOT NULL DEFAULT now());

ALTER TABLE public.tourism_content_internal ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.tourism_content_internal FROM PUBLIC, anon, authenticated, service_role;

GRANT SELECT, INSERT, UPDATE ON public.tourism_content_internal TO authenticated;

DROP POLICY IF EXISTS content_internal_staff ON public.tourism_content_internal;

CREATE POLICY content_internal_staff ON public.tourism_content_internal FOR ALL TO authenticated USING (EXISTS (SELECT 1 FROM public.tourism_content c WHERE c.id=tourism_content_internal.id AND tourism_private.can_edit(c.municipality_id))) WITH CHECK (EXISTS (SELECT 1 FROM public.tourism_content c WHERE c.id=tourism_content_internal.id AND tourism_private.can_edit(c.municipality_id)));

DROP TRIGGER IF EXISTS tourism_guard_edit ON public.tourism_content_internal;

CREATE TRIGGER tourism_guard_edit BEFORE UPDATE ON public.tourism_content_internal FOR EACH ROW EXECUTE FUNCTION tourism_private.guard_edit();

DROP TRIGGER IF EXISTS tourism_audit_row ON public.tourism_content_internal;

CREATE TRIGGER tourism_audit_row AFTER INSERT OR UPDATE OR DELETE ON public.tourism_content_internal FOR EACH ROW EXECUTE FUNCTION tourism_private.audit_row();

CREATE TABLE IF NOT EXISTS tourism_private.cartography_validation (content_id text PRIMARY KEY REFERENCES public.tourism_content(id) ON DELETE CASCADE, snapshot jsonb NOT NULL, validator_id uuid NOT NULL, validator_name text NOT NULL, validated_at timestamptz NOT NULL DEFAULT clock_timestamp());

REVOKE ALL ON tourism_private.cartography_validation FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION tourism_private.cartography_snapshot(c public.tourism_content) RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path='' AS $f$ SELECT jsonb_build_object('kind',c.kind,'latitude',c.latitude,'longitude',c.longitude,'geometry',c.geometry,'precision',c.details->'precision','cartographicPreview',c.details->'cartographicPreview','access',c.details->'access','address',c.details->'address','map_points',c.details->'map_points') $f$;

REVOKE ALL ON FUNCTION tourism_private.cartography_snapshot(public.tourism_content) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION tourism_private.check_cartography(c public.tourism_content) RETURNS void LANGUAGE plpgsql SET search_path='' AS $f$
DECLARE seg jsonb; pt jsonb;
BEGIN
 IF (c.latitude IS NULL) <> (c.longitude IS NULL) OR (c.latitude IS NOT NULL AND NOT (c.latitude BETWEEN -90 AND 90 AND c.longitude BETWEEN -180 AND 180)) THEN RAISE EXCEPTION 'Completá ambas coordenadas válidas o dejalas vacías'; END IF;
 IF NOT (c.kind='trail' OR (c.kind='circuit' AND c.geometry IS DISTINCT FROM '[]'::jsonb AND c.geometry IS NOT NULL)) THEN RETURN; END IF;
 IF c.latitude IS NULL OR c.longitude IS NULL OR c.details->>'precision' IS DISTINCT FROM 'verified' THEN RAISE EXCEPTION 'Faltan coordenadas de acceso verificadas para el recorrido'; END IF;
 IF c.kind IN ('trail','circuit') THEN
  IF c.details->>'cartographicPreview' IS DISTINCT FROM 'false' OR jsonb_typeof(c.geometry) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Falta trazado validado'; END IF;
  IF jsonb_array_length(c.geometry)=0 THEN RAISE EXCEPTION 'Falta trazado validado'; END IF;
  FOR seg IN SELECT value FROM jsonb_array_elements(c.geometry) LOOP
   IF jsonb_typeof(seg) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Segmento inválido'; END IF;
   IF jsonb_array_length(seg)<2 THEN RAISE EXCEPTION 'Segmento inválido'; END IF;
   FOR pt IN SELECT value FROM jsonb_array_elements(seg) LOOP
    IF jsonb_typeof(pt) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Punto inválido'; END IF;
    IF jsonb_array_length(pt)<>2 OR jsonb_typeof(pt->0) IS DISTINCT FROM 'number' OR jsonb_typeof(pt->1) IS DISTINCT FROM 'number' THEN RAISE EXCEPTION 'Punto inválido'; END IF;
    IF NOT ((pt->>0)::numeric BETWEEN -90 AND 90 AND (pt->>1)::numeric BETWEEN -180 AND 180) THEN RAISE EXCEPTION 'Punto fuera de rango'; END IF;
   END LOOP;
  END LOOP;
 END IF;
END;$f$;

REVOKE ALL ON FUNCTION tourism_private.check_cartography(public.tourism_content) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.tourism_validate_cartography(p_id text,p_updated_at timestamptz) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $f$
DECLARE c public.tourism_content%ROWTYPE; p public.tourism_profiles%ROWTYPE; stamp timestamptz:=clock_timestamp();
BEGIN
 IF NOT tourism_private.is_ente() THEN RAISE EXCEPTION 'Solo el Ente puede validar'; END IF;
 SELECT * INTO c FROM public.tourism_content WHERE id=p_id FOR UPDATE;
 IF NOT FOUND OR c.updated_at IS DISTINCT FROM p_updated_at THEN RAISE EXCEPTION 'La ficha cambió; recargá antes de validar'; END IF;
 SELECT * INTO p FROM public.tourism_profiles WHERE id=auth.uid() AND active;
 IF NOT FOUND THEN RAISE EXCEPTION 'Cuenta sin permisos'; END IF;
 IF NOT (c.kind='trail' OR (c.kind='circuit' AND c.geometry IS NOT NULL AND c.geometry IS DISTINCT FROM '[]'::jsonb)) THEN RAISE EXCEPTION 'Esta propuesta no requiere validación cartográfica'; END IF;
 PERFORM tourism_private.check_cartography(c);
 INSERT INTO tourism_private.cartography_validation(content_id,snapshot,validator_id,validator_name,validated_at) VALUES(c.id,tourism_private.cartography_snapshot(c),p.id,p.display_name,stamp) ON CONFLICT(content_id) DO UPDATE SET snapshot=excluded.snapshot,validator_id=excluded.validator_id,validator_name=excluded.validator_name,validated_at=excluded.validated_at;
 INSERT INTO public.tourism_audit(actor_id,actor_name,actor_role,table_name,record_id,municipality_id,action,note) VALUES(p.id,p.display_name,p.role,'tourism_content',c.id,c.municipality_id,'validacion_cartografica','Validación de coordenadas y trazado guardados');
END;$f$;

REVOKE ALL ON FUNCTION public.tourism_validate_cartography(text,timestamptz) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION public.tourism_validate_cartography(text,timestamptz) TO authenticated;

CREATE OR REPLACE FUNCTION public.tourism_cartography_status(p_id text) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $f$
DECLARE c public.tourism_content%ROWTYPE; v tourism_private.cartography_validation%ROWTYPE;
BEGIN
 SELECT * INTO c FROM public.tourism_content WHERE id=p_id;
 IF NOT FOUND OR NOT tourism_private.can_edit(c.municipality_id) THEN RAISE EXCEPTION 'Acceso denegado'; END IF;
 IF NOT (c.kind='trail' OR (c.kind='circuit' AND c.geometry IS NOT NULL AND c.geometry IS DISTINCT FROM '[]'::jsonb)) THEN RETURN jsonb_build_object('required',false,'valid',true); END IF;
 SELECT * INTO v FROM tourism_private.cartography_validation WHERE content_id=p_id;
 IF NOT FOUND OR v.snapshot IS DISTINCT FROM tourism_private.cartography_snapshot(c) THEN RETURN jsonb_build_object('valid',false); END IF;
 RETURN jsonb_build_object('valid',true,'validator_name',v.validator_name,'validated_at',v.validated_at);
END;$f$;

REVOKE ALL ON FUNCTION public.tourism_cartography_status(text) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION public.tourism_cartography_status(text) TO authenticated;

CREATE OR REPLACE FUNCTION tourism_private.guard_publish() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $f$
DECLARE needs_validation boolean:=true; current_snapshot jsonb;
BEGIN
 IF NEW.status NOT IN ('published','suspended','reprogrammed') THEN RETURN NEW; END IF;
 IF NEW.status='suspended' THEN
  IF TG_OP='UPDATE' THEN
   IF OLD.status IN ('published','suspended','reprogrammed') AND tourism_private.cartography_snapshot(NEW) IS NOT DISTINCT FROM tourism_private.cartography_snapshot(OLD) THEN RETURN NEW; END IF;
  END IF;
 END IF;
 IF nullif(btrim(NEW.title),'') IS NULL OR nullif(btrim(NEW.description),'') IS NULL THEN RAISE EXCEPTION 'Falta título o descripción'; END IF;
 IF NEW.kind='event' AND NEW.starts_at IS NULL THEN RAISE EXCEPTION 'Falta fecha de inicio'; END IF;
 IF NEW.kind IN ('event','attraction') AND nullif(btrim(coalesce(NEW.details->>'address','')),'') IS NULL THEN RAISE EXCEPTION 'Ingresá el lugar o dirección de la propuesta'; END IF;
 IF NEW.ends_at IS NOT NULL AND NEW.starts_at IS NOT NULL AND NEW.ends_at<NEW.starts_at THEN RAISE EXCEPTION 'La fecha de fin es anterior al inicio'; END IF;
 PERFORM tourism_private.check_cartography(NEW);
 IF NOT (NEW.kind='trail' OR (NEW.kind='circuit' AND NEW.geometry IS NOT NULL AND NEW.geometry IS DISTINCT FROM '[]'::jsonb)) THEN RETURN NEW; END IF;
 current_snapshot:=tourism_private.cartography_snapshot(NEW);
 IF TG_OP='UPDATE' THEN
  IF OLD.status IN ('published','reprogrammed') AND current_snapshot IS NOT DISTINCT FROM tourism_private.cartography_snapshot(OLD) THEN needs_validation:=false; END IF;
 END IF;
 IF needs_validation AND NOT EXISTS(SELECT 1 FROM tourism_private.cartography_validation v WHERE v.content_id=NEW.id AND v.snapshot=current_snapshot) THEN RAISE EXCEPTION 'Guardá la ficha como borrador o revisión y solicitá validación cartográfica del Ente antes de publicar'; END IF;
 RETURN NEW;
END;$f$;

REVOKE ALL ON FUNCTION tourism_private.guard_publish() FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION tourism_private.invalidate_cartography() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $f$
BEGIN IF tourism_private.cartography_snapshot(NEW) IS DISTINCT FROM tourism_private.cartography_snapshot(OLD) THEN DELETE FROM tourism_private.cartography_validation WHERE content_id=NEW.id; END IF; RETURN NEW; END;$f$;

REVOKE ALL ON FUNCTION tourism_private.invalidate_cartography() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS tourism_invalidate_cartography ON public.tourism_content;

CREATE TRIGGER tourism_invalidate_cartography AFTER UPDATE ON public.tourism_content FOR EACH ROW EXECUTE FUNCTION tourism_private.invalidate_cartography();

CREATE INDEX IF NOT EXISTS tourism_audit_batch55 ON public.tourism_audit(batch_id, occurred_at);

CREATE OR REPLACE FUNCTION public.tourism_user_mutation(p_actor uuid,p_target uuid,p_action text,p_data jsonb DEFAULT '{}'::jsonb) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
DECLARE a public.tourism_profiles%ROWTYPE; t public.tourism_profiles%ROWTYPE;
BEGIN
 SELECT * INTO a FROM public.tourism_profiles WHERE id=p_actor AND active;
 IF NOT FOUND OR a.role NOT IN ('superadmin','ente_admin') THEN RAISE EXCEPTION 'Acceso denegado'; END IF;
 PERFORM set_config('tourism.actor',p_actor::text,true);
 IF p_action='create' THEN
   IF p_data->>'role' NOT IN ('ente_admin','municipal') OR (a.role<>'superadmin' AND p_data->>'role'<>'municipal') THEN RAISE EXCEPTION 'Rol no permitido'; END IF;
   INSERT INTO public.tourism_profiles(id,username,display_name,role,municipality_id,active,can_publish) VALUES(p_target,p_data->>'username',p_data->>'display_name',p_data->>'role',p_data->>'municipality_id',true,coalesce((p_data->>'can_publish')::boolean,false));
 ELSE
   SELECT * INTO t FROM public.tourism_profiles WHERE id=p_target;
   IF NOT FOUND OR t.role='superadmin' OR (a.role<>'superadmin' AND t.role<>'municipal') THEN RAISE EXCEPTION 'Acceso denegado'; END IF;
   IF p_action='set_active' THEN UPDATE public.tourism_profiles SET active=(p_data->>'active')::boolean WHERE id=p_target;
   ELSIF p_action='set_publish' AND t.role='municipal' THEN UPDATE public.tourism_profiles SET can_publish=(p_data->>'can_publish')::boolean WHERE id=p_target;
   ELSIF p_action IN ('reset_password_requested','reset_password_failed','reset_password') THEN INSERT INTO public.tourism_audit(actor_id,actor_name,actor_role,table_name,record_id,municipality_id,action,note) VALUES(a.id,a.display_name,a.role,'tourism_profiles',t.id::text,t.municipality_id,p_action,CASE WHEN p_data ? 'operation_id' THEN 'Operación: '||(p_data->>'operation_id')::uuid::text ELSE NULL END);
   ELSE RAISE EXCEPTION 'Acción inválida'; END IF;
 END IF;
END;$fn$;

REVOKE ALL ON FUNCTION public.tourism_user_mutation(uuid,uuid,text,jsonb) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION public.tourism_user_mutation(uuid,uuid,text,jsonb) TO service_role;

DO $f$ BEGIN IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.tourism_site'::regclass AND conname='tourism_communications_private') THEN ALTER TABLE public.tourism_site ADD CONSTRAINT tourism_communications_private CHECK(id<>'communications' OR NOT published); END IF; END;$f$;

NOTIFY pgrst, 'reload schema';
COMMIT;
