DO $storage55$
DECLARE old_qual text; old_roles name[];
BEGIN
 IF to_regprocedure('storage.allow_any_operation(text[])') IS NULL THEN RAISE EXCEPTION 'Storage no dispone del helper requerido; no se modificó ninguna política'; END IF;
 SELECT qual,roles INTO old_qual,old_roles FROM pg_policies WHERE schemaname='storage' AND tablename='objects' AND policyname='turismo_media_public_read';
 IF old_qual IS NULL THEN RAISE EXCEPTION 'No existe la política pública esperada'; END IF;
 IF position('allow_any_operation' in old_qual)=0 THEN
  EXECUTE format('ALTER POLICY turismo_media_public_read ON storage.objects USING ((%s) AND storage.allow_any_operation(ARRAY[''storage.object.sign'',''storage.object.sign_many'',''storage.object.get_authenticated'',''storage.object.get_authenticated_info'']))',old_qual);
 END IF;
END;$storage55$;
