import { test, expect, mock } from 'claude-code/testing'

const E = (changed: string[], rateLimits: any[]) => ({ changed, rateLimits }) as any

test('schreibt die Limits zuerst daneben und benennt dann um', async ($, on) => {
  const log: string[] = []
  mock.clock(on, { now: 1000 })
  on('fs.write', async (_$: any, e: any) => { log.push('write ' + e.path + ' ' + e.text); return { value: undefined } as any })
  on('fs.rename', async (_$: any, e: any) => { log.push('rename ' + e.to); return { value: undefined } as any })
  on('session.measure', async (_$: any, e: any) => ({ changed: e.changed }) as any)
  await $.session.measure(E(['context'], [{ kind: 'seven_day', percentUsed: 41, resetsAt: '2027-01-01T00:00:00Z' }]))
  expect(log.length).toBe(2)
  expect(log[0]).toContain('"percentUsed":41')
  expect(log[1]).toContain('limits.json')
})
