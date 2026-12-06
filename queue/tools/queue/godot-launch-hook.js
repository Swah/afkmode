#!/usr/bin/env node
'use strict';
// Mandatory PreToolUse hook for every queue worker (Claude, Codex, Qwen): refuses unsafe Godot or
// project-refused launches (AGENT_QUEUE_REFUSED_COMMANDS) and tool calls naming a denied path
// (AGENT_QUEUE_DENIED_PATHS, a JSON array resolved by the runner from the host checkout's
// WorkerDeniedPaths, never from the worktree the agent edits).
const fs = require('fs');
const { decide } = require('./godot-launch-policy.js');
try {
  const denied = JSON.parse(process.env.AGENT_QUEUE_DENIED_PATHS || 'null');
  if (!Array.isArray(denied)) throw new Error('AGENT_QUEUE_DENIED_PATHS is missing or not a JSON array');
  const event = JSON.parse(fs.readFileSync(0, 'utf8').replace(/^﻿/, ''));
  const reason = decide(event, denied);
  if (reason) {
    // Claude, Codex and Qwen all use the PreToolUse response shape.
    process.stdout.write(JSON.stringify({ hookSpecificOutput: {
      hookEventName: 'PreToolUse', permissionDecision: 'deny', permissionDecisionReason: reason,
    } }));
  }
} catch (error) {
  console.error(`Queue worker guard could not inspect tool input: ${error.message}`);
  process.exitCode = 2; // fail closed; never silently disable the guard
}
