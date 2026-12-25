// Runs the real SQL files in an in-process Postgres (no network, no Supabase).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { PGlite } from '@electric-sql/pglite';
import { code as lookup } from '../activepieces/code/parse_usda_lookup.js';

const sql = ['01_schema', '02_parse_functions', '03_coaches'].map(f => fs.readFileSync(new URL(`../sql/${f}.sql`, import.meta.url), 'utf8'));
const TODAY = '2026-12-20';
const ME = 42;

const template = new PGlite();
await template.exec('create role anon; create role authenticated;');
for (const s of [...sql, ...sql]) await template.exec(s);        // twice: the files claim to be re-runnable
await template.exec(`insert into gym_state values ('owner_chat_id', '${ME}')`);

async function fresh() {
  const db = await template.clone();
  await db.exec(`set timezone to 'America/Toronto'`);
  const q = async (s, p) => (await db.query(s, p)).rows;
  const base = { foods: [], sets: [], supplements: [], body: [], mentioned_food: false, mentioned_lifting: false };
  const log = async (x, foods = [], look = {}) => {
    await q(`select * from gym_receive($1, 'text', 'msg')`, [ME]);
    const [m] = await q('select * from gym_claim_pending()');
    const [{ missing_foods }] = await q('select * from gym_missing_foods($1, $2)', [m.id, JSON.stringify({ ...base, ...x })]);
    const [r] = await q('select * from gym_apply_parse($1, $2, $3)', [m.id, JSON.stringify(foods), JSON.stringify(look)]);
    return { ...r, id: m.id, missing: missing_foods, known: m.known_exercises };
  };
  const n = async t => (await q(`select count(*)::int n from ${t}`))[0].n;
  return { db, q, log, n };
}
const set = (exercise, weight_lbs, reps, rir = null) => ({ exercise, weight_lbs, reps, rir });
const food = (name, quantity, unit) => ({ name, brand: null, quantity, unit, usda_query: name });
const EGG_G = { name: 'egg', brand: '', description: 'Egg, whole, raw', serving_size: 100, serving_unit: 'g', calories: 143, protein_g: 12.6, carbs_g: 0.7, fat_g: 9.5 };
const EGG_1 = { ...EGG_G, serving_size: 1, serving_unit: 'egg', calories: 71.5, protein_g: 6.3, carbs_g: 0.35, fat_g: 4.75 };

// Seed helpers that bypass the parser. ago = days before TODAY, noon Toronto time.
const at = ago => `(date '${TODAY}' - ${ago} + time '12:00') at time zone 'America/Toronto'`;
async function lift(q, ago, name, pattern, sets) {
  await q(`insert into exercises (name, pattern) values ($1, $2) on conflict (name) do nothing`, [name, pattern]);
  const d = `date '${TODAY}' - ${ago}`;
  await q(`insert into workouts (session_date) select ${d} where not exists (select 1 from workouts where session_date = ${d})`);
  for (const [i, [w, r, rir]] of sets.entries())
    await q(`insert into workout_sets (workout_id, exercise_id, set_index, weight_lbs, reps, rir)
             select (select id from workouts where session_date = ${d}), (select id from exercises where name = $1), ${i + 1}, $2, $3, $4`, [name, w, r, rir ?? null]);
}
const weigh = (q, ago, lb) => q(`insert into body_metrics (weight_lbs, recorded_at) values ($1, ${at(ago)})`, [lb]);
async function eat(q, ago, name, kcal, p) {
  await q(`insert into foods (name, serving_size, serving_unit, calories, protein_g) select $1, 100, 'g', 400, 80 where not exists (select 1 from foods where name = $1)`, [name]);
  await q(`insert into food_log (food_id, quantity, calories, protein_g, carbs_g, fat_g, consumed_at) select id, 1, $2, $3, 0, 0, ${at(ago)} from foods where name = $1`, [name, kcal, p]);
}
const training = async (q, dry = false, day = TODAY) => (await q(`select * from gym_training_message($1, $2)`, [dry, day]))[0]?.out_message;
const nutrition = async (q, dry = false, day = TODAY) => (await q(`select * from gym_nutrition_message($1, $2)`, [dry, day]))[0]?.out_message;

test('logging: sets, e1rm, reply, known exercises', async () => {
  const { log, q } = await fresh();
  const r = await log({ sets: [set('bench', 225, 8, 2)], mentioned_lifting: true });
  assert.equal(r.out_status, 'parsed');
  assert.match(r.out_reply, /bench: 285\.0 lb today/);
  assert.equal((await log({})).known, 'bench');
  assert.equal(Number((await q('select e1rm from workout_sets'))[0].e1rm), 285);
});

