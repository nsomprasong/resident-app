-- Resource additions for an existing booking; no deletion, booking modification or payment grants.
BEGIN;
CREATE ROLE resident_booking_resource_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_booking_resource_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_booking_resource_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch)
  ON public.employees TO resident_booking_resource_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_booking_resource_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_booking_resource_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_booking_resource_executor;
CREATE POLICY resident_booking_resource_actor_lookup ON public.employees FOR SELECT TO resident_booking_resource_executor
  USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,check_in,check_out) ON public.bookings TO resident_booking_resource_executor;
GRANT SELECT (id,booking_id,room_id,rate), INSERT (id,booking_id,room_id,rate,is_extra)
 ON public.booking_rooms TO resident_booking_resource_executor;
GRANT SELECT (booking_id,raft_id,rate), INSERT (id,booking_id,raft_id,rate,is_extra)
 ON public.booking_rafts TO resident_booking_resource_executor;
GRANT SELECT (id,number,status,room_type_id), UPDATE (status,updated_at) ON public.rooms TO resident_booking_resource_executor;
GRANT SELECT (id,base_price) ON public.room_types TO resident_booking_resource_executor;
GRANT SELECT (id,number,status,base_price) ON public.rafts TO resident_booking_resource_executor;
GRANT INSERT (id,booking_id,type,description,amount) ON public.charges TO resident_booking_resource_executor;
GRANT INSERT (id,booking_room_id,status,created_at,updated_at) ON public.room_inspections TO resident_booking_resource_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 ON public.audit_logs TO resident_booking_resource_executor;

