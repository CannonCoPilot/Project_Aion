import type { FastifyInstance } from 'fastify'

// NO default. Upstream Alfred-Dev ran its PAI observability server on :4000; in Aion :4000 is
// LiteLLM. The old default therefore sent the observability bar's 10-second /pai/health poll to
// LiteLLM's /health, which runs a REAL completion on every configured model, so qwen3:32b and
// qwen3:8b (~42 GB) could never unload (found 2026-11-04 under high memory pressure). The PAI
// backend is not deployed here; until PAI_BACKEND_URL names it, these routes fetch nothing.
const PAI_BACKEND_URL = process.env.PAI_BACKEND_URL || ''

async function proxyPai(url: string): Promise<{ status: number; body: unknown }> {
  if (!PAI_BACKEND_URL) {
    return { status: 503, body: { error: 'PAI backend not configured (set PAI_BACKEND_URL)' } }
  }
  try {
    const res = await fetch(url)
    const body = await res.json()
    return { status: res.status, body }
  } catch {
    return { status: 503, body: { error: 'PAI backend unreachable' } }
  }
}

export async function paiProxyRoutes(app: FastifyInstance) {
  app.get('/api/pai/health', async (_req, reply) => {
    const { status, body } = await proxyPai(`${PAI_BACKEND_URL}/health`)
    return reply.status(status).send(body)
  })

  app.get('/api/pai/stats', async (_req, reply) => {
    const { status, body } = await proxyPai(`${PAI_BACKEND_URL}/stats`)
    return reply.status(status).send(body)
  })

  app.get<{ Querystring: { limit?: string; since?: string } }>(
    '/api/pai/events/recent',
    async (req, reply) => {
      const params = new URLSearchParams()
      if (req.query.limit) params.set('limit', req.query.limit)
      if (req.query.since) params.set('since', req.query.since)
      const qs = params.toString()
      const url = `${PAI_BACKEND_URL}/events/recent${qs ? '?' + qs : ''}`
      const { status, body } = await proxyPai(url)
      return reply.status(status).send(body)
    }
  )

  app.get('/api/pai/patterns', async (_req, reply) => {
    const { status, body } = await proxyPai(`${PAI_BACKEND_URL}/api/patterns`)
    return reply.status(status).send(body)
  })

  app.get('/api/pai/infra-status', async (_req, reply) => {
    const { status, body } = await proxyPai(`${PAI_BACKEND_URL}/api/infra-status`)
    return reply.status(status).send(body)
  })

  app.get<{ Params: { sessionId: string } }>(
    '/api/pai/events/session/:sessionId',
    async (req, reply) => {
      const { status, body } = await proxyPai(
        `${PAI_BACKEND_URL}/events/session/${encodeURIComponent(req.params.sessionId)}`
      )
      return reply.status(status).send(body)
    }
  )
}
