// Synthetic fixtures only. Run: node --test Tests/catalog.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, symlinkSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { archived, history, historyImage, links, listed, models, readableArchived, routines, search, sessionDetails, sessionFiles, stepDetail } from '../Mac/catalog.mjs';

const root = mkdtempSync(join(tmpdir(), 'sidecar-catalog-'));
process.on('exit', () => rmSync(root, { recursive: true, force: true }));

const bay = new DatabaseSync(join(root, 'bayside.sqlite'));
bay.exec(`CREATE TABLE bayside_events (session TEXT NOT NULL, seq INTEGER NOT NULL, epoch INTEGER NOT NULL,
  at INTEGER NOT NULL, kind TEXT NOT NULL, body TEXT NOT NULL, PRIMARY KEY (session, seq)) WITHOUT ROWID`);
const log = (session, events) => events.forEach((e, i) => bay.prepare(
  'INSERT INTO bayside_events VALUES (?, ?, 1, 0, ?, ?)').run(session, i + 1, e.kind, JSON.stringify(e)));
const user = (requestId, content, extra = {}) => ({ kind: 'input', requestId, mode: 'prompt', message: { role: 'user', content }, ...extra });
const say = (text, more = []) => ({ kind: 'message', turnId: 't', message: { role: 'assistant', content: [...more, { type: 'text', text }] } });
const result = message => ({ kind:'message', message:{role:'toolResult', ...message} });
const browsed = eventID => ({ role: 'steps', eventID, text: '', steps: [{ kind: 'tool', action: 'Used', detail: 'browse', status: 'done', icon: 'tool' }] });

log('chat', [
  user('r1', 'old draft'),                                                    // 1
  { kind: 'update', requestId: 'r1', message: { role: 'user', content: [{ type: 'text', text: 'Hello' }] } }, // 2
  { kind: 'turnStart', turnId: 't1', requestId: 'r1' },                       // 3
  say('Checking', [{ type: 'toolCall', id: 'c1', name: 'browse', arguments: {} }]), // 4
  { kind: 'message', message: { role: 'toolResult', toolCallId: 'c1', content: [{ type: 'text', text: 'TOOL' }] } }, // 5
  say('Hi there'),                                                            // 6
  { kind: 'turnEnd', turnId: 't1', status: 'done' },                          // 7
  user('r2', 'Rewound question'),                                             // 8
  { kind: 'turnStart', turnId: 't2', requestId: 'r2' },                       // 9
  say('Rewound answer'),                                                      // 10
  { kind: 'turnEnd', turnId: 't2', status: 'stopped' },                       // 11
  { kind: 'rewind', requestId: 'rw', to: 7 },                                 // 12
  user('rw:effects', 'The conversation was rewound', { mode: 'notice', quiet: true, from: 'rewind' }), // 13
  user('r3', 'Never sent'), { kind: 'cancel', requestId: 'r3' },              // 14, 15
  user('r4', 'Second'), { kind: 'turnStart', turnId: 't4', requestId: 'r4' }, // 16, 17
  { kind: 'message', message: { role: 'assistant', content: [], stopReason: 'error' } }, // 18
  say('Answer two'), { kind: 'turnStart', turnId: 't5', requestId: 'r3' },     // 19, 20
]);
log('branch', [
  { kind: 'fork', from: 'chat', upTo: 7 },
  user('b1', 'Branch question'), { kind: 'turnStart', turnId: 'b', requestId: 'b1' }, say('Branch answer'),
]);
log('long', Array.from({ length: 1100 }, (_, i) => [user('q' + i, 'Q' + i), { kind: 'turnStart', turnId: 'l' + i, requestId: 'q' + i }, say('A' + i)]).flat());
log('huge', Array.from({ length: 300 }, (_, i) => say(String(i).padEnd(15_000, '.'))));
log('gone', [user('g1', 'secret'), { kind: 'turnStart', turnId: 'g', requestId: 'g1' }, { kind: 'delete' }]);
log('search', [
  result({details:{sources:[
    {id:'a', url:'https://example.org', title:'One\npage'},
    {id:'b', url:'https://example.org/', title:'Second'},
    {id:'c', url:'https://user@example.org/private'},
    {id:'d', url:'file:///tmp/bad'},
    {id:'e', url:'http://example.org/other'}
  ]}}),
  result({toolName:'websearch',content:[{type:'text',text:JSON.stringify({
    results:[{source_id:'old#1', url:'https://old.example.org/x?q=keep#part', title:'T'.repeat(300)}]
  })}]}),
  say('<citation refs="b, old#1">Answer</citation>'),
  say('<citation refs="e">Later</citation>'),
]);
log('many', [result({details:{sources:Array.from({length:205}, (_,i) => ({id:String(i),url:'https://example.org/' + i}))}})]);
log('fork', [{kind:'fork',from:'search',upTo:3},
  result({details:{sources:[{id:'gone',url:'https://gone.example.org/'}]}}),
  say('<citation refs="e">Removed</citation>'), {kind:'rewind', to:1}]);
log('cites', [
  {kind:'fork',from:'fork',upTo:4},
  say('<citation refs="gone,missing,c,d">No link</citation>'),
  say('First\uE200cite\uE202e\uE201 then\uE200citation refs="a#1"\uE201 and <citation refs="e,e"><quote>again</quote></citation>'),
  say('<citation refs="a">' + 'x'.repeat(15995) + '</citation>'),
]);
log('repeat', [
  user('r','<citation refs="a">Literal</citation>'), {kind:'turnStart',requestId:'r'},
  result({details:{sources:[{id:'a',url:'https://example.org/a)b'}]}}),
  say('\uE200cite\uE202a\uE201'.repeat(1000))
]);
bay.close();

test('history numbers safe sources per message after forks and rewinds, then truncates', () => {
  assert.deepEqual(history(root,'cites'), [
    {role:'assistant', eventID: '2:3',text:'Answer [1](https://example.org/) [2](https://old.example.org/x?q=keep#part)'},
    {role:'assistant', eventID: '0:2',text:'No link'},
    {role:'assistant', eventID: '0:3',text:'First [1](http://example.org/other) then [2](https://example.org/) and again [1](http://example.org/other)'},
    {role:'assistant', eventID: '0:4',text:'x'.repeat(15995) + ' [1](…'}
  ]);
  assert.equal(history(root,'search',1)[0].text,'Later [1](http://example.org/other)');
  assert.ok(links(root,'cites').sources.find(s => s.url === 'http://example.org/other').cited);
  const [user, answer] = history(root,'repeat');
  assert.equal(user.text,'<citation refs="a">Literal</citation>');
  assert.equal(answer.text,' [1](https://example.org/a%29b)'.repeat(1000).trim().slice(0,16000) + '…');
});

test('links combine duplicate URLs, follow visible citations and filter credentials and other sessions', () => {
  const db = new DatabaseSync(join(root,'state.db'));
  db.exec(`CREATE TABLE session_tabs (session_id TEXT, url TEXT, data TEXT, ownership TEXT);
    INSERT INTO session_tabs VALUES
    ('fork','https://page.example.org','{"title":"Page"}','shared'),
    ('fork','https://page.example.org/?q=remove#part','{}','owned'),
    ('fork','https://page.example.org/path#remove','{}','shared'),
    ('fork','https://page.example.org/plain','{}','shared'),
    ('fork','http://user:pass@example.org','{}','owned'),
    ('fork','chrome://settings','{}','owned'),
    ('search','http://other.example.org','{}','owned');
    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<205)
    INSERT INTO session_tabs SELECT 'many','https://page.example.org/'||i,'{}','shared' FROM n;`);
  db.close();
  const many = links(root,'many');
  assert.equal(many.sources.length, 200);
  assert.equal(many.tabs.length, 200);
  assert.deepEqual(links(root,'fork'), {
    sources:[
      {url:'https://example.org/', title:'One page', cited:true},
      {url:'http://example.org/other', title:'example.org', cited:false},
      {url:'https://old.example.org/x?q=keep#part', title:'T'.repeat(256), cited:true}
    ],
    tabs:[
      {url:'https://page.example.org/', title:'Page', agent:true, shortened:true},
      {url:'https://page.example.org/path', title:'page.example.org', agent:false, shortened:true},
      {url:'https://page.example.org/plain', title:'page.example.org', agent:false}
    ]
  });
});

test('history keeps visible user/assistant text and respects edits, rewinds, cancels, tools', () => {
  assert.deepEqual(history(root, 'chat'), [
    { role: 'user', eventID: '0:3', text: 'Hello' },
    browsed('0:4.0'),
    { role: 'assistant', eventID: '0:4', text: 'Checking' },
    { role: 'assistant', eventID: '0:6', text: 'Hi there' },
    { role: 'user', eventID: '0:17', text: 'Second' },
    { role: 'assistant', eventID: '0:19', text: 'Answer two' },
  ]);
});