CREATE FUNCTION resident_ops.add_booking_resources(p_booking_id uuid,p_room_ids uuid[],p_raft_ids uuid[])
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE
  v_claims jsonb := coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
  v_auth_id uuid := nullif(v_claims->>'sub','')::uuid;
  v_epoch text := coalesce(v_claims->'app_metadata'->>'session_epoch','0');
  v_actor_id uuid;
  v_status public."BookingStatus";
  v_check_in date;
  v_check_out date;
  v_nights integer;
  v_room_count integer;
  v_raft_count integer;
  v_key text;
  v_conflict text;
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
  IF p_booking_id IS NULL OR p_room_ids IS NULL OR p_raft_ids IS NULL
    OR cardinality(p_room_ids)+cardinality(p_raft_ids)=0
    OR array_position(p_room_ids,NULL) IS NOT NULL OR array_position(p_raft_ids,NULL) IS NOT NULL
    OR cardinality(p_room_ids)<>(SELECT count(DISTINCT id) FROM unnest(p_room_ids) id)
    OR cardinality(p_raft_ids)<>(SELECT count(DISTINCT id) FROM unnest(p_raft_ids) id) THEN
    RAISE EXCEPTION 'NOT_FOUND_RESOURCE' USING ERRCODE='22023';
  END IF;

  -- Match lifecycle and financial lock order; the resource keys match the
  -- existing date-range booking code. All validation happens under the locks.
  PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
  FOR v_key IN SELECT key FROM (
      SELECT 'booking-room:'||id::text AS key FROM unnest(p_room_ids) id
      UNION SELECT 'booking-raft:'||id::text FROM unnest(p_raft_ids) id
    ) keys ORDER BY key
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended(v_key,0));
  END LOOP;
  SELECT status,check_in,check_out INTO v_status,v_check_in,v_check_out FROM public.bookings WHERE id=p_booking_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  IF v_status IN ('CHECKED_OUT','CANCELLED') THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
  IF EXISTS (SELECT 1 FROM public.booking_rooms WHERE booking_id=p_booking_id AND room_id=ANY(p_room_ids))
    OR EXISTS (SELECT 1 FROM public.booking_rafts WHERE booking_id=p_booking_id AND raft_id=ANY(p_raft_ids)) THEN
    RAISE EXCEPTION 'ALREADY_ADDED' USING ERRCODE='22023';
  END IF;
  SELECT count(*) INTO v_room_count FROM public.rooms WHERE id=ANY(p_room_ids);
  SELECT count(*) INTO v_raft_count FROM public.rafts WHERE id=ANY(p_raft_ids);
  IF v_room_count<>cardinality(p_room_ids) OR v_raft_count<>cardinality(p_raft_ids) THEN
    RAISE EXCEPTION 'NOT_FOUND_RESOURCE' USING ERRCODE='22023';
  END IF;
  IF EXISTS (SELECT 1 FROM public.rooms WHERE id=ANY(p_room_ids) AND status NOT IN ('AVAILABLE','OCCUPIED','CLEANING')) THEN
    RAISE EXCEPTION 'ROOM_NOT_AVAILABLE' USING ERRCODE='22023';
  END IF;
  IF EXISTS (SELECT 1 FROM public.rafts WHERE id=ANY(p_raft_ids) AND status<>'AVAILABLE') THEN
    RAISE EXCEPTION 'RAFT_NOT_AVAILABLE' USING ERRCODE='22023';
  END IF;
  SELECT r.number INTO v_conflict FROM public.booking_rooms br JOIN public.bookings b ON b.id=br.booking_id
    JOIN public.rooms r ON r.id=br.room_id WHERE br.room_id=ANY(p_room_ids) AND b.id<>p_booking_id
    AND b.status IN ('PENDING','CONFIRMED','CHECKED_IN') AND b.check_in<v_check_out AND b.check_out>v_check_in ORDER BY r.number LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION 'ROOM_CONFLICT:%',v_conflict USING ERRCODE='22023'; END IF;
  SELECT r.number INTO v_conflict FROM public.booking_rafts br JOIN public.bookings b ON b.id=br.booking_id
    JOIN public.rafts r ON r.id=br.raft_id WHERE br.raft_id=ANY(p_raft_ids) AND b.id<>p_booking_id
    AND b.status IN ('PENDING','CONFIRMED','CHECKED_IN') AND b.check_in<v_check_out AND b.check_out>v_check_in ORDER BY r.number LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION 'RAFT_CONFLICT:%',v_conflict USING ERRCODE='22023'; END IF;

  v_nights:=greatest(1,v_check_out-v_check_in);
  IF v_room_count>0 THEN
    INSERT INTO public.booking_rooms(id,booking_id,room_id,rate,is_extra)
      SELECT gen_random_uuid(),p_booking_id,r.id,t.base_price,true FROM public.rooms r
      JOIN public.room_types t ON t.id=r.room_type_id WHERE r.id=ANY(p_room_ids);
    INSERT INTO public.charges(id,booking_id,type,description,amount)
      SELECT gen_random_uuid(),p_booking_id,'ROOM','เพิ่มห้องพัก '||v_room_count||' ห้อง · '||v_nights||' คืน',sum(rate)*v_nights
      FROM public.booking_rooms WHERE booking_id=p_booking_id AND room_id=ANY(p_room_ids);
    IF v_status='CHECKED_IN' THEN
      UPDATE public.rooms SET status='OCCUPIED',updated_at=now() WHERE id=ANY(p_room_ids);
      INSERT INTO public.room_inspections(id,booking_room_id,status,created_at,updated_at)
        SELECT gen_random_uuid(),id,'PENDING',now(),now() FROM public.booking_rooms WHERE booking_id=p_booking_id AND room_id=ANY(p_room_ids);
    END IF;
  END IF;
  IF v_raft_count>0 THEN
    INSERT INTO public.booking_rafts(id,booking_id,raft_id,rate,is_extra)
      SELECT gen_random_uuid(),p_booking_id,id,base_price,true FROM public.rafts WHERE id=ANY(p_raft_ids);
    INSERT INTO public.charges(id,booking_id,type,description,amount)
      SELECT gen_random_uuid(),p_booking_id,'RAFT','เพิ่มแพ '||v_raft_count||' หลัง · '||v_nights||' คืน',sum(rate)*v_nights
      FROM public.booking_rafts WHERE booking_id=p_booking_id AND raft_id=ANY(p_raft_ids);
  END IF;
  v_result:=jsonb_build_object('roomCount',v_room_count,'raftCount',v_raft_count,'nights',v_nights);
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
    VALUES(v_actor_id,v_auth_id,'BOOKING_RESOURCES_ADDED','BOOKING',p_booking_id::text,v_result);
  RETURN v_result;
END;
$fn$;
GRANT resident_booking_resource_executor TO CURRENT_USER WITH SET TRUE;
ALTER FUNCTION resident_ops.add_booking_resources(uuid,uuid[],uuid[]) OWNER TO resident_booking_resource_executor;
REVOKE SET OPTION FOR resident_booking_resource_executor FROM CURRENT_USER;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_booking_resource_executor;
REVOKE ALL ON FUNCTION resident_ops.add_booking_resources(uuid,uuid[],uuid[]) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.add_booking_resources(uuid,uuid[],uuid[]) TO authenticated;

CREATE FUNCTION public.resident_add_booking_resources(p_booking_id uuid,p_room_ids uuid[],p_raft_ids uuid[])
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = '' AS $fn$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL OR v_uid::text IS DISTINCT FROM auth.jwt()->>'sub' THEN
    RAISE EXCEPTION 'Resource change is not authorized' USING ERRCODE='42501';
  END IF;
  RETURN resident_ops.add_booking_resources(p_booking_id,p_room_ids,p_raft_ids);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_add_booking_resources(uuid,uuid[],uuid[]) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_add_booking_resources(uuid,uuid[],uuid[]) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