test('unclear messages are kept for review, not crashed, and keep what was clear', async () => {
  const { log, n } = await fresh();
  let r = await log({ mentioned_lifting: true, body: [{ weight_lbs: 180 }] });
  assert.equal(r.out_status, 'needs_review'); assert.equal(await n('body_metrics'), 1);
  r = await log({ sets: [set('', 225, 8)], mentioned_lifting: true });
  assert.equal(r.out_status, 'needs_review'); assert.equal(await n('workouts'), 0);
  r = await log({ foods: [food('zzz', 1, 'g')], mentioned_food: true }, [], { not_found: ['zzz'] });
  assert.match(r.out_reply, /no nutrition data found for "zzz"/);
});

test('foods: grams and counts of the same food, missing amounts', async () => {
  const { log, n } = await fresh();
  assert.match((await log({ foods: [food('egg', 100, 'g')], mentioned_food: true }, [EGG_G])).out_reply, /143 kcal.*USDA match: Egg, whole, raw/);
  const r = await log({ foods: [food('egg', 2, 'egg'), food('egg', 100, 'g'), food('black coffee', null, null)], mentioned_food: true }, [EGG_1]);
  assert.equal(r.missing.length, 1); assert.equal(r.missing[0].unit, 'egg');
  assert.match(r.out_reply, /2 egg: 143 kcal/); assert.equal(r.out_reply.match(/USDA match/g).length, 1); assert.match(r.out_reply, /how much black coffee\?/);
  assert.equal(r.out_status, 'needs_review'); assert.equal(await n('food_log'), 3);
  assert.deepEqual((await log({ foods: [food('egg', 3, 'eggs')], mentioned_food: true })).missing, []);
});

test('bodyweight lifts use bodyweight plus added load', async () => {
  const { log, q } = await fresh();
  assert.match((await log({ sets: [set('pull up', null, 10)], mentioned_lifting: true })).out_reply, /send me your bodyweight/);
  await log({ body: [{ weight_lbs: 180 }] });
  await log({ sets: [set('pull up', null, 10), set('dip', 45, 5), set('assisted pull up', 40, 8), set('dumbbell curl', 30, 10)], mentioned_lifting: true });
  assert.deepEqual((await q('select weight_lbs from workout_sets order by id')).map(r => r.weight_lbs && Number(r.weight_lbs)), [null, 180, 225, 140, 30]);
});

test('undo removes only the last logged message, its new foods and empty workouts', async () => {
  const { log, q, n } = await fresh();
  await log({ sets: [set('bench', 225, 8)], mentioned_lifting: true });
  await log({ sets: [set('squat', 315, 5)], foods: [food('egg', 2, 'egg')], mentioned_lifting: true, mentioned_food: true }, [EGG_1]);
  const undo = async () => (await q(`select * from gym_receive($1, 'voice', 'Undo.')`, [ME]))[0].out_reply;
  assert.match(await undo(), /^Undone/);
  assert.deepEqual([await n('workout_sets'), await n('food_log'), await n('foods'), await n('workouts')], [1, 0, 0, 1]);
  await undo(); assert.deepEqual([await n('workout_sets'), await n('workouts')], [0, 0]);
  assert.equal(await undo(), 'Nothing to undo.');
});

test('undoing the message that opened the workout, then the rest, leaves no empty workout', async () => {
  const { log, q, n } = await fresh();
  const a = await log({ sets: [set('bench', 225, 8)], mentioned_lifting: true });
  const b = await log({ sets: [set('squat', 315, 5)], mentioned_lifting: true });
  await q('select gym_delete_children($1)', [a.id]); assert.equal(await n('workouts'), 1);
  await q('select gym_delete_children($1)', [b.id]); assert.equal(await n('workouts'), 0);
});

test('re-applying a message never duplicates', async () => {
  const { log, q, n } = await fresh();
  const r = await log({ sets: [set('bench', 225, 8)], foods: [food('egg', 1, 'egg')], mentioned_lifting: true, mentioned_food: true }, [EGG_1]);
  await q('select * from gym_apply_parse($1, $2, $3)', [r.id, JSON.stringify([EGG_1]), '{}']);
  assert.deepEqual([await n('workout_sets'), await n('food_log'), await n('foods'), await n('workouts')], [1, 1, 1, 1]);
});