test('history follows forks and hides deleted or unknown chats', () => {
  assert.deepEqual(history(root, 'branch').map(m => m.text), ['Hello', '', 'Checking', 'Hi there', 'Branch question', 'Branch answer']);
  assert.deepEqual(history(root, 'gone'), []);
  assert.deepEqual(history(root, 'missing'), []);
  assert.deepEqual(history(root, 'chat/child'), []);
  assert.deepEqual(history(join(root, 'nope'), 'chat'), []);
});

test('models merges defaults, Aside visibility, provider catalogs, custom and used models', () => {
  writeFileSync(join(root, 'settings.json'), JSON.stringify({
    defaultModel: { provider: 'claude-code', modelId: 'claude-opus-5-5', thinkingLevel: 'high' },
    asideModelCatalog: { added: ['max', 'unknown'], removed: ['instant'] },
    customModels: [{ provider: 'ollama', id: 'llama-9', name: 'Llama 9' }],
  }));
  mkdirSync(join(root, 'cache'), { recursive: true });
  writeFileSync(join(root, 'cache', 'models.json'), JSON.stringify({
    '["models","aside-catalog","v2"]': { updatedAt: 1, value: { fetchedAt: 1, visibleModelIds: ['normal', 'instant'],
      models: [{ id: 'normal', name: 'Normal' }, { id: 'instant', name: 'Instant' }, { id: 'max', name: 'Max' }] } },
    '["models","provider-catalog","anthropic"]': { updatedAt: 1, value: { visibleModelIds: ['claude-opus-5-5'],
      models: [{ id: 'claude-opus-5-5', name: 'Claude Opus 5.5' }, { id: 'hidden-model', name: 'Hidden' }] } },
    '["models","provider-catalog","demo"]': { value: { models: [{id:'basic',name:'Basic'}] } },
    '["models","provider-catalog","empty"]': { value: { visibleModelIds:[],models: [{id:'hidden'}] } },
    '["models","provider-catalog","google"]': { updatedAt: 1, value: { visibleModelIds: ['gemini-4'], models: [] } },
  }));
  writeFileSync(join(root, 'cache', 'openai-codex-models.json'), JSON.stringify({catalog:{modelIds:['test-codex']}}));
  const state = new DatabaseSync(join(root, 'state.db'));
  state.exec(`CREATE TABLE sessions (id TEXT PRIMARY KEY, incognito INTEGER DEFAULT 0, model TEXT NOT NULL DEFAULT '{}', updated_at INTEGER NOT NULL DEFAULT 0)`);
  state.prepare('INSERT INTO sessions(id, model, updated_at) VALUES (?, ?, ?)').run('s1', JSON.stringify({ provider: 'openai', modelId: 'gpt-6' }), 2);
  state.prepare('INSERT INTO sessions(id, model, updated_at) VALUES (?, ?, ?)').run('s2', '{}', 3);
  state.prepare('INSERT INTO sessions(id, model, updated_at) VALUES (?, ?, ?)').run('s3', 'null', 4);
  state.close();

  assert.deepEqual(models(root), [
    { provider: 'claude-code', id: 'claude-opus-5-5', name: 'Claude Opus 5.5' },
    { provider: 'aside', id: 'normal', name: 'Normal' },
    { provider: 'aside', id: 'max', name: 'Max' },
    { provider: 'demo', id:'basic', name:'Basic' },
    { provider: 'google', id: 'gemini-4', name: 'gemini-4' },
    { provider: 'openai-codex', id: 'test-codex', name: 'test-codex' },
    { provider: 'ollama', id: 'llama-9', name: 'Llama 9' },
    { provider: 'openai', id: 'gpt-6', name: 'gpt-6' },
  ]);
  assert.deepEqual(models(join(root, 'nope')), [{ provider: 'aside', id: 'normal', name: 'normal' }]);
});

test('history defaults to the newest 200, accepts up to 1000, and caps total text', () => {
  const tail = history(root, 'long');
  assert.equal(tail.length, 200);
  assert.deepEqual(tail.at(-1), { role: 'assistant', eventID: '0:3300', text: 'A1099' });
  const more = history(root, 'long', 1000);
  assert.equal(more.length, 1000);
  assert.deepEqual(more.slice(-200), tail, 'loading older history preserves row IDs');
  assert.deepEqual(more[0], { role: 'user', eventID: '0:1802', text: 'Q600' });
  const huge = history(root, 'huge', 1000);
  assert.equal(huge.length, 133); // 133 x 15,000 characters fits under the 2,000,000 character cap.
  assert.ok(huge.at(-1).text.startsWith('299.'));
});

