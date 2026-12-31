-- Separate catalog mutation roles with static allow-listed fields.
BEGIN;
CREATE ROLE resident_master_inspection_catalog_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_inspection_catalog_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_inspection_catalog_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_inspection_catalog_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_inspection_catalog_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_inspection_catalog_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_inspection_catalog_executor;
CREATE POLICY resident_master_inspection_catalog_executor_actor ON public.employees FOR SELECT TO resident_master_inspection_catalog_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_inspection_catalog_executor;
GRANT SELECT (id,name,type,unit_price,is_active),INSERT (id,name,type,unit_price,is_active,updated_at), UPDATE (name,type,unit_price,is_active,updated_at) ON public.inspection_catalogs TO resident_master_inspection_catalog_executor;

CREATE FUNCTION resident_ops.save_master_inspection_catalog(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_old record; v_name text; v_type public."InspectionItemType"; v_unit_price numeric; v_is_active boolean; 
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='catalog.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('create','update') OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR (p_action='create') IS DISTINCT FROM (p_id IS NULL) OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k NOT IN ('name','type','unitPrice','isActive')) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='update' AND p_data='{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='create' AND NOT (p_data ?& ARRAY['name','type','unitPrice']) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action<>'create' THEN
 SELECT id,name,type,unit_price,is_active INTO v_old FROM public.inspection_catalogs WHERE id=p_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 v_id:=p_id;
 ELSE v_id:=gen_random_uuid(); v_created:=true; END IF;
 IF p_data ? 'name' THEN
 IF jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string' OR length(btrim(p_data->>'name')) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'INVALID_NAME' USING ERRCODE='22023'; END IF;
 v_name:=btrim(p_data->>'name');
 ELSIF p_action='create' THEN v_name:=NULL; ELSE v_name:=v_old.name; END IF;
 IF p_data ? 'type' THEN
 IF jsonb_typeof(p_data->'type') IS DISTINCT FROM 'string' OR p_data->>'type' NOT IN ('MINIBAR','DAMAGE','STAIN','MISSING','OTHER') THEN RAISE EXCEPTION 'INVALID_TYPE' USING ERRCODE='22023'; END IF;
 v_type:=(p_data->>'type')::public."InspectionItemType";
 ELSIF p_action='create' THEN v_type:=NULL; ELSE v_type:=v_old.type; END IF;
 IF p_data ? 'unitPrice' THEN
 IF jsonb_typeof(p_data->'unitPrice') IS DISTINCT FROM 'number' OR (p_data->>'unitPrice')::numeric NOT BETWEEN 0 AND 99999999.99 OR (p_data->>'unitPrice')::numeric<>round((p_data->>'unitPrice')::numeric,2) THEN RAISE EXCEPTION 'INVALID_UNIT_PRICE' USING ERRCODE='22023'; END IF;
 v_unit_price:=(p_data->>'unitPrice')::numeric;
 ELSIF p_action='create' THEN v_unit_price:=NULL; ELSE v_unit_price:=v_old.unit_price; END IF;
 IF p_data ? 'isActive' THEN
 IF jsonb_typeof(p_data->'isActive') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_IS_ACTIVE' USING ERRCODE='22023'; END IF;
 v_is_active:=(p_data->>'isActive')::boolean;
 ELSIF p_action='create' THEN v_is_active:=true; ELSE v_is_active:=v_old.is_active; END IF;
 IF p_action='create' THEN v_is_active:=true; END IF;
 IF p_action='create' THEN
 INSERT INTO public.inspection_catalogs(id,name,type,unit_price,is_active,updated_at) VALUES(v_id,v_name,v_type,v_unit_price,v_is_active,now() AT TIME ZONE 'UTC'); v_event:='INSPECTION_CATALOG_CREATED';
 ELSIF v_name IS DISTINCT FROM v_old.name OR v_type IS DISTINCT FROM v_old.type OR v_unit_price IS DISTINCT FROM v_old.unit_price OR v_is_active IS DISTINCT FROM v_old.is_active THEN UPDATE public.inspection_catalogs SET name=v_name,type=v_type,unit_price=v_unit_price,is_active=v_is_active,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_id; v_event:='INSPECTION_CATALOG_UPDATED';
 ELSE v_changed:=false; END IF;
 IF v_changed THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'INSPECTION_CATALOG',v_id::text,jsonb_build_object('name',v_name,'type',v_type,'unitPrice',v_unit_price,'isActive',v_is_active)); END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_inspection_catalog_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_inspection_catalog(uuid,text,jsonb) OWNER TO resident_master_inspection_catalog_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_inspection_catalog_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_inspection_catalog(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_inspection_catalog(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_inspection_catalog(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_inspection_catalog(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_inspection_catalog(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_inspection_catalog(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_inspection_catalog_executor FROM CURRENT_USER;

CREATE ROLE resident_master_product_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_product_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_product_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_product_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_product_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_product_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_product_executor;
CREATE POLICY resident_master_product_executor_actor ON public.employees FOR SELECT TO resident_master_product_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_product_executor;
GRANT SELECT (id,name,description,price,type_id,category_id,is_minibar,image_url,is_active),INSERT (id,name,description,price,type_id,category_id,is_minibar,image_url,is_active,updated_at), UPDATE (name,description,price,type_id,category_id,is_minibar,image_url,is_active,updated_at) ON public.products TO resident_master_product_executor;
GRANT SELECT (id,is_active,requires_food_category) ON public.product_types TO resident_master_product_executor;
GRANT SELECT (id,is_active) ON public.food_categories TO resident_master_product_executor;
CREATE FUNCTION resident_ops.save_master_product(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_old record; v_name text; v_description text; v_price numeric; v_type_id uuid; v_category_id uuid; v_is_minibar boolean; v_image_url text; v_is_active boolean; v_requires_category boolean;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='catalog.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('create','update') OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR (p_action='create') IS DISTINCT FROM (p_id IS NULL) OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k NOT IN ('name','description','price','typeId','categoryId','isMinibar','imageUrl','isActive')) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='update' AND p_data='{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='create' AND NOT (p_data ?& ARRAY['name','price','typeId']) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action<>'create' THEN
 SELECT id,name,description,price,type_id,category_id,is_minibar,image_url,is_active INTO v_old FROM public.products WHERE id=p_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 v_id:=p_id;
 ELSE v_id:=gen_random_uuid(); v_created:=true; END IF;
 IF p_data ? 'name' THEN
 IF jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string' OR length(btrim(p_data->>'name')) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'INVALID_NAME' USING ERRCODE='22023'; END IF;
 v_name:=btrim(p_data->>'name');
 ELSIF p_action='create' THEN v_name:=NULL; ELSE v_name:=v_old.name; END IF;
 IF p_data ? 'description' THEN
 IF p_data->'description'='null'::jsonb THEN v_description:=NULL; ELSE
 IF jsonb_typeof(p_data->'description') IS DISTINCT FROM 'string' OR length(p_data->>'description')>8000 THEN RAISE EXCEPTION 'INVALID_DESCRIPTION' USING ERRCODE='22023'; END IF;
 v_description:=btrim(p_data->>'description');
 END IF;
 ELSIF p_action='create' THEN v_description:=NULL; ELSE v_description:=v_old.description; END IF;
 IF p_data ? 'price' THEN
 IF jsonb_typeof(p_data->'price') IS DISTINCT FROM 'number' OR (p_data->>'price')::numeric NOT BETWEEN 0 AND 99999999.99 OR (p_data->>'price')::numeric<>round((p_data->>'price')::numeric,2) THEN RAISE EXCEPTION 'INVALID_PRICE' USING ERRCODE='22023'; END IF;
 v_price:=(p_data->>'price')::numeric;
 ELSIF p_action='create' THEN v_price:=NULL; ELSE v_price:=v_old.price; END IF;
 IF p_data ? 'typeId' THEN
 IF jsonb_typeof(p_data->'typeId') IS DISTINCT FROM 'string' OR p_data->>'typeId' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN RAISE EXCEPTION 'INVALID_TYPE_ID' USING ERRCODE='22023'; END IF;
 v_type_id:=(p_data->>'typeId')::uuid;
 ELSIF p_action='create' THEN v_type_id:=NULL; ELSE v_type_id:=v_old.type_id; END IF;
 IF p_data ? 'categoryId' THEN
 IF p_data->'categoryId'='null'::jsonb THEN v_category_id:=NULL; ELSE
 IF jsonb_typeof(p_data->'categoryId') IS DISTINCT FROM 'string' OR p_data->>'categoryId' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN RAISE EXCEPTION 'INVALID_CATEGORY_ID' USING ERRCODE='22023'; END IF;
 v_category_id:=(p_data->>'categoryId')::uuid;
 END IF;
 ELSIF p_action='create' THEN v_category_id:=NULL; ELSE v_category_id:=v_old.category_id; END IF;
 IF p_data ? 'isMinibar' THEN
 IF jsonb_typeof(p_data->'isMinibar') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_IS_MINIBAR' USING ERRCODE='22023'; END IF;
 v_is_minibar:=(p_data->>'isMinibar')::boolean;
 ELSIF p_action='create' THEN v_is_minibar:=false; ELSE v_is_minibar:=v_old.is_minibar; END IF;
 IF p_data ? 'imageUrl' THEN
 IF p_data->'imageUrl'='null'::jsonb THEN v_image_url:=NULL; ELSE
 IF jsonb_typeof(p_data->'imageUrl') IS DISTINCT FROM 'string' OR length(p_data->>'imageUrl')>2000 OR p_data->>'imageUrl' !~* '^https?://' THEN RAISE EXCEPTION 'INVALID_IMAGE_URL' USING ERRCODE='22023'; END IF;
 v_image_url:=btrim(p_data->>'imageUrl');
 END IF;
 ELSIF p_action='create' THEN v_image_url:=NULL; ELSE v_image_url:=v_old.image_url; END IF;
 IF p_data ? 'isActive' THEN
 IF jsonb_typeof(p_data->'isActive') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_IS_ACTIVE' USING ERRCODE='22023'; END IF;
 v_is_active:=(p_data->>'isActive')::boolean;
 ELSIF p_action='create' THEN v_is_active:=true; ELSE v_is_active:=v_old.is_active; END IF;
 IF p_action='create' THEN v_is_active:=true; END IF;
 SELECT requires_food_category INTO v_requires_category FROM public.product_types WHERE id=v_type_id AND is_active;
 IF NOT FOUND THEN RAISE EXCEPTION 'INVALID_PRODUCT_TYPE' USING ERRCODE='22023'; END IF;
 IF v_requires_category THEN
  IF v_category_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.food_categories WHERE id=v_category_id AND is_active) THEN RAISE EXCEPTION 'INVALID_CATEGORY' USING ERRCODE='22023'; END IF;
 ELSE v_category_id:=NULL; END IF;
 IF p_action='create' THEN
 INSERT INTO public.products(id,name,description,price,type_id,category_id,is_minibar,image_url,is_active,updated_at) VALUES(v_id,v_name,v_description,v_price,v_type_id,v_category_id,v_is_minibar,v_image_url,v_is_active,now() AT TIME ZONE 'UTC'); v_event:='PRODUCT_CREATED';
 ELSIF v_name IS DISTINCT FROM v_old.name OR v_description IS DISTINCT FROM v_old.description OR v_price IS DISTINCT FROM v_old.price OR v_type_id IS DISTINCT FROM v_old.type_id OR v_category_id IS DISTINCT FROM v_old.category_id OR v_is_minibar IS DISTINCT FROM v_old.is_minibar OR v_image_url IS DISTINCT FROM v_old.image_url OR v_is_active IS DISTINCT FROM v_old.is_active THEN UPDATE public.products SET name=v_name,description=v_description,price=v_price,type_id=v_type_id,category_id=v_category_id,is_minibar=v_is_minibar,image_url=v_image_url,is_active=v_is_active,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_id; v_event:='PRODUCT_UPDATED';
 ELSE v_changed:=false; END IF;
 IF v_changed THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'PRODUCT',v_id::text,jsonb_build_object('name',v_name,'price',v_price,'typeId',v_type_id,'isMinibar',v_is_minibar,'isActive',v_is_active)); END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_product_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_product(uuid,text,jsonb) OWNER TO resident_master_product_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_product_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_product(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_product(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_product(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_product(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_product(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_product(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_product_executor FROM CURRENT_USER;

CREATE ROLE resident_master_food_category_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_food_category_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_food_category_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_food_category_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_food_category_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_food_category_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_food_category_executor;
CREATE POLICY resident_master_food_category_executor_actor ON public.employees FOR SELECT TO resident_master_food_category_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_food_category_executor;
GRANT SELECT (id,name,is_active), INSERT (id,name,is_active,updated_at), UPDATE (name,is_active,updated_at) ON public.food_categories TO resident_master_food_category_executor;
CREATE FUNCTION resident_ops.save_master_food_category(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_name text; v_existing record; v_count integer;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='catalog.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS DISTINCT FROM 'create' OR p_id IS NOT NULL OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string' OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k<>'name') THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_name:=btrim(p_data->>'name'); IF length(v_name) NOT BETWEEN 1 AND 80 THEN RAISE EXCEPTION 'INVALID_NAME' USING ERRCODE='22023'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('master-food_category:'||lower(v_name),0));
 SELECT count(*) INTO v_count FROM public.food_categories WHERE lower(name)=lower(v_name);
 IF v_count>1 THEN RAISE EXCEPTION 'DUPLICATE_NAME' USING ERRCODE='23505'; END IF;
 SELECT id,name,is_active INTO v_existing FROM public.food_categories WHERE lower(name)=lower(v_name) FOR UPDATE;
 IF FOUND THEN
  v_id:=v_existing.id;
  IF v_existing.is_active THEN v_changed:=false;
  ELSE UPDATE public.food_categories SET name=v_name,is_active=true,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_id; v_event:='FOOD_CATEGORY_REACTIVATED'; END IF;
 ELSE
  v_id:=gen_random_uuid(); v_created:=true; v_event:='FOOD_CATEGORY_CREATED';
  INSERT INTO public.food_categories(id,name,is_active,updated_at) VALUES(v_id,v_name,true,now() AT TIME ZONE 'UTC');
 END IF;
 IF v_changed THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'FOOD_CATEGORY',v_id::text,jsonb_build_object('name',v_name,'isActive',true)); END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_food_category_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_food_category(uuid,text,jsonb) OWNER TO resident_master_food_category_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_food_category_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_food_category(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_food_category(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_food_category(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_food_category(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_food_category(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_food_category(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_food_category_executor FROM CURRENT_USER;

CREATE ROLE resident_master_product_type_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_product_type_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_product_type_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_product_type_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_product_type_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_product_type_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_product_type_executor;
CREATE POLICY resident_master_product_type_executor_actor ON public.employees FOR SELECT TO resident_master_product_type_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_product_type_executor;
GRANT SELECT (id,name,is_active,requires_food_category), INSERT (id,name,is_active,requires_food_category,updated_at), UPDATE (name,is_active,updated_at) ON public.product_types TO resident_master_product_type_executor;
CREATE FUNCTION resident_ops.save_master_product_type(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_name text; v_existing record; v_count integer;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='catalog.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS DISTINCT FROM 'create' OR p_id IS NOT NULL OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string' OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k<>'name') THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_name:=btrim(p_data->>'name'); IF length(v_name) NOT BETWEEN 1 AND 80 THEN RAISE EXCEPTION 'INVALID_NAME' USING ERRCODE='22023'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('master-product_type:'||lower(v_name),0));
 SELECT count(*) INTO v_count FROM public.product_types WHERE lower(name)=lower(v_name);
 IF v_count>1 THEN RAISE EXCEPTION 'DUPLICATE_NAME' USING ERRCODE='23505'; END IF;
 SELECT id,name,is_active INTO v_existing FROM public.product_types WHERE lower(name)=lower(v_name) FOR UPDATE;
 IF FOUND THEN
  v_id:=v_existing.id;
  IF v_existing.is_active THEN v_changed:=false;
  ELSE UPDATE public.product_types SET name=v_name,is_active=true,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_id; v_event:='PRODUCT_TYPE_REACTIVATED'; END IF;
 ELSE
  v_id:=gen_random_uuid(); v_created:=true; v_event:='PRODUCT_TYPE_CREATED';
  INSERT INTO public.product_types(id,name,is_active,requires_food_category,updated_at) VALUES(v_id,v_name,true,position('อาหาร' in lower(v_name))>0,now() AT TIME ZONE 'UTC');
 END IF;
 IF v_changed THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'PRODUCT_TYPE',v_id::text,jsonb_build_object('name',v_name,'isActive',true)); END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_product_type_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_product_type(uuid,text,jsonb) OWNER TO resident_master_product_type_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_product_type_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_product_type(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_product_type(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_product_type(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_product_type(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_product_type(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_product_type(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_product_type_executor FROM CURRENT_USER;

NOTIFY pgrst,'reload schema';
COMMIT;
