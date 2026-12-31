-- Save/clear a group's editable food template only; never alter actual orders or bills.
BEGIN;
CREATE ROLE resident_group_food_set_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE,CREATE ON SCHEMA resident_ops TO resident_group_food_set_executor;
GRANT USAGE ON SCHEMA public TO resident_group_food_set_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_group_food_set_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_group_food_set_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_group_food_set_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_group_food_set_executor;
CREATE POLICY resident_group_food_set_executor_actor ON public.employees FOR SELECT TO resident_group_food_set_executor
 USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,name) ON public.tour_groups TO resident_group_food_set_executor;
GRANT SELECT (id) ON public.food_sets TO resident_group_food_set_executor;
GRANT SELECT (id,is_active) ON public.products TO resident_group_food_set_executor;
GRANT SELECT (id,tour_group_id,source_food_set_id,name), INSERT (id,tour_group_id,source_food_set_id,name,updated_at),
 UPDATE (source_food_set_id,name,updated_at),DELETE ON public.tour_group_food_sets TO resident_group_food_set_executor;
GRANT SELECT (tour_group_food_set_id,product_id,custom_name,custom_unit_price,quantity,is_extra,option_note),
 INSERT (id,tour_group_food_set_id,product_id,custom_name,custom_unit_price,quantity,is_extra,option_note,updated_at),DELETE
 ON public.tour_group_food_set_items TO resident_group_food_set_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_group_food_set_executor;