test('sessionDetails reads model and Project name only for requested, non-incognito chats', () => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-details-'));
  try {
    const db = new DatabaseSync(join(dir, 'state.db'));
    db.exec(`CREATE TABLE projects (id TEXT PRIMARY KEY, name TEXT NOT NULL);
      CREATE TABLE sessions (id TEXT PRIMARY KEY, project_id TEXT, incognito INTEGER NOT NULL DEFAULT 0, model TEXT NOT NULL DEFAULT '{}',
        status TEXT DEFAULT 'idle', suspension TEXT, permission_mode TEXT NOT NULL DEFAULT 'guard');
      INSERT INTO projects VALUES ('p', 'Work');
      INSERT INTO sessions(id,project_id,incognito,model) VALUES
        ('a', 'p', 0, '{"provider":"openai","modelId":"gpt-6","thinkingLevel":"high","speed":"fast"}'), ('b', NULL, 0, '{}'),
        ('private', 'p', 1, '{"provider":"x","modelId":"y"}'), ('other', 'p', 0, '{"provider":"x","modelId":"y"}');
      UPDATE sessions SET suspension='{"kind":"approval","request":"omit"}';
      UPDATE sessions SET status='suspended' WHERE id='a';
      UPDATE sessions SET permission_mode='full-access' WHERE id='a';
      UPDATE sessions SET permission_mode='unknown' WHERE id='b';`);
    db.close();
    const details = sessionDetails(dir, ['a', 'b', 'private', 'missing']);
    assert.deepEqual([...details.keys()], ['a', 'b']);
    assert.deepEqual(details.get('a'), { provider: 'openai', modelID: 'gpt-6', project: 'Work', effort:'high', speed:'fast', pending:'approval',
      permission: 'full-access' });
    assert.deepEqual(details.get('b'), {}, 'only guard or full-access');
    assert.equal(sessionDetails(join(dir, 'nope'), ['a']).size, 0);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('sessionDetails projects at most 50 non-cancelled todos, omitting empty and malformed lists', t => {
  const dir = mkdtempSync(join(tmpdir(),'sidecar-todos-'));
  t.after(() => rmSync(dir,{recursive:true}));
  const db = new DatabaseSync(join(dir,'state.db'));
  db.exec('CREATE TABLE projects (id TEXT, name TEXT); CREATE TABLE sessions (id TEXT, project_id TEXT, incognito INTEGER, model TEXT, tool_state TEXT)');
  const add = db.prepare('INSERT INTO sessions VALUES (?, NULL, 0, ?, ?)');
  add.run('a','{}',JSON.stringify({todo:{todos:[
    {id:'1',content:'  Read\u0000\u202E now ',status:'completed'},
    {id:'2',content:'Skip',status:'cancelled'}, null, {content:' ',status:'pending'},
    {id:'3',content:'x'.repeat(301),status:'in_progress'},
    ...Array.from({length:55},(_,i) => ({content:String(i),status:'pending'}))
  ]}}));
  add.run('b','{}','{"todo":{"todos":[]}}');
  add.run('c','{}','broken');
  db.close();
  const details = sessionDetails(dir,['a','b','c']);
  const {todos} = details.get('a');
  assert.equal(todos.length,50);
  assert.deepEqual(todos.slice(0,2),[{text:'Read now',status:'completed'},{text:'x'.repeat(300),status:'in_progress'}]);
  assert.deepEqual(todos.at(-1),{text:'47',status:'pending'});
  assert.deepEqual(details.get('b'),{});
  assert.deepEqual(details.get('c'),{});
});

test('routines skip internal, deleted and private runs and pick the latest by creation time', t => {
  const dir = mkdtempSync(join(tmpdir(),'sidecar-routines-'));
  t.after(() => rmSync(dir,{recursive:true}));
  const db = new DatabaseSync(join(dir,'state.db'));
  db.exec(`CREATE TABLE routines (id TEXT, name TEXT, prompt TEXT, rrule TEXT, status TEXT, next_run_at TEXT,
      type TEXT, deleted_at INTEGER, created_at INTEGER);
    INSERT INTO routines VALUES
      ('r','Daily','${'a'.repeat(2001)}','FREQ=DAILY','active','2026-09-01T00:00:00Z','standalone',NULL,2),
      ('p','Paused','Check','','paused',NULL,'child',NULL,1),
      ('i','Hidden','','','active',NULL,'internal',NULL,3),
      ('d','Gone','','','completed',NULL,'child',10,4);
    CREATE TABLE sessions (id TEXT, routine_id TEXT, status TEXT, incognito INTEGER, created_at INTEGER, updated_at INTEGER, archived_at INTEGER);
    INSERT INTO sessions VALUES ('old','r','idle',0,1,10,NULL), ('new','r','running',0,2,3,NULL), ('private','r','idle',1,4,5,NULL),
      ('archived','r','idle',0,9,9,5);`);
  db.close();
  assert.deepEqual(routines(dir), [
    {id:'r',name:'Daily',prompt:'a'.repeat(2000),schedule:'FREQ=DAILY',status:'active',nextRunAt:'2026-09-01T00:00:00.000Z',
      lastRun:{id:'new',status:'running',updatedAt:'1970-01-01T00:00:03.000Z'},runs:3},
    {id:'p',name:'Paused',prompt:'Check',schedule:null,status:'paused',nextRunAt:null,lastRun:null,runs:0},
  ]);
});

test('configured artifact folders must stay in the matched session', t => {
  const dir = mkdtempSync(join(tmpdir(),'sidecar-folders-'));
  t.after(() => rmSync(dir,{recursive:true}));
  const db = new DatabaseSync(join(dir,'state.db'));
  db.exec(`CREATE TABLE sessions (id TEXT, incognito INTEGER, created_at INTEGER, folders TEXT);
    INSERT INTO sessions VALUES ('demo',0,1,'{"artifacts":"sessions/2026-01-01_demo/custom"}'),
      ('other',0,1,'{"artifacts":"sessions/2026-01-01_demo/custom"}');`);
  db.close();
  for (const id of ['demo','other']) {
    const folder = join(dir,'sessions','2026-01-01_' + id,'custom');
    mkdirSync(join(folder,'tab-previews'), {recursive:true});
    writeFileSync(join(folder,'result'), 'ok');
    writeFileSync(join(folder,'tab-previews/preview'), 'skip');
  }
  assert.deepEqual(sessionFiles(dir,{id:'demo'}).map(f => f.path), ['custom/result']);
  assert.deepEqual(sessionFiles(dir,{id:'other'}), []);
});

test('history and links read a child session (routine run) under its ancestor path', t => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-child-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const state = new DatabaseSync(join(dir, 'state.db'));
  state.exec(`CREATE TABLE sessions (id TEXT PRIMARY KEY, parent_id TEXT);
    INSERT INTO sessions VALUES ('top', NULL), ('mid', 'top'), ('kid', 'mid'), ('loop', 'loop')`);
  state.close();
  const db = new DatabaseSync(join(dir, 'bayside.sqlite'));
  db.exec(`CREATE TABLE bayside_events (session TEXT, seq INTEGER, epoch INTEGER, at INTEGER, kind TEXT, body TEXT)`);
  const add = (session, events) => events.forEach((e, i) => db.prepare(
    'INSERT INTO bayside_events VALUES (?, ?, 1, 0, ?, ?)').run(session, i + 1, e.kind, JSON.stringify(e)));
  add('top/mid/kid', [user('k', 'Routine prompt'), { kind: 'turnStart', turnId: 'k', requestId: 'k' }, say('Routine answer'),
    result({ details: { sources: [{ id: 's', url: 'https://example.org/s' }] } })]);
  add('loop', [say('Self parent')]);
  db.close();
  assert.deepEqual(history(dir, 'kid'), [{ role: 'user', eventID: '0:2', text: 'Routine prompt' }, { role: 'assistant', eventID: '0:3', text: 'Routine answer' }]);
  assert.equal(links(dir, 'kid').sources[0].url, 'https://example.org/s');
  assert.deepEqual(history(dir, 'loop'), [{ role: 'assistant', eventID: '0:1', text: 'Self parent' }], 'a parent loop stops');
});

test('sessionDetails previews the latest turn as one short line, reply first', t => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-preview-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const db = new DatabaseSync(join(dir, 'state.db'));
  db.exec(`CREATE TABLE sessions (id TEXT, incognito INTEGER, model TEXT, project_id TEXT);
    CREATE TABLE projects (id TEXT, name TEXT);
    CREATE TABLE session_turns (id INTEGER PRIMARY KEY, session_id TEXT, user_message TEXT, final_assistant_message TEXT);
    INSERT INTO sessions VALUES ('a',0,'{}',NULL), ('b',0,'{}',NULL), ('p',1,'{}',NULL);
    INSERT INTO session_turns (session_id, user_message, final_assistant_message) VALUES
      ('a','Old','Old reply'), ('a','[{"role":"user","content":"Find a **train**"}]',
        '[{"role":"assistant","content":[{"type":"thinking","thinking":"x"},{"type":"text","text":"See <citation refs=\\"x\\">the timetable</citation>\\n\\nfor details"}]}]'),
      ('b','${'w'.repeat(200)}',NULL), ('l','Q','[{"role":"assistant","content":"I sent it on [ticket 42](https://mail.example.com/u/2/x) ![chart](https://x.example/c.png)"}]'), ('p','private','secret'),
      ('c','[{"role":"user","content":"My question"},{"role":"user","metadata":{"contextRecall":true},"content":"Recalled"},{"role":"system-message","content":"Note"},{"metadata":{"contextRecall":true},"content":"Roleless recall"}]',NULL);
    INSERT INTO sessions VALUES ('c',0,'{}',NULL), ('l',0,'{}',NULL)`);
  db.close();
  const d = sessionDetails(dir, ['a', 'b', 'p', 'c', 'l']);
  assert.deepEqual(d.get('l').preview, { role: 'assistant', text: 'I sent it on ticket 42 chart' }, 'Markdown links show as their text');
  assert.deepEqual(d.get('c').preview, { role: 'user', text: 'My question' }, 'recalled context and system notes are skipped');
  assert.deepEqual(d.get('a').preview, { role: 'assistant', text: 'See the timetable for details' });
  assert.deepEqual(d.get('b').preview, { role: 'user', text: 'w'.repeat(139) + '…' });
  assert.equal(d.get('p'), undefined, 'private sessions get nothing');
});

test('history skips Aside recalled context, in inputs and in migrated messages, and never cuts an emoji in half', t => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-recall-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const db = new DatabaseSync(join(dir, 'bayside.sqlite'));
  db.exec('CREATE TABLE bayside_events (session TEXT, seq INTEGER, epoch INTEGER, at INTEGER, kind TEXT, body TEXT)');
  [user('c', 'Recalled', { message: { role: 'user', content: 'Recalled', metadata: { contextRecall: true } } }),
   { kind: 'turnStart', requestId: 'c' },
   { kind: 'custom', type: 'aside.message', data: { role: 'user', content: 'Old recall', metadata: { contextRecall: true } } },
   { kind: 'custom', type: 'aside.message', data: { role: 'user', content: 'Old prompt' } },
   say('x'.repeat(15999) + '😀 tail')].forEach((e, i) =>
    db.prepare('INSERT INTO bayside_events VALUES (?,?,1,0,?,?)').run('s', i + 1, e.kind, JSON.stringify(e)));
  db.close();
  const h = history(dir, 's');
  assert.deepEqual(h.map(m => m.role), ['user', 'assistant']);
  assert.equal(h[0].text, 'Old prompt');
  assert.equal(h[1].text, 'x'.repeat(15999) + '…', 'the half emoji is dropped, not shown as a replacement character');
});

