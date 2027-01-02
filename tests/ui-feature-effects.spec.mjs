import { test, expect } from '@playwright/test';

// A screen that draws something is not a feature that works. Each test here
// does something in the page the way a person would and then checks the
// effect it is supposed to have: the agent really hands the work over, the
// room's lead really gets the message, a price really counts, a model that is
// switched off really is not offered. The effect is read through the API (or
// shown by the mock model), never taken from what the page says.
const baseURL = process.env.ALLGRES_UI_URL || 'http://127.0.0.1:8088';
test.describe.configure({ mode: 'serial' });

async function login(page, username, password) {
  const rpc = async body => (await page.request.post(baseURL + '/api/v1/rpc', { headers: { 'x-allgres-client': 'dashboard' }, data: body })).json();
  const t = await rpc({ action: 'auth.login', username, password });
  if (t.session_token) await rpc({ action: 'me.prefs_set', session_token: t.session_token, prefs: { 'ui.page': null, theme: null, lang: null,
    'canvas.help_seen': null, 'canvas.ran': null, 'canvas.system': null, 'canvas.guide_hidden': null, 'ui.conv_id': null } });
  await page.goto(baseURL);
  await page.locator('#liUser').fill(username);
  await page.locator('#liPass').fill(password);
  await page.locator('#liGo').click();
  await expect(page.locator('#whoami')).toContainText(username);
}
const HUB = { APIs: ['Connections', 'APIs'], Chat: ['Chat', 'Chat'], Agents: ['Agents'], Activity: ['Activity', 'Activity'], Schedules: ['Activity', 'Schedules'], 'Kinds of work': ['Kinds of work'], 'Models & prices': ['Connections', 'Models & prices'] };
async function go(page, label) {
  const [nav, tab] = HUB[label] || [label];
  await page.locator('#nav').getByRole('button', { name: nav, exact: true }).click();
  if (tab && (await page.locator('#pageTabs').getByRole('tab').count()) > 0 && (await page.locator('#pageTabs').getByRole('tab', { name: tab, exact: true }).getAttribute('aria-selected')) !== 'true')
    await page.locator('#pageTabs').getByRole('tab', { name: tab, exact: true }).click();
}
// One API call as the signed-in person.
const api = (page, body) => page.evaluate(async b => (await (await fetch('/api/v1/rpc', { method: 'POST',
  headers: { 'content-type': 'application/json', 'x-allgres-client': 'dashboard' },
  body: JSON.stringify({ ...b, session_token: sessionStorage.getItem('allgres_session_token') }) })).json()), body);
const need = r => { if (r.ok === false) throw new Error(JSON.stringify(r)); return r; };

// The built-in mock model, a provider on it, and agents that run on it. An agent's
// own prompt can script what the mock answers ("MOCK_SCRIPT: ..." is its answer, "MOCK_ACTION: ..." an action).
async function seed(page) {
  const p = await api(page, { action: 'provider.create', name: 'fx_mock', kind: 'openai_compat', base_url: baseURL + '/mock', allow_private_network: true });
  if (p.ok === false && !/already|duplicate key/i.test(String(p.error))) throw new Error(p.error);
}
async function makeAgent(page, name, prompt) {
  const a = await api(page, { action: 'agents.create', name, system_prompt: prompt, llm_config: { provider: 'fx_mock', model: 'allgres-mock' }, is_active: true });
  if (a.ok === false && !/already|duplicate key/i.test(String(a.error))) throw new Error(a.error);
  return (await api(page, { action: 'agents.list' })).agents.find(x => x.name === name).agent_id;
}
async function finished(page, session_id, ms = 60000) {
  const until = Date.now() + ms;
  for (;;) {
    const s = await api(page, { action: 'sessions.get', session_id });
    if (s.ok !== false && (s.tasks || []).length && (s.tasks || []).every(t => ['completed', 'failed', 'cancelled'].includes(t.status))) return s;
    if (Date.now() > until) throw new Error('session did not finish: ' + JSON.stringify(s).slice(0, 600));
    await page.waitForTimeout(500);
  }
}

test('a line drawn on the Canvas is what lets an agent hand work over', async ({ page }) => {
  const S = '_' + Date.now().toString(36);   // names of this attempt only: a retry starts from a clean slate
  test.setTimeout(120000);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  // MOCK_ACTION makes the mock model answer with exactly this action.
  const script = `MOCK_ACTION: {"action":"delegate","agent_name":"fx_helper${S}","input":{"goal":"count the invoices"},"wait":false}`;
  const boss = await makeAgent(page, 'fx_boss'+S, script);
  await makeAgent(page, 'fx_helper'+S, 'Answers briefly.');

  // No line: the boss tries to hand work over and is refused, so nothing is made for the helper.
  const before = await finished(page, need(await api(page, { action: 'run', agent_id: boss, goal: 'go' })).session_id);
  expect(before.tasks.filter(t => t.agent === 'fx_helper'+S)).toHaveLength(0);

  // Draw the line in the Canvas's details, as a person does.
  await go(page, 'Agents');
  await page.locator('#toCanvas').click();
  const cv = page.frameLocator('#canvasFrame');
  await cv.locator('.an-head', { hasText: 'fx_boss'+S }).first().dispatchEvent('click');   // the board may still be settling: a real click can land on a card that is moving
  await expect(cv.locator(`aside.inspector[aria-label="fx_boss${S}"]`)).toBeVisible({ timeout: 20000 });
  await cv.getByLabel('Add who it hands work to').selectOption({ label: 'fx_helper'+S });
  await expect.poll(async () => (await api(page, { action: 'permissions.list', agent_id: boss })).permissions?.some(p => p.type === 'agent' && p.ref === 'fx_helper'+S),
    { timeout: 20000 }).toBe(true);

  // With the line: the same request now ends with a task for the helper, and it ran.
  const after = await finished(page, need(await api(page, { action: 'run', agent_id: boss, goal: 'go again' })).session_id, 90000);
  const helperTask = after.tasks.find(t => t.agent === 'fx_helper'+S);
  expect(helperTask, 'the helper got a task').toBeTruthy();
  expect(helperTask.parent_task_id).toBe(after.tasks.find(t => t.agent === 'fx_boss'+S).task_id);
  expect(helperTask.status).toBe('completed');
});

