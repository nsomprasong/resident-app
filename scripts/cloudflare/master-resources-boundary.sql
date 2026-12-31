-- Separate room-type, room and raft mutation roles; no direct authenticated writes.
BEGIN;
CREATE ROLE resident_master_room_type_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_room_type_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_room_type_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_room_type_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_room_type_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_room_type_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_room_type_executor;
CREATE POLICY resident_master_room_type_executor_actor ON public.employees FOR SELECT TO resident_master_room_type_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_room_type_executor;
GRANT SELECT (id,name,description,base_price,capacity,bed_type,is_active),INSERT (id,name,description,base_price,capacity,bed_type,is_active,updated_at), UPDATE (name,description,base_price,capacity,bed_type,is_active,updated_at) ON public.room_types TO resident_master_room_type_executor;
GRANT DELETE ON public.room_types TO resident_master_room_type_executor;
GRANT SELECT (room_type_id) ON public.rooms TO resident_master_room_type_executor;
CREATE FUNCTION resident_ops.save_master_room_type(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_old record; v_name text; v_description text; v_base_price numeric; v_capacity integer; v_bed_type text; v_is_active boolean; 
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='settings.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('create','update','delete') OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR (p_action='create') IS DISTINCT FROM (p_id IS NULL) OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k NOT IN ('name','description','basePrice','capacity','bedType','isActive')) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='update' AND p_data='{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='create' AND NOT (p_data ?& ARRAY['name','basePrice','capacity']) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action<>'create' THEN
 SELECT id,name,description,base_price,capacity,bed_type,is_active INTO v_old FROM public.room_types WHERE id=p_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 v_id:=p_id;
 ELSE v_id:=gen_random_uuid(); v_created:=true; END IF;
 IF p_action='delete' THEN
 IF p_data<>'{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF EXISTS(SELECT 1 FROM public.rooms WHERE room_type_id=v_id) THEN RAISE EXCEPTION 'ROOM_TYPE_IN_USE' USING ERRCODE='22023'; END IF;
 DELETE FROM public.room_types WHERE id=v_id;
 INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,'ROOM_TYPE_DELETED','ROOM_TYPE',v_id::text,jsonb_build_object('name',v_old.name,'capacity',v_old.capacity,'bedType',v_old.bed_type));
 RETURN jsonb_build_object('id',v_id,'created',false,'changed',true); END IF;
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
 IF p_data ? 'basePrice' THEN
 IF jsonb_typeof(p_data->'basePrice') IS DISTINCT FROM 'number' OR (p_data->>'basePrice')::numeric NOT BETWEEN 0 AND 99999999.99 OR (p_data->>'basePrice')::numeric<>round((p_data->>'basePrice')::numeric,2) THEN RAISE EXCEPTION 'INVALID_BASE_PRICE' USING ERRCODE='22023'; END IF;
 v_base_price:=(p_data->>'basePrice')::numeric;
 ELSIF p_action='create' THEN v_base_price:=NULL; ELSE v_base_price:=v_old.base_price; END IF;
 IF p_data ? 'capacity' THEN
 IF jsonb_typeof(p_data->'capacity') IS DISTINCT FROM 'number' OR (p_data->>'capacity')::numeric NOT BETWEEN 1 AND 2147483647 OR (p_data->>'capacity')::numeric<>trunc((p_data->>'capacity')::numeric) THEN RAISE EXCEPTION 'INVALID_CAPACITY' USING ERRCODE='22023'; END IF;
 v_capacity:=(p_data->>'capacity')::numeric::integer;
 ELSIF p_action='create' THEN v_capacity:=NULL; ELSE v_capacity:=v_old.capacity; END IF;
 IF p_data ? 'bedType' THEN
 IF p_data->'bedType'='null'::jsonb THEN v_bed_type:=NULL; ELSE
 IF jsonb_typeof(p_data->'bedType') IS DISTINCT FROM 'string' OR p_data->>'bedType' NOT IN ('เตียงเดี่ยว','เตียงคู่','3 เตียง','4 เตียง','บ้านรวมพัก') THEN RAISE EXCEPTION 'INVALID_BED_TYPE' USING ERRCODE='22023'; END IF;
 v_bed_type:=btrim(p_data->>'bedType');
 END IF;
 ELSIF p_action='create' THEN v_bed_type:=NULL; ELSE v_bed_type:=v_old.bed_type; END IF;
 IF p_data ? 'isActive' THEN
 IF jsonb_typeof(p_data->'isActive') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_IS_ACTIVE' USING ERRCODE='22023'; END IF;
 v_is_active:=(p_data->>'isActive')::boolean;
 ELSIF p_action='create' THEN v_is_active:=true; ELSE v_is_active:=v_old.is_active; END IF;
 IF p_action='create' THEN v_is_active:=true; END IF;
 IF p_action='create' THEN
 INSERT INTO public.room_types(id,name,description,base_price,capacity,bed_type,is_active,updated_at) VALUES(v_id,v_name,v_description,v_base_price,v_capacity,v_bed_type,v_is_active,now() AT TIME ZONE 'UTC'); v_event:='ROOM_TYPE_CREATED';
 ELSIF v_name IS DISTINCT FROM v_old.name OR v_description IS DISTINCT FROM v_old.description OR v_base_price IS DISTINCT FROM v_old.base_price OR v_capacity IS DISTINCT FROM v_old.capacity OR v_bed_type IS DISTINCT FROM v_old.bed_type OR v_is_active IS DISTINCT FROM v_old.is_active THEN UPDATE public.room_types SET name=v_name,description=v_description,base_price=v_base_price,capacity=v_capacity,bed_type=v_bed_type,is_active=v_is_active,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_id; v_event:='ROOM_TYPE_UPDATED';
 ELSE v_changed:=false; END IF;
 IF v_changed THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'ROOM_TYPE',v_id::text,jsonb_build_object('name',v_name,'basePrice',v_base_price,'isActive',v_is_active)); END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_room_type_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_room_type(uuid,text,jsonb) OWNER TO resident_master_room_type_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_room_type_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_room_type(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_room_type(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_room_type(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_room_type(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_room_type(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_room_type(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_room_type_executor FROM CURRENT_USER;

CREATE ROLE resident_master_room_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_room_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_room_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_room_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_room_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_room_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_room_executor;
CREATE POLICY resident_master_room_executor_actor ON public.employees FOR SELECT TO resident_master_room_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_room_executor;
GRANT SELECT (id,number,zone_id,room_type_id,floor,status),INSERT (id,number,zone_id,room_type_id,floor,status,updated_at), UPDATE (number,zone_id,room_type_id,floor,status,updated_at) ON public.rooms TO resident_master_room_executor;
GRANT SELECT (id,is_active) ON public.zones,public.room_types TO resident_master_room_executor;
GRANT SELECT (id,room_id,booking_id) ON public.booking_rooms TO resident_master_room_executor;
GRANT SELECT (id,status,closed_at) ON public.bookings TO resident_master_room_executor;
GRANT SELECT (booking_room_id,status) ON public.room_inspections TO resident_master_room_executor;
CREATE FUNCTION resident_ops.save_master_room(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_old record; v_number text; v_zone_id uuid; v_room_type_id uuid; v_floor integer; v_status public."RoomStatus"; 
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='resource.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('create','update') OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR (p_action='create') IS DISTINCT FROM (p_id IS NULL) OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k NOT IN ('number','zoneId','roomTypeId','floor','status')) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='update' AND p_data='{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='create' AND NOT (p_data ?& ARRAY['number','zoneId','roomTypeId']) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action<>'create' THEN
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-room:'||p_id::text,0));
 SELECT id,number,zone_id,room_type_id,floor,status INTO v_old FROM public.rooms WHERE id=p_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 v_id:=p_id;
 ELSE v_id:=gen_random_uuid(); v_created:=true; END IF;
 IF p_data ? 'number' THEN
 IF jsonb_typeof(p_data->'number') IS DISTINCT FROM 'string' OR length(btrim(p_data->>'number')) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'INVALID_NUMBER' USING ERRCODE='22023'; END IF;
 v_number:=btrim(p_data->>'number');
 ELSIF p_action='create' THEN v_number:=NULL; ELSE v_number:=v_old.number; END IF;
 IF p_data ? 'zoneId' THEN
 IF jsonb_typeof(p_data->'zoneId') IS DISTINCT FROM 'string' OR p_data->>'zoneId' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN RAISE EXCEPTION 'INVALID_ZONE_ID' USING ERRCODE='22023'; END IF;
 v_zone_id:=(p_data->>'zoneId')::uuid;
 ELSIF p_action='create' THEN v_zone_id:=NULL; ELSE v_zone_id:=v_old.zone_id; END IF;
 IF p_data ? 'roomTypeId' THEN
 IF jsonb_typeof(p_data->'roomTypeId') IS DISTINCT FROM 'string' OR p_data->>'roomTypeId' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' THEN RAISE EXCEPTION 'INVALID_ROOM_TYPE_ID' USING ERRCODE='22023'; END IF;
 v_room_type_id:=(p_data->>'roomTypeId')::uuid;
 ELSIF p_action='create' THEN v_room_type_id:=NULL; ELSE v_room_type_id:=v_old.room_type_id; END IF;
 IF p_data ? 'floor' THEN
 IF p_data->'floor'='null'::jsonb THEN v_floor:=NULL; ELSE
 IF jsonb_typeof(p_data->'floor') IS DISTINCT FROM 'number' OR (p_data->>'floor')::numeric NOT BETWEEN -2147483648 AND 2147483647 OR (p_data->>'floor')::numeric<>trunc((p_data->>'floor')::numeric) THEN RAISE EXCEPTION 'INVALID_FLOOR' USING ERRCODE='22023'; END IF;
 v_floor:=(p_data->>'floor')::numeric::integer;
 END IF;
 ELSIF p_action='create' THEN v_floor:=NULL; ELSE v_floor:=v_old.floor; END IF;
 IF p_data ? 'status' THEN
 IF jsonb_typeof(p_data->'status') IS DISTINCT FROM 'string' OR p_data->>'status' NOT IN ('AVAILABLE','OCCUPIED','CLEANING','MAINTENANCE') THEN RAISE EXCEPTION 'INVALID_STATUS' USING ERRCODE='22023'; END IF;
 v_status:=(p_data->>'status')::public."RoomStatus";
 ELSIF p_action='create' THEN v_status:='AVAILABLE'::public."RoomStatus"; ELSE v_status:=v_old.status; END IF;
 IF p_action='create' OR p_data ? 'zoneId' OR p_data ? 'roomTypeId' THEN
 IF NOT EXISTS(SELECT 1 FROM public.zones WHERE id=v_zone_id AND is_active) THEN RAISE EXCEPTION 'INVALID_ZONE' USING ERRCODE='22023'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.room_types WHERE id=v_room_type_id AND is_active) THEN RAISE EXCEPTION 'INVALID_ROOM_TYPE' USING ERRCODE='22023'; END IF;
 END IF;
 IF p_action='update' THEN
 IF p_data ? 'status' AND v_status IS DISTINCT FROM v_old.status THEN
 IF v_status<>'OCCUPIED' AND EXISTS(SELECT 1 FROM public.booking_rooms br JOIN public.bookings b ON b.id=br.booking_id WHERE br.room_id=p_id AND b.status='CHECKED_IN') THEN RAISE EXCEPTION 'ROOM_OCCUPIED' USING ERRCODE='22023'; END IF;
 IF v_status='AVAILABLE' AND EXISTS(SELECT 1 FROM public.booking_rooms br JOIN public.bookings b ON b.id=br.booking_id LEFT JOIN public.room_inspections ri ON ri.booking_room_id=br.id WHERE br.room_id=p_id AND b.status='CHECKED_OUT' AND b.closed_at IS NULL AND (ri.booking_room_id IS NULL OR ri.status<>'COMPLETED')) THEN RAISE EXCEPTION 'ROOM_INSPECTION_PENDING' USING ERRCODE='22023'; END IF;
 END IF; END IF;
 IF p_action='create' THEN
 INSERT INTO public.rooms(id,number,zone_id,room_type_id,floor,status,updated_at) VALUES(v_id,v_number,v_zone_id,v_room_type_id,v_floor,v_status,now() AT TIME ZONE 'UTC'); v_event:='ROOM_CREATED';
 ELSIF v_number IS DISTINCT FROM v_old.number OR v_zone_id IS DISTINCT FROM v_old.zone_id OR v_room_type_id IS DISTINCT FROM v_old.room_type_id OR v_floor IS DISTINCT FROM v_old.floor OR v_status IS DISTINCT FROM v_old.status THEN UPDATE public.rooms SET number=v_number,zone_id=v_zone_id,room_type_id=v_room_type_id,floor=v_floor,status=v_status,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_id; v_event:='ROOM_UPDATED';
 ELSE v_changed:=false; END IF;
 IF v_changed THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'ROOM',v_id::text,jsonb_build_object('number',v_number,'zoneId',v_zone_id,'roomTypeId',v_room_type_id,'status',v_status)); END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_room_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_room(uuid,text,jsonb) OWNER TO resident_master_room_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_room_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_room(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_room(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_room(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_room(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_room(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_room(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_room_executor FROM CURRENT_USER;

CREATE ROLE resident_master_raft_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_raft_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_raft_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_raft_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_raft_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_raft_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_raft_executor;
CREATE POLICY resident_master_raft_executor_actor ON public.employees FOR SELECT TO resident_master_raft_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_raft_executor;
GRANT SELECT (id,number,name,capacity,base_price,status),INSERT (id,number,name,capacity,base_price,status,updated_at), UPDATE (number,name,capacity,base_price,status,updated_at) ON public.rafts TO resident_master_raft_executor;

CREATE FUNCTION resident_ops.save_master_raft(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_old record; v_number text; v_name text; v_capacity integer; v_base_price numeric; v_status public."RaftStatus"; 
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='resource.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('create','update') OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR (p_action='create') IS DISTINCT FROM (p_id IS NULL) OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k NOT IN ('number','name','capacity','basePrice','status')) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='update' AND p_data='{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='create' AND NOT (p_data ?& ARRAY['number','name','capacity','basePrice']) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action<>'create' THEN
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-raft:'||p_id::text,0));
 SELECT id,number,name,capacity,base_price,status INTO v_old FROM public.rafts WHERE id=p_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 v_id:=p_id;
 ELSE v_id:=gen_random_uuid(); v_created:=true; END IF;
 IF p_data ? 'number' THEN
 IF jsonb_typeof(p_data->'number') IS DISTINCT FROM 'string' OR length(btrim(p_data->>'number')) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'INVALID_NUMBER' USING ERRCODE='22023'; END IF;
 v_number:=btrim(p_data->>'number');
 ELSIF p_action='create' THEN v_number:=NULL; ELSE v_number:=v_old.number; END IF;
 IF p_data ? 'name' THEN
 IF jsonb_typeof(p_data->'name') IS DISTINCT FROM 'string' OR length(btrim(p_data->>'name')) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'INVALID_NAME' USING ERRCODE='22023'; END IF;
 v_name:=btrim(p_data->>'name');
 ELSIF p_action='create' THEN v_name:=NULL; ELSE v_name:=v_old.name; END IF;
 IF p_data ? 'capacity' THEN
 IF jsonb_typeof(p_data->'capacity') IS DISTINCT FROM 'number' OR (p_data->>'capacity')::numeric NOT BETWEEN 1 AND 2147483647 OR (p_data->>'capacity')::numeric<>trunc((p_data->>'capacity')::numeric) THEN RAISE EXCEPTION 'INVALID_CAPACITY' USING ERRCODE='22023'; END IF;
 v_capacity:=(p_data->>'capacity')::numeric::integer;
 ELSIF p_action='create' THEN v_capacity:=NULL; ELSE v_capacity:=v_old.capacity; END IF;
 IF p_data ? 'basePrice' THEN
 IF jsonb_typeof(p_data->'basePrice') IS DISTINCT FROM 'number' OR (p_data->>'basePrice')::numeric NOT BETWEEN 0 AND 99999999.99 OR (p_data->>'basePrice')::numeric<>round((p_data->>'basePrice')::numeric,2) THEN RAISE EXCEPTION 'INVALID_BASE_PRICE' USING ERRCODE='22023'; END IF;
 v_base_price:=(p_data->>'basePrice')::numeric;
 ELSIF p_action='create' THEN v_base_price:=NULL; ELSE v_base_price:=v_old.base_price; END IF;
 IF p_data ? 'status' THEN
 IF jsonb_typeof(p_data->'status') IS DISTINCT FROM 'string' OR p_data->>'status' NOT IN ('AVAILABLE','MAINTENANCE') THEN RAISE EXCEPTION 'INVALID_STATUS' USING ERRCODE='22023'; END IF;
 v_status:=(p_data->>'status')::public."RaftStatus";
 ELSIF p_action='create' THEN v_status:='AVAILABLE'::public."RaftStatus"; ELSE v_status:=v_old.status; END IF;
 IF p_action='create' THEN
 INSERT INTO public.rafts(id,number,name,capacity,base_price,status,updated_at) VALUES(v_id,v_number,v_name,v_capacity,v_base_price,v_status,now() AT TIME ZONE 'UTC'); v_event:='RAFT_CREATED';
 ELSIF v_number IS DISTINCT FROM v_old.number OR v_name IS DISTINCT FROM v_old.name OR v_capacity IS DISTINCT FROM v_old.capacity OR v_base_price IS DISTINCT FROM v_old.base_price OR v_status IS DISTINCT FROM v_old.status THEN UPDATE public.rafts SET number=v_number,name=v_name,capacity=v_capacity,base_price=v_base_price,status=v_status,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_id; v_event:='RAFT_UPDATED';
 ELSE v_changed:=false; END IF;
 IF v_changed THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'RAFT',v_id::text,jsonb_build_object('number',v_number,'name',v_name,'basePrice',v_base_price,'status',v_status)); END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_raft_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_raft(uuid,text,jsonb) OWNER TO resident_master_raft_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_raft_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_raft(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_raft(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_raft(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_raft(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_raft(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_raft(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_raft_executor FROM CURRENT_USER;

NOTIFY pgrst,'reload schema';
COMMIT;