test('history stamps the first and last visible text of each turn, preferring Aside custom boundaries', t => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-times-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const db = new DatabaseSync(join(dir, 'bayside.sqlite'));
  db.exec('CREATE TABLE bayside_events (session TEXT, seq INTEGER, epoch INTEGER, at INTEGER, kind TEXT, body TEXT)');
  const T = Date.UTC(2026, 11, 15, 9), iso = ms => new Date(T + ms).toISOString();
  const life = (event, turnId, ms) => ({ kind: 'custom', type: 'aside.message', data: { role: 'turn-lifecycle', event, turnId, timestamp: T + ms } });
  [[0, user('a', 'Plain')], [1000, { kind: 'turnStart', turnId: 'n', requestId: 'a' }],
   [2000, say('Checking', [{ type: 'toolCall', id: 'c', name: 'browse', arguments: {} }])],
   [3000, result({ toolCallId: 'c', content: 'TOOL' })], [4000, say('Done')],
   [5000, { kind: 'turnEnd', turnId: 'x', status: 'done' }], [6000, { kind: 'turnEnd', turnId: 'n', status: 'done' }],
   [0, life('started', 'c', 10_000)], [0, user('b', 'Marked')], [10_500, { kind: 'turnStart', turnId: 'c', requestId: 'b' }],
   [11_000, { kind: 'turnStart', turnId: 'c:sub' }], [11_500, say('Nested')], [12_000, { kind: 'turnEnd', turnId: 'c:sub' }],
   [0, user('s', 'Steer', { mode: 'steer' })], [13_000, { kind: 'place', requestId: 's' }], [14_000, say('Final')],
   [14_500, { kind: 'turnEnd', turnId: 'c', status: 'done' }], [0, life('finished', 'c', 15_000)],
   [0, user('o', 'Ongoing')], [20_000, { kind: 'turnStart', turnId: 'o', requestId: 'o' }], [21_000, say('Working')],
  ].forEach(([ms, e], i) => db.prepare('INSERT INTO bayside_events VALUES (?,?,1,?,?,?)').run('s', i + 1, ms && T + ms, e.kind, JSON.stringify(e)));
  db.close();
  const expected = [
    { role: 'user', eventID: '0:2', text: 'Plain', startedAt: iso(1000) }, browsed('0:3.0'), { role: 'assistant', eventID: '0:3', text: 'Checking' },
    { role: 'assistant', eventID: '0:5', text: 'Done', endedAt: iso(6000), workedMs: 5000 },
    { role: 'user', eventID: '0:10', text: 'Marked', startedAt: iso(10_000) }, { role: 'assistant', eventID: '0:12', text: 'Nested' },
    { role: 'user', eventID: '0:15', text: 'Steer' }, { role: 'assistant', eventID: '0:16', text: 'Final', endedAt: iso(15_000), workedMs: 5000 },
    { role: 'user', eventID: '0:20', text: 'Ongoing', startedAt: iso(20_000) }, { role: 'assistant', eventID: '0:21', text: 'Working' },
  ];
  assert.deepEqual(history(dir, 's'), expected);
  assert.deepEqual(history(dir, 's', 200, 'Pending').at(-1), { role: 'assistant', text: 'Pending' }, 'no end time before the log finishes');
});

test('history lists your own attached images, and historyImage reads only those, bounded and signature-checked', t => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-images-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const png = Buffer.from('89504e470d0a1a0a0000', 'hex'), jpg = Buffer.from('ffd8ffe000', 'hex');
  const sha = b => 'media/' + createHash('sha256').update(b).digest('hex');
  const fake = Buffer.from('not an image'), big = Buffer.concat([png, Buffer.alloc(8 * 1024 * 1024)]);
  const files = join(dir, 'sessions', '2026-01-01_img', 'attachments');
  mkdirSync(files, { recursive: true });
  writeFileSync(join(files, 'photo.png'), png);
  writeFileSync(join(files, 'unlisted.png'), png);
  writeFileSync(join(files, 'fake.png'), fake);
  writeFileSync(join(files, 'big.png'), big);
  writeFileSync(join(dir, 'outside.png'), png);
  symlinkSync(join(dir, 'outside.png'), join(files, 'link.png'));
  const db = new DatabaseSync(join(dir, 'bayside.sqlite'));
  db.exec(`CREATE TABLE bayside_events (session TEXT, seq INTEGER, epoch INTEGER, at INTEGER, kind TEXT, body TEXT);
    CREATE TABLE bayside_blobs (key TEXT, part INTEGER, data BLOB)`);
  const blob = (key, ...parts) => parts.forEach((d, i) => db.prepare('INSERT INTO bayside_blobs VALUES (?,?,?)').run(key, i, d));
  blob(sha(jpg), jpg.subarray(0, 2), jpg.subarray(2));
  blob(sha(png), fake); // stored bytes do not match their hash
  const image = ref => ({ type: 'image', mimeType: 'image/jpeg', data: '', ref });
  const meta = (...paths) => ({ role: 'user-message-metadata', attachments: paths.map(path => ({ type: 'file', path })) });
  const tool = { type: 'image', mimeType: 'image/png', data: '', ref: sha(fake) };
  const attached = meta('./attachments/photo.png', './attachments/fake.png', './attachments/big.png',
    './attachments/link.png', './attachments/notes.pdf', './attachments/../outside.png');
  attached.attachments.push({ type: 'file', path: './attachments/shot.png', appshot: { app: 'X' } }); // a window capture
  [user('a', [{ type: 'text', text: 'Look' }, image(sha(jpg))], { context: [attached] }),
   { kind: 'turnStart', turnId: 'a', requestId: 'a' },
   result({ content: [tool] }), say('Nice', [tool]),
   user('b', [image(sha(png))]), { kind: 'turnStart', turnId: 'b', requestId: 'b' },
   { kind: 'custom', type: 'aside.message', data: meta('./attachments/photo.png') },
   { kind: 'custom', type: 'unrelated' },
   user('native', 'Picture'), { kind: 'turnStart', requestId: 'native' },
   user('next', 'No attachment'), { kind: 'turnStart', requestId: 'next' },
   { kind: 'custom', type: 'aside.message', data: meta('attachments/photo.png') },
   { kind: 'custom', type: 'aside.message', data: { role: 'user', content: [{ type: 'text', text: '[older image removed: image/jpeg]' }],
     details: { display: [image(sha(jpg))] } } },
  ].forEach((e, i) => db.prepare('INSERT INTO bayside_events VALUES (?,?,1,0,?,?)').run('img', i + 1, e.kind, JSON.stringify(e)));
  db.close();
  const listed = ['attachments/photo.png', 'attachments/fake.png', 'attachments/big.png', 'attachments/link.png'];
  assert.deepEqual(history(dir, 'img'), [
    { role: 'user', eventID: '0:2', text: 'Look', images: [...listed, sha(jpg)] }, { role: 'assistant', eventID: '0:4', text: 'Nice' },
    { role: 'user', eventID: '0:6', text: '', images: [sha(png)] }, // an image-only prompt
    { role: 'user', eventID: '0:10', text: 'Picture', images: ['attachments/photo.png'] },
    { role: 'user', eventID: '0:12', text: 'No attachment' },
    { role: 'user', eventID: '0:14', text: '[older image removed: image/jpeg]', images: ['attachments/photo.png', sha(jpg)] },
  ]);
  const session = { id: 'img', createdAt: Date.UTC(2026, 0, 1, 12) };
  assert.deepEqual(historyImage(dir, session, 'attachments/photo.png'), png);
  assert.deepEqual(historyImage(dir, session, sha(jpg)), jpg, 'blob parts are joined');
  for (const ref of ['attachments/unlisted.png', 'attachments/fake.png', 'attachments/big.png', 'attachments/link.png',
    'attachments/../outside.png', sha(png), sha(fake), '../outside.png'])
    assert.equal(historyImage(dir, session, ref), undefined, ref);
  assert.equal(historyImage(dir, { id: 'other', createdAt: session.createdAt }, 'attachments/photo.png'), undefined);
});

// A fresh account folder with these sessions' event logs. An event's `at` becomes its time.
function account(t, sessions) {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-steps-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const db = new DatabaseSync(join(dir, 'bayside.sqlite'));
  db.exec('CREATE TABLE bayside_events (session TEXT, seq INTEGER, epoch INTEGER, at INTEGER, kind TEXT, body TEXT)');
  for (const [session, events] of Object.entries(sessions)) events.forEach((e, i) =>
    db.prepare('INSERT INTO bayside_events VALUES (?,?,1,?,?,?)').run(session, i + 1, e.at ?? 0, e.kind, JSON.stringify(e)));
  db.close();
  return dir;
}
const act = (...content) => ({ kind: 'message', message: { role: 'assistant', content } });
const think = thinking => ({ type: 'thinking', thinking }), text = text => ({ type: 'text', text });
const call = (id, name, args = {}) => ({ type: 'toolCall', id, name, arguments: args });
const done = (toolCallId, extra = {}) => result({ toolCallId, isError: false, content: [text('SECRET result')], ...extra });

