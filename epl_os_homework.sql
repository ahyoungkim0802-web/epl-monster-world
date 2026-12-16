-- =====================================================================
-- MONSTER WORLD × EPL OS · 숙제 실시간 연동 (v2.29)
-- Supabase SQL Editor에서 한 번 실행하세요. 여러 번 실행해도 안전합니다.
--
--   · epl-os에서 세션을 저장하면 알림장의 숙제 한 줄마다 mw_missions로 미션이 배정됩니다.
--   · 학생이 몬스터월드에서 '숙제 했다!'를 누르면(요청) 선생님 승인 후 XP가 지급됩니다.
--   · epl-os는 source_ref('epl_os:<세션>:<항목>')로 진행 현황을 읽어 화면에 표시합니다.
--   · 같은 세션을 다시 저장해도 source_ref·batch_id가 같아 미션이 중복 생성되지 않습니다.
--   · 선생님이 항목을 고치거나 지우면 아직 학생이 요청하지 않은(assigned/rejected) 미션만 취소합니다.
-- =====================================================================
alter table mw_missions add column if not exists source_ref text;
create unique index if not exists mw_missions_source_ref_key on mw_missions(student_id, source_ref);

create or replace function mw_sync_homework(p_student uuid, p_session text, p_due date, p_items jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_ac uuid := mw_my_academy();
  v_xp jsonb;
  v_item jsonb;
  v_id text; v_text text; v_act text; v_xp_item int; v_ref text; v_batch uuid;
  v_keep text[] := '{}';
  v_out jsonb;
begin
  perform mw_need_teacher();
  if p_student is null or not mw_same(p_student) then
    raise exception '우리 학원 학생만 처리할 수 있습니다.';
  end if;
  if p_session is null or length(btrim(p_session)) < 1 or length(p_session) > 120 then
    raise exception '세션 번호가 올바르지 않습니다.';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 40 then
    raise exception '숙제 항목이 올바르지 않습니다.';
  end if;

  v_xp := coalesce(mw_setting(v_ac, 'activity_xp'), '{}'::jsonb);

  for v_item in select value from jsonb_array_elements(p_items) loop
    if jsonb_typeof(v_item) <> 'object' then continue; end if;
    v_id := left(btrim(coalesce(v_item ->> 'id', '')), 40);
    v_text := left(btrim(coalesce(v_item ->> 'text', '')), 200);
    if v_id = '' or v_text = '' then continue; end if;
    v_act := coalesce(nullif(btrim(coalesce(v_item ->> 'activity', '')), ''), 'homework');
    if not (v_xp ? v_act) then v_act := 'homework'; end if;
    v_xp_item := coalesce((v_xp ->> v_act)::int, 0);
    if v_xp_item < -5000 or v_xp_item > 5000 then v_xp_item := 0; end if;
    v_ref := 'epl_os:' || p_session || ':' || v_id;
    v_batch := md5(v_ref)::uuid;
    insert into mw_missions(student_id, activity, title, xp, due_date, status, batch_id, created_by, source_ref)
    values (p_student, v_act, v_text, v_xp_item, coalesce(p_due, current_date), 'assigned', v_batch, auth.uid(), v_ref)
    on conflict (student_id, source_ref) do update
      set activity = excluded.activity, title = excluded.title, xp = excluded.xp, due_date = excluded.due_date
      where mw_missions.status in ('assigned', 'rejected');
    v_keep := array_append(v_keep, v_ref);
  end loop;

  -- 이전 세션에서 아직 학생이 요청하지 않은 숙제는 정리 (요청·승인·반려된 기록은 남김)
  update mw_missions set status = 'cancelled', decided_by = auth.uid(), decided_at = now()
   where student_id = p_student and source_ref like 'epl_os:%'
     and not (source_ref = any(v_keep))
     and source_ref not like ('epl_os:' || p_session || ':%')
     and status in ('assigned', 'rejected');
  -- 이번 세션에서 선생님이 지운 항목도 정리
  update mw_missions set status = 'cancelled', decided_by = auth.uid(), decided_at = now()
   where student_id = p_student and source_ref like ('epl_os:' || p_session || ':%')
     and not (source_ref = any(v_keep))
     and status in ('assigned', 'rejected');

  select coalesce(jsonb_agg(jsonb_build_object(
      'ref', source_ref, 'id', id, 'activity', activity, 'title', title, 'xp', xp, 'status', status,
      'due_date', due_date, 'requested_at', requested_at, 'decided_at', decided_at) order by created_at), '[]'::jsonb)
    into v_out
    from mw_missions
   where student_id = p_student and source_ref = any(v_keep);

  perform mw_log('sync_homework', p_student,
    jsonb_build_object('session', p_session, 'count', coalesce(array_length(v_keep, 1), 0)));
  return jsonb_build_object('ok', true, 'items', v_out);
end $$;

revoke all on function mw_sync_homework(uuid, text, date, jsonb) from public;
revoke all on function mw_sync_homework(uuid, text, date, jsonb) from anon;
grant execute on function mw_sync_homework(uuid, text, date, jsonb) to authenticated;

notify pgrst, 'reload schema';