test('the lead of a room is the one who gets a message that calls nobody', async ({ page }) => {
  const S = '_' + Date.now().toString(36);
  test.setTimeout(120000);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  const lead = await makeAgent(page, 'fx_room_lead'+S, 'Answers briefly.');
  const mate = await makeAgent(page, 'fx_room_mate'+S, 'Answers briefly.');
  const room = need(await api(page, { action: 'rooms.create', name: 'fx-lead-room'+S })).room_id;
  for (const id of [lead, mate]) need(await api(page, { action: 'rooms.member_add', room_id: room, agent_id: id }));

  await go(page, 'Chat');
  await page.locator('#convList .convItem', { hasText: 'fx-lead-room'+S }).click();
  await page.locator('#view .row', { hasText: 'fx_room_lead'+S }).getByRole('button', { name: 'Make lead' }).click();
  await expect.poll(async () => (await api(page, { action: 'rooms.get', room_id: room })).room.lead_agent_id, { timeout: 20000 }).toBe(lead);

  await page.locator('#rmText').fill('Who is looking at the quarter figures?');
  await page.locator('#rmSend').click();
  // Nobody was called by name, yet an agent answered, and it was the lead and nobody else.
  // First the server's side (so a failure says where it stopped), then what the page shows.
  let got;
  await expect.poll(async () => {
    got = await api(page, { action: 'rooms.get', room_id: room });
    return (got.messages || []).some(m => m.by_agent && m.kind === 'say');
  }, { timeout: 60000, message: () => 'no agent answered in the room: ' + JSON.stringify({ lead: got?.room?.lead_agent_id, want: lead, status: got?.room?.status, messages: (got?.messages || []).map(m => [m.author, m.kind, String(m.text || '').slice(0, 60)]) }) }).toBe(true);
  await expect(page.locator('#rmThread .msg', { hasText: 'Allgres mock runtime OK' })).toBeVisible({ timeout: 30000 });
  const answers = got.messages.filter(m => m.by_agent && m.kind === 'say');
  expect(answers.length).toBeGreaterThan(0);
  expect(answers.every(m => m.author === 'fx_room_lead'+S)).toBe(true);
});

test('a price typed beside a model is the price that counts toward a room\'s cost', async ({ page }) => {
  const S = '_' + Date.now().toString(36);
  test.setTimeout(120000);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  const agent = await makeAgent(page, 'fx_priced'+S, 'Answers briefly.');
  const room = need(await api(page, { action: 'rooms.create', name: 'fx-cost-room'+S })).room_id;
  need(await api(page, { action: 'rooms.member_add', room_id: room, agent_id: agent }));

  await go(page, 'Models & prices');
  const prov = page.locator('details.mrProv[data-prov="fx_mock"]');
  await expect(prov).toBeVisible();
  if ((await prov.getAttribute('open')) === null) await prov.locator('summary').click();
  const row = prov.locator('tr[data-model="allgres-mock"]');
  await expect(row).toBeVisible({ timeout: 30000 });
  await row.locator('.mrIn').fill('5');
  await row.locator('.mrOut').fill('10');
  await row.locator('.mrPriceSave').click();
  await expect(prov.locator('tr[data-model="allgres-mock"] .mrIn')).toHaveValue('5');

  need(await api(page, { action: 'rooms.post', room_id: room, text: 'hello @fx_priced'+S }));
  await expect.poll(async () => Number((await api(page, { action: 'rooms.get', room_id: room })).room.cost_usd), { timeout: 60000 }).toBeGreaterThan(0);
});

test('a model that is switched off is not offered, is refused by Use on agents, and fails an agent set to it', async ({ page }) => {
  const S = '_' + Date.now().toString(36);
  test.setTimeout(90000);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  await makeAgent(page, 'fx_off_target'+S, 'Answers briefly.');
  const offered = async () => (await api(page, { action: 'providers.available' })).providers.find(p => p.name === 'fx_mock')?.available_models || [];

  await go(page, 'Models & prices');
  const prov = page.locator('details.mrProv[data-prov="fx_mock"]');
  if ((await prov.getAttribute('open')) === null) await prov.locator('summary').click();
  const row = prov.locator('tr[data-model="allgres-mock-embed"]');
  await expect(row).toBeVisible({ timeout: 30000 });
  expect(await offered()).toContain('allgres-mock-embed');
  await row.locator('.mrOn').uncheck();
  await expect.poll(offered, { timeout: 20000 }).not.toContain('allgres-mock-embed');

  // "Use on agents…" refuses it. An agent that was set to it some other way says why it cannot
  // work, and its turn fails instead of calling the model.
  const agents = (await api(page, { action: 'agents.list' })).agents;
  const target = agents.find(a => a.name === 'fx_off_target'+S);
  const applied = await api(page, { action: 'models.apply', provider: 'fx_mock', model: 'allgres-mock-embed', agent_ids: [target.agent_id] });
  expect(applied.ok).toBe(false);
  need(await api(page, { action: 'agents.update', agent_id: target.agent_id, llm_config: { provider: 'fx_mock', model: 'allgres-mock-embed' } }));
  const listed = (await api(page, { action: 'agents.list' })).agents.find(a => a.agent_id === target.agent_id);
  expect(listed.model_issue).toMatch(/switched off/);
  const ran = await finished(page, need(await api(page, { action: 'run', agent_id: target.agent_id, goal: 'go' })).session_id);
  expect(ran.tasks[0].status).toBe('failed');
  need(await api(page, { action: 'agents.update', agent_id: target.agent_id, llm_config: { provider: 'fx_mock', model: 'allgres-mock' } }));
  // Switch it back on so later tests find it.
  await prov.locator('tr[data-model="allgres-mock-embed"] .mrOn').check();
  await expect.poll(offered, { timeout: 20000 }).toContain('allgres-mock-embed');
});