test('history shows a turn\'s thinking and tool calls as one steps group between the prompt and the reply', t => {
  const T = Date.UTC(2026, 11, 15, 9), iso = ms => new Date(T + ms).toISOString();
  const dir = account(t, { s: [
    user('a', 'Plan my trip'), { kind: 'turnStart', turnId: 'a', requestId: 'a', at: T },                        // 1, 2
    act(think('  Check trains first  '), call('c1', 'bash', { title: 'List https://u:p@example.org files', command: 'curl SECRET' })),
    done('c1', { details: { elapsedMs: 1234.4, exitCode: 0, display: 'SECRET' }, durationMs: 5000 }),            // 3, 4
    act(call('c2', 'read_file', { path: '/Users/me/trip/notes.md' })), done('c2', { durationMs: 15.2 }),         // 5, 6
    act(call('c3', 'websearch', { objective: 'night trains' })),                                                  // 7
    result({ toolCallId: 'c3', toolName: 'websearch', isError: true, content: [text('SECRET')], timing: { durationMs: 80 } }),
    act(text('Take the 8pm train.')), { kind: 'turnEnd', turnId: 'a', at: T + 9000 },                             // 9, 10
  ] });
  const h = history(dir, 's');
  assert.deepEqual(h, [
    { role: 'user', eventID: '0:2', text: 'Plan my trip', startedAt: iso(0) },
    { role: 'steps', eventID: '0:3.0', text: '', steps: [
      { kind: 'thinking', action: 'Thought', detail: 'Check trains first', status: 'done' },
      { kind: 'tool', action: 'Ran', detail: 'List https://example.org files', status: 'done', ms: 1234, icon: 'terminal', callId: 'c1' },
      { kind: 'tool', action: 'Read', detail: 'notes.md', status: 'done', ms: 15, icon: 'file' },
      { kind: 'tool', action: 'Search failed', detail: '"night trains"', status: 'failed', ms: 80, icon: 'search' },
    ] },
    { role: 'assistant', eventID: '0:9', text: 'Take the 8pm train.', endedAt: iso(9000), workedMs: 9000 },
  ]);
  assert.deepEqual(h[1].steps.map(s => s.ms), [undefined, 1234, 15, 80], 'elapsedMs, then durationMs, then timing.durationMs');
  assert.doesNotMatch(JSON.stringify(h), /SECRET|curl|u:p@|Users/, 'no tool results, other arguments or credentials');
});

test('history shows a running turn\'s steps as running until the turn ends', t => {
  const live = [
    user('a', 'Go'), { kind: 'turnStart', turnId: 'a', requestId: 'a' },
    act(text('Looking'), call('c1', 'webfetch', { url: 'https://user:pass@www.example.org/private?q=1' })), done('c1'),
    act(think('Next'), call('c2', 'repl', { code: 'secret()' })),
  ];
  const dir = account(t, { live, ended: [...live, { kind: 'turnEnd', turnId: 'a' }],
    musing: [user('a', 'Hm'), { kind: 'turnStart', turnId: 'a', requestId: 'a' }, act(think('Still thinking'))] });
  const fetched = { kind: 'tool', action: 'Fetched', detail: 'example.org', status: 'done', icon: 'browser' };
  const thought = { kind: 'thinking', action: 'Thought', detail: 'Next', status: 'done' };
  assert.deepEqual(history(dir, 'live'), [
    { role: 'user', eventID: '0:2', text: 'Go' }, { role: 'assistant', eventID: '0:3', text: 'Looking' },
    { role: 'steps', eventID: '0:3.1', text: '', steps: [fetched, thought, { kind: 'tool', action: 'Running', detail: 'code', status: 'running', icon: 'code', callId: 'c2' }] },
  ]);
  assert.deepEqual(history(dir, 'ended').at(-1).steps.at(-1), { kind: 'tool', action: 'Ran', detail: 'code', status: 'done', icon: 'code', callId: 'c2' });
  assert.deepEqual(history(dir, 'musing').at(-1).steps, [{ kind: 'thinking', action: 'Thought', detail: 'Still thinking', status: 'running' }]);
  assert.deepEqual(history(dir, 'live', 1, 'Answer'), [{ role: 'assistant', text: 'Answer' }], 'a CLI answer follows the steps');
});

test('step groups count toward the history limit and each stays within MAX_TEXT', t => {
  const turn = (id, n) => [user(id, 'Q' + n), { kind: 'turnStart', turnId: id, requestId: id }, act(think('T' + n), text('A' + n))];
  const dir = account(t, { s: [...turn('a', 1), ...turn('b', 2)], big: [act(...Array.from({ length: 10 }, () => think('x'.repeat(5000))))] });
  assert.equal(history(dir, 's').length, 6);
  assert.deepEqual(history(dir, 's', 2).map(m => m.role), ['steps', 'assistant']);
  assert.deepEqual(history(dir, 's', 3).map(m => m.text || m.steps[0].detail), ['Q2', 'T2', 'A2']);
  const big = history(dir, 'big');
  assert.deepEqual(big.map(m => [m.eventID, m.steps.length]), [['0:1.0', 7], ['0:1.7', 3]], 'split at 16,000 characters');
  assert.ok(big.every(m => m.steps.every(s => s.detail === 'x'.repeat(1999) + '…')));
});

test('history labels MCP and unknown tools as Used, hides what Aside hides and keeps labels to one safe line', t => {
  const ids = ['m', 'u', 's', 'k', 'b', 'h', 'w'];
  const dir = account(t, { s: [act(
    call('m', 'mcp__github__create_issue', { title: 'SECRET' }), call('u', 'my_tool', { token: 'SECRET' }),
    call('s', 'subagent', { action: 'spawn', description: 'Check\nhttps://me:pw@example.org/x' }),
    call('k', 'read_file', { path: '/x/skills/pdf-tools/SKILL.md' }), call('b', 'bash', { title: 'y'.repeat(300) }),
    call('h', 'get_time'), call('w', 'write_todos', { todos: [] }), call('st', 'status'), { type: 'toolCall', id: 'n' },
  ), ...ids.map(id => done(id))] });
  assert.deepEqual(history(dir, 's'), [{ role: 'steps', eventID: '0:1.0', text: '', steps: [
    { kind: 'tool', action: 'Used', detail: 'github / create_issue', status: 'done', icon: 'mcp' },
    { kind: 'tool', action: 'Used', detail: 'my_tool', status: 'done', icon: 'tool' },
    { kind: 'tool', action: 'Spawned', detail: 'Check https://example.org/x', status: 'done', icon: 'subagent' },
    { kind: 'tool', action: 'Used', detail: 'PDF Tools skill', status: 'done', icon: 'skill' },
    { kind: 'tool', action: 'Ran', detail: 'y'.repeat(139) + '…', status: 'done', icon: 'terminal', callId: 'b' },
  ] }]);
});

test('archived list, search, origin and run times, as Aside lists them', t => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-list-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const db = new DatabaseSync(join(dir, 'state.db'));
  db.exec(`CREATE TABLE sessions (id TEXT, title TEXT, incognito INTEGER, model TEXT, project_id TEXT, parent_id TEXT,
      trigger TEXT, updated_at INTEGER, archived_at INTEGER);
    CREATE TABLE projects (id TEXT, name TEXT);
    CREATE TABLE session_turns (id INTEGER PRIMARY KEY, session_id TEXT, user_message TEXT, final_assistant_message TEXT,
      started_at INTEGER, finished_at INTEGER, aborted_at INTEGER);
    INSERT INTO sessions VALUES
      ('live','Find trains',0,'{}',NULL,NULL,'{"type":"routine"}',30,NULL),
      ('old','Kyoto plan',0,'{}',NULL,NULL,'{"type":"user","title":"Weekend trip"}',20,500),
      ('secret','Private',1,'{}',NULL,NULL,NULL,10,600),
      ('kid','Sub',0,'{}',NULL,'old','{"type":"subagent"}',5,NULL),
      ('trip','Kyoto trip',0,'{}',NULL,NULL,'{"type":"user","title":"Weekend away"}',25,NULL);
    INSERT INTO session_turns (session_id,user_message,final_assistant_message,started_at,finished_at,aborted_at) VALUES
      ('live','Find an early train',NULL,1765800000,NULL,NULL),
      ('old','Which temples?','Try Nanzen-ji 100% early',1765700000,1765700060,NULL),
      ('trip','[{"role":"user","content":[{"type":"text","text":"Which temples?"}]}]',
        '[{"role":"assistant","content":[{"type":"text","text":"Try **Nanzen-ji** 100% early"}]}]',1765750000,1765750060,NULL)`);
  db.close();
  const d = sessionDetails(dir, ['live', 'old']);
  assert.equal(d.get('live').origin, 'routine');
  assert.equal(d.get('live').runningSince, new Date(1765800000 * 1000).toISOString(), 'an unfinished turn is running');
  assert.equal(d.get('old').runningSince, undefined);
  assert.equal(d.get('old').lastRunAt, new Date(1765700000 * 1000).toISOString());
  assert.deepEqual(archived(dir).map(s => s.id), ['old'], 'archived: top level and never private');
  assert.equal(archived(dir)[0].status, 'archived');
  assert.ok(readableArchived(dir, 'old') && !readableArchived(dir, 'secret') && !readableArchived(dir, 'live'));
  assert.deepEqual(search(dir, 'early'), ['live', 'trip'], 'prompt and reply both match, newest first');
  assert.deepEqual(search(dir, 'weekend'), ['trip'], 'the trigger title matches');
  assert.deepEqual(search(dir, '100%'), ['trip'], '% is literal');
  assert.deepEqual(search(dir, '**nanzen'), ['trip'], 'the query is cleaned up as the shown text is');
  assert.deepEqual(search(dir, 'temples'), ['trip'], 'text inside the JSON messages matches');
  assert.deepEqual(search(dir, 'private'), [], 'private sessions never match');
  for (const key of ['role', 'content', 'type', 'text', 'user'])
    assert.deepEqual(search(dir, key), [], `the JSON key "${key}" is not message text`);
  assert.deepEqual(search(dir, 'kyoto'), ['trip'], 'archived sessions are not in the list');
  assert.deepEqual(search(dir, 'sub'), [], 'subagent sessions are not in the list');
});

