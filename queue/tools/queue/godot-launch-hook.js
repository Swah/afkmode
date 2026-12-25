#!/usr/bin/env node
'use strict';
// Mandatory PreToolUse hook for every queue worker (Claude, Codex, Qwen, Antigravity): refuses unsafe Godot or
// project-refused launches (AGENT_QUEUE_REFUSED_COMMANDS) and tool calls naming a denied path
// (AGENT_QUEUE_DENIED_PATHS, a JSON array resolved by the runner from the host checkout's
// WorkerDeniedPaths, never from the worktree the agent edits).
// --antigravity: agy's hook protocol (https://antigravity.google/docs/hooks): the call arrives as
// toolCall {name, args} and a refusal is {decision: 'deny', reason}. AGENT_QUEUE_WRITE_ROOTS (a JSON array,
// the worktree first) names the folders its file tools may change.
const fs = require('fs');
const { decide } = require('./godot-launch-policy.js');
const antigravity = process.argv.includes('--antigravity');
const deny = reason => process.stdout.write(JSON.stringify(antigravity
  ? { decision: 'deny', reason }
  // Claude, Codex and Qwen all use the PreToolUse response shape.
  : { hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'deny', permissionDecisionReason: reason } }));
try {
  const denied = JSON.parse(process.env.AGENT_QUEUE_DENIED_PATHS || 'null');
  if (!Array.isArray(denied)) throw new Error('AGENT_QUEUE_DENIED_PATHS is missing or not a JSON array');
  const event = JSON.parse(fs.readFileSync(0, 'utf8').replace(/^﻿/, ''));
  const writeRoots = antigravity ? JSON.parse(process.env.AGENT_QUEUE_WRITE_ROOTS || '[]') : [];
  const reason = decide(event, denied, { hostCommands: antigravity, writeRoots });
  if (reason) deny(reason);
} catch (error) {
  console.error(`Queue worker guard could not inspect tool input: ${error.message}`);
  // Fail closed; never silently disable the guard. agy documents no exit-code refusal, so its
  // answer is the documented deny decision.
  if (antigravity) deny(`Queue worker guard could not inspect tool input: ${error.message}`);
  else process.exitCode = 2;
}