test('an agent switched off in the Canvas takes no work, and switched on takes it again', async ({ page }) => {
  const S = '_' + Date.now().toString(36);
  test.setTimeout(120000);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  const id = await makeAgent(page, 'fx_switch'+S, 'Answers briefly.');
  await page.locator('#toCanvas').click();
  const cv = page.frameLocator('#canvasFrame');
  await cv.locator('.an-head', { hasText: 'fx_switch'+S }).first().dispatchEvent('click');
  const insp = cv.locator(`aside.inspector[aria-label="fx_switch${S}"]`);
  await expect(insp).toBeVisible({ timeout: 20000 });
  const sw = insp.getByRole('switch');
  if ((await sw.getAttribute('aria-checked')) === 'true') await sw.click();
  await expect.poll(async () => (await api(page, { action: 'agents.list' })).agents.find(a => a.agent_id === id).is_active, { timeout: 20000 }).toBe(false);
  const refused = await api(page, { action: 'run', agent_id: id, goal: 'work please' });
  expect(refused.ok).toBe(false);

  await sw.click();
  await expect.poll(async () => (await api(page, { action: 'agents.list' })).agents.find(a => a.agent_id === id).is_active, { timeout: 20000 }).toBe(true);
  const done = await finished(page, need(await api(page, { action: 'run', agent_id: id, goal: 'work please' })).session_id);
  expect(done.tasks[0].status).toBe('completed');
});

test('an archived chat leaves the list and takes no more messages', async ({ page }) => {
  test.setTimeout(90000);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  page.on('dialog', d => d.accept());
  await go(page, 'Chat');
  await expect(page.locator('#convList .convItem').first()).toBeVisible();   // the list has arrived
  await page.locator('#convNew').click();
  // (A chat that is already blank is the one "New chat" gives back; if the pane has not shown it, pick it from the list.)
  if (!(await page.locator('#convArchive').isVisible({ timeout: 3000 }).catch(() => false))) await page.locator('#convList .convItem', { hasText: 'New chat' }).first().click();
  await expect(page.locator('#convArchive')).toBeVisible();
  const id = await page.evaluate(() => state.convId);
  expect(id).toBeTruthy();
  await page.locator('#convArchive').click();
  await expect(page.locator(`#convList .convItem[data-id="${id}"]`)).toHaveCount(0);
  const listed = (await api(page, { action: 'conv.list' })).conversations.map(c => c.conversation_id);
  expect(listed).not.toContain(id);
  const sent = await api(page, { action: 'conv.send', conversation_id: id, message: 'still there?' });
  expect(sent.ok).toBe(false);
});

test('a model step added to a procedure is asked, answered and counted', async ({ page }) => {
  test.setTimeout(90000);
  const S = Date.now().toString(36);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  const name = 'fx_triage_' + S;
  // The result carries "proposal_id" because that is what makes the mock stop repeating its action.
  need(await api(page, { action: 'procedures.create', name, content: 'Triage a message.',
    body: `BEGIN p_result := jsonb_build_object('proposal_id', 'none', 'kind', allgres_private.fn_infer('classify', p_args->'text')->>'category'); END` }));
  const open = async () => page.locator(`.editProc[data-id="${(await api(page, { action: 'procedures.list' })).procedures.find(p => p.name === name).procedure_id}"]`).click();
  await go(page, 'Abilities');
  await open();
  await page.locator('#stepAdd').click();
  await page.locator('#stName').fill('classify');
  await page.locator('#stText').fill('Classify the message.\nMOCK_ACTION: {"category":"bug"}');
  await page.locator('#stFormat').fill('{"type":"object"');
  await page.locator('#stSave').click();
  await expect(page.locator('body')).toContainText('The answer format is not valid JSON.');
  await page.locator('#stFormat').fill('{"type":"object","fields":{"category":{"type":"string","one_of":["bug","question"]}}}');
  await page.locator('#stSave').click();
  await expect(page.locator('#pcSteps')).toContainText('Calls: 0');
  await page.locator('#closeM').click();

  const agent = await makeAgent(page, 'fx_triager_' + S, `MOCK_ACTION: {"action":"run_procedure","procedure":"${name}","args":{"text":"it crashes"}}`);
  need(await api(page, { action: 'permissions.grant', agent_id: agent, type: 'procedure', ref: name }));
  await expect.poll(async () => (await api(page, { action: 'procedures.list' })).procedures.find(p => p.name === name).build_status, { timeout: 15000 }).toBe('built');
  const run = need(await api(page, { action: 'run', agent_id: agent, goal: 'triage ' + S }));
  const s = await finished(page, run.session_id);
  expect(JSON.stringify(s)).toMatch(/"kind":\s*"bug"/);
  await open();
  await expect(page.locator('#pcSteps')).toContainText('Calls: 1');
});

test('a schedule set to a procedure runs it without the agent, and says when the agent took over', async ({ page }) => {
  test.setTimeout(90000);
  const S = Date.now().toString(36);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  const agent = await makeAgent(page, 'fx_sched' + S, 'Answers briefly.');
  const name = 'fx_daily_' + S;
  const id = need(await api(page, { action: 'procedures.create', name, content: 'Daily numbers.',
    body: "BEGIN IF p_args->>'region' = 'mars' THEN p_result := '{\"fallback\":true,\"reason\":\"unknown region\"}'; ELSE p_result := '{\"answer\":\"12 orders\"}'; END IF; END" })).procedure_id;
  await expect.poll(async () => (await api(page, { action: 'procedures.get', procedure_id: id })).procedure.build_status, { timeout: 20000 }).toBe('built');
  need(await api(page, { action: 'permissions.grant', agent_id: agent, type: 'procedure', ref: name }));

  await go(page, 'Schedules');
  await page.locator('#newSched').click();
  await page.locator('#nscName').fill('fx-daily-' + S);
  await page.locator('#nscAgent').selectOption(agent);
  await page.locator('#nscGoal').fill('Report the orders of the day.');
  await expect(page.locator('#scArgs')).toBeHidden();
  await page.locator('#scProc').selectOption(id);
  await page.locator('#scArgs').fill('{"region":"seoul"}');
  await page.locator('#saveNewSched').click();
  const row = page.locator('#view tr', { hasText: 'fx-daily-' + S });
  await expect(row).toContainText('Procedure: ' + name);
  const get = async () => (await api(page, { action: 'schedules.list' })).schedules.find(s => s.name === 'fx-daily-' + S);
  const run = async () => { const s = await get(); return s.last_session_id ? (await api(page, { action: 'sessions.get', session_id: s.last_session_id })) : null; };
  // It is due at once, and nobody presses anything.
  await expect.poll(async () => JSON.stringify(await run()), { timeout: 30000 }).toContain('12 orders');

  await row.getByRole('button', { name: 'Edit' }).click();
  await page.locator('#scArgs').fill('{"region":"mars"}');
  await page.locator('#saveSched').click();
  await expect.poll(async () => (await get()).procedure_args.region).toBe('mars');
  await row.getByRole('button', { name: 'Run now' }).click();
  await expect.poll(async () => { const s = await get(); return s.last_handover; }, { timeout: 30000 }).toBe('unknown region');
  await go(page, 'Activity');
  await go(page, 'Schedules');
  await expect(row).toContainText('The agent took over the last run: unknown region');
});

