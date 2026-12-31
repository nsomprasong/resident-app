-- Service-only finalization checks stored object metadata; restricted executor
-- writes only a fixed image upload audit entry for a currently authorized actor.
BEGIN;
CREATE SCHEMA resident_image_ops;
REVOKE ALL ON SCHEMA resident_image_ops FROM PUBLIC,anon,authenticated,service_role;
GRANT USAGE ON SCHEMA resident_image_ops TO service_role;
CREATE ROLE resident_image_audit_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_image_ops TO resident_image_audit_executor;
GRANT CREATE ON SCHEMA resident_image_ops TO resident_image_audit_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_image_audit_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_image_audit_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_image_audit_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_image_audit_executor;
CREATE POLICY resident_image_audit_actor ON public.employees FOR SELECT TO resident_image_audit_executor USING (auth_user_id=(SELECT nullif(current_setting('resident.image_actor',true),'')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata),SELECT (actor_auth_user_id,action,entity_id,metadata) ON public.audit_logs TO resident_image_audit_executor;

CREATE FUNCTION resident_image_ops.finalize(p_bucket text,p_path text,p_content_type text,p_size integer,p_actor_auth_id uuid,p_session_epoch bigint)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE v_actor uuid; v_permission text; v_action text; v_entity text; v_max integer; v_meta jsonb; v_existing record;
BEGIN
 IF current_setting('role',true) IS DISTINCT FROM 'service_role' OR p_actor_auth_id IS NULL OR p_session_epoch IS NULL OR p_session_epoch NOT BETWEEN 0 AND 2147483647 THEN RAISE EXCEPTION 'Image audit not authorized' USING ERRCODE='42501'; END IF;
 CASE p_bucket
 WHEN 'inspection-images' THEN v_permission:='inspection.write'; v_action:='INSPECTION_IMAGE_UPLOADED'; v_entity:='INSPECTION_IMAGE'; v_max:=3145728;
 WHEN 'product-images' THEN v_permission:='catalog.manage'; v_action:='PRODUCT_IMAGE_UPLOADED'; v_entity:='PRODUCT_IMAGE'; v_max:=3145728;
 WHEN 'pos-product-images' THEN v_permission:='pos.product.manage'; v_action:='POS_PRODUCT_IMAGE_UPLOADED'; v_entity:='POS_PRODUCT_IMAGE'; v_max:=8388608;
 ELSE RAISE EXCEPTION 'INVALID_BUCKET' USING ERRCODE='22023'; END CASE;
 IF p_size IS NULL OR p_size NOT BETWEEN 1 AND v_max OR p_content_type IS NULL OR p_content_type NOT IN ('image/jpeg','image/png','image/webp','image/gif') OR p_path IS NULL OR p_path !~ ('^[0-9]{13}-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}[.]'||CASE p_content_type WHEN 'image/jpeg' THEN 'jpg' WHEN 'image/png' THEN 'png' WHEN 'image/webp' THEN 'webp' ELSE 'gif' END||'$') THEN RAISE EXCEPTION 'INVALID_IMAGE' USING ERRCODE='22023'; END IF;
 PERFORM set_config('resident.image_actor',p_actor_auth_id::text,true);
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=p_actor_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=p_session_epoch AND r.is_active AND p.code=v_permission;
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Image audit not authorized' USING ERRCODE='42501'; END IF;
 v_meta:=jsonb_build_object('bucket',p_bucket,'contentType',p_content_type,'size',p_size);
 PERFORM pg_advisory_xact_lock(hashtextextended('image-audit:'||p_bucket||':'||p_path,0));
 SELECT actor_auth_user_id,metadata INTO v_existing FROM public.audit_logs WHERE action=v_action AND entity_id=p_path LIMIT 1;
 IF FOUND THEN
  IF v_existing.actor_auth_user_id IS DISTINCT FROM p_actor_auth_id OR v_existing.metadata IS DISTINCT FROM v_meta THEN RAISE EXCEPTION 'IMAGE_AUDIT_CONFLICT' USING ERRCODE='22023'; END IF;
  RETURN jsonb_build_object('ok',true,'replayed',true);
 END IF;
 INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,p_actor_auth_id,v_action,v_entity,p_path,v_meta);
 RETURN jsonb_build_object('ok',true,'replayed',false);
END;
$fn$;
GRANT resident_image_audit_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_image_ops.finalize(text,text,text,integer,uuid,bigint) OWNER TO resident_image_audit_executor;
REVOKE CREATE ON SCHEMA resident_image_ops FROM resident_image_audit_executor;
REVOKE ALL ON FUNCTION resident_image_ops.finalize(text,text,text,integer,uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_image_ops.finalize(text,text,text,integer,uuid,bigint) TO service_role;
CREATE FUNCTION public.resident_finalize_image_upload(p_bucket text,p_path text,p_content_type text,p_size integer,p_actor_auth_id uuid,p_session_epoch bigint)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
DECLARE v_meta jsonb;
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'Image audit not authorized' USING ERRCODE='42501'; END IF;
 IF p_bucket IS NULL OR p_bucket NOT IN ('inspection-images','product-images','pos-product-images') THEN RAISE EXCEPTION 'INVALID_BUCKET' USING ERRCODE='22023'; END IF;
 SELECT o.metadata INTO v_meta FROM storage.objects o JOIN storage.buckets b ON b.id=o.bucket_id WHERE b.id=p_bucket AND b.public AND o.name=p_path;
 IF NOT FOUND OR v_meta->>'size' IS DISTINCT FROM p_size::text OR v_meta->>'mimetype' IS DISTINCT FROM p_content_type THEN RAISE EXCEPTION 'IMAGE_NOT_FOUND' USING ERRCODE='22023'; END IF;
 RETURN resident_image_ops.finalize(p_bucket,p_path,p_content_type,p_size,p_actor_auth_id,p_session_epoch);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_finalize_image_upload(text,text,text,integer,uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_finalize_image_upload(text,text,text,integer,uuid,bigint) TO service_role;
REVOKE resident_image_audit_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
