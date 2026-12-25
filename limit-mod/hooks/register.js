// install.sh ersetzt __STATE__ durch den Ordner ~/.agent-huddle.
export function register(on) {
  on('session.measure', async ($, e, next) => {
    if (e.rateLimits.length) {
      const t = await $.clock.now()
      const tmp = `__STATE__/.limits-${t}.tmp`
      const rateLimits = e.rateLimits.map(({ kind, percentUsed, resetsAt }) => ({ kind, percentUsed, resetsAt }))
      try {
        await $.fs.write(tmp, JSON.stringify({ t, rateLimits }))
        await $.fs.rename(tmp, '__STATE__/limits.json')
      } catch {}
    }
    return next(e)
  })
}