test('a new chat is not covered by a room that finishes loading late', async ({ page }) => {
  const S = Date.now().toString(36);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  need(await api(page, { action: 'rooms.create', name: 'fx-late-room' + S }));
  await go(page, 'Chat');
  await expect(page.locator('#convList .convItem', { hasText: 'fx-late-room' + S })).toBeVisible();
  await page.route('**/api/v1/rpc', async route => {
    if (route.request().postDataJSON().action === 'rooms.get') await new Promise(r => setTimeout(r, 2000));
    return route.continue();
  });
  await page.locator('#convList .convItem', { hasText: 'fx-late-room' + S }).click();
  await page.locator('#convNew').click();
  await expect(page.locator('#convInput')).toBeVisible();
  await page.waitForTimeout(3000);
  await expect(page.locator('#convInput')).toBeVisible();
  await page.unrouteAll({ behavior: 'wait' });
});

test('a conversation picked while a new chat is still being made stays', async ({ page }) => {
  const S = Date.now().toString(36);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  const agent = await makeAgent(page, 'fx_pick' + S, 'Answers briefly.');
  const old = need(await api(page, { action: 'conv.new', agent_id: agent })).conversation_id;
  await go(page, 'Chat');
  const item = page.locator(`#convList .convItem[data-id="${old}"]`);
  await expect(item).toBeVisible();
  await expect(page.locator('#convInput')).toBeVisible();
  let made = false;
  await page.route('**/api/v1/rpc', async route => {
    if (route.request().postDataJSON().action !== 'conv.new') return route.continue();
    await new Promise(r => setTimeout(r, 1500));
    await route.continue();
    made = true;
  });
  await page.locator('#convNew').click();
  await item.click();
  await expect.poll(() => made, { timeout: 10000 }).toBe(true);
  await page.waitForTimeout(1500);
  await expect(item).toHaveClass(/primary/);
  await expect(page.locator('#convInput')).toHaveAttribute('placeholder', new RegExp('fx_pick' + S));
  await page.unrouteAll({ behavior: 'wait' });
});

test('a schedule is registered as a kind of work, judged by a check and by a person, and its steps are read', async ({ page }) => {
  test.setTimeout(90000);
  const S = Date.now().toString(36);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  const agent = await makeAgent(page, 'fx_work' + S, 'Answers briefly.');
  const fn = need(await api(page, { action: 'functions.create', name: 'fx_check_' + S, description: 'check', handler: 'plpgsql',
    body: "BEGIN RETURN jsonb_build_object('pass', false, 'reason', 'too short: ' || length(p_args->>'answer')); END;" })).function_id;
  const sched = need(await api(page, { action: 'schedules.create', name: 'fx-work-' + S, agent_id: agent, goal: 'Say how the day went.', interval_seconds: 86400 })).schedule_id;
  const list = async () => (await api(page, { action: 'work.list' })).kinds.find(k => k.name === 'fx-work-' + S);

  // From the schedule to its kind of work, which takes in the runs it already has.
  for (let i = 0; i < 4; i++) need(await api(page, { action: 'schedules.run_now', schedule_id: sched }));
  await expect.poll(async () => (await api(page, { action: 'schedules.list' })).schedules.find(s => s.schedule_id === sched).run_count, { timeout: 20000 }).toBe(5);
  await go(page, 'Schedules');
  await page.locator('#view tr', { hasText: 'fx-work-' + S }).getByRole('button', { name: 'Analyze' }).click();
  await expect(page.locator('#wkEdit')).toBeVisible();
  await expect.poll(async () => (await list()).open, { timeout: 30000 }).toBe(5);
  await go(page, 'Activity');
  await go(page, 'Kinds of work');
  const row = page.locator('#view tr', { hasText: 'fx-work-' + S });
  await expect(row).toContainText('Part code, part model');
  await row.getByRole('button', { name: 'Open' }).click();
  await expect(page.locator('#wkShape')).toContainText('Give the answer');

  // A person's word, and changing it.
  const first = page.locator('[data-task]').first();
  await first.getByRole('button', { name: 'Right', exact: true }).click();
  await expect(first.locator('.status')).toHaveText('right');
  expect((await list()).passed).toBe(1);
  await first.getByRole('button', { name: 'Wrong', exact: true }).click();
  await page.locator('#wkExpected').fill('It went well.');
  await page.locator('#wkWrongGo').click();
  await expect(first.locator('.status')).toHaveText('wrong');
  await expect(first).toContainText('Right answer: It went well.');
  expect((await list()).failed).toBe(1);

  // A check function judges only what finishes from now on.
  await page.locator('#wkEdit').click();
  await page.locator('#wkCheck').selectOption(fn);
  await page.locator('#wkSave').click();
  await expect(page.locator('#modal')).toBeHidden();
  need(await api(page, { action: 'schedules.run_now', schedule_id: sched }));
  await expect.poll(async () => (await list()).failed, { timeout: 30000 }).toBe(2);
  expect((await list()).open).toBe(4);
  await go(page, 'Activity');
  await go(page, 'Kinds of work');
  await row.getByRole('button', { name: 'Open' }).click();
  await expect(page.locator('[data-task]').first()).toContainText('Check: too short');

  // What the agent answered is shown as it is, even when it is a word the page would translate.
  await page.evaluate(async () => { PREFS.lang = 'ko'; await setUiLang('ko', false); document.querySelector('.wkAnswer').parentElement.insertAdjacentHTML('beforeend', '<div class="wkProbe"><b translate="no">none</b><i>none</i></div>'); });
  await expect(page.locator('.wkProbe i')).toHaveText('없음');
  await expect(page.locator('.wkProbe b')).toHaveText('none');
  await expect(page.locator('.wkAnswer').first()).toHaveAttribute('translate', 'no');
});

