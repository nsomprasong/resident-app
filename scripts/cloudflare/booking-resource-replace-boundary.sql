-- Booking resource replacement only. The owner cannot delete bookings, rooms, rafts, payment or charge records.
BEGIN;
CREATE ROLE resident_resource_replace_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_resource_replace_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_resource_replace_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch)
  ON public.employees TO resident_resource_replace_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_resource_replace_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_resource_replace_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_resource_replace_executor;
CREATE POLICY resident_resource_replace_actor_lookup ON public.employees FOR SELECT TO resident_resource_replace_executor
  USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,check_in,check_out,tour_group_id) ON public.bookings TO resident_resource_replace_executor;
GRANT SELECT (id,booking_id,room_id,rate,is_extra), INSERT (id,booking_id,room_id,rate,is_extra), UPDATE (is_extra)
 ON public.booking_rooms TO resident_resource_replace_executor;
GRANT SELECT (id,booking_id,raft_id,rate,is_extra), INSERT (id,booking_id,raft_id,rate,is_extra), UPDATE (is_extra)
 ON public.booking_rafts TO resident_resource_replace_executor;
-- DELETE is limited to assignment links, never the booked resource or booking.
GRANT DELETE ON public.booking_rooms,public.booking_rafts TO resident_resource_replace_executor;
GRANT SELECT (id,number,status,room_type_id), UPDATE (status,updated_at) ON public.rooms TO resident_resource_replace_executor;
GRANT SELECT (id,base_price) ON public.room_types TO resident_resource_replace_executor;
GRANT SELECT (id,number,name,status,base_price) ON public.rafts TO resident_resource_replace_executor;
GRANT SELECT (inspection_id), INSERT (id,booking_id,type,description,amount) ON public.charges TO resident_resource_replace_executor;
-- UPDATE(updated_at) is required for a row lock; this function does not modify inspection history.
GRANT SELECT (id,booking_room_id,status,notes,completed_at,completed_by_id), INSERT (id,booking_room_id,status,created_at,updated_at), UPDATE (updated_at)
 ON public.room_inspections TO resident_resource_replace_executor;
GRANT SELECT (inspection_id) ON public.inspection_items TO resident_resource_replace_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 ON public.audit_logs TO resident_resource_replace_executor;