test('history shows Aside notices where they happened, with Aside titles and no summaries or credentials', t => {
  const failedTurn = (turnId, providerFailure, reason = 'failed') => ({ kind: 'turnEnd', turnId, status: 'failed', reason, providerFailure });
  const turn = id => [user(id, id), { kind: 'turnStart', turnId: id, requestId: id }];
  const dir = account(t, { s: [
    ...turn('a'),                                                                                                   // 1, 2
    { kind: 'retry', turnId: 'a', attempt: 1, maxAttempts: 10, reason: 'HTTP 529 at https://u:p@api.example.org/v1?key=SECRET' },
    failedTurn('a', { kind: 'rate_limit', provider: 'claude-code' }, 'gave up after 1 retries: rate limited'),     // 3, 4
    ...turn('b'), { kind: 'compaction', summary: 'SECRET summary', tokensBefore: 182345 },                         // 5, 6, 7
    act(text('Partial')), { kind: 'turnEnd', turnId: 'b', status: 'stopped', reason: 'stopped by the user' },     // 8, 9
    ...turn('c'), { kind: 'message', message: { role: 'assistant', content: [], stopReason: 'error', provider: 'openai',
      errorMessage: '401 {"error":{"message":"Invalid API key sk-abcdefghijklmnop1234 for Bearer abc.def"}}' } },  // 10, 11, 12
    failedTurn('c', undefined, 'shown once'),                                                                       // 13
    { kind: 'custom', type: 'aside.message', data: { role: 'compaction', summary: 'SECRET', tokensBefore: 5 } },   // 14
    { kind: 'compaction', summary: 'SECRET', tokensBefore: 5 },                                                    // 15: Aside skips it
    ...turn('d'), { kind: 'turnEnd', turnId: 'd', status: 'stopped', reason: 'rewound' },                         // 16-18
  ], titles: [
    ...turn('p'), failedTurn('p', { kind: 'policy', policyBlock: 'output', provider: 'anthropic' }),
    ...turn('q'), failedTurn('q', { kind: 'quota', provider: 'openai-codex', subscriptionLimit: { resetsAt: 1 } }),
    ...turn('o'), failedTurn('o', undefined, 'getaddrinfo ENOTFOUND api.example.org'),
    ...turn('x'), failedTurn('x', { kind: 'server', provider: 'my-llm' }),
    ...turn('z'), { kind: 'turnEnd', turnId: 'z', status: 'failed' },
  ] });
  const h = history(dir, 's');
  assert.deepEqual(h, [
    { role: 'user', eventID: '0:2', text: 'a' },
    { role: 'notice', eventID: '0:3.n', text: '', notice: { kind: 'retry', title: 'Retrying… attempt 1 of 10',
      detail: 'HTTP 529 at https://api.example.org/v1?key=…' } },
    { role: 'notice', eventID: '0:4.n', text: '', notice: { kind: 'error', title: 'Claude rate-limited this request',
      detail: 'gave up after 1 retries: rate limited' } },
    { role: 'user', eventID: '0:6', text: 'b' },
    { role: 'notice', eventID: '0:7.n', text: '', notice: { kind: 'compaction', title: 'Context compacted', detail: '182,345 tokens summarized' } },
    { role: 'assistant', eventID: '0:8', text: 'Partial' },
    { role: 'notice', eventID: '0:9.n', text: '', notice: { kind: 'stopped', title: 'Interrupted' } },
    { role: 'user', eventID: '0:11', text: 'c' },
    { role: 'notice', eventID: '0:12.n', text: '', notice: { kind: 'error', title: 'Provider authentication failed',
      detail: 'Invalid API key … for Bearer …' } },
    { role: 'notice', eventID: '0:14.n', text: '', notice: { kind: 'compaction', title: 'Context compacted', detail: '5 tokens summarized' } },
    { role: 'user', eventID: '0:17', text: 'd' },
  ]);
  assert.doesNotMatch(JSON.stringify(h), /SECRET|summary|sk-|u:p@|abc\.def/);
  assert.deepEqual(history(dir, 's', 2).map(m => m.eventID), ['0:14.n', '0:17'], 'notices count toward the limit');
  assert.deepEqual(history(dir, 'titles').filter(m => m.notice).map(m => m.notice.title), ['Model response blocked',
    "You're out of ChatGPT subscription usage", "Couldn't run the task", "Couldn't connect to My Llm", "Couldn't run the task"]);
  assert.deepEqual(history(dir, 'titles').at(-1).notice, { kind: 'error', title: "Couldn't run the task", detail: 'This Turn failed.' });
});

test('history adds Worked for to a finished turn\'s reply and links subagent steps to their readable child', t => {
  const T = Date.UTC(2026, 11, 15, 9);
  const dir = account(t, { p: [
    user('a', 'Research'), { kind: 'turnStart', turnId: 'a', requestId: 'a', at: T },
    act(call('s1', 'subagent', { action: 'spawn', description: 'Hotels' }), call('s2', 'subagent', { action: 'spawn', description: 'Hidden' }),
      call('s3', 'subagent', { action: 'resume', task_id: 'kid' }), call('s4', 'subagent', { action: 'resume', task_id: 'stranger' })),
    done('s1'), done('s2'), done('s3'), done('s4'),
    act(text('Found three')), { kind: 'turnEnd', turnId: 'a', at: T + 60_000 },
    user('b', 'More'), { kind: 'turnStart', turnId: 'b', requestId: 'b', at: T + 70_000 }, act(text('Thanks')),
    { kind: 'turnEnd', turnId: 'b', at: T + 75_000 },
    user('c', 'Again'), { kind: 'turnStart', turnId: 'c', requestId: 'c', at: T + 80_000 }, act(text('Working')),
  ] });
  const db = new DatabaseSync(join(dir, 'state.db'));
  db.exec(`CREATE TABLE sessions (id TEXT, parent_id TEXT, incognito INTEGER, archived_at INTEGER, trigger TEXT);
    INSERT INTO sessions VALUES ('p',NULL,0,NULL,NULL), ('kid','p',0,NULL,'{"type":"subagent","toolCallId":"s1"}'),
      ('hidden','p',1,NULL,'{"type":"subagent","toolCallId":"s2"}'), ('stranger','other',0,NULL,'{"type":"subagent","toolCallId":"s4"}');
    CREATE TABLE session_turns (session_id TEXT, turn_id TEXT, started_at INTEGER, final_started_at INTEGER, finished_at INTEGER, aborted_at INTEGER);
    INSERT INTO session_turns VALUES ('p','a',${T / 1000},${T + 4200},${T / 1000 + 60},NULL)`);
  db.close();
  const h = history(dir, 'p');
  assert.deepEqual(h[1].steps.map(s => [s.callId, s.child]), [[undefined, 'kid'], [undefined, undefined], [undefined, 'kid'], [undefined, undefined]]);
  assert.equal(h[2].workedMs, 4200, 'final_started_at - started_at from session_turns');
  assert.equal(h[4].workedMs, 5000, 'else the turn\'s start to its end');
  assert.equal(h.at(-1).text, 'Working');
  assert.equal(h.at(-1).workedMs, undefined, 'an unfinished turn has none');
  assert.equal(h.filter(m => 'workedMs' in m).length, 2, 'only the final reply of a finished turn');
});

