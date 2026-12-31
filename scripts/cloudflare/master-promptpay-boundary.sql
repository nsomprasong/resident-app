-- PromptPay settings only; no payment writes; full identifiers never in RPC result/audit.
BEGIN;
CREATE ROLE resident_master_promptpay_account_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_master_promptpay_account_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_master_promptpay_account_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_master_promptpay_account_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_master_promptpay_account_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_master_promptpay_account_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_master_promptpay_account_executor;
CREATE POLICY resident_master_promptpay_account_executor_actor ON public.employees FOR SELECT TO resident_master_promptpay_account_executor USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_master_promptpay_account_executor;
GRANT SELECT (id,display_name,id_type,identifier,account_name,bank_name,notes,is_active,is_primary,updated_at),INSERT (id,display_name,id_type,identifier,account_name,bank_name,notes,is_active,is_primary,created_by_id,updated_by_id,updated_at),UPDATE (display_name,id_type,identifier,account_name,bank_name,notes,is_active,is_primary,updated_by_id,updated_at) ON public.promptpay_accounts TO resident_master_promptpay_account_executor;
GRANT SELECT (promptpay_account_id) ON public.payments TO resident_master_promptpay_account_executor;
CREATE FUNCTION resident_ops.save_master_promptpay_account(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_id uuid; v_created boolean:=false; v_changed boolean:=true; v_event text;
 v_old record; v_display_name text; v_id_type public."PromptPayIdType"; v_identifier text; v_account_name text; v_bank_name text; v_notes text; v_is_active boolean; v_is_primary boolean; v_local text; v_mask text; v_count integer; v_demoted uuid;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='payment.promptpay_settings.manage';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('create','update') OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR (p_action='create') IS DISTINCT FROM (p_id IS NULL) OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_data) k WHERE k NOT IN ('displayName','idType','identifier','accountName','bankName','notes','isActive','isPrimary')) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='update' AND p_data='{}'::jsonb THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='create' AND NOT (p_data ?& ARRAY['displayName','idType','identifier','accountName']) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;

 PERFORM pg_advisory_xact_lock(hashtextextended('master-promptpay-account',0));
 IF p_action='create' THEN v_id:=gen_random_uuid(); v_created:=true;
 ELSE
  SELECT id,display_name,id_type,identifier,account_name,bank_name,notes,is_active,is_primary,updated_at INTO v_old FROM public.promptpay_accounts WHERE id=p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  v_id:=p_id;
 END IF;
 IF p_data ? 'displayName' THEN
 IF jsonb_typeof(p_data->'displayName') IS DISTINCT FROM 'string' OR length(btrim(p_data->>'displayName')) NOT BETWEEN 1 AND 120 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_display_name:=btrim(p_data->>'displayName');
 ELSIF p_action='create' THEN v_display_name:=NULL; ELSE v_display_name:=v_old.display_name; END IF;
 IF p_data ? 'accountName' THEN
 IF jsonb_typeof(p_data->'accountName') IS DISTINCT FROM 'string' OR length(btrim(p_data->>'accountName')) NOT BETWEEN 1 AND 160 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_account_name:=btrim(p_data->>'accountName');
 ELSIF p_action='create' THEN v_account_name:=NULL; ELSE v_account_name:=v_old.account_name; END IF;
 IF p_data ? 'idType' THEN
 IF jsonb_typeof(p_data->'idType') IS DISTINCT FROM 'string' OR p_data->>'idType' NOT IN ('PHONE','NATIONAL_ID_OR_TAX_ID','EWALLET') THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_id_type:=(p_data->>'idType')::public."PromptPayIdType";
 ELSIF p_action='create' THEN v_id_type:=NULL; ELSE v_id_type:=v_old.id_type; END IF;
 IF p_data ? 'identifier' THEN
 IF jsonb_typeof(p_data->'identifier') IS DISTINCT FROM 'string' OR length(p_data->>'identifier') NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_identifier:=regexp_replace(p_data->>'identifier','[[:space:]-]','','g');
 ELSIF p_action='create' THEN v_identifier:=NULL; ELSE v_identifier:=v_old.identifier; END IF;
 IF p_data ? 'isActive' THEN
 IF jsonb_typeof(p_data->'isActive') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_is_active:=(p_data->>'isActive')::boolean;
 ELSIF p_action='create' THEN v_is_active:=true; ELSE v_is_active:=v_old.is_active; END IF;
 IF p_data ? 'isPrimary' THEN
 IF jsonb_typeof(p_data->'isPrimary') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_is_primary:=(p_data->>'isPrimary')::boolean;
 ELSIF p_action='create' THEN v_is_primary:=false; ELSE v_is_primary:=v_old.is_primary; END IF;

 IF p_data ? 'bankName' THEN
  IF p_data->'bankName'='null'::jsonb THEN v_bank_name:=NULL;
  ELSIF jsonb_typeof(p_data->'bankName')='string' AND length(p_data->>'bankName')<=500 THEN v_bank_name:=nullif(btrim(p_data->>'bankName'),'');
  ELSE RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 ELSIF p_action='create' THEN v_bank_name:=NULL; ELSE v_bank_name:=v_old.bank_name; END IF;
 IF p_data ? 'notes' THEN
  IF p_data->'notes'='null'::jsonb THEN v_notes:=NULL;
  ELSIF jsonb_typeof(p_data->'notes')='string' AND length(p_data->>'notes')<=8000 THEN v_notes:=nullif(btrim(p_data->>'notes'),'');
  ELSE RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 ELSIF p_action='create' THEN v_notes:=NULL; ELSE v_notes:=v_old.notes; END IF;
 -- Validate the final type/identifier pair, including partial updates, without logging the identifier.
 v_local:=CASE WHEN left(v_identifier,2)='66' THEN '0'||substr(v_identifier,3) ELSE v_identifier END;
 IF v_id_type='PHONE' AND v_local ~ '^0[0-9]{8,9}$' THEN v_mask:=left(v_local,3)||'-XXX-'||right(v_local,4);
 ELSIF v_id_type='NATIONAL_ID_OR_TAX_ID' AND v_identifier ~ '^[0-9]{13}$' THEN v_mask:=left(v_identifier,1)||'-XXXX-XXXXX-'||right(v_identifier,2);
 ELSIF v_id_type='EWALLET' AND v_identifier ~ '^[0-9]{15}$' THEN v_mask:=left(v_identifier,4)||'…'||right(v_identifier,4);
 ELSE RAISE EXCEPTION 'INVALID_IDENTIFIER' USING ERRCODE='22023'; END IF;
 IF NOT v_is_active THEN v_is_primary:=false; END IF;
 IF v_is_active AND v_is_primary THEN
  FOR v_demoted IN UPDATE public.promptpay_accounts SET is_primary=false,updated_by_id=v_actor,updated_at=greatest(now() AT TIME ZONE 'UTC',updated_at+interval '1 millisecond') WHERE is_active AND is_primary AND id<>v_id RETURNING id LOOP
   INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,'PROMPTPAY_ACCOUNT_PRIMARY_CLEARED','PROMPTPAY_ACCOUNT',v_demoted::text,jsonb_build_object('isPrimary',false));
  END LOOP;
 END IF;
 IF v_created THEN
  INSERT INTO public.promptpay_accounts(id,display_name,id_type,identifier,account_name,bank_name,notes,is_active,is_primary,created_by_id,updated_by_id,updated_at) VALUES(v_id,v_display_name,v_id_type,v_identifier,v_account_name,v_bank_name,v_notes,v_is_active,v_is_primary,v_actor,v_actor,now() AT TIME ZONE 'UTC');
  v_event:='PROMPTPAY_ACCOUNT_CREATED';
 ELSIF v_display_name IS DISTINCT FROM v_old.display_name OR v_id_type IS DISTINCT FROM v_old.id_type OR v_identifier IS DISTINCT FROM v_old.identifier OR v_account_name IS DISTINCT FROM v_old.account_name OR v_bank_name IS DISTINCT FROM v_old.bank_name OR v_notes IS DISTINCT FROM v_old.notes OR v_is_active IS DISTINCT FROM v_old.is_active OR v_is_primary IS DISTINCT FROM v_old.is_primary THEN
  UPDATE public.promptpay_accounts SET display_name=v_display_name,id_type=v_id_type,identifier=v_identifier,account_name=v_account_name,bank_name=v_bank_name,notes=v_notes,is_active=v_is_active,is_primary=v_is_primary,updated_by_id=v_actor,updated_at=greatest(now() AT TIME ZONE 'UTC',v_old.updated_at+interval '1 millisecond') WHERE id=v_id;
  v_event:='PROMPTPAY_ACCOUNT_UPDATED';
 ELSE v_changed:=false; END IF;
 IF v_changed THEN
  SELECT count(*) INTO v_count FROM public.payments WHERE promptpay_account_id=v_id;
  IF NOT v_created THEN IF v_old.is_active AND NOT v_is_active AND v_count>0 THEN INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,'PROMPTPAY_ACCOUNT_DEACTIVATE_WITH_PAYMENTS','PROMPTPAY_ACCOUNT',v_id::text,jsonb_build_object('displayName',v_display_name,'paymentCount',v_count)); END IF; END IF;
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) VALUES(v_actor,v_auth_id,v_event,'PROMPTPAY_ACCOUNT',v_id::text,jsonb_build_object('displayName',v_display_name,'idType',v_id_type,'isActive',v_is_active,'isPrimary',v_is_primary,'identifierMasked',v_mask));
 END IF;
 RETURN jsonb_build_object('id',v_id,'created',v_created,'changed',v_changed);
END;
$fn$;
GRANT resident_master_promptpay_account_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_master_promptpay_account(uuid,text,jsonb) OWNER TO resident_master_promptpay_account_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_master_promptpay_account_executor;
REVOKE ALL ON FUNCTION resident_ops.save_master_promptpay_account(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_master_promptpay_account(uuid,text,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_master_promptpay_account(p_id uuid,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Master operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_master_promptpay_account(p_id,p_action,p_data);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_master_promptpay_account(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_master_promptpay_account(uuid,text,jsonb) TO authenticated;
REVOKE resident_master_promptpay_account_executor FROM CURRENT_USER;


COMMIT;
