-- Separate catalog, booking and payment channel permission boundaries.
BEGIN;
CREATE ROLE resident_master_food_set_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_food_set_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_food_set_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_food_set_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_food_set_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_food_set_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_food_set_executor;
CREATE POLICY resident_master_food_set_executor_actor ON public.employees FOR SELECT TO resident_master_food_set_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_food_set_executor;
GRANT SELECT (id,name,description,is_active),INSERT (id,name,description,is_active,updated_at),UPDATE (name,description,is_active,updated_at),DELETE ON public.food_sets TO resident_master_food_set_executor;
GRANT SELECT (food_set_id,product_id,quantity,sort_order,require_options),INSERT (id,food_set_id,product_id,quantity,sort_order,require_options,updated_at),DELETE ON public.food_set_items TO resident_master_food_set_executor;
GRANT SELECT (id,is_active) ON public.products TO resident_master_food_set_executor;
CREATE FUNCTION resident_ops.save_master_food_set(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_old record; v_name text; v_description text; v_is_active boolean; v_item jsonb; v_items jsonb; v_previous jsonb; v_count integer; v_items_changed boolean:=false;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='catalog.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('create','update','delete') OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR (p_action='create') IS DISTINCT FROM (p_id IS NULL) OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k NOT IN ('name','description','isActive','items')) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='update' AND p_data='{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='create' AND NOT (p_data ?& ARRAY['name','items']) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;

 IF p_action<>'create' THEN
  PERFORM pg_advisory_xact_lock(hashtextextended('master-food-set:'||p_id::text,0));
  SELECT id,name,description,is_active INTO v_old FROM public.food_sets WHERE id=p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  v_id:=p_id;
 ELSE v_id:=gen_random_uuid(); v_created:=true; END IF;
 IF p_action='delete' THEN
  IF p_data<>'{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  DELETE FROM public.food_sets WHERE id=v_id;
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,'FOOD_SET_DELETED','FOOD_SET',v_id::text,jsonb_build_object('name',v_old.name));
  RETURN jsonb_build_object('id',v_id,'created',false,'changed',true);
 END IF;
 IF p_data ? 'name' THEN
 IF jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string' OR length(btrim(p_data->>'name')) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_name:=btrim(p_data->>'name');
 ELSIF p_action='create' THEN v_name:=NULL; ELSE v_name:=v_old.name; END IF;

 IF p_data ? 'description' THEN
  IF p_data->'description'='null'::jsonb THEN v_description:=NULL;
  ELSIF jsonb_typeof(p_data->'description')='string' AND length(p_data->>'description')<=8000 THEN v_description:=nullif(btrim(p_data->>'description'),'');
  ELSE RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 ELSIF p_action='create' THEN v_description:=NULL; ELSE v_description:=v_old.description; END IF;
 IF p_data ? 'isActive' THEN
 IF jsonb_typeof(p_data->'isActive') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_is_active:=(p_data->>'isActive')::boolean;
 ELSIF p_action='create' THEN v_is_active:=true; ELSE v_is_active:=v_old.is_active; END IF;

 SELECT coalesce(jsonb_agg(jsonb_build_object('productId',product_id,'quantity',quantity,'sortOrder',sort_order,'requireOptions',require_options) ORDER BY product_id),'[]'::jsonb) INTO v_previous FROM public.food_set_items WHERE food_set_id=v_id;
 IF p_data ? 'items' THEN
  IF jsonb_typeof(p_data->'items') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'INVALID_ITEMS' USING ERRCODE='22023'; END IF;
  IF jsonb_array_length(p_data->'items') NOT BETWEEN 1 AND 1000 THEN RAISE EXCEPTION 'INVALID_ITEMS' USING ERRCODE='22023'; END IF;
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_data->'items') LOOP
   IF jsonb_typeof(v_item) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'INVALID_ITEMS' USING ERRCODE='22023'; END IF;
   IF NOT (v_item ?& ARRAY['productId','quantity','sortOrder','requireOptions']) OR EXISTS(SELECT 1 FROM jsonb_object_keys(v_item) k WHERE k NOT IN ('productId','quantity','sortOrder','requireOptions')) OR jsonb_typeof(v_item->'productId') IS DISTINCT FROM 'string' OR v_item->>'productId' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' OR jsonb_typeof(v_item->'quantity') IS DISTINCT FROM 'number' OR jsonb_typeof(v_item->'sortOrder') IS DISTINCT FROM 'number' OR jsonb_typeof(v_item->'requireOptions') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_ITEMS' USING ERRCODE='22023'; END IF;
   IF (v_item->>'quantity')::numeric NOT BETWEEN 1 AND 2147483647 OR (v_item->>'sortOrder')::numeric NOT BETWEEN 0 AND 2147483647 OR (v_item->>'quantity')::numeric<>trunc((v_item->>'quantity')::numeric) OR (v_item->>'sortOrder')::numeric<>trunc((v_item->>'sortOrder')::numeric) THEN RAISE EXCEPTION 'INVALID_ITEMS' USING ERRCODE='22023'; END IF;
   IF NOT EXISTS(SELECT 1 FROM public.products WHERE id=(v_item->>'productId')::uuid AND is_active) THEN RAISE EXCEPTION 'INVALID_ITEMS' USING ERRCODE='22023'; END IF;
  END LOOP;
  SELECT count(DISTINCT (i->>'productId')::uuid),jsonb_agg(jsonb_build_object('productId',(i->>'productId')::uuid,'quantity',(i->>'quantity')::numeric::integer,'sortOrder',(i->>'sortOrder')::numeric::integer,'requireOptions',(i->>'requireOptions')::boolean) ORDER BY (i->>'productId')::uuid) INTO v_count,v_items FROM jsonb_array_elements(p_data->'items') i;
  IF v_count<>jsonb_array_length(p_data->'items') THEN RAISE EXCEPTION 'INVALID_ITEMS' USING ERRCODE='22023'; END IF;
  v_items_changed:=v_items IS DISTINCT FROM v_previous;
 ELSE v_items:=v_previous; END IF;
 IF p_action='create' THEN
  INSERT INTO public.food_sets(id,name,description,is_active,updated_at) VALUES(v_id,v_name,v_description,v_is_active,now() AT TIME ZONE 'UTC');
  v_event:='FOOD_SET_CREATED';
 ELSIF v_items_changed OR v_name IS DISTINCT FROM v_old.name OR v_description IS DISTINCT FROM v_old.description OR v_is_active IS DISTINCT FROM v_old.is_active THEN
  UPDATE public.food_sets SET name=v_name,description=v_description,is_active=v_is_active,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_id; v_event:='FOOD_SET_UPDATED';
 ELSE v_changed:=false; END IF;
 IF v_items_changed THEN
  DELETE FROM public.food_set_items WHERE food_set_id=v_id;
  INSERT INTO public.food_set_items(id,food_set_id,product_id,quantity,sort_order,require_options,updated_at)
   SELECT gen_random_uuid(),v_id,(i->>'productId')::uuid,(i->>'quantity')::integer,(i->>'sortOrder')::integer,(i->>'requireOptions')::boolean,now() AT TIME ZONE 'UTC' FROM jsonb_array_elements(v_items) i;
 END IF;
 IF v_changed THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'FOOD_SET',v_id::text,jsonb_build_object('name',v_name,'isActive',v_is_active,'itemCount',jsonb_array_length(v_items))); END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_food_set_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_food_set(uuid,text,jsonb) OWNER TO resident_master_food_set_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_food_set_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_food_set(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_food_set(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_food_set(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_food_set(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_food_set(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_food_set(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_food_set_executor FROM CURRENT_USER;

CREATE ROLE resident_master_payment_channel_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_payment_channel_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_payment_channel_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_payment_channel_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_payment_channel_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_payment_channel_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_payment_channel_executor;
CREATE POLICY resident_master_payment_channel_executor_actor ON public.employees FOR SELECT TO resident_master_payment_channel_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_payment_channel_executor;
GRANT SELECT (id,name,method,is_active),INSERT (id,name,method,is_active,updated_at),UPDATE (name,method,is_active,updated_at) ON public.payment_channels TO resident_master_payment_channel_executor;
GRANT SELECT (channel_id) ON public.payments TO resident_master_payment_channel_executor;
CREATE FUNCTION resident_ops.save_master_payment_channel(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_old record; v_name text; v_method public."PaymentMethod"; v_is_active boolean; v_count integer;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='payment_channel.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('create','update') OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR (p_action='create') IS DISTINCT FROM (p_id IS NULL) OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k NOT IN ('name','method','isActive')) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='update' AND p_data='{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='create' AND NOT (p_data ?& ARRAY['name','method']) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;

 PERFORM pg_advisory_xact_lock(hashtextextended('master-payment-channel',0));
 IF p_action='create' THEN
  SELECT id,name,method,is_active INTO v_old FROM public.payment_channels WHERE name=btrim(p_data->>'name') FOR UPDATE;
  IF FOUND THEN v_id:=v_old.id; ELSE v_id:=gen_random_uuid(); v_created:=true; END IF;
 ELSE
  SELECT id,name,method,is_active INTO v_old FROM public.payment_channels WHERE id=p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  v_id:=p_id;
 END IF;
 IF p_data ? 'name' THEN
 IF jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string' OR length(btrim(p_data->>'name')) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_name:=btrim(p_data->>'name');
 ELSIF p_action='create' THEN v_name:=NULL; ELSE v_name:=v_old.name; END IF;
 IF p_data ? 'method' THEN
 IF jsonb_typeof(p_data->'method') IS DISTINCT FROM 'string' OR p_data->>'method' NOT IN ('CASH','PROMPTPAY','PROMPTPAY_QR','TRANSFER','CARD','ROOM_CHARGE') THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_method:=(p_data->>'method')::public."PaymentMethod";
 ELSIF p_action='create' THEN v_method:=NULL; ELSE v_method:=v_old.method; END IF;
 IF p_data ? 'isActive' THEN
 IF jsonb_typeof(p_data->'isActive') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_is_active:=(p_data->>'isActive')::boolean;
 ELSIF p_action='create' THEN v_is_active:=true; ELSE v_is_active:=v_old.is_active; END IF;

 IF p_action='create' THEN v_is_active:=true; END IF;
 IF v_created THEN
  INSERT INTO public.payment_channels(id,name,method,is_active,updated_at) VALUES(v_id,v_name,v_method,v_is_active,now() AT TIME ZONE 'UTC');
  v_event:='PAYMENT_CHANNEL_UPSERTED';
 ELSIF v_name IS DISTINCT FROM v_old.name OR v_method IS DISTINCT FROM v_old.method OR v_is_active IS DISTINCT FROM v_old.is_active THEN
  UPDATE public.payment_channels SET name=v_name,method=v_method,is_active=v_is_active,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_id;
  v_event:=CASE WHEN p_action='create' THEN 'PAYMENT_CHANNEL_UPSERTED' ELSE 'PAYMENT_CHANNEL_UPDATED' END;
 ELSE v_changed:=false; END IF;
 IF v_changed THEN
  SELECT count(*) INTO v_count FROM public.payments WHERE channel_id=v_id;
  IF NOT v_created AND v_old.is_active AND NOT v_is_active AND v_count>0 THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,'PAYMENT_CHANNEL_DEACTIVATE_WITH_PAYMENTS','PAYMENT_CHANNEL',v_id::text,jsonb_build_object('name',v_name,'paymentCount',v_count)); END IF;
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'PAYMENT_CHANNEL',v_id::text,jsonb_build_object('name',v_name,'method',v_method,'isActive',v_is_active,'paymentCount',v_count));
 END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_payment_channel_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_payment_channel(uuid,text,jsonb) OWNER TO resident_master_payment_channel_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_payment_channel_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_payment_channel(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_payment_channel(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_payment_channel(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_payment_channel(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_payment_channel(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_payment_channel(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_payment_channel_executor FROM CURRENT_USER;

CREATE ROLE resident_master_charge_template_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_charge_template_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_charge_template_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_charge_template_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_charge_template_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_charge_template_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_charge_template_executor;
CREATE POLICY resident_master_charge_template_executor_actor ON public.employees FOR SELECT TO resident_master_charge_template_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_charge_template_executor;
GRANT SELECT (id,name,type,default_amount,is_active,sort_order),INSERT (id,name,type,default_amount,is_active,sort_order,updated_at),UPDATE (name,type,default_amount,is_active,updated_at) ON public.booking_charge_templates TO resident_master_charge_template_executor;
CREATE FUNCTION resident_ops.save_master_charge_template(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_old record; v_name text; v_type public."ChargeType"; v_default_amount numeric; v_is_active boolean;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='booking.write';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('create','update','delete') OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR (p_action='create') IS DISTINCT FROM (p_id IS NULL) OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k NOT IN ('name','type','defaultAmount','isActive')) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='update' AND p_data='{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='create' AND NOT (p_data ?& ARRAY['name','type','defaultAmount','isActive']) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;

 PERFORM pg_advisory_xact_lock(hashtextextended('master-charge-template',0));
 IF p_action='create' THEN
  SELECT id,name,type,default_amount,is_active,sort_order INTO v_old FROM public.booking_charge_templates WHERE name=btrim(p_data->>'name') FOR UPDATE;
  IF FOUND THEN v_id:=v_old.id; ELSE v_id:=gen_random_uuid(); v_created:=true; END IF;
 ELSE
  SELECT id,name,type,default_amount,is_active,sort_order INTO v_old FROM public.booking_charge_templates WHERE id=p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  v_id:=p_id;
 END IF;
 IF p_action='delete' THEN
  IF p_data<>'{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  IF v_old.is_active THEN
   UPDATE public.booking_charge_templates SET is_active=false,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_id;
   INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,'BOOKING_CHARGE_TEMPLATE_DEACTIVATED','BOOKING_CHARGE_TEMPLATE',v_id::text,jsonb_build_object('name',v_old.name));
  END IF;
  RETURN jsonb_build_object('id',v_id,'created',false,'changed',v_old.is_active);
 END IF;
 IF p_data ? 'name' THEN
 IF jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string' OR length(btrim(p_data->>'name')) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_name:=btrim(p_data->>'name');
 ELSIF p_action='create' THEN v_name:=NULL; ELSE v_name:=v_old.name; END IF;
 IF p_data ? 'type' THEN
 IF jsonb_typeof(p_data->'type') IS DISTINCT FROM 'string' OR p_data->>'type' NOT IN ('ROOM','RAFT','FOOD','MINIBAR','DAMAGE','CLEANING','OTHER','SUPERMARKET') THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_type:=(p_data->>'type')::public."ChargeType";
 ELSIF p_action='create' THEN v_type:=NULL; ELSE v_type:=v_old.type; END IF;
 IF p_data ? 'defaultAmount' THEN
 IF jsonb_typeof(p_data->'defaultAmount') IS DISTINCT FROM 'number' OR (p_data->>'defaultAmount')::numeric NOT BETWEEN 0 AND 99999999.99 OR (p_data->>'defaultAmount')::numeric<>round((p_data->>'defaultAmount')::numeric,2) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_default_amount:=(p_data->>'defaultAmount')::numeric;
 ELSIF p_action='create' THEN v_default_amount:=NULL; ELSE v_default_amount:=v_old.default_amount; END IF;
 IF p_data ? 'isActive' THEN
 IF jsonb_typeof(p_data->'isActive') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_is_active:=(p_data->>'isActive')::boolean;
 ELSIF p_action='create' THEN v_is_active:=true; ELSE v_is_active:=v_old.is_active; END IF;

 IF v_created THEN
  INSERT INTO public.booking_charge_templates(id,name,type,default_amount,is_active,sort_order,updated_at) VALUES(v_id,v_name,v_type,v_default_amount,v_is_active,100,now() AT TIME ZONE 'UTC'); v_event:='BOOKING_CHARGE_TEMPLATE_CREATED';
 ELSIF v_name IS DISTINCT FROM v_old.name OR v_type IS DISTINCT FROM v_old.type OR v_default_amount IS DISTINCT FROM v_old.default_amount OR v_is_active IS DISTINCT FROM v_old.is_active THEN
  UPDATE public.booking_charge_templates SET name=v_name,type=v_type,default_amount=v_default_amount,is_active=v_is_active,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_id; v_event:='BOOKING_CHARGE_TEMPLATE_UPDATED';
 ELSE v_changed:=false; END IF;
 IF v_changed THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'BOOKING_CHARGE_TEMPLATE',v_id::text,jsonb_build_object('name',v_name,'defaultAmount',v_default_amount)); END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_charge_template_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_charge_template(uuid,text,jsonb) OWNER TO resident_master_charge_template_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_charge_template_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_charge_template(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_charge_template(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_charge_template(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_charge_template(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_charge_template(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_charge_template(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_charge_template_executor FROM CURRENT_USER;


COMMIT;
