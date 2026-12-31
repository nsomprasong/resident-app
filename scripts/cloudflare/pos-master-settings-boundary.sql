-- POS categories and setting values only; does not grant stock/sales mutations.
BEGIN;
CREATE ROLE resident_master_pos_category_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_pos_category_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_pos_category_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_pos_category_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_pos_category_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_pos_category_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_pos_category_executor;
CREATE POLICY resident_master_pos_category_executor_actor ON public.employees FOR SELECT TO resident_master_pos_category_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_pos_category_executor;
GRANT SELECT (id,name,sort_order,is_active),INSERT (id,name,sort_order,is_active,updated_at),UPDATE (name,sort_order,is_active,updated_at),DELETE ON public.pos_categories TO resident_master_pos_category_executor;
GRANT SELECT (category_id) ON public.pos_products TO resident_master_pos_category_executor;
CREATE FUNCTION resident_ops.save_master_pos_category(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_old record; v_name text; v_sort_order integer; v_is_active boolean;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='pos.product.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('create','update','delete') OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR (p_action='create') IS DISTINCT FROM (p_id IS NULL) OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k NOT IN ('name','sortOrder','isActive')) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='update' AND p_data='{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='create' AND NOT (p_data ? 'name') THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;

 IF p_action='create' THEN v_id:=gen_random_uuid(); v_created:=true;
 ELSE
  SELECT id,name,sort_order,is_active INTO v_old FROM public.pos_categories WHERE id=p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  v_id:=p_id;
 END IF;
 IF p_action='delete' THEN
  IF p_data<>'{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  IF EXISTS(SELECT 1 FROM public.pos_products WHERE category_id=v_id) THEN RAISE EXCEPTION 'CATEGORY_IN_USE' USING ERRCODE='22023'; END IF;
  DELETE FROM public.pos_categories WHERE id=v_id;
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,'POS_CATEGORY_DELETED','POS_CATEGORY',v_id::text,jsonb_build_object('name',v_old.name));
  RETURN jsonb_build_object('id',v_id,'created',false,'changed',true);
 END IF;
 IF p_data ? 'name' THEN
 IF jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string' OR length(btrim(p_data->>'name')) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_name:=btrim(p_data->>'name');
 ELSIF p_action='create' THEN v_name:=NULL; ELSE v_name:=v_old.name; END IF;
 IF p_data ? 'isActive' THEN
 IF jsonb_typeof(p_data->'isActive') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_is_active:=(p_data->>'isActive')::boolean;
 ELSIF p_action='create' THEN v_is_active:=true; ELSE v_is_active:=v_old.is_active; END IF;
 IF p_data ? 'sortOrder' THEN
 IF jsonb_typeof(p_data->'sortOrder') IS DISTINCT FROM 'number' OR (p_data->>'sortOrder')::numeric NOT BETWEEN -2147483648 AND 2147483647 OR (p_data->>'sortOrder')::numeric<>trunc((p_data->>'sortOrder')::numeric) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_sort_order:=(p_data->>'sortOrder')::numeric::integer;
 ELSIF p_action='create' THEN v_sort_order:=0; ELSE v_sort_order:=v_old.sort_order; END IF;

 IF p_action='create' THEN
  INSERT INTO public.pos_categories(id,name,sort_order,is_active,updated_at) VALUES(v_id,v_name,v_sort_order,v_is_active,now()); v_event:='POS_CATEGORY_CREATED';
 ELSIF v_name IS DISTINCT FROM v_old.name OR v_sort_order IS DISTINCT FROM v_old.sort_order OR v_is_active IS DISTINCT FROM v_old.is_active THEN
  UPDATE public.pos_categories SET name=v_name,sort_order=v_sort_order,is_active=v_is_active,updated_at=now() WHERE id=v_id; v_event:='POS_CATEGORY_UPDATED';
 ELSE v_changed:=false; END IF;
 IF v_changed THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'POS_CATEGORY',v_id::text,jsonb_build_object('name',v_name,'sortOrder',v_sort_order,'isActive',v_is_active)); END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_pos_category_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_pos_category(uuid,text,jsonb) OWNER TO resident_master_pos_category_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_pos_category_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_pos_category(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_pos_category(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_pos_category(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_pos_category(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_pos_category(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_pos_category(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_pos_category_executor FROM CURRENT_USER;

CREATE ROLE resident_master_pos_settings_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_pos_settings_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_pos_settings_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_pos_settings_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_pos_settings_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_pos_settings_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_pos_settings_executor;
CREATE POLICY resident_master_pos_settings_executor_actor ON public.employees FOR SELECT TO resident_master_pos_settings_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_pos_settings_executor;
GRANT SELECT (id,key,value),INSERT (id,key,value,updated_at),UPDATE (value,updated_at) ON public.pos_settings TO resident_master_pos_settings_executor;
CREATE FUNCTION resident_ops.save_master_pos_settings(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_key text; v_value jsonb; v_old record; v_row_id uuid; v_any_changed boolean:=false;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='pos.settings.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;

 IF p_action IS DISTINCT FROM 'create' OR p_id IS NOT NULL OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR p_data='{}'::jsonb OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k NOT IN ('allowNegativeStock','receiptPrefix','maxRefundDays','defaultLowStock','storeName')) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('pos-settings',0));
 FOR v_key,v_value IN SELECT key,value FROM jsonb_each(p_data) ORDER BY key LOOP
  CASE v_key
  WHEN 'allowNegativeStock' THEN
   IF jsonb_typeof(v_value) IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  WHEN 'receiptPrefix' THEN
   IF jsonb_typeof(v_value) IS DISTINCT FROM 'string' OR btrim(v_value#>>'{}') !~ '^[A-Za-z0-9_-]{1,30}$' OR upper(btrim(v_value#>>'{}'))='SKU' OR upper(btrim(v_value#>>'{}')) ~ '-(HOLD|REFUND|STOCK)$' THEN RAISE EXCEPTION 'INVALID_RECEIPT_PREFIX' USING ERRCODE='22023'; END IF;
   v_value:=to_jsonb(btrim(v_value#>>'{}'));
  WHEN 'maxRefundDays' THEN
   IF jsonb_typeof(v_value) IS DISTINCT FROM 'number' OR (v_value#>>'{}')::numeric NOT BETWEEN 0 AND 3650 OR (v_value#>>'{}')::numeric<>trunc((v_value#>>'{}')::numeric) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  WHEN 'defaultLowStock' THEN
   IF jsonb_typeof(v_value) IS DISTINCT FROM 'number' OR (v_value#>>'{}')::numeric NOT BETWEEN 0 AND 999999999.999 OR (v_value#>>'{}')::numeric<>round((v_value#>>'{}')::numeric,3) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  WHEN 'storeName' THEN
   IF jsonb_typeof(v_value) IS DISTINCT FROM 'string' OR length(btrim(v_value#>>'{}')) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
   v_value:=to_jsonb(btrim(v_value#>>'{}'));
  ELSE RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END CASE;
  SELECT id,value INTO v_old FROM public.pos_settings WHERE key=v_key FOR UPDATE;
  IF NOT FOUND THEN
   v_row_id:=gen_random_uuid(); INSERT INTO public.pos_settings(id,key,value,updated_at) VALUES(v_row_id,v_key,v_value,now()); v_created:=true; v_changed:=true;
  ELSE
   v_row_id:=v_old.id; v_changed:=v_value IS DISTINCT FROM v_old.value;
   IF v_changed THEN UPDATE public.pos_settings SET value=v_value,updated_at=now() WHERE id=v_row_id; END IF;
  END IF;
  v_id:=coalesce(v_id,v_row_id);
  IF v_changed THEN
   v_any_changed:=true;
   INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,'POS_SETTING_UPDATED','POS_SETTING',v_row_id::text,jsonb_build_object('key',v_key,'value',v_value));
  END IF;
 END LOOP;
 v_changed:=v_any_changed;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_pos_settings_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_pos_settings(uuid,text,jsonb) OWNER TO resident_master_pos_settings_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_pos_settings_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_pos_settings(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_pos_settings(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_pos_settings(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_pos_settings(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_pos_settings(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_pos_settings(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_pos_settings_executor FROM CURRENT_USER;


COMMIT;
