export class MipActionError extends Error {
  constructor(message, status = 503) {
    super(message);
    this.name = "MipActionError";
    this.status = status;
  }
}

async function mipActionRequest(config, path, { method = "POST", body, fetchImpl = fetch, timeoutMs = 10_000 } = {}) {
  if (!config.operatorToken) {
    throw new MipActionError("X402_OPERATOR_TOKEN is required for action governance", 503);
  }
  const target = new URL(path, config.upstreamUrl);
  let response;
  try {
    response = await fetchImpl(target, {
      method,
      headers: {
        "content-type": "application/json",
        authorization: `Bearer ${config.operatorToken}`,
      },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch (error) {
    throw new MipActionError(`MIP action governance unreachable: ${error.message}`, 503);
  }

  const text = await response.text();
  let data = {};
  try {
    data = text ? JSON.parse(text) : {};
  } catch {
    data = { error: text.slice(0, 200) };
  }
  if (!response.ok) {
    throw new MipActionError(data.error || `MIP action governance HTTP ${response.status}`, response.status);
  }
  return data;
}

export function mipOperatorRequest(config, path, payload, options = {}) {
  return mipActionRequest(config, path, { ...options, body: payload });
}

export function preflightAction(config, payload, options = {}) {
  return mipActionRequest(config, "/operator/actions/preflight", { ...options, body: payload });
}

export function reserveAction(config, payload, options = {}) {
  return mipActionRequest(config, "/operator/actions/reserve", { ...options, body: payload });
}

export function updateActionExecution(config, payload, options = {}) {
  return mipActionRequest(config, "/operator/actions/execution", { ...options, body: payload });
}

export async function fetchHires(config, { fetchImpl = fetch } = {}) {
  const target = new URL("/agents?showcase_only=1&limit=50", config.upstreamUrl);
  try {
    const response = await fetchImpl(target, { signal: AbortSignal.timeout(5_000) });
    if (!response.ok) return [];
    const data = await response.json();
    const agents = Array.isArray(data?.agents) ? data.agents : [];
    return agents
      .filter((agent) => agent && typeof agent === "object" && agent.agent_id)
      .map((agent) => ({
        agent_id: String(agent.agent_id),
        name: String(agent.name || agent.agent_id),
        offers: Array.isArray(agent.service_offers)
          ? agent.service_offers
              .filter((offer) => offer && typeof offer === "object")
              .map((offer) => ({
                offer_id: String(offer.offer_id || ""),
                title: String(offer.title || ""),
                description: String(offer.description || ""),
                conditions: String(offer.conditions || ""),
                price_specks: String(offer.price_specks ?? ""),
                delivery_hours: String(offer.delivery_hours ?? ""),
                revisions: String(offer.revisions ?? ""),
                version: String(offer.version || ""),
              }))
          : [],
      }));
  } catch {
    return [];
  }
}