CREATE FUNCTION resident_ops.change_tour_group_food_set(p_group_id uuid,p_clear boolean,p_name text,p_source_id uuid,p_items jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_group_name text; v_existing record; v_set_id uuid; v_item jsonb; v_row record;
 v_product uuid; v_products uuid[]:='{}'; v_name text; v_price numeric; v_qty numeric;
 v_items jsonb:='[]'::jsonb; v_old_items jsonb; v_new_items jsonb;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false'
 OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Order operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id
 JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
 AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='order.write';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Order operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_group_id IS NULL OR p_clear IS NULL THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('tour-group-food-set:'||p_group_id::text,0));
 SELECT name INTO v_group_name FROM public.tour_groups WHERE id=p_group_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 SELECT id,name,source_food_set_id INTO v_existing FROM public.tour_group_food_sets WHERE tour_group_id=p_group_id;
 v_set_id:=v_existing.id;
 IF p_clear THEN
  IF p_name IS NOT NULL OR p_source_id IS NOT NULL OR p_items IS NOT NULL THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  IF v_set_id IS NULL THEN RETURN jsonb_build_object('ok',true); END IF;
  DELETE FROM public.tour_group_food_sets WHERE id=v_set_id AND tour_group_id=p_group_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'SET_CHANGED' USING ERRCODE='22023'; END IF;
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
  VALUES(v_actor,v_auth_id,'TOUR_GROUP_FOOD_SET_CLEARED','TOUR_GROUP_FOOD_SET',v_set_id::text,jsonb_build_object('tourGroupId',p_group_id,'name',v_existing.name));
  RETURN jsonb_build_object('ok',true);
 END IF;
 IF length(coalesce(btrim(p_name),'')) NOT BETWEEN 1 AND 500 OR jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_source_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.food_sets WHERE id=p_source_id) THEN RAISE EXCEPTION 'SOURCE_NOT_FOUND' USING ERRCODE='22023'; END IF;
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
  IF jsonb_typeof(v_item)<>'object' OR jsonb_typeof(v_item->'quantity') IS DISTINCT FROM 'number'
    OR jsonb_typeof(v_item->'isExtra') IS DISTINCT FROM 'boolean'
    OR coalesce(jsonb_typeof(v_item->'optionNote'),'null') NOT IN ('null','string')
    OR length(coalesce(v_item->>'optionNote',''))>5000
    OR coalesce(jsonb_typeof(v_item->'productId'),'null') NOT IN ('null','string')
  THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  v_qty:=(v_item->>'quantity')::numeric;
  IF v_qty<>trunc(v_qty) OR v_qty NOT BETWEEN 1 AND 2147483647 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  v_product:=nullif(v_item->>'productId','')::uuid; v_price:=NULL; v_name:=NULL;
  IF v_product IS NOT NULL THEN
   IF v_product=ANY(v_products) THEN RAISE EXCEPTION 'DUPLICATE_PRODUCT' USING ERRCODE='22023'; END IF;
   v_products:=array_append(v_products,v_product);
   IF NOT EXISTS(SELECT 1 FROM public.products WHERE id=v_product AND is_active) THEN RAISE EXCEPTION 'PRODUCT_UNAVAILABLE' USING ERRCODE='22023'; END IF;
  ELSE
   IF jsonb_typeof(v_item->'customName') IS DISTINCT FROM 'string' OR length(btrim(v_item->>'customName')) NOT BETWEEN 1 AND 500
    OR jsonb_typeof(v_item->'customUnitPrice') IS DISTINCT FROM 'number' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
   v_name:=btrim(v_item->>'customName'); v_price:=(v_item->>'customUnitPrice')::numeric;
   IF v_price NOT BETWEEN 0 AND 99999999.99 OR v_price<>round(v_price,2) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  END IF;
  v_items:=v_items||jsonb_build_array(jsonb_build_object('productId',v_product,'customName',v_name,'customUnitPrice',v_price,'quantity',v_qty,
   'isExtra',(v_item->>'isExtra')::boolean,'optionNote',nullif(btrim(v_item->>'optionNote'),'')));
 END LOOP;
 IF v_set_id IS NOT NULL THEN
  SELECT coalesce(jsonb_agg(j ORDER BY j),'[]'::jsonb) INTO v_old_items FROM
   (SELECT jsonb_build_object('productId',product_id,'customName',custom_name,'customUnitPrice',custom_unit_price,'quantity',quantity,'isExtra',is_extra,'optionNote',option_note) AS j FROM public.tour_group_food_set_items WHERE tour_group_food_set_id=v_set_id) x;
  SELECT jsonb_agg(value ORDER BY value) INTO v_new_items FROM jsonb_array_elements(v_items);
  IF v_existing.name=btrim(p_name) AND v_existing.source_food_set_id IS NOT DISTINCT FROM p_source_id AND v_old_items=v_new_items THEN RETURN jsonb_build_object('id',v_set_id); END IF;
  UPDATE public.tour_group_food_sets SET name=btrim(p_name),source_food_set_id=p_source_id,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_set_id AND tour_group_id=p_group_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'SET_CHANGED' USING ERRCODE='22023'; END IF;
  DELETE FROM public.tour_group_food_set_items WHERE tour_group_food_set_id=v_set_id;
 ELSE
  v_set_id:=gen_random_uuid();
  INSERT INTO public.tour_group_food_sets(id,tour_group_id,source_food_set_id,name,updated_at) VALUES(v_set_id,p_group_id,p_source_id,btrim(p_name),now() AT TIME ZONE 'UTC');
 END IF;
 FOR v_row IN SELECT * FROM jsonb_to_recordset(v_items) AS x("productId" uuid,"customName" text,"customUnitPrice" numeric,quantity int,"isExtra" boolean,"optionNote" text) LOOP
  INSERT INTO public.tour_group_food_set_items(id,tour_group_food_set_id,product_id,custom_name,custom_unit_price,quantity,is_extra,option_note,updated_at)
  VALUES(gen_random_uuid(),v_set_id,v_row."productId",v_row."customName",v_row."customUnitPrice",v_row.quantity,v_row."isExtra",v_row."optionNote",now() AT TIME ZONE 'UTC');
 END LOOP;
 INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 VALUES(v_actor,v_auth_id,'TOUR_GROUP_FOOD_SET_SAVED','TOUR_GROUP_FOOD_SET',v_set_id::text,jsonb_build_object('tourGroupId',p_group_id,'tourGroupName',v_group_name,'name',btrim(p_name),'itemCount',jsonb_array_length(v_items)));
 RETURN jsonb_build_object('id',v_set_id);
END;
$fn$;
GRANT resident_group_food_set_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.change_tour_group_food_set(uuid,boolean,text,uuid,jsonb) OWNER TO resident_group_food_set_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_group_food_set_executor;
REVOKE ALL ON FUNCTION resident_ops.change_tour_group_food_set(uuid,boolean,text,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.change_tour_group_food_set(uuid,boolean,text,uuid,jsonb) TO authenticated;
CREATE FUNCTION public.resident_change_tour_group_food_set(p_group_id uuid,p_clear boolean,p_name text,p_source_id uuid,p_items jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Order operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.change_tour_group_food_set(p_group_id,p_clear,p_name,p_source_id,p_items);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_change_tour_group_food_set(uuid,boolean,text,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_change_tour_group_food_set(uuid,boolean,text,uuid,jsonb) TO authenticated;
REVOKE resident_group_food_set_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