test('a cheaper model is found for a step: nothing is asked before Start, the right one is assigned and can be undone', async ({ page }) => {
  test.setTimeout(120000);
  const S = Date.now().toString(36);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  // Three models at the mock, which answers by the name of the model asked.
  const prov = 'fx_steps' + S;
  const provider_id = need(await api(page, { action: 'provider.create', name: prov, kind: 'openai_compat', base_url: baseURL + '/mock', allow_private_network: true })).provider_id;
  for (const [model, price] of [['fx-large', 0.01], ['fx-medium', 0.002], ['fx-small', 0.001]]) {
    need(await api(page, { action: 'models.registry_add', provider: prov, model }));
    need(await api(page, { action: 'model_prices.set', provider_id, model, input_price_per_1k: price, output_price_per_1k: price }));
  }
  need(await api(page, { action: 'agents.create', name: 'fx_step' + S, system_prompt: 'Works.', llm_config: { provider: prov, model: 'fx-large' }, is_active: true }));
  const agent = (await api(page, { action: 'agents.list' })).agents.find(x => x.name === 'fx_step' + S).agent_id;
  const name = 'fx_steps_' + S;
  const id = need(await api(page, { action: 'procedures.create', name, content: 'classifies', body: "BEGIN p_result := jsonb_build_object('answer', allgres_private.fn_infer('classify', p_args->'text')); END;" })).procedure_id;
  need(await api(page, { action: 'procedures.steps.save', procedure_id: id, step: 'classify', instructions: 'Classify.\nMOCK_BY_MODEL: {"fx-small": "wish", "fx-medium": "bug", "fx-large": "bug"}', answer_format: { type: 'text', one_of: ['bug', 'wish'] } }));
  need(await api(page, { action: 'permissions.grant', agent_id: agent, type: 'procedure', ref: name }));
  await expect.poll(async () => (await api(page, { action: 'procedures.get', procedure_id: id })).procedure?.build_status, { timeout: 20000 }).toBe('built');
  const sched = need(await api(page, { action: 'schedules.create', name: 'fx-steps-' + S, agent_id: agent, goal: 'Classify it.', interval_seconds: 86400, procedure_id: id, procedure_args: { text: 'It crashes' } })).schedule_id;
  const step = () => api(page, { action: 'procedures.steps.get', procedure_id: id, step: 'classify' });
  await expect.poll(async () => (await step()).cases.length, { timeout: 30000 }).toBe(1);

  // From the schedule's kind of work to its step.
  await go(page, 'Schedules');
  await page.locator('#view tr', { hasText: 'fx-steps-' + S }).getByRole('button', { name: 'Analyze' }).click();
  await page.locator('#wkSteps .wkStep').click();
  await expect(page.locator('#stNow')).toHaveText('fx-large');
  await expect(page.locator('#stFew')).toBeVisible();
  await page.locator('.stRight').click();
  await expect(page.locator('[data-case] .status')).toHaveText('right');
  for (let i = 1; i <= 4; i++) {
    await page.locator('#stAddCase').click();
    await page.locator('#csInput').fill('It breaks ' + i);
    await page.locator('#csExpected').fill(i === 1 ? 'nonsense' : 'bug');
    await page.locator('#csSave').click();
    if (i === 1) {
      await expect(page.locator('#toast')).toContainText('does not fit');
      await page.locator('#csExpected').fill('bug');
      await page.locator('#csSave').click();
    }
    await expect(page.locator('[data-case]')).toHaveCount(i + 1);
  }

  // The dearer and the unpriced cannot be chosen; nothing was tried yet.
  expect((await step()).trials).toEqual([]);
  for (const m of ['fx-small', 'fx-medium']) await page.locator('tr', { hasText: prov + ' / ' + m }).locator('.stCand').check();
  await page.locator('#stStart').click();
  await expect(page.locator('#stTrial')).toHaveAttribute('data-status', 'assigned', { timeout: 40000 });
  await expect(page.locator('#stTrial [data-model="fx-small"] .status')).toHaveText('wrong');
  await expect(page.locator('#stTrial [data-model="fx-medium"]')).toContainText('5 of 5');
  await expect(page.locator('#stNow')).toHaveText('fx-medium');
  // The next run uses it.
  need(await api(page, { action: 'schedules.run_now', schedule_id: sched }));
  await expect.poll(async () => (await api(page, { action: 'procedures.get', procedure_id: id })).steps[0].calls, { timeout: 30000 }).toBe(2);
  await page.locator('#stUndo').click();
  await expect(page.locator('#stNow')).toHaveText('fx-large');
  await expect(page.locator('#stUndo')).toHaveCount(0);

  // A cheaper model appears: Home tells, nothing is asked, and "Not now" ends it.
  need(await api(page, { action: 'models.registry_add', provider: prov, model: 'fx-fresh' }));
  need(await api(page, { action: 'model_prices.set', provider_id, model: 'fx-fresh', input_price_per_1k: 0.0005, output_price_per_1k: 0.0005 }));
  const news = page.locator('[data-news]', { hasText: name });
  await go(page, 'Home');
  await expect(news).toHaveAttribute('data-news', 'new_models');
  await news.getByRole('button', { name: 'Open' }).click();
  await expect(page.locator('#stNew')).toContainText('fx-fresh');
  await page.locator('#stNotNow').click();
  await expect(page.locator('#stNew')).toHaveCount(0);
  expect((await step()).trials).toHaveLength(1);

  // Assigned again, and wrong three times by a person's word: it is taken off, and Home tells.
  await page.locator('tr', { hasText: prov + ' / fx-medium' }).locator('.stCand').check();
  await page.locator('#stStart').click();
  await expect(page.locator('#stNow')).toHaveText('fx-medium', { timeout: 40000 });
  for (let i = 0; i < 3; i++) need(await api(page, { action: 'schedules.run_now', schedule_id: sched }));
  await expect.poll(async () => (await api(page, { action: 'procedures.get', procedure_id: id })).steps[0].calls, { timeout: 30000 }).toBe(5);
  await page.locator('[data-case]', { hasText: 'It crashes' }).locator('.stWrong').click();
  await page.locator('#csExpected').fill('wish');
  await page.locator('#csSave').click();
  await expect(page.locator('#stSlipped')).toContainText('3 of 3 wrong');
  await expect(page.locator('#stSlipped')).toContainText('no other approved model');
  await expect(page.locator('#stNow')).toHaveText('fx-large');
});