test('stepDetail returns a visible call\'s plain output, exit code or diff, capped as Aside caps them', t => {
  const dir = account(t, { s: [
    act(call('b1', 'bash', { title: 'Build', command: 'make SECRET' }), call('e1', 'edit_file', { path: '/x/app.js' }),
      call('r1', 'repl', {}), call('w1', 'websearch', { objective: 'x' }), call('h1', 'get_time')),                    // 1
    done('b1', { content: [text('\x1b[32mok\x1b[0m https://u:p@host.example/x\r\n[session 3 still running]\n' + 'y'.repeat(9000))],
      details: { exitCode: 2 } }),                                                                                       // 2
    done('e1', { content: [text('Edited')], details: { diff: '@@\n-a\n+b\n' + 'z'.repeat(21000) } }),                    // 3
    done('r1', { content: [text('hidden')], details: { display: [text('shown')] } }), done('w1'), done('h1'),           // 4-6
    act(call('gone', 'bash', { title: 'Rewound' })), done('gone'), { kind: 'rewind', to: 6 },                            // 7-9
  ] });
  const b = stepDetail(dir, 's', 'b1');
  assert.deepEqual([b.title, b.exitCode, b.diff], ['Build', 2, undefined]);
  assert.ok(b.output.startsWith('ok https://host.example/x\nyyy'), 'no ANSI codes, CR, session note or user:pass@');
  assert.equal(b.output.length, 8000);
  assert.ok(b.output.endsWith('…'));
  const e = stepDetail(dir, 's', 'e1');
  assert.deepEqual([e.title, e.output, e.diff.length], ['app.js', undefined, 20000]);
  assert.ok(e.diff.startsWith('@@\n-a\n+b\nzzz'));
  assert.deepEqual(stepDetail(dir, 's', 'r1'), { title: 'code', output: 'shown' }, 'details.display, as Aside shows it');
  assert.deepEqual(stepDetail(dir, 's', 'w1'), { title: '"x"' });
  for (const id of ['h1', 'gone', 'missing', '', null]) assert.equal(stepDetail(dir, 's', id), undefined, String(id));
  assert.equal(stepDetail(dir, 'other', 'b1'), undefined);
  assert.doesNotMatch(JSON.stringify(history(dir, 's')), /SECRET|ok https|shown|zzz/, 'history still never loads results');
  assert.deepEqual(history(dir, 's')[0].steps.map(s => s.callId), ['b1', 'e1', 'r1', undefined],
    'only steps with output or a diff open on the phone');
});

test('sessionDetails adds queue, steering, a safe ask, context, branch, parent and routine name', t => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-ask-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const db = new DatabaseSync(join(dir, 'state.db'));
  db.exec(`CREATE TABLE projects (id TEXT, name TEXT); CREATE TABLE routines (id TEXT, name TEXT);
    CREATE TABLE sessions (id TEXT, title TEXT, incognito INTEGER, model TEXT DEFAULT '{}', project_id TEXT, status TEXT, suspension TEXT,
      queued_messages TEXT DEFAULT '[]', steering_messages TEXT DEFAULT '[]', context_window TEXT DEFAULT '{}', branched_from TEXT,
      parent_id TEXT, routine_id TEXT);
    INSERT INTO routines VALUES ('r1','Morning brief');`);
  const add = db.prepare(`INSERT INTO sessions (id,title,incognito,status,suspension,queued_messages,steering_messages,context_window,
    branched_from,parent_id,routine_id) VALUES (?,?,?,?,?,?,?,?,?,?,?)`);
  const ask = (kind, request) => JSON.stringify({ kind, toolCallId: 'c', request });
  const say = content => ({ role: 'user', content });
  add.run('q', 'Queue', 0, 'suspended', ask('ask-user-question', { questions: [{ header: 'Hotel', question: 'Which hotel?',
    options: [{ label: 'Ritz', description: 'SECRET' }, { label: 'Savoy' }] }, { header: 'Two', question: 'Later?' }] }),
    JSON.stringify([say('First'), { role: 'user-message-metadata', attachments: [] }, say('q'.repeat(600)),
      say('Photo' + '\n\nFarside photos — use read_file on these local images:\n/x/1.jpg'), ...Array.from({ length: 25 }, (_, i) => say(String(i)))]),
    JSON.stringify([say([{ type: 'text', text: 'Steer now' }])]), '{"usedTokens":51234,"totalTokens":200000}', 'src', 'top', 'r1');
  add.run('src', 'Source chat', 0, 'idle', null, '[]', '[]', '{}', null, null, null);
  add.run('top', 'Top task', 0, 'idle', null, '[]', '[]', '{}', null, null, null);
  add.run('priv', 'Private', 1, 'idle', null, '[]', '[]', '{}', null, null, null);
  const approval = scope => ask('approval', { scope });
  add.run('a1', 'Browser', 0, 'suspended', approval({ type: 'browser', action: 'read', url: 'https://u:p@www.example.org/private?token=SECRET' }),
    '[]', '[]', '{"usedTokens":0,"totalTokens":0}', 'priv', 'priv', 'gone');
  add.run('a2', 'File', 0, 'suspended', approval({ type: 'file', mode: 'write', path: '/Users/me/SECRET/notes.md' }), '[]', '[]', '{}', null, null, null);
  add.run('a3', 'Confirm', 0, 'suspended', ask('action-confirmation', { title: 'Send email?', message: 'To: team\nSubject: Plan',
    artifact: { type: 'email-draft', data: { body: 'SECRET' } } }), '[]', '[]', '{}', null, null, null);
  add.run('a4', 'Form', 0, 'suspended', ask('secure-form', { title: 'Card', fields: [{ value: 'SECRET' }] }), '[]', '[]', '{}', null, null, null);
  add.run('a5', 'Running', 0, 'running', approval({ type: 'tool', tool: 'bash' }), '[]', '[]', '{}', null, null, null);
  add.run('a6', 'Computer', 0, 'suspended', approval({ type: 'computer', actions: ['click'], app: { name: 'Notes', bundleId: 'com.apple.Notes' } }),
    '[]', '[]', '{}', null, null, null);
  add.run('a7', 'Network', 0, 'suspended', approval({ type: 'network', url: 'https://api.example.org/v1/keys?secret=SECRET' }), '[]', '[]', '{}', null, null, null);
  db.close();
  const d = sessionDetails(dir, ['q', 'a1', 'a2', 'a3', 'a4', 'a5', 'a6', 'a7']);
  const q = d.get('q');
  assert.equal(q.queued.length, 20);
  assert.deepEqual(q.queued.slice(0, 3), ['First', 'q'.repeat(499) + '…', 'Photo']);
  assert.deepEqual(q.steering, ['Steer now']);
  assert.deepEqual(q.ask, { kind: 'ask-user-question', title: 'Which hotel?', detail: 'Hotel', options: ['Ritz', 'Savoy'] });
  assert.deepEqual(q.context, { used: 51234, total: 200000 });
  assert.deepEqual([q.branchedFrom, q.parent, q.routineName], [{ id: 'src', title: 'Source chat' }, { id: 'top', title: 'Top task' }, 'Morning brief']);
  assert.deepEqual(d.get('a1').ask, { kind: 'approval', title: 'Allow Aside to do this action?', detail: 'Read browser www.example.org' });
  assert.deepEqual([d.get('a1').context, d.get('a1').parent, d.get('a1').branchedFrom, d.get('a1').routineName], [undefined, undefined, undefined, undefined],
    'no empty context, never a private parent or source');
  assert.deepEqual(d.get('a2').ask.detail, 'Write notes.md');
  assert.deepEqual(d.get('a3').ask, { kind: 'action-confirmation', title: 'Send email?', detail: 'To: team\nSubject: Plan' });
  assert.equal(d.get('a4').ask, undefined, 'never a secure form');
  assert.equal(d.get('a4').pending, 'secure-form');
  assert.equal(d.get('a5').ask, undefined, 'only while suspended');
  assert.deepEqual(d.get('a6').ask, { kind: 'approval', title: 'Allow Aside to use Notes?', detail: 'Notes' });
  assert.deepEqual(d.get('a7').ask.detail, 'Access network api.example.org');
  assert.doesNotMatch(JSON.stringify([...d.values()]), /SECRET|private|token|u:p@|Users/);
});

test('history reuses a read until the log or session changes, and reports a read error as null, not an empty chat', t => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-cache-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const db = new DatabaseSync(join(dir, 'bayside.sqlite'));
  db.exec(`CREATE TABLE bayside_events (session TEXT, seq INTEGER, epoch INTEGER, at INTEGER, kind TEXT, body TEXT);
    CREATE TABLE bayside_sessions (session TEXT PRIMARY KEY, tree TEXT, last_seq INTEGER, open INTEGER);
    INSERT INTO bayside_sessions VALUES ('s', 's', 1, 1);`);
  const event = (seq, text) => db.prepare('INSERT OR REPLACE INTO bayside_events VALUES (?, ?, 1, 0, ?, ?)').run('s', seq, 'message', JSON.stringify(say(text)));
  event(1, 'First');
  assert.deepEqual(history(dir, 's').map(m => m.text), ['First']);
  history(dir, 's')[0].text = 'edited by a caller';
  db.exec("UPDATE bayside_events SET body = replace(body, 'First', 'Changed')"); // same last_seq: the saved read
  assert.deepEqual(history(dir, 's').map(m => m.text), ['First']);
  event(2, 'Second');
  db.exec('UPDATE bayside_sessions SET last_seq = 2');
  assert.deepEqual(history(dir, 's').map(m => m.text), ['First', 'Second'], 'only the new row is read');
  db.exec('DROP TABLE bayside_events; DROP TABLE bayside_sessions');
  db.close();
  assert.equal(history(dir, 's'), null);
  assert.deepEqual(history(join(dir, 'none'), 's'), [], 'no log at all is an empty chat');
});

