export const meta = {
  name: 'host-bench',
  description: 'A model drives each benchmark task through the computer-use bridge, one task at a time, and reports',
  whenToUse: 'After `hostbench.py prepare` and `serve`; pass the output of `hostbench.py workflow-args` as args',
  phases: [{ title: 'Drive', detail: 'one host agent per task, strictly one after another (one desktop)', model: 'opus' }],
}

const SCHEMA = {
  type: 'object',
  properties: {
    claimed_success: { type: 'boolean', description: 'whether you believe the task is completely and correctly done' },
    blocked: { type: 'boolean', description: 'true when something only the person can do stopped you (a sign-in, a licence, a permission)' },
    blocked_reason: { type: 'string', description: 'what blocked you, or empty' },
    summary: { type: 'string', description: 'two or three sentences: what you did and how you know the result' },
    tool_calls: { type: 'integer', description: 'how many computer-use tool calls you made' },
    problems: { type: 'array', items: { type: 'string' }, description: 'tool errors, confusing results, retries, anything that cost you time; empty if none' },
  },
  required: ['claimed_success', 'blocked', 'blocked_reason', 'summary', 'tool_calls', 'problems'],
}

const approvals = (t) => {
  const own = (t.allow || []).map(c => `\`${c}\` for this task's own document, scene or form`)
  return [...own, `\`overwrite\` for files under ${t.out}/`].join(', ')
}

const prompt = (a, t) => `You are the host model of a coding assistant. A macOS computer-use MCP server is connected. Its documentation (server instructions, every tool with its arguments, and the usage guidance shipped with it) is in ${a.doc}: read that file first, completely.

In this session you call its tools through the shell instead of as native tool calls. One call:

CU_TAG=${t.id} python3 -I '${a.cu}' '${a.sock}' <tool> - <<'JSON'
{ ...the tool's arguments as one JSON object... }
JSON

The command prints the tool's text result. A picture in a result is saved to a file whose path is printed; view it with your Read tool when you need to see it. Make ONE tool call per shell command (never chain several in one command), so that each call is a separate step, as with native tool calls.

Your task, to be done in ${t.app} by driving it through that server only:

${t.goal}

Rules:
- Work as you would for a user who is waiting: be efficient, but the result must be right. Check the result before you finish.
- Do the task only through the computer-use tools. Do not use osascript/AppleScript, \`open\`, \`defaults\`, or file commands (mkdir, mv, cp, touch, redirects, editors) to produce any part of the result. You may use \`ls\`, \`cat\` or \`sips -g\` at the end only to confirm what the app wrote into ${t.out}.
- This Mac's interface language is ${a.language}: apps that follow it show their menus and buttons in it.
- Other documents, windows or browser tabs may already be open; leave them alone and do not close or change them.
- If a tool result asks for confirmation of an irreversible step, you may approve (with \`allow\`) only ${approvals(t)}. Anything else: stop and report.${t.ownInstance ? `
- ${t.app} was started for this task with a profile of its own. Do not launch, quit or relaunch it, and do not open it some other way: a new instance would be the person's own. If it is not running, stop and report it as blocked.` : ''}
- Do not sign in to any account, buy or subscribe to anything, install anything, or change the app's settings beyond what the task needs. A welcome screen, splash screen or tip you may close; a question about sending data, choose the option that sends nothing. If a step needs something only the person can do (sign in, accept a licence, grant a permission), stop and report it as blocked.
- Do not ask questions; decide yourself. Stop after at most ${a.maxCalls} tool calls or when the task is done, whichever comes first.

Finish with the structured result.`

// The arguments are the output of \`hostbench.py workflow-args\`, as an object or as its JSON text.
const A = typeof args === 'string' ? JSON.parse(args) : args
const model = A.host || 'opus'
const runs = Number(A.runs || 1)

phase('Drive')
const out = []
for (let rep = 1; rep <= runs; rep++) {
  for (const t of A.tasks) {
    const label = runs > 1 ? `${t.id}#${rep}` : t.id
    const r = await agent(prompt(A, t), { label, phase: 'Drive', model, schema: SCHEMA })
    out.push({ task: t.id, app: t.app, rep, model, result: r })
    log(`${label} → ${r ? (r.blocked ? 'blocked: ' + r.blocked_reason : (r.claimed_success ? 'claims success' : 'claims failure')) + `, ${r.tool_calls} calls` : 'no result'}`)
  }
}
// The caller saves this as the run's host-results.json (A.results), which \`hostbench.py report\` reads.
return out
