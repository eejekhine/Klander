// Flow -> Klander: keeps shifts from the Training Hub's Flow in the Klander calendar.
// POST { shifts: [{ date: 'YYYY-MM-DD', start: 'HH:MM', hours: 7.6, status: 'booked'|'cancelled' }] }
// Header x-flow-secret must match private.flow_sync (checked via the flow_check_secret RPC).
// Booked: makes sure one shift event exists that night (Flow's own, or one added by hand).
// Cancelled: removes the shift event(s) starting that night.
// Flow's events are marked by external_uid 'flow:shift:DATE' (source must be one of Klander's allowed values, so 'import').
//
// Personal values are NOT in this file. Set these Supabase function secrets:
//   FLOW_OWNER_ID    user id that owns the shift events
//   FLOW_SHIFT_CAT   id of the category used for shifts
//   FLOW_SHIFT_PLACE location text put on each shift event
import 'jsr:@supabase/functions-js/edge-runtime.d.ts'
import { createClient } from 'npm:@supabase/supabase-js@2'

const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } })
const OWNER = Deno.env.get('FLOW_OWNER_ID') || ''
const SHIFT_CAT = Deno.env.get('FLOW_SHIFT_CAT') || ''
const PLACE = Deno.env.get('FLOW_SHIFT_PLACE') || ''
const TZ = 'Europe/London'
const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { 'Content-Type': 'application/json' } })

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

Deno.serve(async req => {
  if (!OWNER || !SHIFT_CAT || !PLACE) return json({ error: 'Not configured: set FLOW_OWNER_ID, FLOW_SHIFT_CAT and FLOW_SHIFT_PLACE' }, 503)
  if (req.method !== 'POST') return json({ error: 'Use POST' }, 405)
  const { data: ok } = await db.rpc('flow_check_secret', { s: req.headers.get('x-flow-secret') || '' })
  if (!ok) return json({ error: 'Not allowed' }, 401)
  const body = await req.json().catch(() => ({}))
  const out: any[] = []
  for (const s of (body.shifts || []) as any[]) {
    const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(s.date || '')
    if (!m) continue
    const [hh, mm] = String(s.start || '23:54').split(':').map(Number)
    const starts = zoned(+m[1], +m[2], +m[3], hh, mm)
    const ends = new Date(starts.getTime() + (Number(s.hours) || 7.6) * 3600000)
    const winA = zoned(+m[1], +m[2], +m[3], 18), winB = zoned(+m[1], +m[2], +m[3] + 1, 6)
    const { data: found } = await db.from('events').select('id, external_uid, title, category_id').eq('owner_id', OWNER)
      .gte('starts_at', winA.toISOString()).lt('starts_at', winB.toISOString())
    const shifts = (found || []).filter(e => e.category_id === SHIFT_CAT || /^shift$/i.test(e.title || '') || String(e.external_uid || '').startsWith('flow:shift:'))
    if (s.status === 'cancelled') {
      if (shifts.length) await db.from('events').delete().in('id', shifts.map(e => e.id))
      out.push({ date: s.date, did: shifts.length ? 'removed' : 'none' })
    } else {
      if (shifts.length) {
        const mine = shifts.find(e => String(e.external_uid || '').startsWith('flow:shift:'))
        if (mine) await db.from('events').update({ starts_at: starts.toISOString(), ends_at: ends.toISOString() }).eq('id', mine.id)
        out.push({ date: s.date, did: 'exists' })
      } else {
        const { error } = await db.from('events').insert({ owner_id: OWNER, title: 'Shift', location: PLACE, notes: 'Added by Flow from your inbox.',
          starts_at: starts.toISOString(), ends_at: ends.toISOString(), all_day: false, category_id: SHIFT_CAT, visibility: 'busy', source: 'import', external_uid: `flow:shift:${s.date}` })
        out.push({ date: s.date, did: error ? 'error: ' + error.message : 'added' })
      }
    }
  }
  return json({ ok: true, results: out })
})