test('a schedule\'s work is turned into a procedure: written by the creator, tried, judged, approved, and then no agent takes a turn', async ({ page }) => {
  test.setTimeout(150000);
  const S = Date.now().toString(36);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  // A provider of its own: another test sets a high price on the shared one, which would use up the budget.
  const prov = 'fx_drafts' + S;
  need(await api(page, { action: 'provider.create', name: prov, kind: 'openai_compat', base_url: baseURL + '/mock', allow_private_network: true }));
  need(await api(page, { action: 'agents.create', name: 'fx_draft' + S, system_prompt: 'MOCK_SCRIPT: all is well', llm_config: { provider: prov, model: 'allgres-mock' }, is_active: true }));
  const agent = (await api(page, { action: 'agents.list' })).agents.find(x => x.name === 'fx_draft' + S).agent_id;
  const name = 'fx-draft-' + S;
  const sched = need(await api(page, { action: 'schedules.create', name, agent_id: agent, goal: 'Say how things are.', interval_seconds: 86400 })).schedule_id;
  // The mock creator answers with the action in the description, which only the creator is sent.
  const answer = text => 'How things are.\nMOCK_ACTION: ' + JSON.stringify({ action: 'draft_procedure', reason: 'it is always the same', steps: [],
    body: `BEGIN p_result := jsonb_build_object('answer', '${text}'); END;` });
  const kind = need(await api(page, { action: 'work.save', name, description: answer('all is fine'), schedule_id: sched })).kind_id;
  const get = async () => await api(page, { action: 'work.get', kind_id: kind });
  for (let i = 0; i < 5; i++) need(await api(page, { action: 'schedules.run_now', schedule_id: sched }));
  await expect.poll(async () => (await get()).results.length, { timeout: 40000 }).toBe(6);

  await go(page, 'Kinds of work');
  await page.locator('#view tr', { hasText: name }).getByRole('button', { name: 'Open' }).click();
  const panel = page.locator('#wkDraft');
  await expect(panel).toHaveAttribute('data-state', 'none');
  expect((await get()).draft).toBeNull();
  await expect(page.locator('#wdNeeded')).toHaveValue('30');
  await page.locator('#wdNeeded').fill('3');
  // The creator has no model of its own here: the schedule's agent's is offered.
  await expect(page.locator('#wdWriter')).toContainText(prov + ' / allgres-mock');
  await page.locator('#wdStart').click();
  // Other words than the agent's: a person has to say.
  await expect(panel).toHaveAttribute('data-state', 'judge', { timeout: 60000 });
  await expect(page.locator('#wdApprove')).toHaveCount(0);
  const run = panel.locator('[data-run]').first();
  await expect(run).toContainText('all is fine');
  await expect(run).toContainText('all is well');
  await run.getByRole('button', { name: 'Wrong', exact: true }).click();
  await expect(panel).toHaveAttribute('data-state', 'wrong');
  await expect.poll(async () => (await get()).draft.counts.wrong).toBe(1);
  // A person's word does not set the creator off again by itself.
  await page.waitForTimeout(1500);
  expect((await get()).draft).toMatchObject({ attempt: 1, state: 'wrong' });

  // Home says that it waits; from there it is written again, with a note.
  await go(page, 'Home');
  await page.locator('.hmDraft[data-id="' + kind + '"]').click();
  need(await api(page, { action: 'work.save', kind_id: kind, name, description: answer('all  is well') }));
  await page.locator('#wdRevise').click();
  await page.locator('#wdNote').fill('Use the words of the agent.');
  await page.locator('#wdGo').click();
  await expect(panel).toHaveAttribute('data-state', 'ready', { timeout: 60000 });
  await expect(page.locator('#wdProven')).toHaveText('3 of 3');
  await page.locator('#wdBody summary').click();
  await expect(page.locator('#wdBody pre')).toContainText('all  is well');
  page.once('dialog', d => d.accept());
  await page.locator('#wdApprove').click();
  await expect(panel).toHaveAttribute('data-state', 'approved');

  const s = need(await api(page, { action: 'schedules.run_now', schedule_id: sched }));
  expect((await finished(page, s.session_id)).tasks[0].status).toBe('completed');
  await expect.poll(async () => (await get()).results[0].answer, { timeout: 20000 }).toBe('all  is well');

  // The agent's instructions change: the work goes back to it, Home says so, and the procedure is tried again.
  need(await api(page, { action: 'agents.update', agent_id: agent, system_prompt: 'Be brief.\nMOCK_SCRIPT: all is well' }));
  await go(page, 'Home');
  await page.locator('.hmDraft[data-id="' + kind + '"]').click();
  await expect(panel).toHaveAttribute('data-state', 'changed');
  await expect(page.locator('#wdChanged')).toContainText('instructions');
  const back = need(await api(page, { action: 'schedules.run_now', schedule_id: sched }));
  expect((await finished(page, back.session_id)).tasks[0].status).toBe('completed');
  await expect.poll(async () => (await get()).results[0].answer, { timeout: 20000 }).toBe('all is well');
  await page.locator('#wdRetry').click();
  await expect(page.locator('#wdNeeded')).toHaveValue('3');
  await page.locator('#wdGo').click();
  await expect(panel).toHaveAttribute('data-state', 'waiting', { timeout: 30000 });
  await expect(page.locator('#wdProven')).toHaveText('1 of 3');
  for (let i = 0; i < 2; i++) need(await api(page, { action: 'schedules.run_now', schedule_id: sched }));
  await expect.poll(async () => (await get()).draft.state, { timeout: 40000 }).toBe('ready');
  await go(page, 'Home');
  await page.locator('.hmDraft[data-id="' + kind + '"]').click();
  page.once('dialog', d => d.accept());
  await page.locator('#wdApprove').click();
  await expect(panel).toHaveAttribute('data-state', 'approved');

  // It is an ordinary procedure now, which may only read until someone says otherwise.
  const id = (await get()).procedure_id;
  const proc = async () => (await api(page, { action: 'procedures.get', procedure_id: id })).procedure;
  expect(await proc()).toMatchObject({ name, read_only: true });
  await page.evaluate(async id => procedureModal((await rpc('procedures.get', { procedure_id: id })).procedure), id);
  await expect(page.locator('#pcReadOnly')).toBeChecked();
  await page.locator('#pcReadOnly').uncheck();
  await page.locator('#savePc').click();
  await expect.poll(async () => (await proc()).read_only).toBe(false);
});