test('a fork of a private session never shows the private text', t => {
  const root = mkdtempSync(join(tmpdir(), 'sidecar-private-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const bay = new DatabaseSync(join(root, 'bayside.sqlite')), state = new DatabaseSync(join(root, 'state.db'));
  bay.exec('CREATE TABLE bayside_events (session TEXT, seq INTEGER, epoch INTEGER, at INTEGER, kind TEXT, body TEXT, PRIMARY KEY (session, seq))');
  state.exec("CREATE TABLE sessions (id TEXT, incognito INTEGER); INSERT INTO sessions VALUES ('open',0), ('secret',1), ('a',0), ('b',0)");
  const add = (session, seq, body) => bay.prepare('INSERT INTO bayside_events VALUES (?,?,0,0,?,?)').run(session, seq, body.kind, JSON.stringify(body));
  const reply = text => ({ kind: 'message', message: { role: 'assistant', content: [{ type: 'text', text }] } });
  for (const s of ['open', 'secret']) add(s, 1, reply(`from ${s}`));
  for (const [s, from] of [['a', 'open'], ['b', 'secret']]) { add(s, 1, { kind: 'fork', from, upTo: 1 }); add(s, 2, reply('own')); }
  bay.close(); state.close();
  const texts = id => history(root, id).map(m => m.text);
  assert.deepEqual(texts('a'), ['from open', 'own']);
  assert.deepEqual(texts('b'), ['own']);
});

test('history read as the log grows is the history read at once, after every single event', t => {
  const dirs = ['grown', 'fresh'].map(() => mkdtempSync(join(tmpdir(), 'sidecar-grown-')));
  t.after(() => dirs.forEach(dir => rmSync(dir, { recursive: true, force: true })));
  const bay = new DatabaseSync(join(root, 'bayside.sqlite'), { readOnly: true }); // this file's logs
  t.after(() => bay.close());
  const from = bay.prepare('SELECT * FROM bayside_events WHERE session = ? ORDER BY seq');
  const [grown, fresh] = dirs.map(dir => {
    const db = new DatabaseSync(join(dir, 'bayside.sqlite'));
    db.exec(`CREATE TABLE bayside_events (session TEXT, seq INTEGER, epoch INTEGER, at INTEGER, kind TEXT, body TEXT, PRIMARY KEY (session, seq));
      CREATE TABLE bayside_sessions (session TEXT PRIMARY KEY, last_seq INTEGER)`);
    return db;
  });
  const add = (db, s, e) => {
    db.prepare('INSERT INTO bayside_events VALUES (?,?,1,?,?,?)').run(s, e.seq, e.at, e.kind, e.body);
    db.prepare('INSERT INTO bayside_sessions VALUES (?1, ?2) ON CONFLICT DO UPDATE SET last_seq = ?2').run(s, e.seq);
  };
  const lifecycle = (turnId, event, timestamp) => ({ kind: 'custom', type: 'aside.message', data: { role: 'turn-lifecycle', turnId, event, timestamp } });
  const tool = (id, name) => ({ kind: 'message', message: { role: 'assistant', content: [{ type: 'thinking', thinking: 'Hm' }, { type: 'toolCall', id, name, arguments: { title: 'Look', command: 'ls' } }] } });
  const mixed = [
    { kind: 'fork', from: 'chat', upTo: 7 },
    lifecycle('m1', 'started', 1766000000000), user('m1', 'Go'), { kind: 'turnStart', turnId: 'm1', requestId: 'm1' }, tool('x1', 'bash'),
    { kind: 'message', message: { role: 'toolResult', toolCallId: 'x1', isError: true, details: { elapsedMs: 5 }, content: [] } },
    { kind: 'retry', attempt: 1 }, tool('x2', 'repl'), { kind: 'compaction', tokensBefore: 9000 }, say('Done <citation refs="s1">x</citation>'),
    { kind: 'turnEnd', turnId: 'm1', status: 'completed' }, lifecycle('m1', 'finished', 1766000009000),
    { kind: 'custom', type: 'aside.message', data: { role: 'user-message-metadata', metadata: { attachments: [] } } }, user('m2', 'More'),
    { kind: 'turnStart', turnId: 'm2', requestId: 'm2' }, say('Working'), { kind: 'rewind', to: 14 }, user('m3', 'Again'),
    { kind: 'turnStart', turnId: 'm3', requestId: 'm3' }, result({ details: { sources: [{ id: 's1', url: 'https://example.org/late' }] } }), tool('x3', 'bash'),
    { kind: 'turnEnd', turnId: 'm3', status: 'failed', reason: 'No network' }, { kind: 'custom', type: 'aside.message', data: { role: 'compaction', tokensBefore: 5 } }, { kind: 'compaction', tokensBefore: 5 },
    { kind: 'rewind', to: 10 }, // m1 is open again: its reply loses its end time
  ].map((e, i) => ({ seq: i + 1, at: 1766000000000 + i * 1000, kind: e.kind, body: JSON.stringify(e) }));
  let compared = 0;
  // Rewinds, forks, cancels, deletes, notices, attachments, turns and steps.
  const names = bay.prepare('SELECT session FROM bayside_events GROUP BY session HAVING count(*) < 100').all().map(r => r.session);
  for (const s of ['chat', ...names.filter(n => n !== 'chat' && !n.includes('/')), 'mixed']) for (const e of s === 'mixed' ? mixed : from.all(s)) {
    add(grown, s, e);
    add(fresh, s, e);
    // Its last_seq says nothing, so this side starts over every time.
    fresh.prepare('UPDATE bayside_sessions SET last_seq = -1 WHERE session = ?').run(s);
    assert.deepEqual(history(dirs[0], s, 200 + compared), history(dirs[1], s, 200 + compared), `${s} at ${e.seq}`);
    compared++;
  }
  assert.ok(compared > 60, `${compared} compared`);
  // A log that was replaced by a shorter one is read again from its start.
  grown.exec("DELETE FROM bayside_events WHERE session = 'mixed' AND seq > 5; UPDATE bayside_sessions SET last_seq = 5 WHERE session = 'mixed'");
  assert.doesNotMatch(JSON.stringify(history(dirs[0], 'mixed')), /Done|Working|Again/);
});

test('listed gives the rows of `aside session list`: never private, archived or child sessions, and nothing for an unknown table', t => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-listed-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  assert.equal(listed(dir), undefined);
  const db = new DatabaseSync(join(dir, 'state.db'));
  db.exec(`CREATE TABLE sessions (id TEXT, title TEXT, status TEXT, incognito INT, ephemeral INT, trigger TEXT, created_at INT, updated_at INT, read_at INT, pinned_at INT, archived_at INT, parent_id TEXT);
    INSERT INTO sessions VALUES ('old','Old','idle',0,0,NULL,1766000000,1766000000,NULL,1766000001,NULL,NULL), ('new','New','running',0,1,'{"type":"user","source":"cli"}',1766000000,1766000009,1766000009,NULL,NULL,NULL),
      ('secret','S','idle',1,0,NULL,1,1,1,NULL,NULL,NULL), ('away','A','idle',0,0,NULL,1,1,1,NULL,5,NULL), ('child','C','idle',0,0,NULL,1,1,1,NULL,NULL,'old')`);
  assert.deepEqual(listed(dir), [
    { id: 'new', title: 'New', status: 'running', incognito: false, ephemeral: true, trigger: { type: 'user', source: 'cli' },
      createdAt: '2025-12-17T19:33:20.000Z', updatedAt: '2025-12-17T19:33:29.000Z', readAt: '2025-12-17T19:33:29.000Z', pinnedAt: null },
    { id: 'old', title: 'Old', status: 'idle', incognito: false, ephemeral: false, trigger: undefined,
      createdAt: '2025-12-17T19:33:20.000Z', updatedAt: '2025-12-17T19:33:20.000Z', readAt: null, pinnedAt: '2025-12-17T19:33:21.000Z' }]);
  db.exec('ALTER TABLE sessions RENAME COLUMN archived_at TO hidden_at');
  assert.equal(listed(dir), undefined, 'Aside changed its table: ask its command instead');
});
