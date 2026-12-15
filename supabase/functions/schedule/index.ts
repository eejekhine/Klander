// Read-only JSON schedule for the Training Hub.
// GET /functions/v1/schedule?token=SECRET&from=YYYY-MM-DD&days=14
// The secret token (table schedule_tokens) is the only key. Returns the owner's own events,
// repeating ones expanded into the window, times as ISO instants (Europe/London is the reference zone).
import 'jsr:@supabase/functions-js/edge-runtime.d.ts'
import { createClient } from 'npm:@supabase/supabase-js@2'

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } })
const TZ = 'Europe/London'
const CORS = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'content-type', 'Access-Control-Allow-Methods': 'GET, OPTIONS' }
const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { ...CORS, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } })

function offset(date: Date) {
  const p = new Intl.DateTimeFormat('en-GB', { timeZone: TZ, hourCycle: 'h23', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit' }).formatToParts(date)
  const g = (t: string) => Number(p.find(x => x.type === t)!.value)
  return Date.UTC(g('year'), g('month') - 1, g('day'), g('hour'), g('minute'), g('second')) - date.getTime()
}
function zoned(y: number, mo: number, d: number, h = 0, mi = 0) {
  const guess = Date.UTC(y, mo - 1, d, h, mi, 0)
  let t = guess - offset(new Date(guess))
  t = guess - offset(new Date(t))
  return new Date(t)
}
function parts(date: Date) {
  const l = new Date(date.getTime() + offset(date))
  return { y: l.getUTCFullYear(), mo: l.getUTCMonth() + 1, d: l.getUTCDate(), h: l.getUTCHours(), mi: l.getUTCMinutes(), wd: l.getUTCDay() }
}
const DAYS = ['SU', 'MO', 'TU', 'WE', 'TH', 'FR', 'SA']

Deno.serve(async req => {
  if (req.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS })
  if (req.method !== 'GET') return json({ error: 'Use GET' }, 405)
  const url = new URL(req.url)
  const token = url.searchParams.get('token') || ''
  if (!/^[0-9a-f]{36}$/.test(token)) return json({ error: 'Not found' }, 404)
  const { data: t } = await admin.from('schedule_tokens').select('user_id').eq('token', token).maybeSingle()
  if (!t) return json({ error: 'Not found' }, 404)

  const fromStr = url.searchParams.get('from') || ''
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(fromStr)
  const today = parts(new Date())
  const y0 = m ? +m[1] : today.y, mo0 = m ? +m[2] : today.mo, d0 = m ? +m[3] : today.d
  const nDays = Math.min(Math.max(parseInt(url.searchParams.get('days') || '14') || 14, 1), 42)
  const winStart = zoned(y0, mo0, d0)
  const winEnd = zoned(y0, mo0, d0 + nDays)

  const cols = 'id, title, location, starts_at, ends_at, all_day, rrule, exdates, source_id, categories(name, colour, is_shift)'
  const [{ data: one }, { data: rep }] = await Promise.all([
    admin.from('events').select(cols).eq('owner_id', t.user_id).is('rrule', null).lt('starts_at', winEnd.toISOString()).gt('ends_at', winStart.toISOString()).limit(1000),
    admin.from('events').select(cols).eq('owner_id', t.user_id).not('rrule', 'is', null).limit(300)
  ])
  const out: any[] = []
  const push = (e: any, s: Date, en: Date) => {
    const c = Array.isArray(e.categories) ? e.categories[0] : e.categories
    out.push({ id: e.id, title: e.title, location: e.location, start: s.toISOString(), end: en.toISOString(), allDay: !!e.all_day,
      category: c?.name || null, colour: c?.colour || null, isShift: !!c?.is_shift, imported: !!e.source_id })
  }
  for (const e of one || []) push(e, new Date(e.starts_at), new Date(e.ends_at))

  for (const e of rep || []) {
    const rule: Record<string, string> = {}
    for (const p of String(e.rrule).replace(/^RRULE:/, '').split(';')) { const [k, v] = p.split('='); if (k) rule[k] = v }
    const base = new Date(e.starts_at), dur = new Date(e.ends_at).getTime() - base.getTime()
    const bp = parts(base)
    const baseDay = Date.UTC(bp.y, bp.mo - 1, bp.d)
    const ex = new Set((e.exdates || []).map((x: string) => new Date(x).getTime()))
    const interval = Math.max(parseInt(rule.INTERVAL || '1') || 1, 1)
    const until = rule.UNTIL ? Date.UTC(+rule.UNTIL.slice(0, 4), +rule.UNTIL.slice(4, 6) - 1, +rule.UNTIL.slice(6, 8)) : null
    const byday = rule.BYDAY ? rule.BYDAY.split(',').map(x => x.slice(-2)) : [DAYS[bp.wd]]
    if (rule.FREQ !== 'WEEKLY' && rule.FREQ !== 'DAILY') {
      if (base < winEnd && new Date(base.getTime() + dur) > winStart) push(e, base, new Date(base.getTime() + dur))
      continue
    }
    for (let i = 0; i < nDays; i++) {
      const dp = parts(zoned(y0, mo0, d0 + i, 12))
      const day = Date.UTC(dp.y, dp.mo - 1, dp.d)
      if (day < baseDay || (until !== null && day > until)) continue
      const diff = Math.round((day - baseDay) / 864e5)
      if (rule.FREQ === 'DAILY') { if (diff % interval) continue }
      else {
        const weeks = Math.floor((diff + ((bp.wd + 6) % 7)) / 7)
        if (weeks % interval || !byday.includes(DAYS[dp.wd])) continue
      }
      const s = zoned(dp.y, dp.mo, dp.d, bp.h, bp.mi)
      if (ex.has(s.getTime())) continue
      push(e, s, new Date(s.getTime() + dur))
    }
  }
  out.sort((a, b) => a.start.localeCompare(b.start))
  return json({ tz: TZ, from: `${y0}-${String(mo0).padStart(2, '0')}-${String(d0).padStart(2, '0')}`, days: nDays, events: out })
})