test('receiving: strangers ignored, bad voice and photos flagged, stuck rows swept', async () => {
  const { q, n } = await fresh();
  assert.deepEqual(await q(`select * from gym_receive(999, 'text', 'hi')`), []); assert.equal(await n('messages'), 0);
  assert.equal((await q(`select * from gym_receive($1, 'voice', null, true)`, [ME]))[0].out_pending, false);
  assert.match((await q(`select * from gym_receive($1, 'text', null)`, [ME]))[0].out_reply, /only read text/);
  assert.equal((await q(`select * from gym_receive($1, 'text', 'bench')`, [ME]))[0].out_pending, true);
  await q('select * from gym_claim_pending()');
  assert.equal((await q('select * from gym_sweep()'))[0].out_pending, 0);
  await q(`update messages set parsed_data = parsed_data || jsonb_build_object('claimed_at', now() - interval '1 hour') where status = 'parsing'`);
  assert.equal((await q('select * from gym_sweep()'))[0].out_pending, 1);
  await q(`update messages set status = 'parsing', parsed_data = '{"attempts": 3, "claimed_at": "2020-01-01"}' where status = 'pending'`);
  assert.equal((await q('select * from gym_sweep()'))[0].out_pending, 0);
});

test('adherence counts planned meals', async () => {
  const { log, q } = await fresh();
  await log({ foods: [food('egg', 1, 'egg')], mentioned_food: true }, [EGG_1]);
  await q(`insert into daily_plan (item_type, label, target_ref) values ('meal', 'breakfast', 'egg')`);
  assert.equal((await q('select hit from v_adherence order by day desc limit 1'))[0].hit, 1);
});

test('nutrition: quiet until enough data, then speaks', async () => {
  const { q } = await fresh();
  assert.match(await nutrition(q), /0 of the last 7 days/); assert.equal(await nutrition(q), undefined);
  assert.match(await nutrition(q, true), /0 of the last 7 days/);      // dry run always shows
  for (const d of [1, 2, 3, 4]) await eat(q, d, 'whey', 2400, 150);
  assert.match(await nutrition(q), /Weight trend: skipped, 0 of the 5/);
});

test('nutrition: protein gap, already fixed, missed meal, weight direction', async () => {
  let { q } = await fresh();
  await weigh(q, 0, 200);
  for (const d of [1, 2, 3, 4]) await eat(q, d, 'whey', 2400, 120);
  let m = await nutrition(q);
  assert.match(m, /protein under 160 g on 4 of 7 days/); assert.match(m, /eat 40 g more protein, about 50 g of whey/);
  assert.match(m, /Not covered/);
  await q(`update foods set protein_g = 1`); assert.match(await nutrition(q), /eat 40 g more protein\.$/); await q(`update foods set protein_g = 80`);
  await eat(q, 1, 'whey', 0, 60);
  assert.match(await nutrition(q), /already cleared the protein floor/);

  for (const [slope, word, change] of [[0.15, 'above target', /200 kcal less/], [-0.15, 'below target', /200 kcal more/], [0.02, 'on target', /no change/]]) {
    ({ q } = await fresh());
    for (let d = 0; d < 10; d++) await weigh(q, d, 200 - slope * d);
    for (const d of [1, 2, 3, 4, 5]) await eat(q, d, 'whey', 2400, 200);
    m = await nutrition(q);
    assert.match(m, new RegExp(word)); assert.match(m, change);
  }
  await q(`insert into daily_plan (item_type, label, target_ref) values ('meal', 'breakfast', 'egg')`);
  assert.match(await nutrition(q), /eat your planned breakfast/);
});