CREATE FUNCTION resident_ops.replace_booking_resources(p_booking_id uuid,p_rooms jsonb,p_rafts jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE
  v_claims jsonb := coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
  v_auth_id uuid := nullif(v_claims->>'sub','')::uuid;
  v_epoch text := coalesce(v_claims->'app_metadata'->>'session_epoch','0');
  v_actor_id uuid;
  v_status public."BookingStatus";
  v_start date;
  v_end date;
  v_group boolean;
  v_nights integer;
  v_room_ids uuid[];
  v_raft_ids uuid[];
  v_add_rooms uuid[];
  v_add_rafts uuid[];
  v_remove_rooms uuid[];
  v_remove_rafts uuid[];
  v_key text;
  v_conflict text;
  v_item record;
  v_extra_count integer;
  v_total numeric;
  v_flag_changes integer:=0;
  v_result jsonb;
BEGIN
  IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated'
    OR coalesce(v_claims->>'is_anonymous','false') <> 'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN
    RAISE EXCEPTION 'Resource change is not authorized' USING ERRCODE='42501';
  END IF;
  SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
      AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='resource.manage';
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Resource change is not authorized' USING ERRCODE='42501'; END IF;
  IF p_booking_id IS NULL OR jsonb_typeof(p_rooms) IS DISTINCT FROM 'array' OR jsonb_typeof(p_rafts) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'NOT_FOUND_RESOURCE' USING ERRCODE='22023';
  END IF;
  IF jsonb_array_length(p_rooms)+jsonb_array_length(p_rafts)=0
    OR EXISTS(SELECT 1 FROM (SELECT value FROM jsonb_array_elements(p_rooms) UNION ALL SELECT value FROM jsonb_array_elements(p_rafts)) x
       WHERE jsonb_typeof(value) IS DISTINCT FROM 'object' OR jsonb_typeof(value->'id') IS DISTINCT FROM 'string'
         OR jsonb_typeof(value->'isExtra') IS DISTINCT FROM 'boolean') THEN
    RAISE EXCEPTION 'NOT_FOUND_RESOURCE' USING ERRCODE='22023';
  END IF;
  SELECT coalesce(array_agg(id),'{}'::uuid[]) INTO v_room_ids FROM jsonb_to_recordset(p_rooms) x(id uuid,"isExtra" boolean);
  SELECT coalesce(array_agg(id),'{}'::uuid[]) INTO v_raft_ids FROM jsonb_to_recordset(p_rafts) x(id uuid,"isExtra" boolean);
  IF cardinality(v_room_ids)<>(SELECT count(DISTINCT id) FROM unnest(v_room_ids) id)
    OR cardinality(v_raft_ids)<>(SELECT count(DISTINCT id) FROM unnest(v_raft_ids) id) THEN
    RAISE EXCEPTION 'NOT_FOUND_RESOURCE' USING ERRCODE='22023';
  END IF;

  -- Serialize same-booking financial/resource/lifecycle operations first,
  -- then lock the union of original and requested resources in one sorted pass.
  PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
  SELECT status,check_in,check_out,tour_group_id IS NOT NULL INTO v_status,v_start,v_end,v_group
    FROM public.bookings WHERE id=p_booking_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  IF v_status IN ('CHECKED_OUT','CANCELLED') THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
  FOR v_key IN SELECT key FROM (
    SELECT 'booking-room:'||id::text AS key FROM unnest(v_room_ids) id
    UNION SELECT 'booking-raft:'||id::text FROM unnest(v_raft_ids) id
    UNION SELECT 'booking-room:'||room_id::text FROM public.booking_rooms WHERE booking_id=p_booking_id
    UNION SELECT 'booking-raft:'||raft_id::text FROM public.booking_rafts WHERE booking_id=p_booking_id
  ) keys ORDER BY key LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended(v_key,0));
  END LOOP;

  SELECT coalesce(array_agg(room_id),'{}'::uuid[]) INTO v_remove_rooms FROM public.booking_rooms
    WHERE booking_id=p_booking_id AND NOT(room_id=ANY(v_room_ids));
  SELECT coalesce(array_agg(raft_id),'{}'::uuid[]) INTO v_remove_rafts FROM public.booking_rafts
    WHERE booking_id=p_booking_id AND NOT(raft_id=ANY(v_raft_ids));
  SELECT coalesce(array_agg(x.resource_id),'{}'::uuid[]) INTO v_add_rooms FROM unnest(v_room_ids) x(resource_id)
    WHERE NOT EXISTS(SELECT 1 FROM public.booking_rooms br WHERE br.booking_id=p_booking_id AND br.room_id=x.resource_id);
  SELECT coalesce(array_agg(x.resource_id),'{}'::uuid[]) INTO v_add_rafts FROM unnest(v_raft_ids) x(resource_id)
    WHERE NOT EXISTS(SELECT 1 FROM public.booking_rafts br WHERE br.booking_id=p_booking_id AND br.raft_id=x.resource_id);
  IF (SELECT count(*) FROM public.rooms WHERE id=ANY(v_add_rooms))<>cardinality(v_add_rooms)
    OR (SELECT count(*) FROM public.rafts WHERE id=ANY(v_add_rafts))<>cardinality(v_add_rafts) THEN
    RAISE EXCEPTION 'NOT_FOUND_RESOURCE' USING ERRCODE='22023';
  END IF;
  IF EXISTS(SELECT 1 FROM public.rooms WHERE id=ANY(v_add_rooms) AND status NOT IN ('AVAILABLE','OCCUPIED','CLEANING')) THEN
    RAISE EXCEPTION 'ROOM_NOT_AVAILABLE' USING ERRCODE='22023';
  END IF;
  IF EXISTS(SELECT 1 FROM public.rafts WHERE id=ANY(v_add_rafts) AND status<>'AVAILABLE') THEN
    RAISE EXCEPTION 'RAFT_NOT_AVAILABLE' USING ERRCODE='22023';
  END IF;
  SELECT r.number INTO v_conflict FROM public.booking_rooms br JOIN public.bookings b ON b.id=br.booking_id
    JOIN public.rooms r ON r.id=br.room_id WHERE br.room_id=ANY(v_add_rooms) AND b.id<>p_booking_id
    AND b.status IN ('PENDING','CONFIRMED','CHECKED_IN') AND b.check_in<v_end AND b.check_out>v_start ORDER BY r.number LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION 'ROOM_CONFLICT:%',v_conflict USING ERRCODE='22023'; END IF;
  SELECT r.number INTO v_conflict FROM public.booking_rafts br JOIN public.bookings b ON b.id=br.booking_id
    JOIN public.rafts r ON r.id=br.raft_id WHERE br.raft_id=ANY(v_add_rafts) AND b.id<>p_booking_id
    AND b.status IN ('PENDING','CONFIRMED','CHECKED_IN') AND b.check_in<v_end AND b.check_out>v_start ORDER BY r.number LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION 'RAFT_CONFLICT:%',v_conflict USING ERRCODE='22023'; END IF;

  -- A removal may cascade into an empty PENDING inspection. Lock the parent
  -- assignment, then inspection before checking history, so concurrent
  -- FK inserts and inspection updates cannot be lost by that cascade.
  PERFORM br.id FROM public.booking_rooms br WHERE br.booking_id=p_booking_id AND br.room_id=ANY(v_remove_rooms) ORDER BY br.id FOR UPDATE;
  PERFORM ri.id FROM public.room_inspections ri JOIN public.booking_rooms br ON br.id=ri.booking_room_id
    WHERE br.booking_id=p_booking_id AND br.room_id=ANY(v_remove_rooms) ORDER BY ri.id FOR UPDATE OF ri;
  IF EXISTS(SELECT 1 FROM public.room_inspections ri JOIN public.booking_rooms br ON br.id=ri.booking_room_id
    WHERE br.booking_id=p_booking_id AND br.room_id=ANY(v_remove_rooms)
      AND (ri.status<>'PENDING' OR ri.notes IS NOT NULL OR ri.completed_at IS NOT NULL OR ri.completed_by_id IS NOT NULL
        OR EXISTS(SELECT 1 FROM public.inspection_items ii WHERE ii.inspection_id=ri.id)
        OR EXISTS(SELECT 1 FROM public.charges c WHERE c.inspection_id=ri.id))) THEN
    RAISE EXCEPTION 'INSPECTION_HISTORY' USING ERRCODE='22023';
  END IF;

  v_nights:=greatest(1,v_end-v_start);
  -- Keep the financial ledger append-only: use saved assignment rate for
  -- removals and group flag adjustments; use the current catalog for additions.
  INSERT INTO public.charges(id,booking_id,type,description,amount)
    SELECT gen_random_uuid(),p_booking_id,'ROOM','ลบห้อง '||r.number,-br.rate*v_nights
    FROM public.booking_rooms br JOIN public.rooms r ON r.id=br.room_id
    WHERE br.booking_id=p_booking_id AND br.room_id=ANY(v_remove_rooms) AND (NOT v_group OR br.is_extra) AND br.rate>0;
  INSERT INTO public.charges(id,booking_id,type,description,amount)
    SELECT gen_random_uuid(),p_booking_id,'RAFT','ลบแพ '||r.name,-br.rate*v_nights
    FROM public.booking_rafts br JOIN public.rafts r ON r.id=br.raft_id
    WHERE br.booking_id=p_booking_id AND br.raft_id=ANY(v_remove_rafts) AND (NOT v_group OR br.is_extra) AND br.rate>0;
  DELETE FROM public.booking_rooms WHERE booking_id=p_booking_id AND room_id=ANY(v_remove_rooms);
  DELETE FROM public.booking_rafts WHERE booking_id=p_booking_id AND raft_id=ANY(v_remove_rafts);
  IF v_status='CHECKED_IN' THEN
    UPDATE public.rooms r SET status='AVAILABLE',updated_at=now()
    WHERE r.id=ANY(v_remove_rooms) AND r.status='OCCUPIED'
      AND NOT EXISTS(SELECT 1 FROM public.booking_rooms br JOIN public.bookings b ON b.id=br.booking_id
        WHERE br.room_id=r.id AND b.id<>p_booking_id AND b.status='CHECKED_IN');
  END IF;

  -- Solo resources are already billed regardless of is_extra. Retain stored
  -- flags on existing solo assignments to avoid recharging original rooms.
  IF v_group THEN
    FOR v_item IN SELECT br.id,br.rate,r.number,x."isExtra" AS next_extra FROM public.booking_rooms br
      JOIN public.rooms r ON r.id=br.room_id JOIN jsonb_to_recordset(p_rooms) x(id uuid,"isExtra" boolean) ON r.id=x.id
      WHERE br.booking_id=p_booking_id AND br.is_extra IS DISTINCT FROM x."isExtra"
    LOOP
      UPDATE public.booking_rooms SET is_extra=v_item.next_extra WHERE id=v_item.id AND booking_id=p_booking_id;
      INSERT INTO public.charges(id,booking_id,type,description,amount)
        VALUES(gen_random_uuid(),p_booking_id,'ROOM',
          CASE WHEN v_item.next_extra THEN 'คิดเพิ่มห้อง '||v_item.number||' · '||v_nights||' คืน' ELSE 'ย้ายห้อง '||v_item.number||' เข้าแพ็กเกจเหมา' END,
          v_item.rate*v_nights*CASE WHEN v_item.next_extra THEN 1 ELSE -1 END);
      v_flag_changes:=v_flag_changes+1;
    END LOOP;
    FOR v_item IN SELECT br.id,br.rate,r.name,x."isExtra" AS next_extra FROM public.booking_rafts br
      JOIN public.rafts r ON r.id=br.raft_id JOIN jsonb_to_recordset(p_rafts) x(id uuid,"isExtra" boolean) ON r.id=x.id
      WHERE br.booking_id=p_booking_id AND br.is_extra IS DISTINCT FROM x."isExtra"
    LOOP
      UPDATE public.booking_rafts SET is_extra=v_item.next_extra WHERE id=v_item.id AND booking_id=p_booking_id;
      INSERT INTO public.charges(id,booking_id,type,description,amount)
        VALUES(gen_random_uuid(),p_booking_id,'RAFT',
          CASE WHEN v_item.next_extra THEN 'คิดเพิ่มแพ '||v_item.name||' · '||v_nights||' คืน' ELSE 'ย้ายแพ '||v_item.name||' เข้าแพ็กเกจเหมา' END,
          v_item.rate*v_nights*CASE WHEN v_item.next_extra THEN 1 ELSE -1 END);
      v_flag_changes:=v_flag_changes+1;
    END LOOP;
  END IF;

  INSERT INTO public.booking_rooms(id,booking_id,room_id,rate,is_extra)
    SELECT gen_random_uuid(),p_booking_id,r.id,t.base_price,NOT v_group OR x."isExtra"
    FROM public.rooms r JOIN public.room_types t ON t.id=r.room_type_id
    JOIN jsonb_to_recordset(p_rooms) x(id uuid,"isExtra" boolean) ON r.id=x.id WHERE r.id=ANY(v_add_rooms);
  SELECT count(*),sum(rate)*v_nights INTO v_extra_count,v_total FROM public.booking_rooms
    WHERE booking_id=p_booking_id AND room_id=ANY(v_add_rooms) AND is_extra;
  IF v_extra_count>0 THEN
    INSERT INTO public.charges(id,booking_id,type,description,amount)
      VALUES(gen_random_uuid(),p_booking_id,'ROOM','เพิ่มห้องพักคิดเพิ่ม '||v_extra_count||' ห้อง · '||v_nights||' คืน',v_total);
  END IF;
  IF v_status='CHECKED_IN' THEN
    UPDATE public.rooms SET status='OCCUPIED',updated_at=now() WHERE id=ANY(v_add_rooms);
    INSERT INTO public.room_inspections(id,booking_room_id,status,created_at,updated_at)
      SELECT gen_random_uuid(),id,'PENDING',now(),now() FROM public.booking_rooms
      WHERE booking_id=p_booking_id AND room_id=ANY(v_add_rooms);
  END IF;
  INSERT INTO public.booking_rafts(id,booking_id,raft_id,rate,is_extra)
    SELECT gen_random_uuid(),p_booking_id,r.id,r.base_price,NOT v_group OR x."isExtra"
    FROM public.rafts r JOIN jsonb_to_recordset(p_rafts) x(id uuid,"isExtra" boolean) ON r.id=x.id WHERE r.id=ANY(v_add_rafts);
  SELECT count(*),sum(rate)*v_nights INTO v_extra_count,v_total FROM public.booking_rafts
    WHERE booking_id=p_booking_id AND raft_id=ANY(v_add_rafts) AND is_extra;
  IF v_extra_count>0 THEN
    INSERT INTO public.charges(id,booking_id,type,description,amount)
      VALUES(gen_random_uuid(),p_booking_id,'RAFT','เพิ่มแพคิดเพิ่ม '||v_extra_count||' หลัง · '||v_nights||' คืน',v_total);
  END IF;

  v_result:=jsonb_build_object('removedRooms',cardinality(v_remove_rooms),'addedRooms',cardinality(v_add_rooms),
    'removedRafts',cardinality(v_remove_rafts),'addedRafts',cardinality(v_add_rafts),'pricingFlagChanges',v_flag_changes);
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
    VALUES(v_actor_id,v_auth_id,'BOOKING_RESOURCES_UPDATED','BOOKING',p_booking_id::text,v_result);
  RETURN v_result;
END;
$fn$;
GRANT resident_resource_replace_executor TO CURRENT_USER WITH SET TRUE;
ALTER FUNCTION resident_ops.replace_booking_resources(uuid,jsonb,jsonb) OWNER TO resident_resource_replace_executor;
REVOKE SET OPTION FOR resident_resource_replace_executor FROM CURRENT_USER;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_resource_replace_executor;
REVOKE ALL ON FUNCTION resident_ops.replace_booking_resources(uuid,jsonb,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.replace_booking_resources(uuid,jsonb,jsonb) TO authenticated;

CREATE FUNCTION public.resident_replace_booking_resources(p_booking_id uuid,p_rooms jsonb,p_rafts jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = '' AS $fn$
DECLARE v_uid uuid:=auth.uid();
BEGIN
  IF v_uid IS NULL OR v_uid::text IS DISTINCT FROM auth.jwt()->>'sub' THEN
    RAISE EXCEPTION 'Resource change is not authorized' USING ERRCODE='42501';
  END IF;
  RETURN resident_ops.replace_booking_resources(p_booking_id,p_rooms,p_rafts);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_replace_booking_resources(uuid,jsonb,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_replace_booking_resources(uuid,jsonb,jsonb) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