test('an agent\'s work goes to the cheapest model that gets every run right, and back when a person says so', async ({ page }) => {
  test.setTimeout(150000);
  const S = Date.now().toString(36);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  const prov = 'fx_work' + S;
  const provider_id = need(await api(page, { action: 'provider.create', name: prov, kind: 'openai_compat', base_url: baseURL + '/mock', allow_private_network: true })).provider_id;
  for (const [model, price] of [['fw-large', 0.01], ['fw-medium', 0.002], ['fw-small', 0.001]]) {
    need(await api(page, { action: 'models.registry_add', provider: prov, model }));
    if (model !== 'fw-large') need(await api(page, { action: 'model_prices.set', provider_id, model, input_price_per_1k: price, output_price_per_1k: price }));
  }
  need(await api(page, { action: 'agents.create', name: 'fx_work' + S, system_prompt: 'Works.', llm_config: { provider: prov, model: 'fw-large' }, is_active: true }));
  const agent = (await api(page, { action: 'agents.list' })).agents.find(x => x.name === 'fx_work' + S).agent_id;
  const say = answer => JSON.stringify({ action: 'final_answer', answer });
  const goal = 'Say how things are.\nMOCK_BY_MODEL: ' + JSON.stringify({ 'fw-large': say('all is well'), 'fw-medium': say('all is fine'), 'fw-small': [JSON.stringify({ action: 'remember', content: 'x' }), say('all is well')] });
  const name = 'fx-work-' + S;
  const sched = need(await api(page, { action: 'schedules.create', name, agent_id: agent, goal, interval_seconds: 86400 })).schedule_id;
  const kind = need(await api(page, { action: 'work.save', name, agent_id: agent })).kind_id;
  const get = async () => await api(page, { action: 'work.get', kind_id: kind });
  const run = async () => { const s = need(await api(page, { action: 'schedules.run_now', schedule_id: sched })); return (await finished(page, s.session_id)).tasks[0]; };
  for (let i = 0; i < 4; i++) await run();
  await expect.poll(async () => (await get()).results.length, { timeout: 40000 }).toBe(5);

  // It says what is missing first.
  await go(page, 'Kinds of work');
  await page.locator('#view tr', { hasText: name }).getByRole('button', { name: 'Open' }).click();
  await expect(page.locator('#wmIssue')).toContainText('set a price');
  need(await api(page, { action: 'model_prices.set', provider_id, model: 'fw-large', input_price_per_1k: 0.01, output_price_per_1k: 0.01 }));
  await page.locator('#wkBack').click();
  await page.locator('#view tr', { hasText: name }).getByRole('button', { name: 'Open' }).click();
  await expect(page.locator('#stCases')).toHaveValue('30');
  await page.locator('#stStart').click();
  await expect(page.locator('#toast, .toast').first()).toContainText('Choose at least one model');
  await page.locator('label', { hasText: prov + ' / fw-small' }).locator('.stCand').check();
  await page.locator('label', { hasText: prov + ' / fw-medium' }).locator('.stCand').check();
  await page.locator('#stCases').fill('5');
  await page.locator('#stStart').click();
  await expect(page.locator('#stTrial')).toHaveAttribute('data-status', 'running');

  // The cheapest one wants to write: out. The next says it in other words, which a person judges.
  await run();
  const row = m => page.locator('#stTrial tr[data-model="' + m + '"]');
  await expect(row('fw-small')).toContainText('wrong', { timeout: 20000 });
  await run();
  const open = page.locator('#wkModels [data-run]');
  await expect(open).toHaveCount(1, { timeout: 20000 });
  await expect(open).toContainText('all is fine');
  await expect(open).toContainText('all is well');
  await expect(page.locator('#stNow')).toHaveText('fw-large');
  await open.getByRole('button', { name: 'Right', exact: true }).click();
  await expect(row('fw-medium')).toContainText('1 of 5');
  await go(page, 'Home');
  for (let i = 0; i < 4; i++) await run();
  await expect.poll(async () => (await get()).models.trials[0].open.length, { timeout: 40000 }).toBe(4);
  await go(page, 'Home');
  await expect(page.locator('[data-work-news="judge"]', { hasText: name })).toContainText('4 answers to judge');
  await page.locator('.hmDraft[data-id="' + kind + '"]').click();
  for (let left = 4; left > 0; left--) {
    await expect(open).toHaveCount(left);
    await open.first().getByRole('button', { name: 'Right', exact: true }).click();
  }
  await expect(page.locator('#stTrial')).toHaveAttribute('data-status', 'assigned', { timeout: 20000 });
  await expect(page.locator('#stNow')).toHaveText('fw-medium');
  expect((await run()).output.answer).toBe('all is fine');
  await expect.poll(async () => (await get()).results[0].assigned).toBe('fw-medium');

  // Changed instructions take it out of use, and Home says so. Then back for good.
  need(await api(page, { action: 'agents.update', agent_id: agent, system_prompt: 'Works well.' }));
  await go(page, 'Home');
  await page.locator('[data-work-news="changed"]', { hasText: name }).getByRole('button').click();
  await expect(page.locator('#wmChanged')).toContainText('instructions');
  await expect(page.locator('#stNow')).toHaveText('fw-large');
  await page.locator('#stUndo').click();
  await expect(page.locator('#stUndo')).toHaveCount(0);
  expect((await run()).output.answer).toBe('all is well');
});

