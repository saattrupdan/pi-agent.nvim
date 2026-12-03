#!/bin/sh
set -eu

node --input-type=module <<'JS'
import assert from 'node:assert/strict';
import { readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import statusExtension from './lua/pi-agent/status.ts';

const path = join(tmpdir(), `pi-agent-status-test-${process.pid}`);
process.env.PI_AGENT_STATUS_FILE = path;
const handlers = new Map();
const listeners = new Map();
const events = {
  on: (name, handler) => listeners.set(name, handler),
  emit: (name, data) => listeners.get(name)?.(data),
};
statusExtension({ events, on: (name, handler) => handlers.set(name, handler) });

function expectStatus(value, label) {
  assert.equal(readFileSync(path, 'utf8'), value, label);
}

function emit(name) {
  handlers.get(name)?.({}, { sessionManager: { getSessionId: () => "test-session" } });
}

try {
  assert.ok(handlers.has('agent_settled'), 'completion uses final settlement');
  expectStatus('idle');
  emit('session_start');
  expectStatus('idle');
  emit('before_agent_start');
  expectStatus('working');
  emit('agent_start');
  emit('agent_end');
  expectStatus('working');
  emit('agent_start');
  emit('agent_end');
  emit('agent_before_settle');
  expectStatus('working');
  emit('agent_settled');
  expectStatus('finished:1');

  emit('agent_start');
  expectStatus('working');
  emit('ui_prompt_start');
  expectStatus('need_input');
  emit('ui_prompt_end');
  expectStatus('working');
  emit('agent_end');
  expectStatus('working');
  emit('agent_settled');
  expectStatus('finished:2');
  emit('session_start');
  expectStatus('idle');

  events.emit('loop:state', { active: true });
  expectStatus('working', 'loop starts before its agent turn');
  emit('agent_start');
  emit('agent_settled');
  expectStatus('working', 'checking/waiting/compacting remain work after settlement');
  emit('ui_prompt_start');
  expectStatus('need_input');
  emit('ui_prompt_end');
  expectStatus('working');
  emit('agent_start');
  events.emit('loop:state', { active: false });
  events.emit('loop:completed', { outcome: 'finished' });
  emit('agent_settled');
  expectStatus('finished:3', 'terminal verdict completes once, even before settlement');

  events.emit('loop:state', { active: true });
  emit('agent_start');
  emit('agent_settled');
  events.emit('loop:state', { active: false });
  expectStatus('idle', 'manual stop between iterations is not completion');
  events.emit('loop:state', { active: true });
  emit('agent_start');
  events.emit('loop:state', { active: false });
  emit('agent_settled');
  expectStatus('idle', 'manual stop during an iteration is not completion');
  emit('agent_start');
  emit('agent_settled');
  expectStatus('finished:4', 'ordinary prompts still complete after a loop');

  emit('session_start');
  emit('agent_start');
  const job = (owner, count, sessionId = 'test-session') => events.emit('background:state', { owner, count, sessionId });
  job('bash', 1);
  job('python', 1);
  emit('agent_settled');
  expectStatus('working', 'settlement with background jobs is not completion');
  job('bash', 0);
  expectStatus('working', 'another runtime still has a job');
  emit('ui_prompt_start');
  expectStatus('need_input');
  emit('ui_prompt_end');
  expectStatus('working');
  job('other', 2, 'another-session');
  job('python', 0);
  expectStatus('idle', 'unrelated conversations do not count');
  emit('agent_start');
  emit('agent_settled');
  expectStatus('finished:5', 'the completion follow-up finishes normally');
  job('bash', 1);
  emit('session_start');
  expectStatus('idle', 'session switch clears old background counts');

  let activeHandlers = handlers;
  for (const handoff of ['isolated_new_branch', 'clean-up-isolated-branch']) {
    activeHandlers.get('agent_start')?.();
    expectStatus('working', `${handoff} starts working`);
    const resumedHandlers = new Map();
    statusExtension({ events, on: (name, handler) => resumedHandlers.set(name, handler) });
    expectStatus('working', `${handoff} keeps working on process startup`);
    resumedHandlers.get('session_start')?.({ reason: 'startup' }, { sessionManager: { getSessionId: () => 'test-session' } });
    expectStatus('working', `${handoff} keeps working through session start`);
    resumedHandlers.get('before_agent_start')?.();
    expectStatus('working', `${handoff} stays working for the continuation`);
    resumedHandlers.get('agent_settled')?.();
    expectStatus('finished:1', `${handoff} completes after continuation`);
    activeHandlers = resumedHandlers;
  }
  console.log('Pi status lifecycle remains working until settlement.');
} finally {
  rmSync(path, { force: true });
  delete process.env.PI_AGENT_STATUS_FILE;
}
JS
