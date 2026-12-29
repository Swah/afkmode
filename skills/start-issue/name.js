'use strict';
// Names the thread that runs this after an issue, "#81 Follow the queue from a phone", so the owner finds it by number:
//   node name.js <issue>
// Run it inside the project's checkout. An Antigravity conversation is renamed here (its own "conversations" skill
// documents the call). Only Claude itself can rename a Claude thread, so there it prints the name to use.

const { execFileSync } = require('child_process');
const { threadName } = require('../../queue/tools/queue/dashboard/threads.js');

async function nameThread(issue) {
  const title = JSON.parse(execFileSync('gh', ['issue', 'view', String(issue), '--json', 'title'], { encoding: 'utf8', windowsHide: true })).title;
  const name = threadName(issue, title);
  const { ANTIGRAVITY_CONVERSATION_ID: id, ANTIGRAVITY_LS_ADDRESS: address, ANTIGRAVITY_CSRF_TOKEN: token } = process.env;
  if (!id) {
    process.stdout.write(`Now rename this thread to "${name}" with the set_session_title tool (session_id "self").\n`);
    return;
  }
  if (!/^(?:127\.0\.0\.1|localhost|\[::1\]):\d+$/.test(address || '')) throw new Error('Antigravity gave this command no local address to rename the conversation with.');
  const answer = await fetch(`http://${address}/product.v1.ConversationService/UpdateConversation`, {
    method: 'POST', headers: { 'content-type': 'application/json', 'connect-protocol-version': '1', 'x-antigravity-csrf-token': token || '' },
    body: JSON.stringify({ conversationId: id, annotations: { title: name } }),
  });
  if (!answer.ok) throw new Error(`Antigravity did not rename the conversation (${answer.status}).`);
  process.stdout.write(`This conversation is now called "${name}".\n`);
}

module.exports = { nameThread };

if (require.main === module) {
  const issue = Number(process.argv[2]);
  if (!Number.isSafeInteger(issue) || issue <= 0) { process.stderr.write('Usage: node name.js <issue>\n'); process.exit(1); }
  nameThread(issue).catch((e) => { process.stderr.write(`${e.message}\n`); process.exit(1); });
}