test('a tool that takes long is shown at work on its server, and the task goes on with its result', async ({ page }) => {
  test.setTimeout(90000);
  const S = Date.now().toString(36);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  const agent = await makeAgent(page, 'fx_long' + S, 'Answers briefly.');
  const conn = need(await api(page, { action: 'mcp.connect', name: 'fx_long_' + S, base_url: baseURL + '/mock/mcp-tasks-2026', auth_kind: 'none', allow_private_network: true })).connection_id;
  const tool = async () => (await api(page, { action: 'mcp.tools', connection_id: conn })).tools.find(t => t.tool_name === 'get_status');
  await expect.poll(async () => !!(await tool()), { timeout: 20000 }).toBe(true);
  need(await api(page, { action: 'mcp.tool_risk', connection_id: conn, tool: 'get_status', risk: 'read' }));
  need(await api(page, { action: 'mcp.tool_register', connection_id: conn, tool: 'get_status' }));
  const fn = await tool();
  const name = 'fx_long_' + S;
  const id = need(await api(page, { action: 'procedures.create', name, content: 'Asks a slow tool.',
    body: `BEGIN p_result := jsonb_build_object('answer', allgres_private.fn_call('${fn.function_name}', '{"job":12,"id":"${name}"}')); END` })).procedure_id;
  need(await api(page, { action: 'functions.bind', procedure_id: id, function_id: fn.function_id }));
  await expect.poll(async () => (await api(page, { action: 'procedures.get', procedure_id: id })).procedure.build_status, { timeout: 20000 }).toBe('built');
  need(await api(page, { action: 'permissions.grant', agent_id: agent, type: 'procedure', ref: name }));
  const goal = 'Ask the slow tool ' + S;
  const sched = need(await api(page, { action: 'schedules.create', name, agent_id: agent, goal, interval_seconds: 86400, procedure_id: id, enabled: false })).schedule_id;
  const session = need(await api(page, { action: 'schedules.run_now', schedule_id: sched })).session_id;
  await expect.poll(async () => (await api(page, { action: 'sessions.get', session_id: session })).tasks.some(t => t.outside), { timeout: 20000 }).toBe(true);

  await go(page, 'Activity');
  await page.locator(`#view .openThread[data-id="${session}"]`).first().click();
  const line = page.locator('.outsideJob');
  await expect(line).toContainText('get_status is working on its own server since');
  await expect(line).toContainText('mock is busy');
  const s = await finished(page, session);
  expect(s.tasks[0].status).toBe('completed');
  expect(JSON.stringify(s.tasks[0])).toContain('mock get_status finished');
  expect(s.tasks[0].outside).toBeFalsy();
});

test('how long a call may take is set in the form of a provider and of a connection', async ({ page }) => {
  const S = Date.now().toString(36);
  await login(page, 'ui_admin', 'ui-admin-password');
  await seed(page);
  const conn = need(await api(page, { action: 'connections.create', name: 'fx_time_' + S, base_url: baseURL + '/mock', allow_private_network: true })).connection_id;
  const provider = async () => (await api(page, { action: 'settings.get' })).providers.find(p => p.name === 'fx_mock').timeout_seconds;
  const connection = async () => (await api(page, { action: 'connections.list' })).connections.find(c => c.connection_id === conn).timeout_seconds;
  expect([await provider(), await connection()]).toEqual([45, 45]);

  await go(page, 'Models & prices');
  await page.locator('#view details', { hasText: 'fx_mock' }).first().locator('.editProvider').click();
  await expect(page.locator('#pTimeout')).toHaveValue('45');
  await page.locator('#pTimeout').fill('4');
  await page.locator('#saveP').click();
  await expect(page.getByText('a call can be given 5 to 3600 seconds')).toBeVisible();
  await page.locator('#pTimeout').fill('600');
  await page.locator('#saveP').click();
  await expect.poll(provider).toBe(600);
  need(await api(page, { action: 'provider.update', provider_id: (await api(page, { action: 'settings.get' })).providers.find(p => p.name === 'fx_mock').provider_id, timeout_seconds: 45 }));

  await go(page, 'APIs');
  await page.locator('#view tr', { hasText: 'fx_time_' + S }).getByRole('button', { name: 'Edit' }).click();
  await page.locator('#cTimeout').fill('120');
  await page.locator('#saveConn').click();
  await expect.poll(connection).toBe(120);
});

test('how long records are kept is set under Settings, forever when empty', async ({ page }) => {
  await login(page, 'ui_admin', 'ui-admin-password');
  const set = async () => { const r = await api(page, { action: 'settings.retention' }); return [r.work_days, r.chats_days, r.audit_days]; };
  expect(await set()).toEqual([null, null, null]);
  await go(page, 'Settings');
  await expect(page.locator('#keepWork')).toHaveValue('');
  await page.locator('#keepWork').fill('0');
  await page.locator('#saveKeep').click();
  await expect(page.getByText('days must be from 1 to 36500')).toBeVisible();
  await page.locator('#keepWork').fill('90');
  await page.locator('#keepAudit').fill('365');
  await page.locator('#saveKeep').click();
  await expect.poll(set).toEqual([90, null, 365]);
  await page.reload();
  await go(page, 'Settings');
  await expect(page.locator('#keepWork')).toHaveValue('90');
  await expect(page.locator('#keepChats')).toHaveValue('');
  await page.locator('#keepWork').fill('');
  await page.locator('#keepAudit').fill('');
  await page.locator('#saveKeep').click();
  await expect.poll(set).toEqual([null, null, null]);
});

test('how many calls go out at once is set under Models & prices', async ({ page }) => {
  await login(page, 'ui_admin', 'ui-admin-password');
  const set = async () => (await api(page, { action: 'settings.get' })).calls_at_once;
  expect(await set()).toEqual({ models: 4, tools: 4 });
  await go(page, 'Models & prices');
  await page.locator('#callsModels').fill('0');
  await page.locator('#saveCalls').click();
  await expect(page.getByText('calls at once must be from 1 to 64')).toBeVisible();
  await page.locator('#callsModels').fill('5');
  await page.locator('#callsTools').fill('7');
  await page.locator('#saveCalls').click();
  await expect.poll(set).toEqual({ models: 5, tools: 7 });
  await page.reload();
  await go(page, 'Models & prices');
  await expect(page.locator('#callsModels')).toHaveValue('5');
  await expect(page.locator('#callsTools')).toHaveValue('7');
  need(await api(page, { action: 'settings.set_calls', models: 4, tools: 4 }));
});
