"""조회 엔드포인트 (scope read). 대부분 schema/02_views.sql 뷰를 그대로 돌려준다.

단위는 DB와 같다: 전압 mV, 전류 mA, 내부저항 mΩ, 시각 UTC(ISO 8601).
"""
from typing import Literal

from fastapi import APIRouter, Depends, HTTPException, Query

from . import db
from .auth import require

router = APIRouter(dependencies=[Depends(require("read"))], tags=["read"])

Line = Literal["2A", "PACK", "2B"]


def _one(row: dict | None, what: str) -> dict:
    if row is None:
        raise HTTPException(404, f"{what} not found")
    return row


@router.get("/stations")
async def stations(line: Line | None = None):
    return await db.fetch(
        "SELECT * FROM station WHERE $1::text IS NULL OR line = $1 ORDER BY line, sort_order", line)


@router.get("/criteria/current")
async def criteria_current():
    return _one(await db.fetchrow(
        "SELECT * FROM criteria_set ORDER BY valid_from DESC, id DESC LIMIT 1"), "criteria")


@router.get("/runs")
async def runs(line: Line | None = None, limit: int = Query(50, ge=1, le=500)):
    return await db.fetch(
        "SELECT * FROM sim_run WHERE $1::text IS NULL OR line = $1 ORDER BY run_id DESC LIMIT $2",
        line, limit)


@router.get("/runs/{run_id}")
async def run(run_id: int):
    """시험 1회 + 수율(v_run_yield) + 세트 편차 비교(v_set_spread_compare)."""
    r = _one(await db.fetchrow("SELECT * FROM sim_run WHERE run_id = $1", run_id), "run")
    r["yield"] = await db.fetchrow("SELECT * FROM v_run_yield WHERE run_id = $1", run_id)
    r["set_spread"] = await db.fetchrow("SELECT * FROM v_set_spread_compare WHERE run_id = $1", run_id)
    return r


@router.get("/runs/{run_id}/testers")
async def run_testers(run_id: int):
    """검사기 레인별 검사 수·NG율·평균 검사 시간 (v_tester_stats)."""
    return await db.fetch(
        "SELECT * FROM v_tester_stats WHERE run_id = $1 ORDER BY station_code", run_id)


@router.get("/runs/{run_id}/equipment")
async def run_equipment(run_id: int):
    """설비 상태별 누적 초 (v_equipment_time)."""
    return await db.fetch(
        "SELECT * FROM v_equipment_time WHERE run_id = $1 ORDER BY station_code, state", run_id)


@router.get("/cells/{cell_id}")
async def cell(cell_id: str):
    """셀 1개 + 검사 이력(시도 순) + 최종 전압 판정."""
    c = _one(await db.fetchrow("SELECT * FROM cell WHERE cell_id = $1", cell_id), "cell")
    c["inspections"] = await db.fetch(
        "SELECT * FROM cell_inspection WHERE cell_id = $1 ORDER BY measured_at, id", cell_id)
    c["electrical_latest"] = await db.fetchrow(
        "SELECT * FROM v_cell_electrical_latest WHERE cell_id = $1", cell_id)
    return c


@router.get("/boxes")
async def boxes(run_id: int | None = None,
                status: Literal["filling", "full", "handed_over", "consumed"] | None = None,
                grade: Literal["A", "B", "C"] | None = None,
                limit: int = Query(100, ge=1, le=1000)):
    """박스 목록 + 세트 편차 (v_box_spread)."""
    return await db.fetch(
        """SELECT * FROM v_box_spread
           WHERE ($1::int IS NULL OR run_id = $1) AND ($2::text IS NULL OR status = $2)
             AND ($3::text IS NULL OR grade = $3)
           ORDER BY packed_at DESC NULLS FIRST, box_id LIMIT $4""",
        run_id, status, grade, limit)


@router.get("/boxes/{box_id}")
async def box(box_id: str):
    b = _one(await db.fetchrow("SELECT * FROM v_box_spread WHERE box_id = $1", box_id), "box")
    b["cells"] = await db.fetch(
        """SELECT c.cell_id, c.box_slot, c.lot_code, c.grade, c.status, e.ocv_mv, e.ir_mohm, e.attempt
           FROM cell c LEFT JOIN v_cell_electrical_latest e USING (cell_id)
           WHERE c.box_id = $1 ORDER BY c.box_slot""", box_id)
    b["handoffs"] = await db.fetch(
        "SELECT * FROM supply_handoff WHERE box_id = $1 ORDER BY requested_at", box_id)
    return b


