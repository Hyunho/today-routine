# Structured.app completion sync

Primary partner for calendar-routine completion is **[Structured](https://structured.app)** (unorderly), not hyunho-feeds.

## What Structured exposes

| Surface | Status | Notes |
|---|---|---|
| Public REST API | **None** | Official answer: [Does Structured Have a Public API?](https://help.structured.app/en/articles/10668226) |
| MCP server | **Yes** | `https://mcp.structured.app/mcp` — OAuth (Structured Cloud / Supabase) |
| Calendar import | **One-way into Structured** | Pro; Apple/Google calendars appear as timeline tasks. Completion is a *local override* in Structured and is **not** written back to EventKit/Google. |
| Calendar export | **No** | Two-way calendar sync is on Structured’s roadmap. |
| Manual JSON export | Settings → Privacy | Not suitable for live sync. |

Relevant MCP tools used by this app:

- `get_today` / `get_tasks_for_day` / `list_tasks` — read schedule + completion
- `complete_task` — mark occurrence done / reopen (`task_id`, `is_completed`)
- `edit_subtasks` — checklist / step completion when titles match

Imported calendar tasks are otherwise read-only in Structured; completion, icon, color, subtasks, and energy remain editable locally.

## Auth required

1. **Structured Cloud account** (same login as Structured Cloud sync).
2. **OAuth 2.0 Authorization Code + PKCE** against  
   `https://zgfbpcdjhiakkczmfldk.supabase.co/auth/v1`  
   - Scope: `email` only (Structured’s protected-resource metadata).  
   - Redirect: `todayroutine://structured-oauth`  
   - Public client id (dynamic registration): `f98ff326-fade-4b11-9897-ab3ff682efb6`
3. App stores access + refresh tokens and calls MCP with `Authorization: Bearer …`.
4. In **설정 → Structured 완료 동기화**, tap **Structured Cloud 로그인**.

Without a successful Cloud login, Structured sync stays off (`StructuredCompletionSync.makeDefault` returns `nil`).

Agent / CI environments without the user’s Structured Cloud credentials **cannot** complete an end-to-end MCP round-trip. Live verification needs a signed-in device build or a pasted access token for a throwaway probe.

## Matching rules (calendar routines)

Only routines with a `calendarLink` participate.

1. Prefer Structured `external_calendar_id` (and related calendar import ids) against the linked EventKit `externalID` / `localItemID` / series id.
2. Else unique title match (`routine.name` / calendar event title).
3. If several share a title, prefer a unique start-time match.

Step ↔ Structured subtask matching is by unique title.

## Sync behaviour

- **Pull** on foreground / refresh: apply Structured completion onto local day records.
- **Push** after local `setStatus` / step toggles: `complete_task` / `edit_subtasks`.
- Skip in today-routine maps to Structured *open* (no skip state on imported events).
- hyunho-feeds `api/done` remains as an optional secondary client when its base URL is configured.

## Limits

- No Structured credentials in this Linux agent → MCP calls return `401 Missing Authorization header`.
- Native OAuth UI needs the URL scheme `todayroutine` (Info.plist) and a device/simulator with AuthenticationServices.
- Title-only matches can collide if two calendar events share a name on the same day.
- Structured Pro is required for calendar import; MCP recurring-series edits also need Pro (completion of occurrences does not).