test('training: every branch', async () => {
  const run = async (loads, { rir = 2, bw } = {}) => {
    const { q } = await fresh();
    for (const [i, w] of loads.entries()) await lift(q, (loads.length - 1 - i) * 3, 'bench', 'horizontal_push', [[w, 8, 3], [w, 8, rir]]);
    if (bw) for (let d = 0; d < 28; d += 3) await weigh(q, d, 200 + bw * d);
    return { q, m: await training(q) };
  };
  assert.match((await run([200, 205, 210, 215])).m, /Horizontal Push - bench: 2 x 8 at 220 lb \(rising, add 5 lb/);
  assert.match((await run([200, 205, 210, 215], { rir: 1 })).m, /2 x 8 at 215 lb \(rising, repeat/);
  assert.match((await run([200, 205, 210, 215], { rir: null })).m, /repeat last session/);
  assert.match((await run([200, 200, 200])).m, /2 x 9 at 200 lb \(stalled/);
  assert.match((await run([200, 200, 200], { bw: 0.1 })).m, /food problem/);
  assert.match((await run([200, 205, 210], { bw: 0.1 })).m, /rising/);          // food rule is only for stalls
  assert.match((await run([200, 200])).m, /no movement pattern has 3 sessions/);

  const { q, m } = await run([240, 220, 200]);
  assert.match(m, /2 x 8 at 180 lb \(falling .* load down 10%/);
  const day = n => `2026-12-${20 + n}`;
  assert.match(await training(q, false, day(1)), /2 x 8 at 180 lb \(load down 10%/);   // not 10% again
  await lift(q, -2, 'bench', 'horizontal_push', [[180, 8, 3], [180, 8, 3]]);
  assert.match(await training(q, false, day(2)), /2 x 8 at 180 lb \(second session/);
  await lift(q, -4, 'bench', 'horizontal_push', [[180, 8, 3], [180, 8, 3]]);
  assert.match(await training(q, false, day(4)), /2 x 9 at 180 lb \(reduced load done/);
});

test('training: nudge once per gap, bodyweight display, ignored patterns', async () => {
  const { q } = await fresh();
  await weigh(q, 0, 180);
  for (const [d, w] of [[8, 200], [6, 205], [4, 210]]) await lift(q, d, 'dip', 'horizontal_push', [[w, 8, 2]]);
  await lift(q, 4, 'row', 'horizontal_pull', [[100, 8, 2]]);
  assert.match(await training(q), /No workout for 4 days\. Last one, .*dip, row/); assert.equal(await training(q), undefined);
  await lift(q, 0, 'dip', 'horizontal_push', [[215, 8, 2]]);
  const m = await training(q);
  assert.match(m, /1 x 8 at BW\+40 lb/); assert.match(m, /Ignored .*horizontal pull/);
});

async function headSeed() {
  const t = await fresh(); const { q } = t;
  await weigh(q, 0, 200);
  for (let d = 84; d >= 0; d -= 4) await lift(q, d, 'bench', 'horizontal_push', [[d > 27 ? 250 - d : 225, 8, 2]]);
  for (let d = 80; d >= 1; d -= 2) await eat(q, d, 'whey', 2400, d > 27 ? 190 : 142);
  return t;
}
const act = o => ({ plan_id: null, item_type: null, label: null, target_ref: null, target_value: null, target_unit: null, time_local: null, active: null, reason: 'Closes the gap.', ...o });
const compose = async (q, llm) => (await q('select * from gym_head_compose($1, $2)', [JSON.stringify(llm), TODAY]))[0];

test('head coach: silent without a link; numbers come from the SQL it prints', async () => {
  let { q } = await fresh();
  const prep = async () => (await q('select * from gym_head_prepare(false, $1)', [TODAY]))[0];
  let p = await prep(); assert.match(p.out_message, /does not support a link/); assert.equal(p.out_data, null); assert.equal(await prep(), undefined);

  ({ q } = await headSeed());
  p = await prep();
  assert.deepEqual(p.out_data.links.map(l => l.link_id), ['horizontal_push/protein']);
  assert.match(p.out_data.links[0].statement, /stalled at 0.* protein averaged 0\.71 .* against 0\.95/);
  for (const r of (await q('select reads from gym_head_links($1)', [TODAY]))[0].reads)
    assert.equal(Number(Object.values((await q(r.sql))[0])[0]), Number(r.value));
  const c = await compose(q, { link_id: 'horizontal_push/protein', why: 'You lost 40 lb', actions: [] });
  assert.doesNotMatch(c.out_message, /40 lb/); assert.equal(c.out_proposal_id, null);
  assert.ok(c.out_message.length < 3500 && c.out_sql.length < 3500);
});

test('head coach: supplement names with quotes and percent signs are safe', async () => {
  const { q } = await headSeed();
  await q(`insert into supplements (name) values ('5% o''malley')`);
  for (let d = 80; d >= 1; d -= d > 27 ? 2 : 9) await q(`insert into supplement_log (supplement_id, taken_at) values (1, ${at(d)})`);
  const ids = (await q('select link_id from gym_head_links($1)', [TODAY])).map(r => r.link_id);
  assert.ok(ids.includes("horizontal_push/supplement:5% o'malley"));
});

test('head coach: limits, approval, rejection, weekly cap', async () => {
  const { q } = await headSeed();
  const go = actions => compose(q, { link_id: 'horizontal_push/protein', why: 'Protein fell.', actions });
  const goal = async () => Number((await q(`select target_value v from daily_plan where label = 'calories'`))[0].v);
  const decide = async (id, ok) => (await q('select * from gym_head_decide($1, $2)', [id, ok]))[0].out_message;

  let c = await go([act({ plan_id: 1, target_value: -2 }), act({ plan_id: 1, target_value: 1 }), act({ plan_id: 2, target_value: 2700 })]);
  assert.equal(c.out_proposal_id, null);                                       // all three refused
  c = await go([act({ plan_id: 2, target_value: 2550 }), act({ item_type: 'meal', label: 'shake', target_ref: 'whey', target_value: 50, target_unit: 'g', time_local: '08:00' }),
                act({ item_type: 'meal', label: 'steak', target_ref: 'unicorn' })]);
  assert.match(c.out_approval, /2400 kcal\n   After: goal "calories", 2550 kcal/); assert.match(c.out_approval, /Left out: "unicorn"/);
  assert.match(c.out_approval, /Before: \(not in plan\)\n   After: meal "shake"/);
  assert.equal(await goal(), 2400);
  assert.match(await decide(c.out_proposal_id, false), /stays as it is/); assert.equal(await goal(), 2400);
  assert.match(await decide(c.out_proposal_id, true), /already dealt with/); assert.equal(await goal(), 2400);

  c = await go([act({ plan_id: 2, target_value: 2550 }), act({ item_type: 'meal', label: 'shake', target_ref: 'whey', time_local: '08:00' })]);
  assert.match(await decide(c.out_proposal_id, true), /Plan updated/); assert.equal(await goal(), 2550);
  assert.equal((await q(`select time_local::text t from daily_plan where label = 'shake'`))[0].t, '08:00:00');
  assert.equal((await go([act({ plan_id: 2, target_value: 2650 })])).out_proposal_id, null);   // 250 in one week
  c = await go([act({ plan_id: 2, target_value: 2600 })]);
  await q(`update daily_plan set target_value = 2000 where id = 2`);
  assert.match(await decide(c.out_proposal_id, true), /plan changed since/); assert.equal(await goal(), 2000);
});

test('nothing is callable by the public API roles', async () => {
  const { q } = await fresh();
  assert.deepEqual(await q(`select proname from pg_proc where proname like 'gym\\_%' and (has_function_privilege('anon', oid, 'execute') or proconfig is null)`), []);
  assert.deepEqual(await q(`select relname from pg_class where relnamespace = 'public'::regnamespace and relkind = 'r' and not relrowsecurity`), []);
});

test('USDA lookup: portions, volumes, failures', async () => {
  const real = globalThis.fetch;
  const egg = { fdcId: 1, description: 'Egg, whole, raw', foodNutrients: [{ nutrientNumber: '208', unitName: 'KCAL', value: 143 }, { nutrientNumber: '203', value: 12.6 }],
    foodMeasures: [{ disseminationText: '1 egg', gramWeight: 50 }, { disseminationText: 'Quantity not specified', gramWeight: 50 }, { disseminationText: '1 cup, chopped', gramWeight: 136 }] };
  const queries = [];
  globalThis.fetch = async (_, o) => { const b = JSON.parse(o.body); queries.push(b.query); return b.query === 'boom' ? { ok: false, status: 429 } : { ok: true, json: async () => ({ foods: b.query === 'none' ? [] : [egg] }) }; };
  try {
    const m = (name, unit, usda_query = 'Egg, whole, raw') => ({ name, brand: '', quantity: 1, unit, usda_query });
    const r = await lookup({ missing: [m('egg', 'eggs'), m('egg', 'tbsp'), m('egg', 'serving'), m('egg', 'g'), m('egg', 'bucket'), m('a', 'g', 'none'), m('b', 'g', 'boom')] });
    assert.equal(queries[0], 'Egg, whole, raw');
    assert.deepEqual(r.new_foods.map(f => [f.serving_size, f.serving_unit, f.calories]), [[1, 'egg', 71.5], [1, 'cup', 194.48], [1, 'serving', 71.5], [100, 'g', 143], [100, 'g', 143]]);
    assert.deepEqual(r.lookup.not_found, ['a', 'b']);
  } finally { globalThis.fetch = real; }
});