@router.get("/lots")
async def lots():
    return await db.fetch("SELECT * FROM v_lot_status ORDER BY lot_code")


@router.get("/alarms/open")
async def alarms_open():
    return await db.fetch("SELECT * FROM v_alarm_open")


@router.get("/collectors")
async def collectors():
    """수집기별 최신 상태 (v_collector_status). stale = 90초 넘게 보고 없음."""
    return await db.fetch("SELECT * FROM v_collector_status ORDER BY line, api_client")


@router.get("/runs/{run_id}/gaps")
async def run_gaps(run_id: int):
    """빠진 이벤트 순번 구간 (v_event_gaps)과 단계가 빠진 셀 (v_cell_incomplete)."""
    gaps = await db.fetch("SELECT * FROM v_event_gaps WHERE run_id = $1 ORDER BY gap_from", run_id)
    cells = await db.fetch("SELECT * FROM v_cell_incomplete WHERE run_id = $1 ORDER BY first_at", run_id)
    # 끝부분 손실 (예: 복원으로 백업 뒤 이벤트가 사라짐)은 구간으로 안 보이므로 수집기가 보고한 마지막 순번과 비교
    tail = await db.fetchrow(
        """SELECT (SELECT max(seq) FROM event_log WHERE run_id = $1)                       AS db_max_seq,
                  (SELECT max((detail->>'last_seq')::bigint) FROM collector_health WHERE run_id = $1) AS collector_last_seq""",
        run_id)
    tail_missing = max(0, (tail["collector_last_seq"] or 0) - (tail["db_max_seq"] or 0)) \
        if tail["collector_last_seq"] is not None else None
    return {"run_id": run_id, "missing_events": sum(g["missing"] for g in gaps) + (tail_missing or 0),
            "gaps": gaps, "tail_missing": tail_missing, **tail, "incomplete_cells": cells}


# ── 팩 품질 (schema/15_pack_quality.sql, 제안) ─────────────

@router.get("/packs")
async def packs(check: Literal["ok", "mismatch", "incomplete"] | None = None,
                missing: bool = False,
                limit: int = Query(100, ge=1, le=1000)):
    """팩 목록 + 분류 대조 (v_pack_quality), 최근 것부터. `missing=true`면 지금 사라진 팩만."""
    return await db.fetch(
        """SELECT * FROM v_pack_quality
            WHERE ($1::text IS NULL OR sort_check = $1) AND (NOT $2 OR missing_at IS NOT NULL)
            ORDER BY created_at DESC, pack_id DESC LIMIT $3""",
        check, missing, limit)


@router.get("/cells/{cell_id}/packs")
async def cell_packs(cell_id: str):
    """셀 → 들어간 팩 (v_cell_pack). 라벨 셀은 여러 팩을 거칠 수 있다, 최근 것부터."""
    return await db.fetch("SELECT * FROM v_cell_pack WHERE cell_id = $1 ORDER BY placed_at DESC", cell_id)


@router.get("/lots/{lot_code}/packs")
async def lot_packs(lot_code: str):
    """LOT → 그 LOT 셀이 들어간 팩과 셀 (v_cell_pack). LOT 문제가 나면 찾아야 할 팩."""
    return await db.fetch(
        """SELECT pack_id, pack_status, final_result, destination, array_agg(cell_id ORDER BY slot_no) AS cells
             FROM v_cell_pack WHERE lot_code = $1
            GROUP BY pack_id, pack_status, final_result, destination ORDER BY max(placed_at) DESC""", lot_code)


@router.get("/packs/{pack_id}/trace")
async def pack_trace(pack_id: str):
    """팩 → 슬롯 → 셀 → LOT·박스·2A 검사값 (v_pack_trace_phys).
    QR로 읽은 셀은 cell_id가 null이고 phys_cell_id(라벨)와 trace_*(그 라벨의 2A 셀·등급·전압·저항)에 나온다."""
    rows = await db.fetch("SELECT * FROM v_pack_trace_phys WHERE pack_id = $1 ORDER BY slot_no", pack_id)
    if not rows:
        raise HTTPException(404, "pack not found")
    return rows


# ── 작업 지시 (schema/12_work_order.sql, 제안) ─────────────

WorkOrderStatus = Literal["created", "released", "loaded", "running", "held", "suspended",
                          "completed", "closed", "aborted", "cancelled"]


@router.get("/work-orders")
async def work_orders(status: list[WorkOrderStatus] | None = Query(None),
                      limit: int = Query(50, ge=1, le=500)):
    """작업 목록 + 진행 (v_work_order_progress). `status=released`를 여러 번 주면 그 상태들만.
    순서: 우선순위 높은 것 → 계획 시작 → 생성 순. 라인이 다음에 올릴 작업은 `?status=released`의 첫 행."""
    return await db.fetch(
        """SELECT * FROM v_work_order_progress
            WHERE $1::text[] IS NULL OR status = ANY($1)
            ORDER BY priority DESC, planned_start NULLS LAST, created_at, job_id LIMIT $2""",
        status, limit)


@router.get("/work-orders/active")
async def work_order_active():
    """라인에 올라간 작업 (loaded·running·held·suspended, 많아야 하나). 없으면 null."""
    return await db.fetchrow(
        "SELECT * FROM v_work_order_progress WHERE status IN ('loaded', 'running', 'held', 'suspended')")


@router.get("/work-orders/{job_id}")
async def work_order(job_id: str):
    """작업 하나: 진행 + PLC 누계 대조(v_work_order_reconcile) + 상태 이력(v_work_order_timeline)."""
    w = _one(await db.fetchrow("SELECT * FROM v_work_order_progress WHERE job_id = $1", job_id), "work order")
    w["reconcile"] = await db.fetchrow("SELECT * FROM v_work_order_reconcile WHERE job_id = $1", job_id)
    w["timeline"] = await db.fetch(
        "SELECT * FROM v_work_order_timeline WHERE job_id = $1 ORDER BY occurred_at", job_id)
    return w


# ── MES 계획 대비 실적 (schema/14_mes_plan.sql, 제안) ──────

@router.get("/mes/forecast")
async def mes_forecast_all():
    """시작 전·운전 중 작업마다 완료 예상 (v_work_order_forecast): 남은 수, takt와 출처, 예상 완료, 계획과 차이(drift_s)."""
    return await db.fetch("SELECT * FROM v_work_order_forecast ORDER BY job_id")


@router.get("/mes/forecast/{job_id}")
async def mes_forecast_job(job_id: str):
    """작업 하나: 지금 예상 + 계획 판 이력(work_order_plan) + 끝났으면 판마다 오차(v_plan_accuracy)."""
    _one(await db.fetchrow("SELECT 1 AS ok FROM work_order WHERE job_id = $1", job_id), "work order")
    f = await db.fetchrow("SELECT * FROM mes_forecast($1)", job_id)
    f["plans"] = await db.fetch("SELECT * FROM work_order_plan WHERE job_id = $1 ORDER BY version", job_id)
    f["accuracy"] = await db.fetch("SELECT * FROM v_plan_accuracy WHERE job_id = $1 ORDER BY version", job_id)
    return f


@router.get("/mes/advice")
async def mes_advice():
    """지금 권고 (v_mes_advice): no_plan · drift · slow_station · ng_streak · held_long. 라인에는 쓰지 않는다."""
    return await db.fetch("SELECT * FROM v_mes_advice ORDER BY job_id NULLS LAST, kind")


@router.get("/mes/stations")
async def mes_stations():
    """스테이션별 최근 20 사이클 중앙값·p90, 표준, 표준 대비, 병목 (v_station_perf)."""
    return await db.fetch("SELECT * FROM v_station_perf ORDER BY station_code")


@router.get("/mes/accuracy")
async def mes_accuracy(limit: int = Query(200, ge=1, le=2000)):
    """끝난 작업의 계획 판마다 예상 완료 - 실제 완료 (error_s, 음수 = 늦게 끝남). KPI."""
    return await db.fetch("SELECT * FROM v_plan_accuracy ORDER BY made_at DESC LIMIT $1", limit)
